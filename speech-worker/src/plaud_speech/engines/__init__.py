# SPDX-License-Identifier: MPL-2.0
"""Pluggable transcription & diarization engine registry."""

from __future__ import annotations

from typing import Dict, List, Optional, Type

from ..env_guard import SpeechStoragePaths
from .base import EngineAvailability, EngineUnavailableError, TranscriptionEngine
from .cloud_stub import (
    AliyunBailianConfig,
    AliyunTingwuBailianEngine,
    CloudEngineNotConfiguredError,
    CloudTranscriptionEngine,
    VolcengineDoubaoConfig,
    VolcengineDoubaoEngine,
)
from .diarizen_engine import DiariZenQwenEngine
from .funasr_engine import FunASRCamPPEngine
from .moss_engine import MossTranscribeDiarizeEngine
from .pyannote_engine import PyannoteQwenEngine

ENGINE_REGISTRY: Dict[str, Type[TranscriptionEngine]] = {
    "g1_pyannote": PyannoteQwenEngine,
    "g2_diarizen": DiariZenQwenEngine,
    "g3_moss": MossTranscribeDiarizeEngine,
    "g4_funasr": FunASRCamPPEngine,
    "cloud_aliyun_bailian": AliyunTingwuBailianEngine,
    "cloud_volcengine_doubao": VolcengineDoubaoEngine,
}


def create_engine(
    engine_id: str,
    storage_paths: Optional[SpeechStoragePaths] = None,
    *,
    enforce_storage: bool = True,
    **kwargs,
) -> TranscriptionEngine:
    key = engine_id.strip().lower()
    if key not in ENGINE_REGISTRY:
        valid = ", ".join(sorted(ENGINE_REGISTRY.keys()))
        raise ValueError(f"Unknown engine_id={engine_id!r}. Valid engines: {valid}")
    cls = ENGINE_REGISTRY[key]
    return cls(storage_paths=storage_paths, enforce_storage=enforce_storage, **kwargs)


def list_engine_availabilities(
    storage_paths: Optional[SpeechStoragePaths] = None,
    *,
    enforce_storage: bool = True,
) -> List[EngineAvailability]:
    results: List[EngineAvailability] = []
    for engine_id in ENGINE_REGISTRY:
        eng = create_engine(engine_id, storage_paths=storage_paths, enforce_storage=enforce_storage)
        results.append(eng.check_availability())
    return results


__all__ = [
    "ENGINE_REGISTRY",
    "EngineAvailability",
    "EngineUnavailableError",
    "TranscriptionEngine",
    "CloudTranscriptionEngine",
    "CloudEngineNotConfiguredError",
    "AliyunBailianConfig",
    "AliyunTingwuBailianEngine",
    "VolcengineDoubaoConfig",
    "VolcengineDoubaoEngine",
    "PyannoteQwenEngine",
    "DiariZenQwenEngine",
    "MossTranscribeDiarizeEngine",
    "FunASRCamPPEngine",
    "create_engine",
    "list_engine_availabilities",
]
