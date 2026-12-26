# SPDX-License-Identifier: MPL-2.0
"""Unified schemas for Plaud Plus speech transcription, diarization, and refinement."""

from __future__ import annotations

import json
from pathlib import Path
from typing import Any, Dict, List, Optional

from pydantic import BaseModel, Field


class WordTimestamp(BaseModel):
    word: str
    start: float
    end: float
    confidence: Optional[float] = None
    speaker_id: Optional[str] = None


class DiarizationTurn(BaseModel):
    start: float
    end: float
    speaker_id: str
    is_overlap: bool = False


class TranscriptSegment(BaseModel):
    index: int = 0
    start: float
    end: float
    speaker_id: str = "SPEAKER_01"
    speaker_name: Optional[str] = None
    match_status: str = "unknown"  # matched | suggested | unknown
    match_confidence: Optional[float] = None
    confidence: Optional[float] = None
    is_overlap: bool = False
    raw_text: str
    refined_text: Optional[str] = None
    words: List[WordTimestamp] = Field(default_factory=list)

    @property
    def display_speaker(self) -> str:
        if self.speaker_name:
            if self.match_status == "suggested":
                return f"{self.speaker_name}?"
            return self.speaker_name
        return format_speaker_label(self.speaker_id)

    @property
    def effective_text(self) -> str:
        return self.refined_text if self.refined_text is not None else self.raw_text


class EngineMetadata(BaseModel):
    engine_id: str
    engine_name: str
    mode: str = "local"  # local | cloud
    asr_model: Optional[str] = None
    aligner_model: Optional[str] = None
    diarizer_model: Optional[str] = None
    voiceprint_model: Optional[str] = None
    extra: Dict[str, Any] = Field(default_factory=dict)


class EngineMetrics(BaseModel):
    audio_duration_sec: float = 0.0
    elapsed_sec: float = 0.0
    rtf: float = 0.0
    peak_rss_mb: float = 0.0
    stage_timings_sec: Dict[str, float] = Field(default_factory=dict)


class ActionItem(BaseModel):
    owner: Optional[str] = None
    task: str
    timestamp: Optional[str] = None


class RefinementSummary(BaseModel):
    status: str = "disabled"  # ok | degraded | disabled
    endpoint: Optional[str] = None
    model: Optional[str] = None
    summary: str = ""
    key_topics: List[str] = Field(default_factory=list)
    decisions: List[str] = Field(default_factory=list)
    action_items: List[ActionItem] = Field(default_factory=list)
    corrections_count: int = 0
    error: Optional[str] = None


class TranscriptionResult(BaseModel):
    source_audio_path: str
    prepared_wav_path: Optional[str] = None
    sample_rate: int = 16000
    channels: int = 1
    language: str = "zh"
    segments: List[TranscriptSegment] = Field(default_factory=list)
    speakers: List[str] = Field(default_factory=list)
    raw_full_text: str = ""
    refined_full_text: Optional[str] = None
    metrics: EngineMetrics = Field(default_factory=EngineMetrics)
    engine: EngineMetadata
    refinement: Optional[RefinementSummary] = None
    warnings: List[str] = Field(default_factory=list)

    def to_json_file(self, path: Path) -> None:
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(
            json.dumps(self.model_dump(mode="json"), ensure_ascii=False, indent=2),
            encoding="utf-8",
        )

    @classmethod
    def from_json_file(cls, path: Path) -> "TranscriptionResult":
        data = json.loads(path.read_text(encoding="utf-8"))
        return cls.model_validate(data)


def format_speaker_label(speaker_id: str) -> str:
    """Normalize internal IDs like SPEAKER_00 / S01 into Orbit-friendly `Speaker N`."""
    raw = (speaker_id or "").strip()
    if not raw:
        return "Speaker 1"
    upper = raw.upper()
    for prefix in ("SPEAKER_", "SPEAKER ", "SPK_", "SPK", "S"):
        if upper.startswith(prefix):
            tail = upper[len(prefix) :].strip()
            if tail.isdigit():
                num = int(tail)
                # Convert 0-based speaker indices (SPEAKER_00) to 1-based display labels
                if prefix in ("SPEAKER_", "SPK_") and raw.endswith("00"):
                    return "Speaker 1"
                return f"Speaker {num if num >= 1 else num + 1}"
    if raw.isdigit():
        num = int(raw)
        return f"Speaker {num if num >= 1 else num + 1}"
    return raw


def format_hhmmss(seconds: float) -> str:
    """Format seconds as `HH:MM:SS` matching Obsidian orbit `转写.md` headings."""
    total = max(0, int(round(seconds)))
    hrs = total // 3600
    mins = (total % 3600) // 60
    secs = total % 60
    return f"{hrs:02d}:{mins:02d}:{secs:02d}"
