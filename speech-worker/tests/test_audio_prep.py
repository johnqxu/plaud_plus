# SPDX-License-Identifier: MPL-2.0
"""Unit tests for audio_prep (48 kHz Ogg Opus -> 16 kHz mono WAV without denoise)."""

from __future__ import annotations

import subprocess
from pathlib import Path

import numpy as np
import pytest
import soundfile as sf

from plaud_speech.audio_prep import AudioPrepError, prepare_wav_16k_mono, probe_audio


def _make_48k_stereo_ogg(path: Path, duration_sec: float = 1.5) -> Path:
    sr = 48000
    t = np.linspace(0, duration_sec, int(sr * duration_sec), endpoint=False, dtype=np.float32)
    wave = np.stack([0.2 * np.sin(2 * np.pi * 440 * t), 0.2 * np.sin(2 * np.pi * 660 * t)], axis=1)
    tmp_wav = path.with_suffix(".src.wav")
    sf.write(str(tmp_wav), wave, sr, subtype="PCM_16")
    subprocess.run(
        ["ffmpeg", "-hide_banner", "-loglevel", "error", "-y", "-i", str(tmp_wav), "-c:a", "libopus", "-b:a", "32k", str(path)],
        check=True,
    )
    tmp_wav.unlink()
    return path


def test_prepare_wav_16k_mono_resamples_and_supports_trim(tmp_path):
    ogg = _make_48k_stereo_ogg(tmp_path / "sample.ogg", duration_sec=2.0)
    src_meta = probe_audio(ogg)
    assert src_meta.codec_name == "opus"
    assert src_meta.sample_rate == 48000

    out_full = prepare_wav_16k_mono(ogg, tmp_path / "full.wav")
    full_meta = probe_audio(out_full)
    assert full_meta.sample_rate == 16000
    assert full_meta.channels == 1
    assert full_meta.codec_name == "pcm_s16le"
    assert 1.8 <= full_meta.duration_sec <= 2.2

    out_trim = prepare_wav_16k_mono(ogg, tmp_path / "trim.wav", start_sec=0.5, duration_sec=1.0)
    trim_meta = probe_audio(out_trim)
    assert trim_meta.sample_rate == 16000
    assert trim_meta.channels == 1
    assert 0.85 <= trim_meta.duration_sec <= 1.15


def test_prepare_wav_rejects_in_place_overwrite(tmp_path):
    wav = tmp_path / "in.wav"
    sf.write(str(wav), np.zeros(16000, dtype=np.float32), 16000)
    with pytest.raises(AudioPrepError):
        prepare_wav_16k_mono(wav, wav)
