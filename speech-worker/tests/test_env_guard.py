# SPDX-License-Identifier: MPL-2.0
"""Unit tests for external-disk storage guard and HF token detection."""

from __future__ import annotations

import os
from pathlib import Path

import pytest

from plaud_speech.env_guard import (
    ENV_CACHE_KEYS,
    StorageGuardError,
    build_storage_paths,
    check_hf_token,
    enforce_external_storage,
    is_under_home,
    verify_active_env_not_in_home,
)


def test_is_under_home_detects_home_and_allows_tmp():
    assert is_under_home(Path.home() / ".cache" / "huggingface") is True
    assert is_under_home(Path("/tmp/plaud-speech-test")) is False


def test_enforce_external_storage_rejects_home_path(tmp_path):
    bad_root = Path.home() / ".plaud_speech_forbidden_test"
    with pytest.raises(StorageGuardError, match="home directory"):
        enforce_external_storage(root=bad_root, allow_home_for_tests=False)


def test_enforce_external_storage_sets_all_cache_env_vars(monkeypatch, tmp_path):
    test_root = tmp_path / "speech"
    for key in ENV_CACHE_KEYS:
        monkeypatch.delenv(key, raising=False)
    monkeypatch.delenv("PLAUD_SPEECH_ROOT", raising=False)
    paths = enforce_external_storage(
        root=test_root,
        min_free_gb=0.01,
        allow_home_for_tests=False,
        create_dirs=True,
    )
    snapshot = verify_active_env_not_in_home(allow_home_for_tests=False)
    for key in ENV_CACHE_KEYS:
        assert key in snapshot
        assert snapshot[key].startswith(str(test_root))
        assert not is_under_home(Path(snapshot[key]))
    assert paths.hf_home.is_dir()
    assert paths.modelscope_cache.is_dir()


def test_check_hf_token_reads_env_without_bypass(monkeypatch, tmp_path):
    monkeypatch.setenv("HOME", str(tmp_path))
    monkeypatch.setenv("HF_HOME", str(tmp_path / "hf"))
    monkeypatch.setenv("HF_TOKEN", "hf_dummy_test_token")
    assert check_hf_token() == "hf_dummy_test_token"

    monkeypatch.delenv("HF_TOKEN", raising=False)
    monkeypatch.delenv("HUGGING_FACE_HUB_TOKEN", raising=False)
    monkeypatch.delenv("HUGGINGFACE_HUB_TOKEN", raising=False)
    paths = build_storage_paths(tmp_path / "empty")
    # Only returns None when no token file exists on disk either
    if not (Path.home() / ".cache" / "huggingface" / "token").is_file():
        assert check_hf_token(paths) is None
