# SPDX-License-Identifier: MPL-2.0
"""Command-line interface for Plaud Plus Speech Worker.

Supports:
- `doctor`: Verify external disk storage guard, env vars, ffmpeg, engines, and local LLM endpoints.
- `transcribe`: Transcribe & diarize a single audio file (subprocess-isolated by default).
- `benchmark`: Run A/B benchmarks across engines with full subprocess memory isolation.
- `voiceprint`: Enroll, list, rename, delete, and match local speaker voiceprints.
- `refine`: Apply local OMLX/MTPLX light proofreading & meeting minutes to a transcript JSON.
- `export-orbit`: Export transcript JSON into Obsidian `orbit` inbox package (dry-run safe).
"""

from __future__ import annotations

import argparse
import contextlib
import fcntl
import time
import json
import sys
import tempfile
from pathlib import Path
from typing import List, Optional, Sequence

from .audio_prep import prepare_wav_16k_mono, probe_audio
from .benchmark import run_ab_benchmark, run_engine_subprocess
from .env_guard import check_hf_token, enforce_external_storage, verify_active_env_not_in_home
from .engines import create_engine, list_engine_availabilities
from .llm_refiner import LocalLLMRefiner
from .models import TranscriptionResult
from .orbit_exporter import OrbitExporter
from .voiceprint import VoiceprintRegistry


def _cmd_doctor(args: argparse.Namespace) -> int:
    paths = enforce_external_storage()
    env_snapshot = verify_active_env_not_in_home()
    avail = list_engine_availabilities(storage_paths=paths)
    refiner = LocalLLMRefiner()
    llm_ep = refiner.probe_endpoint()
    payload = {
        "storage_root": str(paths.root),
        "env_verified_outside_home": True,
        "cache_env": env_snapshot,
        "hf_token_present": bool(check_hf_token(paths)),
        "engines": [
            {
                "engine_id": a.engine_id,
                "available": a.available,
                "mode": a.mode,
                "requires_hf_token": a.requires_hf_token,
                "reason": a.reason,
            }
            for a in avail
        ],
        "local_llm_endpoint": (
            {"base_url": llm_ep.base_url, "model_id": llm_ep.model_id} if llm_ep else None
        ),
    }
    print(json.dumps(payload, ensure_ascii=False, indent=2))
    return 0


def _emit_progress(stage: str) -> None:
    print(f"PROGRESS:{stage}", file=sys.stderr, flush=True)


