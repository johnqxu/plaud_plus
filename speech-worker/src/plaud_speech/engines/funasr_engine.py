# SPDX-License-Identifier: MPL-2.0
"""G4 Engine: Classic Chinese Baseline — FunASR (Paraformer-zh + FSMN-VAD + CT-Punc + CAM++)."""

from __future__ import annotations

import time
from pathlib import Path
from typing import Any, List, Optional

from ..audio_prep import probe_audio
from ..env_guard import SpeechStoragePaths
from ..models import (
    EngineMetadata,
    EngineMetrics,
    TranscriptSegment,
    TranscriptionResult,
    WordTimestamp,
)
from .base import (
    EngineAvailability,
    EngineUnavailableError,
    TranscriptionEngine,
    get_peak_rss_mb,
    release_accelerator_memory,
)

DEFAULT_FUNASR_ASR = "paraformer-zh"
DEFAULT_FUNASR_VAD = "fsmn-vad"
DEFAULT_FUNASR_PUNC = "ct-punc"
DEFAULT_FUNASR_SPK = "cam++"


def _normalize_funasr_speaker(raw_spk: Any) -> str:
    if raw_spk is None:
        return "SPEAKER_01"
    s = str(raw_spk).strip()
    if s.isdigit():
        num = int(s)
        # FunASR cam++ speaker IDs are often 0-based integers
        return f"SPEAKER_{num + 1:02d}"
    if s.upper().startswith("SPEAKER"):
        return s.upper()
    return f"SPEAKER_{s}"


class FunASRCamPPEngine(TranscriptionEngine):
    """G4: Industrial Chinese baseline using FunASR Paraformer-zh + CAM++ 3D-Speaker."""

    engine_id = "g4_funasr"
    engine_name = "G4: FunASR (Paraformer-zh + FSMN-VAD + CT-Punc + CAM++)"

    def __init__(
        self,
        storage_paths: Optional[SpeechStoragePaths] = None,
        *,
        asr_model: str = DEFAULT_FUNASR_ASR,
        vad_model: str = DEFAULT_FUNASR_VAD,
        punc_model: str = DEFAULT_FUNASR_PUNC,
        spk_model: str = DEFAULT_FUNASR_SPK,
        device: str = "cpu",
        enforce_storage: bool = True,
    ) -> None:
        super().__init__(storage_paths=storage_paths, enforce_storage=enforce_storage)
        self.asr_model = asr_model
        self.vad_model = vad_model
        self.punc_model = punc_model
        self.spk_model = spk_model
        self.device = device

    def check_availability(self) -> EngineAvailability:
        try:
            import funasr  # noqa: F401
            import modelscope  # noqa: F401
        except ImportError:
            return EngineAvailability(
                engine_id=self.engine_id,
                available=False,
                reason="缺少 funasr / modelscope 依赖",
            )
        return EngineAvailability(engine_id=self.engine_id, available=True, reason="ready (ungated, ModelScope)")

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
        from funasr import AutoModel

        # Work around PyTorch ARM macOS oneDNN/MKL-DNN primitive error in FunASR BiLSTM CIF predictor
        if hasattr(torch.backends, "mkldnn"):
            torch.backends.mkldnn.enabled = False

        wav_path = Path(wav_16k_path).expanduser().resolve()
        meta = probe_audio(wav_path)

        t0 = time.perf_counter()
        model = AutoModel(
            model=self.asr_model,
            vad_model=self.vad_model,
            punc_model=self.punc_model,
            spk_model=self.spk_model,
            device=self.device,
            disable_update=True,
        )
        t_load = time.perf_counter()
        try:
            gen_kwargs = {
                "input": str(wav_path),
                "batch_size_s": 300,
                "sentence_timestamp": True,
            }
            if max_speakers is not None and min_speakers is not None and min_speakers == max_speakers:
                gen_kwargs["preset_spk_num"] = max_speakers
            res = model.generate(**gen_kwargs)
        finally:
            del model
            release_accelerator_memory()
        t_end = time.perf_counter()

        segments: List[TranscriptSegment] = []
        raw_full_text = ""

        if res and isinstance(res, list):
            item = res[0]
            raw_full_text = str(item.get("text", "")).strip()
            sentence_info = item.get("sentence_info") or []
            for sent in sentence_info:
                text = str(sent.get("text", "")).strip()
                if not text:
                    continue
                start_ms = float(sent.get("start", 0.0))
                end_ms = float(sent.get("end", start_ms))
                spk = _normalize_funasr_speaker(sent.get("spk"))

                words: List[WordTimestamp] = []
                ts_list = sent.get("timestamp") or []
                clean_chars = [c for c in text if not c.isspace()]
                if ts_list and len(ts_list) == len(clean_chars):
                    for ch, pair in zip(clean_chars, ts_list):
                        words.append(
                            WordTimestamp(
                                word=ch,
                                start=round(float(pair[0]) / 1000.0, 3),
                                end=round(float(pair[1]) / 1000.0, 3),
                                speaker_id=spk,
                            )
                        )

                segments.append(
                    TranscriptSegment(
                        index=len(segments),
                        start=round(start_ms / 1000.0, 3),
                        end=round(end_ms / 1000.0, 3),
                        speaker_id=spk,
                        raw_text=text,
                        words=words,
                    )
                )

            if not segments and raw_full_text:
                segments.append(
                    TranscriptSegment(
                        index=0,
                        start=0.0,
                        end=round(meta.duration_sec, 3),
                        speaker_id="SPEAKER_01",
                        raw_text=raw_full_text,
                    )
                )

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
            raw_full_text=raw_full_text,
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
                asr_model=self.asr_model,
                diarizer_model=f"{self.vad_model}+{self.spk_model}",
                extra={"punc_model": self.punc_model, "device": self.device},
            ),
        )
