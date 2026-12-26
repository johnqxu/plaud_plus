# SPDX-License-Identifier: MPL-2.0
"""Unit tests for VoiceprintRegistry (pure segment selection, enroll, Hungarian matching, CRUD)."""

from __future__ import annotations

from pathlib import Path

import numpy as np
import soundfile as sf

from plaud_speech.models import EngineMetadata, TranscriptSegment, TranscriptionResult
from plaud_speech.voiceprint import (
    VoiceprintRegistry,
    l2_normalize,
    select_pure_speaker_windows,
    subtract_intervals,
)


class MockFrequencyExtractor:
    """Deterministic embedding extractor keyed on dominant tone frequency for unit tests."""

    model_id = "mock-eres2netv2-v1"

    def extract_embedding(self, waveform_16k: np.ndarray, sample_rate: int = 16000) -> np.ndarray:
        spectrum = np.abs(np.fft.rfft(waveform_16k))
        freqs = np.fft.rfftfreq(len(waveform_16k), 1.0 / sample_rate)
        peak_freq = float(freqs[int(np.argmax(spectrum))])
        # Map peak frequency onto distinct 8-D unit vectors
        vec = np.zeros(8, dtype=np.float32)
        if peak_freq < 350:
            vec[0], vec[1] = 1.0, 0.05
        elif peak_freq < 700:
            vec[2], vec[3] = 1.0, 0.05
        else:
            vec[4], vec[5] = 1.0, 0.05
        return l2_normalize(vec)

    def unload(self) -> None:
        pass


def _write_multi_tone_wav(path: Path, blocks: list[tuple[float, float]]) -> Path:
    sr = 16000
    parts = []
    for freq, dur in blocks:
        t = np.linspace(0, dur, int(sr * dur), endpoint=False, dtype=np.float32)
        parts.append(0.3 * np.sin(2 * np.pi * freq * t))
    sf.write(str(path), np.concatenate(parts), sr, subtype="PCM_16")
    return path


def test_subtract_intervals_and_pure_window_selection():
    clean = subtract_intervals((0.0, 10.0), [(2.0, 4.0), (7.5, 8.5)])
    assert clean == [(0.0, 2.0), (4.0, 7.5), (8.5, 10.0)]

    sr = 16000
    wav = np.concatenate(
        [
            0.05 * np.ones(sr * 2, dtype=np.float32),
            0.5 * np.ones(sr * 4, dtype=np.float32),
            0.2 * np.ones(sr * 4, dtype=np.float32),
        ]
    )
    windows = select_pure_speaker_windows(
        wav,
        sr,
        target_segments=[(0.0, 10.0)],
        all_other_segments=[(2.0, 3.0)],
        min_segment_sec=1.5,
    )
    assert len(windows) >= 2
    assert all(w.end <= 2.0 or w.start >= 3.0 for w in windows)
    # Highest energy window should rank first
    assert windows[0].start >= 3.0


def test_enroll_match_hungarian_and_crud_persistence(tmp_path):
    store = tmp_path / "vp_store"
    wav_a = _write_multi_tone_wav(tmp_path / "rec_a.wav", [(220.0, 3.0), (520.0, 3.0)])
    wav_b = _write_multi_tone_wav(tmp_path / "rec_b.wav", [(520.0, 3.0), (220.0, 3.0), (980.0, 3.0)])

    reg = VoiceprintRegistry(store, extractor=MockFrequencyExtractor())
    p1 = reg.enroll("示例A", wav_a, [(0.0, 3.0)], all_other_segments=[(3.0, 6.0)])
    p2 = reg.enroll("示例B", wav_a, [(3.0, 6.0)], all_other_segments=[(0.0, 3.0)])
    assert len(reg.list_speakers()) == 2

    # Reload from disk to verify persistence
    reg2 = VoiceprintRegistry(store, extractor=MockFrequencyExtractor())
    assert [p.name for p in reg2.list_speakers()] == ["示例A", "示例B"]

    # Cross-recording identification on rec_b (speakers reversed + 1 unknown speaker)
    res = TranscriptionResult(
        source_audio_path=str(wav_b),
        segments=[
            TranscriptSegment(index=0, start=0.0, end=3.0, speaker_id="SPEAKER_01", raw_text="我是示例B"),
            TranscriptSegment(index=1, start=3.0, end=6.0, speaker_id="SPEAKER_02", raw_text="我是示例A"),
            TranscriptSegment(index=2, start=6.0, end=9.0, speaker_id="SPEAKER_03", raw_text="陌生人"),
        ],
        speakers=["SPEAKER_01", "SPEAKER_02", "SPEAKER_03"],
        engine=EngineMetadata(engine_id="g2_diarizen", engine_name="G2"),
    )
    identified, decisions = reg2.identify_result(res, wav_b)
    assert decisions["SPEAKER_01"].status == "matched"
    assert decisions["SPEAKER_01"].matched_name == "示例B"
    assert decisions["SPEAKER_02"].status == "matched"
    assert decisions["SPEAKER_02"].matched_name == "示例A"
    assert decisions["SPEAKER_03"].status == "unknown"
    assert identified.segments[0].display_speaker == "示例B"
    assert identified.segments[1].display_speaker == "示例A"
    assert identified.segments[2].display_speaker == "Speaker 3"

    # Rename & delete CRUD
    renamed = reg2.rename_speaker(p1.speaker_uuid, "示例A-产品")
    assert renamed.name == "示例A-产品"
    assert reg2.delete_speaker(p2.speaker_uuid) is True
    assert len(reg2.list_speakers()) == 1