def _cmd_transcribe(args: argparse.Namespace) -> int:
    paths = enforce_external_storage()
    input_path = Path(args.audio).expanduser().resolve()
    source_path = Path(args.source_audio).expanduser().resolve() if args.source_audio else input_path
    out_path = Path(args.output).expanduser().resolve()

    if not args.in_process:
        started = time.monotonic()
        # Subprocess isolation: guarantees 100% memory release when command finishes
        if args.skip_prep:
            wav_path = input_path
            cleanup_wav = False
        else:
            _emit_progress("preparing_audio")
            tmp = tempfile.NamedTemporaryFile(dir=str(paths.tmp_dir), suffix=".16k.wav", delete=False)
            tmp.close()
            wav_path = prepare_wav_16k_mono(
                input_path,
                Path(tmp.name),
                start_sec=args.start_sec,
                duration_sec=args.duration_sec,
            )
            cleanup_wav = True
        try:
            prepared = time.monotonic()
            _emit_progress(f"running_engine:{args.engine}")
            res = run_engine_subprocess(
                wav_path,
                source_audio_path=source_path,
                engine_id=args.engine,
                out_json_path=out_path,
                storage_paths=paths,
                language=args.language,
                min_speakers=args.min_speakers,
                max_speakers=args.max_speakers,
            )
            stages = res.metrics.stage_timings_sec
            stages["decode_sec"] = round(prepared - started, 3)
            stages["engine_sec"] = round(time.monotonic() - prepared, 3)
            if args.match_voiceprints:
                _emit_progress("matching_voiceprints")
                t = time.monotonic()
                try:
                    reg = VoiceprintRegistry(paths.voiceprints_dir)
                    try:
                        with contextlib.redirect_stdout(sys.stderr):
                            res, _ = reg.identify_result(res, wav_path)
                    finally:
                        reg.extractor.unload()
                except Exception as error:
                    res.warnings.append(f"声纹匹配已跳过，未自动署名：{error}")
                res.metrics.stage_timings_sec["voiceprint_sec"] = round(time.monotonic() - t, 3)
            if args.refine:
                _emit_progress("refining_llm")
                t = time.monotonic()
                res = LocalLLMRefiner(enabled=True).refine(res)
                res.metrics.stage_timings_sec["refine_sec"] = round(time.monotonic() - t, 3)
            res.metrics.elapsed_sec = round(time.monotonic() - started, 3)
            res.metrics.stage_timings_sec["total_sec"] = res.metrics.elapsed_sec
            res.metrics.rtf = round(res.metrics.elapsed_sec / max(res.metrics.audio_duration_sec, .001), 4)
            res.to_json_file(out_path)
            _emit_progress("completed")
        finally:
            if cleanup_wav and wav_path.exists():
                wav_path.unlink(missing_ok=True)
        print(
            json.dumps(
                {
                    "status": "ok",
                    "engine": res.engine.engine_id,
                    "output": str(out_path),
                    "segments": len(res.segments),
                    "speakers": res.speakers,
                    "elapsed_sec": res.metrics.elapsed_sec,
                    "rtf": res.metrics.rtf,
                    "peak_rss_mb": res.metrics.peak_rss_mb,
                },
                ensure_ascii=False,
            )
        )
        return 0

    # In-process execution (invoked by subprocess wrapper or explicitly requested)
    if args.skip_prep:
        wav_path = input_path
        cleanup_wav = False
    else:
        tmp = tempfile.NamedTemporaryFile(dir=str(paths.tmp_dir), suffix=".16k.wav", delete=False)
        tmp.close()
        wav_path = prepare_wav_16k_mono(
            input_path,
            Path(tmp.name),
            start_sec=args.start_sec,
            duration_sec=args.duration_sec,
        )
        cleanup_wav = True

    engine = create_engine(args.engine, storage_paths=paths)
    try:
        res = engine.transcribe(
            wav_path,
            source_audio_path=source_path,
            language=args.language,
            min_speakers=args.min_speakers,
            max_speakers=args.max_speakers,
        )
        res.to_json_file(out_path)
    finally:
        engine.unload()
        if cleanup_wav and wav_path.exists():
            wav_path.unlink(missing_ok=True)
    return 0


def _cmd_benchmark(args: argparse.Namespace) -> int:
    paths = enforce_external_storage()
    entries = run_ab_benchmark(
        args.audios,
        engine_ids=args.engines,
        out_dir=args.out_dir,
        storage_paths=paths,
        language=args.language,
        min_speakers=args.min_speakers,
        max_speakers=args.max_speakers,
    )
    print(json.dumps([e.__dict__ for e in entries], ensure_ascii=False, indent=2))
    return 0


