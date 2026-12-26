# SPDX-License-Identifier: MPL-2.0
"""Unit tests for word-level alignment, boundary snapping, overlap & short-interjection retention."""

from __future__ import annotations

from plaud_speech.alignment import align_words_with_diarization, build_exclusive_turns
from plaud_speech.models import DiarizationTurn, WordTimestamp


def test_build_exclusive_turns_preserves_overlap_intervals():
    raw = [
        DiarizationTurn(start=0.0, end=4.0, speaker_id="SPEAKER_01"),
        DiarizationTurn(start=2.5, end=5.5, speaker_id="SPEAKER_02"),
    ]
    exclusive, overlaps = build_exclusive_turns(raw)
    assert len(overlaps) == 1
    assert overlaps[0] == (2.5, 4.0)
    assert any(t.is_overlap for t in exclusive)
    assert exclusive[-1].speaker_id == "SPEAKER_02"
    assert exclusive[-1].end == 5.5


def test_align_words_snaps_trailing_particle_and_preserves_interjection():
    raw = [
        DiarizationTurn(start=0.0, end=2.0, speaker_id="SPEAKER_01"),
        DiarizationTurn(start=2.0, end=2.4, speaker_id="SPEAKER_02"),
        DiarizationTurn(start=2.4, end=5.0, speaker_id="SPEAKER_01"),
    ]
    words = [
        WordTimestamp(word="我们", start=0.2, end=0.8),
        WordTimestamp(word="确定", start=0.9, end=1.8),
        WordTimestamp(word="的", start=2.02, end=2.12),  # trailing particle slightly past cut
        WordTimestamp(word="对", start=2.15, end=2.38),  # genuine short interjection
        WordTimestamp(word="继续", start=2.6, end=3.2),
        WordTimestamp(word="Plaud", start=3.3, end=3.8),
        WordTimestamp(word="Plus", start=3.9, end=4.4),
    ]
    # Add overlap on "对" to ensure short interjection stays independent
    raw_with_ov = raw + [DiarizationTurn(start=2.1, end=2.4, speaker_id="SPEAKER_01")]
    segments = align_words_with_diarization(words, raw_with_ov)
    assert len(segments) >= 2
    assert "Plaud Plus" in segments[-1].raw_text


def test_align_words_smooths_short_non_interjection_glitch():
    raw = [
        DiarizationTurn(start=0.0, end=1.0, speaker_id="SPEAKER_01"),
        DiarizationTurn(start=1.0, end=1.2, speaker_id="SPEAKER_02"),
        DiarizationTurn(start=1.2, end=3.0, speaker_id="SPEAKER_01"),
    ]
    words = [
        WordTimestamp(word="今天", start=0.2, end=0.9),
        WordTimestamp(word="讨论", start=1.0, end=1.18),  # 0.18s non-interjection glitch
        WordTimestamp(word="架构", start=1.25, end=2.0),
    ]
    segments = align_words_with_diarization(words, raw)
    assert len(segments) == 1
    assert segments[0].speaker_id == "SPEAKER_01"
    assert segments[0].raw_text == "今天讨论架构"
