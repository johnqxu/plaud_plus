# SPDX-License-Identifier: MPL-2.0
"""G3 Engine: End-to-End MOSS-Transcribe-Diarize (0.9B MLX via mlx-audio)."""

from __future__ import annotations

import re
import time
from pathlib import Path
from typing import List, Optional

from ..audio_prep import probe_audio
from ..env_guard import SpeechStoragePaths
from ..models import (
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

DEFAULT_MOSS_MODEL = "majentik/MOSS-Transcribe-Diarize-MLX-8bit"
SPEAKER_PREFIX_RE = re.compile(r"^\[(?P<spk>S\d+)\]\s*")


def normalize_moss_speaker(raw_speaker: Optional[str]) -> str:
    if not raw_speaker:
        return "SPEAKER_01"
    s = raw_speaker.strip().upper()
    if s.startswith("S") and s[1:].isdigit():
        return f"SPEAKER_{int(s[1:]):02d}"
    return s


class MossTranscribeDiarizeEngine(TranscriptionEngine):
    """G3: Single-pass joint ASR + Speaker Diarization with MOSS-Transcribe-Diarize (0.9B MLX)."""

    engine_id = "g3_moss"
    engine_name = "G3: MOSS-Transcribe-Diarize (0.9B MLX)"

    def __init__(
        self,
        storage_paths: Optional[SpeechStoragePaths] = None,
        *,
        model_id: str = DEFAULT_MOSS_MODEL,
        hotwords: Optional[List[str]] = None,
        max_tokens: int = 4096,
        enforce_storage: bool = True,
    ) -> None:
        super().__init__(storage_paths=storage_paths, enforce_storage=enforce_storage)
        self.model_id = model_id
        self.hotwords = hotwords
        self.max_tokens = max_tokens

    def check_availability(self) -> EngineAvailability:
        try:
            from mlx_audio.stt.models import moss_transcribe_diarize  # noqa: F401
        except ImportError:
            return EngineAvailability(
                engine_id=self.engine_id,
                available=False,
                reason="缺少 mlx-audio (moss_transcribe_diarize) 依赖",
            )
        return EngineAvailability(engine_id=self.engine_id, available=True, reason="ready (ungated)")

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

        from mlx_audio.stt.utils import load_model

        wav_path = Path(wav_16k_path).expanduser().resolve()
        meta = probe_audio(wav_path)

        t0 = time.perf_counter()
        model = load_model(self.model_id)
        # Fix Conv1d weight layout for community 8-bit checkpoints whose whisper_encoder
        # conv weights remained in PyTorch (out, in, kernel=3) instead of MLX (out, kernel=3, in).
        encoder = getattr(getattr(model, "model", None), "whisper_encoder", None)
        if encoder is not None:
            for conv_name in ("conv1", "conv2"):
                conv = getattr(encoder, conv_name, None)
                if conv is not None and hasattr(conv, "weight"):
                    w = conv.weight
                    if len(w.shape) == 3 and w.shape[1] != 3 and w.shape[2] == 3:
                        conv.weight = w.swapaxes(1, 2)
        t_load = time.perf_counter()
        try:
            out = model.generate(
                str(wav_path),
                max_tokens=self.max_tokens,
                temperature=0.0,
                hotwords=self.hotwords,
                verbose=False,
            )
        finally:
            del model
            release_accelerator_memory()
        t_end = time.perf_counter()

        segments: List[TranscriptSegment] = []
        raw_segs = getattr(out, "segments", None) or []
        for seg in raw_segs:
            start = round(float(seg.get("start", 0.0)), 3)
            end = round(float(seg.get("end", meta.duration_sec)), 3)
            text = str(seg.get("text", "")).strip()
            spk_raw = seg.get("speaker_id")
            m = SPEAKER_PREFIX_RE.match(text)
            if m:
                spk_raw = spk_raw or m.group("spk")
                text = text[m.end() :].strip()
            if not text:
                continue
            segments.append(
                TranscriptSegment(
                    index=len(segments),
                    start=start,
                    end=max(end, start),
                    speaker_id=normalize_moss_speaker(spk_raw),
                    raw_text=text,
                )
            )

        full_text = "\n".join(s.raw_text for s in segments).strip() or str(getattr(out, "text", "")).strip()
        speakers = sorted({s.speaker_id for s in segments})
        elapsed = round(t_end - t0, 3)
        rtf = round(elapsed / meta.duration_sec, 4) if meta.duration_sec > 0 else 0.0

        return TranscriptionResult(
            source_audio_path=str(source_audio_path or wav_path),
            prepared_wav_path=str(wav_path),
            sample_rate=meta.sample_rate,
            channels=meta.channels,
            language=language,
            segments=segments,
            speakers=speakers,
            raw_full_text=full_text,
            metrics=EngineMetrics(
                audio_duration_sec=round(meta.duration_sec, 3),
                elapsed_sec=elapsed,
                rtf=rtf,
                peak_rss_mb=get_peak_rss_mb(),
                stage_timings_sec={
                    "load_sec": round(t_load - t0, 3),
                    "infer_sec": round(t_end - t_load, 3),
                },
            ),
            engine=EngineMetadata(
                engine_id=self.engine_id,
                engine_name=self.engine_name,
                mode="local",
                asr_model=self.model_id,
                diarizer_model=self.model_id,
                extra={
                    "generation_tokens": getattr(out, "generation_tokens", None),
                    "generation_tps": round(float(getattr(out, "generation_tps", 0.0) or 0.0), 2),
                },
            ),
        )
