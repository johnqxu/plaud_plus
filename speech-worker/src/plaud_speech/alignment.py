# SPDX-License-Identifier: MPL-2.0
"""Word-level ASR <-> Diarization alignment with overlap retention & boundary snapping."""

from __future__ import annotations

import re
from typing import Dict, List, Optional, Tuple

from .models import DiarizationTurn, TranscriptSegment, WordTimestamp

PUNCTUATION_END_RE = re.compile(r"[。！？!?；;…\.]$")
PARTICLE_WORDS = {"的", "了", "啊", "呢", "吧", "嘛", "呀", "吗"}
INTERJECTION_WORDS = {"对", "嗯", "是", "行", "好", "哦", "噢", "对对", "是的", "没错", "等等", "等一下", "确实", "不行", "可以", "ok", "yes", "no", "yeah"}


def build_exclusive_turns(raw_turns: List[DiarizationTurn]) -> Tuple[List[DiarizationTurn], List[Tuple[float, float]]]:
    """Convert raw overlapping turns into an exclusive timeline plus overlap intervals.

    When multiple speakers overlap on a sub-interval, the speaker who started earlier
    (or has longer surrounding turn) holds the exclusive slot, while the overlap window
    is recorded explicitly so downstream alignment can preserve `[重叠]` flags.
    """
    if not raw_turns:
        return [], []

    boundaries = sorted({t.start for t in raw_turns} | {t.end for t in raw_turns})
    exclusive: List[DiarizationTurn] = []
    overlaps: List[Tuple[float, float]] = []

    for i in range(len(boundaries) - 1):
        a, b = boundaries[i], boundaries[i + 1]
        if b - a <= 1e-4:
            continue
        mid = 0.5 * (a + b)
        active = [t for t in raw_turns if t.start <= mid <= t.end]
        if not active:
            continue
        is_ov = len({t.speaker_id for t in active}) > 1
        if is_ov:
            if overlaps and abs(overlaps[-1][1] - a) < 1e-3:
                overlaps[-1] = (overlaps[-1][0], b)
            else:
                overlaps.append((a, b))
        # Prefer speaker with earliest start, then longest duration
        chosen = sorted(active, key=lambda t: (t.start, -(t.end - t.start), t.speaker_id))[0]
        if exclusive and exclusive[-1].speaker_id == chosen.speaker_id and abs(exclusive[-1].end - a) < 1e-3 and exclusive[-1].is_overlap == is_ov:
            exclusive[-1].end = b
        else:
            exclusive.append(
                DiarizationTurn(start=a, end=b, speaker_id=chosen.speaker_id, is_overlap=is_ov)
            )

    return exclusive, overlaps


def _interval_overlap(a0: float, a1: float, b0: float, b1: float) -> float:
    return max(0.0, min(a1, b1) - max(a0, b0))


def _assign_speaker_to_interval(
    start: float,
    end: float,
    turns: List[DiarizationTurn],
) -> str:
    if not turns:
        return "SPEAKER_01"

    votes: Dict[str, float] = {}
    for turn in turns:
        ov = _interval_overlap(start, end, turn.start, turn.end)
        if ov > 0:
            votes[turn.speaker_id] = votes.get(turn.speaker_id, 0.0) + ov

    if votes:
        return max(votes.items(), key=lambda kv: kv[1])[0]

    # Fallback: nearest turn midpoint distance
    mid = 0.5 * (start + end)
    nearest = min(turns, key=lambda t: min(abs(mid - t.start), abs(mid - t.end)))
    return nearest.speaker_id


def _is_in_overlap(start: float, end: float, overlaps: List[Tuple[float, float]]) -> bool:
    dur = max(end - start, 1e-4)
    ov_total = sum(_interval_overlap(start, end, o0, o1) for o0, o1 in overlaps)
    return (ov_total / dur) >= 0.25


