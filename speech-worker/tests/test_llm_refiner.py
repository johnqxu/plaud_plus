# SPDX-License-Identifier: MPL-2.0
"""Unit tests for LocalLLMRefiner (endpoint probe, chunking, timestamp preservation, fallback)."""

from __future__ import annotations

import json

import httpx

from plaud_speech.llm_refiner import LocalLLMRefiner, chunk_segments
from plaud_speech.models import EngineMetadata, TranscriptSegment, TranscriptionResult


def _make_transcript(count: int = 3) -> TranscriptionResult:
    segs = [
        TranscriptSegment(
            index=i,
            start=float(i * 5),
            end=float(i * 5 + 4),
            speaker_id=f"SPEAKER_{(i % 2) + 1:02d}",
            raw_text=f"第{i}句普劳德语音测试",
        )
        for i in range(count)
    ]
    return TranscriptionResult(
        source_audio_path="/tmp/test.ogg",
        segments=segs,
        speakers=["SPEAKER_01", "SPEAKER_02"],
        raw_full_text="\n".join(s.raw_text for s in segs),
        engine=EngineMetadata(engine_id="g2_diarizen", engine_name="G2"),
    )


def test_chunk_segments_splits_long_meetings():
    res = _make_transcript(20)
    chunks = chunk_segments(res.segments, max_chars_per_chunk=200, max_segments_per_chunk=6)
    assert len(chunks) >= 4
    flattened = [s.index for ch in chunks for s in ch]
    assert flattened == list(range(20))


def test_refiner_disabled_mode():
    res = _make_transcript(2)
    refiner = LocalLLMRefiner(enabled=False)
    out = refiner.refine(res)
    assert out.refinement is not None
    assert out.refinement.status == "disabled"
    assert out.segments[0].refined_text is None


def test_refiner_preserves_timestamps_and_parses_json():
    def handler(request: httpx.Request) -> httpx.Response:
        if request.url.path.endswith("/models"):
            return httpx.Response(
                200,
                json={"data": [{"id": "example-model"}]},
            )
        body = json.loads(request.content.decode("utf-8"))
        user_msg = body["messages"][1]["content"]
        if "轻校对" in user_msg:
            content = json.dumps(
                {"corrections": [{"index": 0, "text": "第0句Plaud语音测试"}]},
                ensure_ascii=False,
            )
        else:
            content = json.dumps(
                {
                    "summary": "简短测试录音。",
                    "key_topics": ["语音测试"],
                    "decisions": ["继续推进"],
                    "action_items": [{"owner": "Speaker 1", "task": "复核结果", "timestamp": "00:00:00"}],
                },
                ensure_ascii=False,
            )
        return httpx.Response(200, json={"choices": [{"message": {"content": content}}]})

    client = httpx.Client(transport=httpx.MockTransport(handler))
    refiner = LocalLLMRefiner(
        endpoints=["http://127.0.0.1:8003/v1"],
        glossary=["Plaud"],
        http_client=client,
    )
    res = _make_transcript(2)
    out = refiner.refine(res)
    assert out.refinement is not None
    assert out.refinement.status == "ok"
    assert out.refinement.corrections_count == 1
    assert out.segments[0].refined_text == "第0句Plaud语音测试"
    assert out.segments[0].start == 0.0 and out.segments[0].end == 4.0
    assert out.segments[1].refined_text == "第1句普劳德语音测试"
    assert out.refinement.summary == "简短测试录音。"
    assert len(out.refinement.action_items) == 1


def test_refiner_graceful_fallback_when_endpoint_unreachable():
    def failing_handler(request: httpx.Request) -> httpx.Response:
        raise httpx.ConnectError("Connection refused")

    client = httpx.Client(transport=httpx.MockTransport(failing_handler))
    refiner = LocalLLMRefiner(endpoints=["http://127.0.0.1:19999/v1"], http_client=client)
    res = _make_transcript(2)
    out = refiner.refine(res)
    assert out.refinement is not None
    assert out.refinement.status == "degraded"
    assert "未探测到可用" in (out.refinement.error or "")
    assert out.segments[0].effective_text == res.segments[0].raw_text
