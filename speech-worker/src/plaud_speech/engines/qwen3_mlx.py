# SPDX-License-Identifier: MPL-2.0
"""Shared MLX Qwen3-ASR-1.7B + Qwen3-ForcedAligner-0.6B transcription and alignment helper."""

from __future__ import annotations

import gc
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Dict, List, Optional, Tuple

import numpy as np
import soundfile as sf

from ..models import WordTimestamp
from .base import release_accelerator_memory

DEFAULT_QWEN3_ASR_MODEL = "mlx-community/Qwen3-ASR-1.7B-8bit"
DEFAULT_QWEN3_ALIGNER_MODEL = "mlx-community/Qwen3-ForcedAligner-0.6B-8bit"

LANGUAGE_MAP = {
    "zh": "Chinese",
    "zh-cn": "Chinese",
    "chinese": "Chinese",
    "en": "English",
    "english": "English",
    "auto": None,
}


@dataclass
class Qwen3ASRAlignOutput:
    raw_text: str
    words: List[WordTimestamp]
    asr_sec: float
    align_sec: float


def reattach_punctuation(asr_text: str, aligned_words: List[WordTimestamp]) -> List[WordTimestamp]:
    """Re-attach punctuation from Qwen3-ASR text onto ForcedAligner word spans."""
    if not asr_text or not aligned_words:
        return aligned_words

    result: List[WordTimestamp] = []
    cursor = 0
    text_len = len(asr_text)

    for idx, item in enumerate(aligned_words):
        tok = item.word.strip()
        if not tok:
            continue
        pos = asr_text.find(tok, cursor)
        if pos == -1:
            pos = asr_text.lower().find(tok.lower(), cursor)

        if pos != -1:
            # Attach any leading punctuation between previous cursor and this token to previous word
            between = asr_text[cursor:pos].strip()
            if between and result:
                result[-1] = result[-1].model_copy(update={"word": result[-1].word + between})
            cursor = pos + len(tok)

        result.append(item.model_copy(update={"word": tok}))

        if idx == len(aligned_words) - 1 and cursor < text_len:
            tail = asr_text[cursor:].strip()
            if tail:
                result[-1] = result[-1].model_copy(update={"word": result[-1].word + tail})

    return result


def run_qwen3_asr_and_align(
    wav_16k_path: Path,
    *,
    asr_model_id: str = DEFAULT_QWEN3_ASR_MODEL,
    aligner_model_id: str = DEFAULT_QWEN3_ALIGNER_MODEL,
    language: str = "zh",
    hotwords: Optional[List[str]] = None,
    max_align_chunk_sec: float = 240.0,
) -> Qwen3ASRAlignOutput:
    """Run MLX Qwen3-ASR-1.7B followed by Qwen3-ForcedAligner-0.6B with explicit memory release.

    Audio longer than `max_align_chunk_sec` (default 240s < 300s aligner limit) is chunked
    automatically so both models stay well within context and memory limits.
    """
    from mlx_audio.stt.utils import load_model

    audio_np, sr = sf.read(str(wav_16k_path), dtype="float32")
    if audio_np.ndim > 1:
        audio_np = audio_np.mean(axis=1)
    if sr != 16000:
        raise ValueError(f"Expected 16 kHz WAV input, got {sr} Hz: {wav_16k_path}")

    total_samples = len(audio_np)
    chunk_samples = int(max_align_chunk_sec * sr)
    chunks: List[Tuple[np.ndarray, float]] = []
    if total_samples == 0:
        return Qwen3ASRAlignOutput(raw_text="", words=[], asr_sec=0.0, align_sec=0.0)

    for offset in range(0, total_samples, chunk_samples):
        piece = audio_np[offset : min(offset + chunk_samples, total_samples)]
        if len(piece) > 0:
            chunks.append((piece, offset / sr))

    qwen_lang = LANGUAGE_MAP.get(language.lower(), "Chinese")

    # Stage 1: Qwen3-ASR-1.7B (unload immediately after finishing)
    t0 = time.perf_counter()
    asr_model = load_model(asr_model_id)
    chunk_texts: List[str] = []
    try:
        for piece, _ in chunks:
            out = asr_model.generate(
                piece,
                language=qwen_lang,
                hotwords=hotwords,
                verbose=False,
            )
            txt = (out.text or "").strip() if hasattr(out, "text") else str(out).strip()
            chunk_texts.append(txt)
    finally:
        del asr_model
        release_accelerator_memory()
    asr_sec = round(time.perf_counter() - t0, 3)

    full_text = "\n".join(t for t in chunk_texts if t).strip()
    if not full_text:
        return Qwen3ASRAlignOutput(raw_text="", words=[], asr_sec=asr_sec, align_sec=0.0)

    # Stage 2: Qwen3-ForcedAligner-0.6B (unload immediately after finishing)
    t1 = time.perf_counter()
    aligner_model = load_model(aligner_model_id)
    align_lang = qwen_lang or "Chinese"
    all_words: List[WordTimestamp] = []
    try:
        for (piece, offset_sec), txt in zip(chunks, chunk_texts):
            if not txt:
                continue
            aligned = aligner_model.generate(piece, text=txt, language=align_lang)
            chunk_words: List[WordTimestamp] = []
            items = aligned.items if hasattr(aligned, "items") else []
            for item in items:
                chunk_words.append(
                    WordTimestamp(
                        word=str(item.text),
                        start=round(float(item.start_time) + offset_sec, 3),
                        end=round(float(item.end_time) + offset_sec, 3),
                    )
                )
            chunk_words = reattach_punctuation(txt, chunk_words)
            all_words.extend(chunk_words)
    finally:
        del aligner_model
        release_accelerator_memory()
        gc.collect()
    align_sec = round(time.perf_counter() - t1, 3)

    return Qwen3ASRAlignOutput(
        raw_text=full_text,
        words=all_words,
        asr_sec=asr_sec,
        align_sec=align_sec,
    )
