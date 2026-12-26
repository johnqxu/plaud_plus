# SPDX-License-Identifier: MPL-2.0
"""Base engine abstractions, availability checks, and memory release helpers."""

from __future__ import annotations

import gc
import os
import resource
import sys
from abc import ABC, abstractmethod
from dataclasses import dataclass
from pathlib import Path
from typing import Optional

from ..env_guard import SpeechStoragePaths, enforce_external_storage
from ..models import TranscriptionResult


class EngineUnavailableError(RuntimeError):
    """Raised when an engine cannot run due to missing token, dependency, or config."""


@dataclass(frozen=True)
class EngineAvailability:
    engine_id: str
    available: bool
    reason: str = "ready"
    requires_hf_token: bool = False
    mode: str = "local"


def get_peak_rss_mb() -> float:
    """Return peak RSS of the current process in MiB (macOS ru_maxrss is in bytes)."""
    ru = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss
    if sys.platform == "darwin":
        return round(ru / (1024 * 1024), 2)
    return round(ru / 1024, 2)


def get_current_rss_mb() -> float:
    """Return current RSS of this process in MiB via psutil when available."""
    try:
        import psutil

        return round(psutil.Process(os.getpid()).memory_info().rss / (1024 * 1024), 2)
    except Exception:
        return get_peak_rss_mb()


def release_accelerator_memory() -> None:
    """Explicitly release MLX Metal cache, PyTorch MPS/CUDA cache, and Python GC."""
    gc.collect()
    try:
        import mlx.core as mx

        if hasattr(mx, "clear_cache"):
            mx.clear_cache()
        elif hasattr(mx, "metal") and hasattr(mx.metal, "clear_cache"):
            mx.metal.clear_cache()
    except Exception:
        pass
    try:
        import torch

        if hasattr(torch, "mps") and torch.backends.mps.is_available():
            torch.mps.empty_cache()
        if torch.cuda.is_available():
            torch.cuda.empty_cache()
    except Exception:
        pass
    gc.collect()


class TranscriptionEngine(ABC):
    """Unified interface implemented by all local and cloud speech engines."""

    engine_id: str = "base"
    engine_name: str = "BaseEngine"
    mode: str = "local"

    def __init__(
        self,
        storage_paths: Optional[SpeechStoragePaths] = None,
        *,
        enforce_storage: bool = True,
    ) -> None:
        if storage_paths is not None:
            self.storage_paths = storage_paths
        elif enforce_storage:
            self.storage_paths = enforce_external_storage()
        else:
            self.storage_paths = enforce_external_storage(
                root=Path("/tmp/plaud-speech-test-root"),
                min_free_gb=0.01,
                allow_home_for_tests=True,
                create_dirs=True,
            )

    @abstractmethod
    def check_availability(self) -> EngineAvailability:
        """Return whether this engine can run in the current environment."""

    @abstractmethod
    def transcribe(
        self,
        wav_16k_path: Path,
        *,
        source_audio_path: Optional[Path] = None,
        language: str = "zh",
        min_speakers: Optional[int] = None,
        max_speakers: Optional[int] = None,
    ) -> TranscriptionResult:
        """Run ASR + speaker diarization on a prepared 16 kHz mono WAV file."""

    def unload(self) -> None:
        """Drop model references and reclaim MLX/PyTorch memory."""
        release_accelerator_memory()