def _join_words(words: List[WordTimestamp]) -> str:
    """Join Chinese characters and English words cleanly with appropriate spacing."""
    parts: List[str] = []
    for w in words:
        tok = w.word.strip()
        if not tok:
            continue
        if not parts:
            parts.append(tok)
            continue
        prev = parts[-1]
        prev_ascii = prev[-1].isascii() and prev[-1].isalnum()
        curr_ascii = tok[0].isascii() and tok[0].isalnum()
        if prev_ascii and curr_ascii:
            parts.append(" " + tok)
        else:
            parts.append(tok)
    return "".join(parts)


def align_words_with_diarization(
    words: List[WordTimestamp],
    raw_turns: List[DiarizationTurn],
    exclusive_turns: Optional[List[DiarizationTurn]] = None,
    *,
    boundary_snap_sec: float = 0.25,
    glitch_min_sec: float = 0.35,
    merge_gap_sec: float = 1.2,
) -> List[TranscriptSegment]:
    """Align word-level timestamps against diarization turns.

    Steps:
    1. Derive exclusive timeline & overlap windows if not supplied.
    2. Assign speaker per word via time-intersection voting.
    3. Snap trailing Chinese particles / punctuation edge words within `boundary_snap_sec`.
    4. Smooth sub-0.35s isolated non-interjection single-word glitches.
    5. Group contiguous same-speaker words into `TranscriptSegment` turns.
    """
    if not words:
        return []

    if exclusive_turns is None:
        exclusive_turns, overlaps = build_exclusive_turns(raw_turns)
    else:
        _, overlaps = build_exclusive_turns(raw_turns)

    aligned: List[WordTimestamp] = []
    for w in words:
        spk = _assign_speaker_to_interval(w.start, w.end, exclusive_turns or raw_turns)
        aligned.append(w.model_copy(update={"speaker_id": spk}))

    # Step 3: Syntax-aware boundary snapping for trailing particles before speaker switch
    for i in range(1, len(aligned) - 1):
        prev_w, curr_w, next_w = aligned[i - 1], aligned[i], aligned[i + 1]
        if curr_w.speaker_id != prev_w.speaker_id and curr_w.speaker_id == next_w.speaker_id:
            gap_prev = curr_w.start - prev_w.end
            clean = curr_w.word.strip(" 。，！？,.!?")
            if clean in PARTICLE_WORDS and gap_prev <= boundary_snap_sec and not PUNCTUATION_END_RE.search(prev_w.word):
                curr_w.speaker_id = prev_w.speaker_id

    # Step 4: Smooth isolated short single-word glitches (while preserving real short interjections / overlaps)
    for i in range(1, len(aligned) - 1):
        prev_w, curr_w, next_w = aligned[i - 1], aligned[i], aligned[i + 1]
        if prev_w.speaker_id == next_w.speaker_id and curr_w.speaker_id != prev_w.speaker_id:
            dur = curr_w.end - curr_w.start
            clean = curr_w.word.strip(" 。，！？,.!?").lower()
            in_ov = _is_in_overlap(curr_w.start, curr_w.end, overlaps)
            if dur < glitch_min_sec and clean not in INTERJECTION_WORDS and not in_ov:
                curr_w.speaker_id = prev_w.speaker_id

    # Step 5: Group into segments
    segments: List[TranscriptSegment] = []
    bucket: List[WordTimestamp] = [aligned[0]]

    def flush(items: List[WordTimestamp]) -> None:
        if not items:
            return
        start = items[0].start
        end = items[-1].end
        spk = items[0].speaker_id or "SPEAKER_01"
        ov = _is_in_overlap(start, end, overlaps)
        segments.append(
            TranscriptSegment(
                index=len(segments),
                start=round(start, 3),
                end=round(end, 3),
                speaker_id=spk,
                is_overlap=ov,
                raw_text=_join_words(items),
                words=items,
            )
        )

    for w in aligned[1:]:
        last = bucket[-1]
        if w.speaker_id == last.speaker_id and (w.start - last.end) <= merge_gap_sec:
            bucket.append(w)
        else:
            flush(bucket)
            bucket = [w]
    flush(bucket)

    return segments
