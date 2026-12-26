# SPDX-License-Identifier: MPL-2.0
"""G2 Engine: Qwen3-ASR-1.7B + Qwen3-ForcedAligner-0.6B (MLX) + DiariZen (VBx)."""

from __future__ import annotations

import json
import os
import subprocess
import tempfile
import time
from pathlib import Path
from typing import List, Optional

from ..alignment import align_words_with_diarization, build_exclusive_turns
from ..audio_prep import probe_audio
from ..env_guard import SpeechStoragePaths
from ..models import (
    DiarizationTurn,
    EngineMetadata,
    EngineMetrics,
    TranscriptSegment,
    TranscriptionResult,
)
from .base import (
    EngineAvailability,
    EngineUnavailableError,
    TranscriptionEngine,
    get_peak_rss_mb,
    release_accelerator_memory,
)
from .qwen3_mlx import (
    DEFAULT_QWEN3_ALIGNER_MODEL,
    DEFAULT_QWEN3_ASR_MODEL,
    run_qwen3_asr_and_align,
)

DEFAULT_DIARIZEN_MODEL = "BUT-FIT/diarizen-wavlm-large-s80-md-v2"


class DiariZenQwenEngine(TranscriptionEngine):
    """G2: Far-field Chinese champion DiariZen + MLX Qwen3-ASR-1.7B + ForcedAligner-0.6B."""

    engine_id = "g2_diarizen"
    engine_name = "G2: Qwen3-ASR-1.7B + ForcedAligner-0.6B (MLX) + DiariZen"

    def __init__(
        self,
        storage_paths: Optional[SpeechStoragePaths] = None,
        *,
        asr_model_id: str = DEFAULT_QWEN3_ASR_MODEL,
        aligner_model_id: str = DEFAULT_QWEN3_ALIGNER_MODEL,
        diarizer_model_id: str = DEFAULT_DIARIZEN_MODEL,
        hotwords: Optional[List[str]] = None,
        enforce_storage: bool = True,
    ) -> None:
        super().__init__(storage_paths=storage_paths, enforce_storage=enforce_storage)
        self.asr_model_id = asr_model_id
        self.aligner_model_id = aligner_model_id
        self.diarizer_model_id = diarizer_model_id
        self.hotwords = hotwords

    @property
    def diarizen_python(self) -> Path:
        return self.storage_paths.diarizen_venv_dir / "bin" / "python"

    def check_availability(self) -> EngineAvailability:
        if not self.diarizen_python.is_file():
            return EngineAvailability(
                engine_id=self.engine_id,
                available=False,
                reason=f"DiariZen 隔离虚拟环境不存在: {self.diarizen_python}",
            )
        try:
            import mlx_audio  # noqa: F401
        except ImportError:
            return EngineAvailability(
                engine_id=self.engine_id,
                available=False,
                reason="缺少 mlx-audio 依赖",
            )
        return EngineAvailability(engine_id=self.engine_id, available=True, reason="ready (ungated)")

    def _run_diarizen_subprocess(
        self,
        wav_16k_path: Path,
        *,
        min_speakers: Optional[int],
        max_speakers: Optional[int],
    ) -> dict:
        script_path = Path(__file__).with_name("diarizen_subprocess.py")
        with tempfile.NamedTemporaryFile(
            dir=str(self.storage_paths.tmp_dir),
            suffix=".diarizen.json",
            delete=False,
        ) as tmp:
            out_json = Path(tmp.name)

        try:
            cmd = [
                str(self.diarizen_python),
                str(script_path),
                "--wav",
                str(wav_16k_path),
                "--model",
                self.diarizer_model_id,
                "--out-json",
                str(out_json),
            ]
            if min_speakers is not None:
                cmd.extend(["--min-speakers", str(min_speakers)])
            if max_speakers is not None:
                cmd.extend(["--max-speakers", str(max_speakers)])

            env = os.environ.copy()
            env.update(self.storage_paths.as_env_dict())

            timeout = max(300, int(probe_audio(wav_16k_path).duration_sec * 4 + 120))
            def invoke(command):
                return subprocess.run(command, capture_output=True, text=True,
                                      env=env, check=False, timeout=timeout)
            proc = invoke(cmd)
            fallback = proc.returncode == 75
            if fallback:  # exit the failed process first to release MPS allocations
                proc = invoke(cmd + ["--cpu"])
            if proc.returncode != 0:
                raise RuntimeError(
                    f"DiariZen subprocess failed (rc={proc.returncode}): "
                    f"{proc.stderr.strip() or proc.stdout.strip()}"
                )
            payload = json.loads(out_json.read_text(encoding="utf-8"))
            payload["fallback"] = fallback
            return payload
        finally:
            if out_json.exists():
                out_json.unlink(missing_ok=True)

    def transcribe(
        self,
        wav_16k_path: Path,
        *,
        source_audio_path: Optional[Path] = None,
        language: str = "zh",
        min_speakers: Optional[int] = None,
        max_speakers: Optional[int] = None,
    ) -> TranscriptionResult:
        avail = self.check_availability()
        if not avail.available:
            raise EngineUnavailableError(f"{self.engine_name}: {avail.reason}")

        wav_path = Path(wav_16k_path).expanduser().resolve()
        meta = probe_audio(wav_path)
        t0 = time.perf_counter()

        # Step 1: Isolated DiariZen subprocess (PyTorch exits & frees 100% RAM before MLX loads)
        diar_payload = self._run_diarizen_subprocess(
            wav_path,
            min_speakers=min_speakers,
            max_speakers=max_speakers,
        )
        diar_total = time.perf_counter() - t0
        raw_turns = [DiarizationTurn.model_validate(t) for t in diar_payload.get("turns", [])]
        exclusive_turns, _ = build_exclusive_turns(raw_turns)

        # Step 2: MLX Qwen3-ASR-1.7B + Qwen3-ForcedAligner-0.6B
        qwen_out = run_qwen3_asr_and_align(
            wav_path,
            asr_model_id=self.asr_model_id,
            aligner_model_id=self.aligner_model_id,
            language=language,
            hotwords=self.hotwords,
        )

        # Step 3: Word-level alignment with overlap retention & boundary snapping
        t_align_merge = time.perf_counter()
        if qwen_out.words and raw_turns:
            segments = align_words_with_diarization(
                qwen_out.words,
                raw_turns,
                exclusive_turns=exclusive_turns,
            )
        elif qwen_out.raw_text:
            spk = raw_turns[0].speaker_id if raw_turns else "SPEAKER_01"
            segments = [
                TranscriptSegment(
                    index=0,
                    start=0.0,
                    end=round(meta.duration_sec, 3),
                    speaker_id=spk,
                    raw_text=qwen_out.raw_text,
                    words=qwen_out.words,
                )
            ]
        else:
            segments = []
        merge_sec = round(time.perf_counter() - t_align_merge, 3)

        elapsed = round(time.perf_counter() - t0, 3)
        rtf = round(elapsed / meta.duration_sec, 4) if meta.duration_sec > 0 else 0.0
        peak_rss = max(get_peak_rss_mb(), float(diar_payload.get("peak_rss_mb", 0.0)))
        speakers = sorted({s.speaker_id for s in segments} | set(diar_payload.get("speakers", [])))

        release_accelerator_memory()
        return TranscriptionResult(
            source_audio_path=str(source_audio_path or wav_path),
            prepared_wav_path=str(wav_path),
            sample_rate=meta.sample_rate,
            channels=meta.channels,
            language=language,
            segments=segments,
            speakers=speakers,
            raw_full_text=qwen_out.raw_text,
            warnings=["MPS 分离不可用，已改用 CPU 完成。"] if diar_payload.get("fallback") else [],
            metrics=EngineMetrics(
                audio_duration_sec=round(meta.duration_sec, 3),
                elapsed_sec=elapsed,
                rtf=rtf,
                peak_rss_mb=round(peak_rss, 2),
                stage_timings_sec={
                    "diarizen_sec": round(diar_total, 3),
                    "diarizen_load_sec": diar_payload.get("load_sec", 0),
                    "diarizen_" + diar_payload.get("device", "cpu") + "_sec": diar_payload.get("infer_sec", 0),
                    "qwen3_asr_sec": qwen_out.asr_sec,
                    "qwen3_align_sec": qwen_out.align_sec,
                    "word_merge_sec": merge_sec,
                },
            ),
            engine=EngineMetadata(
                engine_id=self.engine_id,
                engine_name=self.engine_name,
                mode="local",
                asr_model=self.asr_model_id,
                aligner_model=self.aligner_model_id,
                diarizer_model=self.diarizer_model_id,
                extra={"diarizen_turns_count": len(raw_turns)},
            ),
        )
