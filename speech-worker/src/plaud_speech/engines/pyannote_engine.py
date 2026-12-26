# SPDX-License-Identifier: MPL-2.0
"""G1 Engine: Qwen3-ASR-1.7B + Qwen3-ForcedAligner-0.6B (MLX) + pyannote community-1.

Respects HuggingFace repository gating strictly: if no HF token is configured locally,
availability reports False with an explicit user-facing instruction and skips cleanly.
"""

from __future__ import annotations

import time
from pathlib import Path
from typing import List, Optional

from ..alignment import align_words_with_diarization, build_exclusive_turns
from ..audio_prep import probe_audio
from ..env_guard import SpeechStoragePaths, check_hf_token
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

DEFAULT_PYANNOTE_MODEL = "pyannote/speaker-diarization-community-1"


class PyannoteQwenEngine(TranscriptionEngine):
    """G1: MLX Qwen3-ASR-1.7B + ForcedAligner-0.6B + pyannote speaker-diarization-community-1."""

    engine_id = "g1_pyannote"
    engine_name = "G1: Qwen3-ASR-1.7B + ForcedAligner-0.6B (MLX) + pyannote community-1"

    def __init__(
        self,
        storage_paths: Optional[SpeechStoragePaths] = None,
        *,
        asr_model_id: str = DEFAULT_QWEN3_ASR_MODEL,
        aligner_model_id: str = DEFAULT_QWEN3_ALIGNER_MODEL,
        diarizer_model_id: str = DEFAULT_PYANNOTE_MODEL,
        hotwords: Optional[List[str]] = None,
        enforce_storage: bool = True,
    ) -> None:
        super().__init__(storage_paths=storage_paths, enforce_storage=enforce_storage)
        self.asr_model_id = asr_model_id
        self.aligner_model_id = aligner_model_id
        self.diarizer_model_id = diarizer_model_id
        self.hotwords = hotwords

    def check_availability(self) -> EngineAvailability:
        token = check_hf_token(self.storage_paths)
        if not token:
            return EngineAvailability(
                engine_id=self.engine_id,
                available=False,
                requires_hf_token=True,
                reason=(
                    "跳过：未检测到本机 HuggingFace Token。"
                    f"{self.diarizer_model_id} 为门控仓库，需配置 HF_TOKEN 并在 HuggingFace 页面同意协议后启用。"
                ),
            )
        try:
            import pyannote.audio  # noqa: F401
        except ImportError:
            return EngineAvailability(
                engine_id=self.engine_id,
                available=False,
                requires_hf_token=True,
                reason="已检测到 HF Token，但当前环境尚未安装 pyannote.audio>=4.0（可选扩展依赖 [pyannote]）。",
            )
        return EngineAvailability(
            engine_id=self.engine_id,
            available=True,
            requires_hf_token=True,
            reason="ready (HF token configured)",
        )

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

        import torch
        from pyannote.audio import Pipeline

        token = check_hf_token(self.storage_paths)
        wav_path = Path(wav_16k_path).expanduser().resolve()
        meta = probe_audio(wav_path)
        t0 = time.perf_counter()

        # Step 1: pyannote community-1 (unload before MLX loads)
        t_diar0 = time.perf_counter()
        pipeline = Pipeline.from_pretrained(self.diarizer_model_id, token=token)
        if torch.backends.mps.is_available():
            pipeline.to(torch.device("mps"))
        try:
            kwargs = {}
            if min_speakers is not None:
                kwargs["min_speakers"] = min_speakers
            if max_speakers is not None:
                kwargs["max_speakers"] = max_speakers
            output = pipeline(str(wav_path), **kwargs)
        finally:
            del pipeline
            release_accelerator_memory()
        diar_sec = round(time.perf_counter() - t_diar0, 3)

        # pyannote 4.x returns DiarizeOutput with .speaker_diarization and .exclusive_speaker_diarization
        raw_annotation = getattr(output, "speaker_diarization", output)
        excl_annotation = getattr(output, "exclusive_speaker_diarization", None)

        raw_turns: List[DiarizationTurn] = []
        for turn, _, speaker in raw_annotation.itertracks(yield_label=True):
            raw_turns.append(
                DiarizationTurn(start=round(turn.start, 3), end=round(turn.end, 3), speaker_id=str(speaker))
            )

        if excl_annotation is not None:
            exclusive_turns = [
                DiarizationTurn(start=round(turn.start, 3), end=round(turn.end, 3), speaker_id=str(speaker))
                for turn, _, speaker in excl_annotation.itertracks(yield_label=True)
            ]
        else:
            exclusive_turns, _ = build_exclusive_turns(raw_turns)

        # Step 2: MLX Qwen3-ASR + ForcedAligner
        qwen_out = run_qwen3_asr_and_align(
            wav_path,
            asr_model_id=self.asr_model_id,
            aligner_model_id=self.aligner_model_id,
            language=language,
            hotwords=self.hotwords,
        )

        # Step 3: Word-level alignment
        if qwen_out.words and raw_turns:
            segments = align_words_with_diarization(
                qwen_out.words,
                raw_turns,
                exclusive_turns=exclusive_turns,
            )
        elif qwen_out.raw_text:
            segments = [
                TranscriptSegment(
                    index=0,
                    start=0.0,
                    end=round(meta.duration_sec, 3),
                    speaker_id=raw_turns[0].speaker_id if raw_turns else "SPEAKER_01",
                    raw_text=qwen_out.raw_text,
                    words=qwen_out.words,
                )
            ]
        else:
            segments = []

        elapsed = round(time.perf_counter() - t0, 3)
        rtf = round(elapsed / meta.duration_sec, 4) if meta.duration_sec > 0 else 0.0
        speakers = sorted({s.speaker_id for s in segments})

        return TranscriptionResult(
            source_audio_path=str(source_audio_path or wav_path),
            prepared_wav_path=str(wav_path),
            sample_rate=meta.sample_rate,
            channels=meta.channels,
            language=language,
            segments=segments,
            speakers=speakers,
            raw_full_text=qwen_out.raw_text,
            metrics=EngineMetrics(
                audio_duration_sec=round(meta.duration_sec, 3),
                elapsed_sec=elapsed,
                rtf=rtf,
                peak_rss_mb=get_peak_rss_mb(),
                stage_timings_sec={
                    "pyannote_sec": diar_sec,
                    "qwen3_asr_sec": qwen_out.asr_sec,
                    "qwen3_align_sec": qwen_out.align_sec,
                },
            ),
            engine=EngineMetadata(
                engine_id=self.engine_id,
                engine_name=self.engine_name,
                mode="local",
                asr_model=self.asr_model_id,
                aligner_model=self.aligner_model_id,
                diarizer_model=self.diarizer_model_id,
            ),
        )
