# SPDX-License-Identifier: MPL-2.0
"""External-disk storage guard and environment enforcement.

Ensures all model weights, HuggingFace/ModelScope/Torch/uv caches, and temp files
stay strictly on `/Volumes/Speech/Models/speech` and never spill into `~/` on the
internal SSD.
"""

from __future__ import annotations

import os
import shutil
from dataclasses import dataclass
from pathlib import Path
from typing import Dict, Optional

DEFAULT_SPEECH_ROOT = Path("/Volumes/Speech/Models/speech")
DEFAULT_VOLUME_ROOT = Path("/Volumes/Speech")

ENV_CACHE_KEYS = (
    "HF_HOME",
    "HUGGINGFACE_HUB_CACHE",
    "MODELSCOPE_CACHE",
    "TORCH_HOME",
    "UV_CACHE_DIR",
    "PIP_CACHE_DIR",
    "XDG_CACHE_HOME",
    "TMPDIR",
)


class StorageGuardError(RuntimeError):
    """Raised when external disk is unavailable or a cache path points into ~/."""


@dataclass(frozen=True)
class SpeechStoragePaths:
    root: Path
    weights_dir: Path
    cache_dir: Path
    hf_home: Path
    hf_hub_cache: Path
    modelscope_cache: Path
    torch_home: Path
    uv_cache_dir: Path
    pip_cache_dir: Path
    xdg_cache_home: Path
    tmp_dir: Path
    voiceprints_dir: Path
    venv_dir: Path
    diarizen_venv_dir: Path

    def as_env_dict(self) -> Dict[str, str]:
        return {
            "PLAUD_SPEECH_ROOT": str(self.root),
            "HF_HOME": str(self.hf_home),
            "HUGGINGFACE_HUB_CACHE": str(self.hf_hub_cache),
            "MODELSCOPE_CACHE": str(self.modelscope_cache),
            "TORCH_HOME": str(self.torch_home),
            "UV_CACHE_DIR": str(self.uv_cache_dir),
            "PIP_CACHE_DIR": str(self.pip_cache_dir),
            "XDG_CACHE_HOME": str(self.xdg_cache_home),
            "TMPDIR": str(self.tmp_dir),
        }


def is_under_home(path: Path) -> bool:
    """Return True if path resolves inside the current user's home directory."""
    home = Path.home().resolve()
    resolved = path.expanduser().resolve()
    try:
        resolved.relative_to(home)
        return True
    except ValueError:
        return False


def build_storage_paths(root: Optional[Path] = None) -> SpeechStoragePaths:
    base = (
        Path(root)
        if root is not None
        else Path(os.environ.get("PLAUD_SPEECH_ROOT", str(DEFAULT_SPEECH_ROOT)))
    ).expanduser()
    cache = base / "cache"
    job = os.environ.get("PLAUD_WORKER_JOB", "")
    tmp = cache / "tmp"
    if job and len(job) == 36 and all(c in "0123456789ABCDEFabcdef-" for c in job):
        tmp = tmp / job
    return SpeechStoragePaths(
        root=base,
        weights_dir=base / "weights",
        cache_dir=cache,
        hf_home=cache / "hf",
        hf_hub_cache=cache / "hf" / "hub",
        modelscope_cache=cache / "modelscope",
        torch_home=cache / "torch",
        uv_cache_dir=cache / "uv",
        pip_cache_dir=cache / "pip",
        xdg_cache_home=cache / "xdg",
        tmp_dir=tmp,
        voiceprints_dir=base / "voiceprints",
        venv_dir=base / "venv",
        diarizen_venv_dir=base / "venv-diarizen",
    )


def enforce_external_storage(
    root: Optional[Path] = None,
    *,
    min_free_gb: float = 5.0,
    allow_home_for_tests: bool = False,
    create_dirs: bool = True,
) -> SpeechStoragePaths:
    """Validate external storage, reject ~/ write-back, and export cache env vars."""
    paths = build_storage_paths(root)

    if not allow_home_for_tests and is_under_home(paths.root):
        raise StorageGuardError(
            f"Refusing to place speech models/caches under home directory: {paths.root}. "
            f"Use external disk ({DEFAULT_SPEECH_ROOT})."
        )

    # When targeting the default external volume, verify it is mounted.
    if str(paths.root).startswith(str(DEFAULT_VOLUME_ROOT)) and not DEFAULT_VOLUME_ROOT.exists():
        raise StorageGuardError(
            f"External volume is not mounted: {DEFAULT_VOLUME_ROOT}. "
            "Refusing to fall back to internal SSD."
        )

    if create_dirs:
        for d in (
            paths.root,
            paths.weights_dir,
            paths.hf_home,
            paths.hf_hub_cache,
            paths.modelscope_cache,
            paths.torch_home,
            paths.uv_cache_dir,
            paths.pip_cache_dir,
            paths.xdg_cache_home,
            paths.tmp_dir,
            paths.voiceprints_dir,
        ):
            d.mkdir(parents=True, exist_ok=True)

    probe_dir = paths.root if paths.root.exists() else paths.root.parent
    usage = shutil.disk_usage(probe_dir)
    free_gb = usage.free / (1024**3)
    if free_gb < min_free_gb:
        raise StorageGuardError(
            f"Insufficient free space on {probe_dir}: {free_gb:.2f} GiB < {min_free_gb:.2f} GiB"
        )

    env_map = paths.as_env_dict()
    for key, val in env_map.items():
        if key in ENV_CACHE_KEYS and not allow_home_for_tests and is_under_home(Path(val)):
            raise StorageGuardError(f"Cache env var {key} resolved inside home directory: {val}")
        os.environ[key] = val

    return paths


def verify_active_env_not_in_home(allow_home_for_tests: bool = False) -> Dict[str, str]:
    """Assert that every active cache env var is set and points outside ~/."""
    snapshot: Dict[str, str] = {}
    for key in ENV_CACHE_KEYS:
        val = os.environ.get(key)
        if not val:
            raise StorageGuardError(f"Required cache environment variable is unset: {key}")
        if not allow_home_for_tests and is_under_home(Path(val)):
            raise StorageGuardError(f"Cache environment variable {key} points inside ~/: {val}")
        snapshot[key] = val
    return snapshot


def check_hf_token(paths: Optional[SpeechStoragePaths] = None) -> Optional[str]:
    """Read an existing HuggingFace token from standard env/file locations (read-only).

    Never attempts to bypass gated repositories. Returns None when no token exists.
    """
    for env_key in ("HF_TOKEN", "HUGGING_FACE_HUB_TOKEN", "HUGGINGFACE_HUB_TOKEN"):
        token = os.environ.get(env_key, "").strip()
        if token:
            return token

    candidate_files = []
    if paths is not None:
        candidate_files.append(paths.hf_home / "token")
    hf_home_env = os.environ.get("HF_HOME")
    if hf_home_env:
        candidate_files.append(Path(hf_home_env) / "token")
    candidate_files.append(Path.home() / ".cache" / "huggingface" / "token")

    for token_path in candidate_files:
        if token_path.is_file():
            content = token_path.read_text(encoding="utf-8").strip()
            if content:
                return content
    return None
