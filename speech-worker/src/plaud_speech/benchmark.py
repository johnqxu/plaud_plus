# SPDX-License-Identifier: MPL-2.0
"""Subprocess-isolated A/B benchmark runner across local speech engines (G1/G2/G3/G4).

Each engine runs in its own short-lived child process so MLX / PyTorch memory is 100%
reclaimed between runs and peak RSS measurements remain uncontaminated.
"""

from __future__ import annotations

import json
import os
import subprocess
import sys
import time
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import Dict, List, Optional, Sequence

from .audio_prep import prepare_wav_16k_mono, probe_audio
from .env_guard import SpeechStoragePaths, enforce_external_storage
from .engines import create_engine
from .models import TranscriptionResult


@dataclass
class BenchmarkEntry:
    audio_file: str
    audio_duration_sec: float
    engine_id: str
    engine_name: str
    status: str  # ok | skipped | failed
    reason: Optional[str] = None
    elapsed_sec: float = 0.0
    rtf: float = 0.0
    peak_rss_mb: float = 0.0
    speakers_detected: int = 0
    segments_count: int = 0
    chars_count: int = 0
    result_json_path: Optional[str] = None
    transcript_md_path: Optional[str] = None


def run_engine_subprocess(
    wav_16k_path: Path,
    *,
    source_audio_path: Path,
    engine_id: str,
    out_json_path: Path,
    storage_paths: SpeechStoragePaths,
    language: str = "zh",
    min_speakers: Optional[int] = None,
    max_speakers: Optional[int] = None,
    # The isolated diarizer has a duration-based deadline. Killing just its
    # parent on a fixed timer would strand the GPU child on long meetings.
    timeout_sec: Optional[int] = None,
) -> TranscriptionResult:
    """Execute a single engine transcription inside an isolated child Python process."""
    cmd = [
        sys.executable,
        "-m",
        "plaud_speech.cli",
        "transcribe",
        str(wav_16k_path),
        "--engine",
        engine_id,
        "--source-audio",
        str(source_audio_path),
        "--language",
        language,
        "--output",
        str(out_json_path),
        "--skip-prep",
        "--in-process",
    ]
    if min_speakers is not None:
        cmd.extend(["--min-speakers", str(min_speakers)])
    if max_speakers is not None:
        cmd.extend(["--max-speakers", str(max_speakers)])

    env = os.environ.copy()
    env.update(storage_paths.as_env_dict())
    src_dir = str(Path(__file__).resolve().parents[1])
    existing_pp = env.get("PYTHONPATH", "")
    if src_dir not in existing_pp.split(":"):
        env["PYTHONPATH"] = f"{src_dir}:{existing_pp}" if existing_pp else src_dir

    proc = subprocess.run(
        cmd,
        capture_output=True,
        text=True,
        env=env,
        timeout=timeout_sec,
        check=False,
    )
    if proc.returncode != 0:
        raise RuntimeError(
            f"Subprocess failed for {engine_id} (rc={proc.returncode}): "
            f"{proc.stderr.strip() or proc.stdout.strip()}"
        )
    return TranscriptionResult.from_json_file(out_json_path)


def run_ab_benchmark(
    audio_files: Sequence[Path | str],
    *,
    engine_ids: Sequence[str] = ("g1_pyannote", "g2_diarizen", "g3_moss", "g4_funasr"),
    out_dir: Path | str = Path("/tmp/plaud-speech-ab"),
    storage_paths: Optional[SpeechStoragePaths] = None,
    language: str = "zh",
    min_speakers: Optional[int] = None,
    max_speakers: Optional[int] = None,
) -> List[BenchmarkEntry]:
    """Run all requested engines in isolated subprocesses on one or more audio files."""
    paths = storage_paths or enforce_external_storage()
    out_root = Path(out_dir).expanduser().resolve()
    wav_dir = out_root / "wav_16k"
    results_dir = out_root / "results"
    wav_dir.mkdir(parents=True, exist_ok=True)
    results_dir.mkdir(parents=True, exist_ok=True)

    entries: List[BenchmarkEntry] = []

    for audio_item in audio_files:
        src = Path(audio_item).expanduser().resolve()
        meta = probe_audio(src)
        wav_path = wav_dir / f"{src.stem}_16k_mono.wav"
        prepare_wav_16k_mono(src, wav_path)

        for engine_id in engine_ids:
            eng = create_engine(engine_id, storage_paths=paths)
            avail = eng.check_availability()
            if not avail.available:
                entries.append(
                    BenchmarkEntry(
                        audio_file=src.name,
                        audio_duration_sec=round(meta.duration_sec, 3),
                        engine_id=engine_id,
                        engine_name=eng.engine_name,
                        status="skipped",
                        reason=avail.reason,
                    )
                )
                continue

            out_json = results_dir / f"{src.stem}__{engine_id}.json"
            out_md = results_dir / f"{src.stem}__{engine_id}.md"
            t0 = time.perf_counter()
            try:
                res = run_engine_subprocess(
                    wav_path,
                    source_audio_path=src,
                    engine_id=engine_id,
                    out_json_path=out_json,
                    storage_paths=paths,
                    language=language,
                    min_speakers=min_speakers,
                    max_speakers=max_speakers,
                )
                from .orbit_exporter import render_transcript_markdown

                out_md.write_text(render_transcript_markdown(res, use_refined=False), encoding="utf-8")
                entries.append(
                    BenchmarkEntry(
                        audio_file=src.name,
                        audio_duration_sec=round(meta.duration_sec, 3),
                        engine_id=engine_id,
                        engine_name=res.engine.engine_name,
                        status="ok",
                        elapsed_sec=res.metrics.elapsed_sec,
                        rtf=res.metrics.rtf,
                        peak_rss_mb=res.metrics.peak_rss_mb,
                        speakers_detected=len(res.speakers),
                        segments_count=len(res.segments),
                        chars_count=len(res.raw_full_text),
                        result_json_path=str(out_json),
                        transcript_md_path=str(out_md),
                    )
                )
            except Exception as exc:
                entries.append(
                    BenchmarkEntry(
                        audio_file=src.name,
                        audio_duration_sec=round(meta.duration_sec, 3),
                        engine_id=engine_id,
                        engine_name=eng.engine_name,
                        status="failed",
                        reason=str(exc),
                        elapsed_sec=round(time.perf_counter() - t0, 3),
                    )
                )

    summary_path = out_root / "benchmark_summary.json"
    summary_path.write_text(
        json.dumps([asdict(e) for e in entries], ensure_ascii=False, indent=2),
        encoding="utf-8",
    )
    return entries
