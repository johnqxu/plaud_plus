# SPDX-License-Identifier: MPL-2.0
"""Unit tests for pluggable engine registry, G1 HF-token gate, and cloud engine stubs."""

from __future__ import annotations

from pathlib import Path

import pytest

from plaud_speech.env_guard import build_storage_paths
from plaud_speech.engines import (
    AliyunBailianConfig,
    AliyunTingwuBailianEngine,
    CloudEngineNotConfiguredError,
    DiariZenQwenEngine,
    EngineUnavailableError,
    FunASRCamPPEngine,
    MossTranscribeDiarizeEngine,
    PyannoteQwenEngine,
    VolcengineDoubaoConfig,
    VolcengineDoubaoEngine,
    create_engine,
)
from plaud_speech.engines.moss_engine import normalize_moss_speaker
from plaud_speech.engines.qwen3_mlx import reattach_punctuation
from plaud_speech.models import WordTimestamp


def test_g1_pyannote_reports_unavailable_without_hf_token(monkeypatch, tmp_path):
    monkeypatch.setenv("HOME", str(tmp_path))
    monkeypatch.setenv("HF_HOME", str(tmp_path / "hf"))
    monkeypatch.delenv("HF_TOKEN", raising=False)
    monkeypatch.delenv("HUGGING_FACE_HUB_TOKEN", raising=False)
    monkeypatch.delenv("HUGGINGFACE_HUB_TOKEN", raising=False)

    paths = build_storage_paths(tmp_path / "test-root")
    eng = PyannoteQwenEngine(storage_paths=paths, enforce_storage=False)
    if not (Path.home() / ".cache" / "huggingface" / "token").is_file():
        avail = eng.check_availability()
        assert avail.available is False
        assert avail.requires_hf_token is True
        with pytest.raises(EngineUnavailableError):
            eng.transcribe(Path("/tmp/nonexistent.wav"))


def test_cloud_stubs_never_send_requests_and_estimate_cost():
    aliyun = AliyunTingwuBailianEngine(AliyunBailianConfig(allow_upload=False))
    assert aliyun.check_availability().available is False
    assert aliyun.estimate_cost_cny(3600) == 0.60
    with pytest.raises(CloudEngineNotConfiguredError):
        aliyun.transcribe(Path("/tmp/nonexistent.wav"))

    doubao = VolcengineDoubaoEngine(VolcengineDoubaoConfig(allow_upload=False))
    assert doubao.check_availability().available is False
    assert doubao.estimate_cost_cny(1800) == 0.50
    with pytest.raises(CloudEngineNotConfiguredError):
        doubao.transcribe(Path("/tmp/nonexistent.wav"))


def test_engine_factory_creates_all_registered_engines():
    paths = build_storage_paths(Path("/tmp/plaud-speech-test-root"))
    assert isinstance(create_engine("g1_pyannote", storage_paths=paths, enforce_storage=False), PyannoteQwenEngine)
    assert isinstance(create_engine("g2_diarizen", storage_paths=paths, enforce_storage=False), DiariZenQwenEngine)
    assert isinstance(create_engine("g3_moss", storage_paths=paths, enforce_storage=False), MossTranscribeDiarizeEngine)
    assert isinstance(create_engine("g4_funasr", storage_paths=paths, enforce_storage=False), FunASRCamPPEngine)
    with pytest.raises(ValueError):
        create_engine("nonexistent_engine", storage_paths=paths, enforce_storage=False)


def test_normalize_moss_speaker_and_punctuation_reattach():
    assert normalize_moss_speaker("S01") == "SPEAKER_01"
    assert normalize_moss_speaker("S2") == "SPEAKER_02"

    words = [
        WordTimestamp(word="你", start=0.0, end=0.2),
        WordTimestamp(word="好", start=0.2, end=0.4),
        WordTimestamp(word="Plaud", start=0.5, end=0.9),
    ]
    patched = reattach_punctuation("你好，Plaud！", words)
    assert "".join(w.word for w in patched) == "你好，Plaud！"