def _cmd_voiceprint(args: argparse.Namespace) -> int:
    paths = enforce_external_storage()
    store_dir = Path(args.store_dir) if args.store_dir else paths.voiceprints_dir
    store_dir.mkdir(parents=True, exist_ok=True)
    with (store_dir / ".lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_SH if args.vp_action == "list" else fcntl.LOCK_EX)
        try:
            output = sys.stdout
            with contextlib.redirect_stdout(sys.stderr):
                return _voiceprint_action(args, paths, VoiceprintRegistry(store_dir), output)
        except Exception as error:
            print(f"声纹操作失败：{error}", file=sys.stderr)
            return 2


def _voiceprint_action(args, paths, reg, output) -> int:
    def reply(data):
        print(json.dumps(data, ensure_ascii=False), file=output)

    if args.vp_action == "list":
        profs = reg.list_speakers()
        reply([p.__dict__ for p in profs])
        return 0

    if args.vp_action == "enroll":
        src = Path(args.audio).expanduser().resolve()
        meta = probe_audio(src)
        tmp = tempfile.NamedTemporaryFile(dir=str(paths.tmp_dir), suffix=".16k.wav", delete=False)
        tmp.close()
        wav_path = prepare_wav_16k_mono(src, Path(tmp.name))
        try:
            start = args.start if args.start is not None else 0.0
            end = args.end if args.end is not None else meta.duration_sec
            prof = reg.enroll(args.name, wav_path, [(start, end)], min_segment_sec=args.min_sec)
            reply(prof.__dict__)
        finally:
            reg.extractor.unload()
            wav_path.unlink(missing_ok=True)
        return 0

    if args.vp_action == "enroll-speaker":
        res = TranscriptionResult.from_json_file(Path(args.transcript_json))
        src = Path(args.audio).expanduser().resolve() if args.audio else Path(res.source_audio_path).expanduser().resolve()
        target_segs = [(s.start, s.end) for s in res.segments if s.speaker_id == args.speaker_id and not s.is_overlap]
        other_segs = [(s.start, s.end) for s in res.segments if s.speaker_id != args.speaker_id or s.is_overlap]
        if not target_segs:
            print(json.dumps({"error": f"没有可用的非重叠发言，请换一位说话人或录音：{args.speaker_id}"}, ensure_ascii=False), file=sys.stderr)
            return 2
        tmp = tempfile.NamedTemporaryFile(dir=str(paths.tmp_dir), suffix=".16k.wav", delete=False)
        tmp.close()
        wav_path = prepare_wav_16k_mono(src, Path(tmp.name))
        try:
            prof = reg.enroll(
                args.name,
                wav_path,
                target_segs,
                all_other_segments=other_segs,
                min_segment_sec=args.min_sec,
            )
            reply(prof.__dict__)
        finally:
            reg.extractor.unload()
            wav_path.unlink(missing_ok=True)
        return 0

    if args.vp_action == "delete":
        ok = reg.delete_speaker(args.uuid)
        reply({"deleted": ok, "uuid": args.uuid})
        return 0 if ok else 1

    if args.vp_action == "rename":
        prof = reg.rename_speaker(args.uuid, args.name)
        reply(prof.__dict__)
        return 0

    return 1


def _cmd_refine(args: argparse.Namespace) -> int:
    enforce_external_storage()
    res = TranscriptionResult.from_json_file(Path(args.transcript_json))
    refiner = LocalLLMRefiner(enabled=not args.disable, glossary=args.glossary or [])
    refined = refiner.refine(res)
    out_path = Path(args.output) if args.output else Path(args.transcript_json)
    refined.to_json_file(out_path)
    print(
        json.dumps(
            refined.refinement.model_dump(mode="json") if refined.refinement else {},
            ensure_ascii=False,
            indent=2,
        )
    )
    return 0


def _cmd_export_orbit(args: argparse.Namespace) -> int:
    enforce_external_storage()
    res = TranscriptionResult.from_json_file(Path(args.transcript_json))
    if args.preview_only:
        exporter = OrbitExporter(
            out_root=args.out_root,
            client_id=args.client_id,
            allow_real_orbit_vault=True,  # preview performs zero writes
        )
        info = exporter.preview(res, title=args.title)
        print(json.dumps(info, ensure_ascii=False, indent=2))
        return 0
    exporter = OrbitExporter(
        out_root=args.out_root,
        client_id=args.client_id,
        allow_real_orbit_vault=args.allow_real_orbit_vault,
    )
    out = exporter.export(
        res,
        title=args.title,
        use_refined=not args.raw_only,
        prevent_overwrite=not args.allow_overwrite,
    )
    print(
        json.dumps(
            {
                "package_dir": str(out.package_dir),
                "source_md": str(out.source_md_path),
                "transcript_md": str(out.transcript_md_path),
                "summary_md": str(out.summary_md_path) if out.summary_md_path else None,
                "record_uuid": out.record_uuid,
                "relative_package_path": out.relative_package_path,
            },
            ensure_ascii=False,
            indent=2,
        )
    )
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(prog="plaud-speech", description="Plaud Plus Local Speech Worker")
    sub = parser.add_subparsers(dest="command", required=True)

    p_doc = sub.add_parser("doctor", help="Check external disk guard, engines, and local LLM endpoints")
    p_doc.set_defaults(func=_cmd_doctor)

    p_tr = sub.add_parser("transcribe", help="Transcribe and diarize an audio file")
    p_tr.add_argument("audio", help="Input audio path (.ogg / .wav / .m4a)")
    p_tr.add_argument("--engine", default="g2_diarizen", help="Engine ID (g2_diarizen, g3_moss, g4_funasr, g1_pyannote)")
    p_tr.add_argument("--output", required=True, help="Output TranscriptionResult JSON path")
    p_tr.add_argument("--source-audio", default=None, help="Original source audio path (when using prepared WAV)")
    p_tr.add_argument("--language", default="zh")
    p_tr.add_argument("--start-sec", type=float, default=None)
    p_tr.add_argument("--duration-sec", type=float, default=None)
    p_tr.add_argument("--min-speakers", type=int, default=None)
    p_tr.add_argument("--max-speakers", type=int, default=None)
    p_tr.add_argument("--skip-prep", action="store_true", help="Input is already 16 kHz mono WAV")
    p_tr.add_argument("--in-process", action="store_true", help="Run inside current process instead of child subprocess")
    p_tr.add_argument("--match-voiceprints", action="store_true", help="Run local voiceprint matching after diarization")
    p_tr.add_argument("--refine", action="store_true", help="Run local OMLX/MTPLX light proofreading & summary")
    p_tr.set_defaults(func=_cmd_transcribe)

    p_bm = sub.add_parser("benchmark", help="Run subprocess-isolated A/B benchmark across engines")
    p_bm.add_argument("audios", nargs="+", help="One or more audio files to benchmark")
    p_bm.add_argument("--engines", nargs="+", default=["g1_pyannote", "g2_diarizen", "g3_moss", "g4_funasr"])
    p_bm.add_argument("--out-dir", default="/tmp/plaud-speech-ab")
    p_bm.add_argument("--language", default="zh")
    p_bm.add_argument("--min-speakers", type=int, default=None)
    p_bm.add_argument("--max-speakers", type=int, default=None)
    p_bm.set_defaults(func=_cmd_benchmark)

    p_vp = sub.add_parser("voiceprint", help="Manage local speaker voiceprint registry")
    p_vp.add_argument("--store-dir", default=None)
    vp_sub = p_vp.add_subparsers(dest="vp_action", required=True)
    vp_sub.add_parser("list", help="List enrolled speakers")

    vp_en = vp_sub.add_parser("enroll", help="Enroll a speaker from an audio file")
    vp_en.add_argument("--name", required=True)
    vp_en.add_argument("--audio", required=True)
    vp_en.add_argument("--start", type=float, default=None)
    vp_en.add_argument("--end", type=float, default=None)
    vp_en.add_argument("--min-sec", type=float, default=1.5)

    vp_en_spk = vp_sub.add_parser("enroll-speaker", help="Enroll a speaker using clean non-overlapping turns from a transcript JSON")
    vp_en_spk.add_argument("--transcript-json", required=True)
    vp_en_spk.add_argument("--speaker-id", required=True)
    vp_en_spk.add_argument("--name", required=True)
    vp_en_spk.add_argument("--audio", default=None)
    vp_en_spk.add_argument("--min-sec", type=float, default=1.5)

    vp_del = vp_sub.add_parser("delete", help="Delete an enrolled speaker by UUID")
    vp_del.add_argument("--uuid", required=True)

    vp_ren = vp_sub.add_parser("rename", help="Rename an enrolled speaker by UUID")
    vp_ren.add_argument("--uuid", required=True)
    vp_ren.add_argument("--name", required=True)
    p_vp.set_defaults(func=_cmd_voiceprint)

    p_ref = sub.add_parser("refine", help="Apply local LLM light proofreading & meeting minutes")
    p_ref.add_argument("transcript_json")
    p_ref.add_argument("--output", default=None)
    p_ref.add_argument("--disable", action="store_true")
    p_ref.add_argument("--glossary", nargs="*", default=None)
    p_ref.set_defaults(func=_cmd_refine)

    p_exp = sub.add_parser("export-orbit", help="Export transcript JSON in Obsidian orbit format")
    p_exp.add_argument("transcript_json")
    p_exp.add_argument("--out-root", default="/tmp/plaud-speech-ab/orbit-dryrun")
    p_exp.add_argument("--client-id", default="plaud-plus")
    p_exp.add_argument("--title", default=None)
    p_exp.add_argument("--raw-only", action="store_true")
    p_exp.add_argument("--preview-only", action="store_true")
    p_exp.add_argument("--allow-overwrite", action="store_true")
    p_exp.add_argument("--allow-real-orbit-vault", action="store_true")
    p_exp.set_defaults(func=_cmd_export_orbit)

    return parser


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    return int(args.func(args))


if __name__ == "__main__":
    raise SystemExit(main())
