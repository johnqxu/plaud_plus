# SPDX-License-Identifier: MPL-2.0
import numpy as np
import pytest
from plaud_speech.voiceprint import select_pure_speaker_windows, ThreeDSpeakerExtractor
from plaud_speech.engines.diarizen_subprocess import choose_device


def test_device_budget():
    assert choose_device(25, 64, True)[0] == "cpu"
    assert choose_device(128, 32, True)[0] == "mps"
    assert choose_device(128, 6, True)[0] == "cpu"
    assert choose_device(128, 64, False)[0] == "cpu"



def test_clean_sample_minimum_and_silence():
    assert not select_pure_speaker_windows(np.zeros(32000), 16000, [(0, 2)])
    assert not select_pure_speaker_windows(np.ones(32000), 16000, [(0, .5)])
    assert select_pure_speaker_windows(np.full(32000, .002), 16000, [(0, 2)])


def test_missing_checkpoint_never_falls_back(monkeypatch, tmp_path):
    monkeypatch.setenv("MODELSCOPE_CACHE", str(tmp_path))
    with pytest.raises(RuntimeError, match="权重"):
        ThreeDSpeakerExtractor().extract_embedding(np.ones(32000))
    folder = tmp_path / "models" / ThreeDSpeakerExtractor.model_id
    folder.mkdir(parents=True)
    (folder / "pretrained_eres2netv2.ckpt").write_bytes(b"truncated")
    with pytest.raises(RuntimeError, match="校验失败"):
        ThreeDSpeakerExtractor().extract_embedding(np.ones(32000))


def test_mps_failure_restarts_on_cpu(monkeypatch, tmp_path):
    import json
    import subprocess
    from pathlib import Path
    from types import SimpleNamespace
    from plaud_speech.engines import diarizen_engine as engine
    from plaud_speech.engines.qwen3_mlx import Qwen3ASRAlignOutput
    from plaud_speech.env_guard import build_storage_paths

    paths = build_storage_paths(tmp_path)
    paths.tmp_dir.mkdir(parents=True)
    g2 = engine.DiariZenQwenEngine(paths)
    monkeypatch.setattr(g2, "check_availability", lambda: SimpleNamespace(available=True))
    monkeypatch.setattr(engine, "probe_audio", lambda _: SimpleNamespace(
        duration_sec=3600, sample_rate=16000, channels=1))
    monkeypatch.setattr(engine, "release_accelerator_memory", lambda: None)
    monkeypatch.setattr(engine, "run_qwen3_asr_and_align",
                        lambda *a, **k: Qwen3ASRAlignOutput("test", [], 1, 1))
    calls = []

    def run(cmd, **kwargs):
        calls.append(cmd)
        assert kwargs["timeout"] > 3600
        if len(calls) == 1:
            return subprocess.CompletedProcess(cmd, 75)
        assert "--cpu" in cmd
        Path(cmd[cmd.index("--out-json") + 1]).write_text(json.dumps({"device": "cpu", "infer_sec": 7}))
        return subprocess.CompletedProcess(cmd, 0)

    monkeypatch.setattr(engine.subprocess, "run", run)
    result = g2.transcribe(tmp_path / "input.wav")
    assert len(calls) == 2 and result.metrics.stage_timings_sec["diarizen_cpu_sec"] == 7
    assert "CPU" in result.warnings[0]
    assert not list(paths.tmp_dir.iterdir())
