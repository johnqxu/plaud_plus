# SPDX-License-Identifier: MPL-2.0
"""Local OpenAI-compatible LLM refiner & meeting summarizer (OMLX :8003 / MTPLX :8002).

Features:
- Auto-probes local endpoints (OMLX `:8003` first, then MTPLX `:8002`).
- Preserves original segment indices and timestamps; only applies light homophone &
  bilingual terminology corrections without rewriting facts.
- Automatically chunks long meetings so 30-60 min recordings stay within prompt budgets.
- Produces structured meeting minutes (summary, key topics, decisions, action items).
- Gracefully degrades when disabled, unreachable, or returning malformed JSON.
"""

from __future__ import annotations

import json
import re
from dataclasses import dataclass
from typing import Any, Dict, List, Optional, Sequence

import httpx

from .models import ActionItem, RefinementSummary, TranscriptSegment, TranscriptionResult, format_hhmmss

DEFAULT_ENDPOINTS = (
    "http://127.0.0.1:8003/v1",  # OMLX
    "http://127.0.0.1:8002/v1",  # MTPLX router (local-default)
)

PREFERRED_MODELS = (
    "local-default",
)

JSON_FENCE_RE = re.compile(r"```(?:json)?\s*(\{.*?\})\s*```", re.DOTALL)


@dataclass(frozen=True)
class DetectedEndpoint:
    base_url: str
    model_id: str


def _extract_json_object(raw_content: str) -> Dict[str, Any]:
    """Robustly parse a JSON object from LLM output, stripping thinking tags / code fences."""
    cleaned = re.sub(r"<think>.*?</think>", "", raw_content, flags=re.DOTALL).strip()
    m = JSON_FENCE_RE.search(cleaned)
    if m:
        cleaned = m.group(1)
    else:
        start = cleaned.find("{")
        end = cleaned.rfind("}")
        if start != -1 and end != -1 and end > start:
            cleaned = cleaned[start : end + 1]
    return json.loads(cleaned)


def chunk_segments(
    segments: Sequence[TranscriptSegment],
    *,
    max_chars_per_chunk: int = 5500,
    max_segments_per_chunk: int = 45,
) -> List[List[TranscriptSegment]]:
    """Split transcript segments into bounded chunks while preserving order."""
    chunks: List[List[TranscriptSegment]] = []
    current: List[TranscriptSegment] = []
    char_count = 0

    for seg in segments:
        seg_len = len(seg.raw_text) + 40
        if current and (
            char_count + seg_len > max_chars_per_chunk or len(current) >= max_segments_per_chunk
        ):
            chunks.append(current)
            current = []
            char_count = 0
        current.append(seg)
        char_count += seg_len

    if current:
        chunks.append(current)
    return chunks


class LocalLLMRefiner:
    """Connects to local OMLX/MTPLX OpenAI-compatible servers for light proofreading & minutes."""

    def __init__(
        self,
        *,
        endpoints: Sequence[str] = DEFAULT_ENDPOINTS,
        preferred_model: Optional[str] = None,
        enabled: bool = True,
        timeout_sec: float = 90.0,
        probe_timeout_sec: float = 2.5,
        max_chars_per_chunk: int = 5500,
        glossary: Optional[Sequence[str]] = None,
        http_client: Optional[httpx.Client] = None,
    ) -> None:
        self.endpoints = list(endpoints)
        self.preferred_model = preferred_model
        self.enabled = enabled
        self.timeout_sec = timeout_sec
        self.probe_timeout_sec = probe_timeout_sec
        self.max_chars_per_chunk = max_chars_per_chunk
        self.glossary = list(glossary or [])
        self._external_client = http_client

    def _client(self, timeout: float) -> httpx.Client:
        if self._external_client is not None:
            return self._external_client
        return httpx.Client(timeout=timeout, trust_env=False)

    def probe_endpoint(self) -> Optional[DetectedEndpoint]:
        """Auto-detect the first live local OpenAI-compatible endpoint and pick the best model."""
        for base_url in self.endpoints:
            url = base_url.rstrip("/") + "/models"
            client = self._client(self.probe_timeout_sec)
            try:
                resp = client.get(url)
                if resp.status_code != 200:
                    continue
                data = resp.json().get("data") or []
                model_ids = [str(item.get("id")) for item in data if item.get("id")]
                if not model_ids:
                    continue
                if self.preferred_model and self.preferred_model in model_ids:
                    return DetectedEndpoint(base_url=base_url.rstrip("/"), model_id=self.preferred_model)
                for pref in PREFERRED_MODELS:
                    if pref in model_ids:
                        return DetectedEndpoint(base_url=base_url.rstrip("/"), model_id=pref)
                return DetectedEndpoint(base_url=base_url.rstrip("/"), model_id=model_ids[0])
            except Exception:
                continue
            finally:
                if self._external_client is None:
                    client.close()
        return None

    def _chat_json(
        self,
        endpoint: DetectedEndpoint,
        system_prompt: str,
        user_prompt: str,
        *,
        max_tokens: int = 2048,
    ) -> Dict[str, Any]:
        url = endpoint.base_url + "/chat/completions"
        payload = {
            "model": endpoint.model_id,
            "temperature": 0.1,
            "max_tokens": max_tokens,
            "messages": [
                {"role": "system", "content": system_prompt},
                {"role": "user", "content": user_prompt},
            ],
        }
        client = self._client(self.timeout_sec)
        try:
            resp = client.post(url, json=payload)
            resp.raise_for_status()
            body = resp.json()
            content = body["choices"][0]["message"]["content"]
            return _extract_json_object(content)
        finally:
            if self._external_client is None:
                client.close()

    def _refine_chunk(
        self,
        endpoint: DetectedEndpoint,
        chunk: Sequence[TranscriptSegment],
    ) -> Dict[int, str]:
        glossary_hint = (
            f"\n常见专有名词/中英术语参考（仅在明显同音误写时修正）：{', '.join(self.glossary)}"
            if self.glossary
            else ""
        )
        system_prompt = (
            "你是严谨的中文与中英混合语音转写轻校对助手。"
            "严格规则：1) 仅修正明显的同音错别字、中英文术语拼写与必要标点；"
            "2) 严禁删减、改写原意或编造内容；3) 严禁更改段落编号与时间戳；"
            "4) 仅输出合法 JSON，格式为 {\"corrections\": [{\"index\": 0, \"text\": \"修正后文本\"}]}，"
            "未改动段落可省略或原样返回。"
        )
        items = [
            {
                "index": seg.index,
                "time": f"{format_hhmmss(seg.start)}-{format_hhmmss(seg.end)}",
                "speaker": seg.display_speaker,
                "text": seg.raw_text,
            }
            for seg in chunk
        ]
        user_prompt = (
            f"请轻校对以下转写片段，仅返回 JSON：{glossary_hint}\n\n"
            + json.dumps(items, ensure_ascii=False)
        )
        parsed = self._chat_json(endpoint, system_prompt, user_prompt, max_tokens=2048)
        updates: Dict[int, str] = {}
        for entry in parsed.get("corrections") or []:
            if not isinstance(entry, dict):
                continue
            idx = entry.get("index")
            txt = entry.get("text")
            if isinstance(idx, int) and isinstance(txt, str) and txt.strip():
                updates[idx] = txt.strip()
        return updates

    def _summarize(
        self,
        endpoint: DetectedEndpoint,
        segments: Sequence[TranscriptSegment],
    ) -> Dict[str, Any]:
        # Build compact timestamped dialogue digest (cap to avoid overlong single prompt)
        lines: List[str] = []
        total_chars = 0
        for seg in segments:
            line = f"[{format_hhmmss(seg.start)}] {seg.display_speaker}: {seg.effective_text}"
            if total_chars + len(line) > 12000:
                lines.append("...（后文已按长度截断摘要）")
                break
            lines.append(line)
            total_chars += len(line)

        system_prompt = (
            "你是精准的会议纪要助手。请基于带时间戳的转写文本生成简洁、忠实于原文的纪要。"
            "严禁编造原文未提及的结论或人名。仅输出合法 JSON："
            "{\"summary\": \"...\", \"key_topics\": [\"...\"], \"decisions\": [\"...\"], "
            "\"action_items\": [{\"owner\": \"责任人或null\", \"task\": \"具体事项\", \"timestamp\": \"HH:MM:SS\"}]}"
        )
        user_prompt = "请生成以下录音的结构化纪要与行动项（仅输出 JSON）：\n\n" + "\n".join(lines)
        return self._chat_json(endpoint, system_prompt, user_prompt, max_tokens=1536)

    def refine(self, result: TranscriptionResult) -> TranscriptionResult:
        """Apply light proofreading + meeting summary in-place on a copy of `TranscriptionResult`."""
        updated = result.model_copy(deep=True)
        if not self.enabled:
            updated.refinement = RefinementSummary(status="disabled")
            return updated

        if not updated.segments:
            updated.refinement = RefinementSummary(
                status="degraded",
                error="无转写分段可供校对与摘要",
            )
            return updated

        endpoint = self.probe_endpoint()
        if endpoint is None:
            updated.refinement = RefinementSummary(
                status="degraded",
                error=f"未探测到可用的本机 LLM 端点（已尝试：{', '.join(self.endpoints)}），已保留原始转写。",
            )
            return updated

        corrections_count = 0
        errors: List[str] = []

        # 1. Chunked light proofreading preserving timestamps
        for chunk in chunk_segments(updated.segments, max_chars_per_chunk=self.max_chars_per_chunk):
            try:
                patch = self._refine_chunk(endpoint, chunk)
                for seg in chunk:
                    if seg.index in patch:
                        new_text = patch[seg.index]
                        seg.refined_text = new_text
                        if new_text != seg.raw_text:
                            corrections_count += 1
                    else:
                        seg.refined_text = seg.raw_text
            except Exception as exc:
                errors.append(f"校对分片降级: {exc}")
                for seg in chunk:
                    if seg.refined_text is None:
                        seg.refined_text = seg.raw_text

        updated.refined_full_text = "\n".join(s.effective_text for s in updated.segments).strip()

        # 2. Meeting summary & action items
        summary_text = ""
        key_topics: List[str] = []
        decisions: List[str] = []
        action_items: List[ActionItem] = []
        try:
            sdata = self._summarize(endpoint, updated.segments)
            summary_text = str(sdata.get("summary") or "").strip()
            key_topics = [str(x).strip() for x in (sdata.get("key_topics") or []) if str(x).strip()]
            decisions = [str(x).strip() for x in (sdata.get("decisions") or []) if str(x).strip()]
            for raw_item in sdata.get("action_items") or []:
                if isinstance(raw_item, dict) and str(raw_item.get("task") or "").strip():
                    owner = raw_item.get("owner")
                    ts = raw_item.get("timestamp")
                    action_items.append(
                        ActionItem(
                            owner=str(owner).strip() if owner else None,
                            task=str(raw_item["task"]).strip(),
                            timestamp=str(ts).strip() if ts else None,
                        )
                    )
        except Exception as exc:
            errors.append(f"纪要生成降级: {exc}")

        status = "ok" if not errors else ("ok" if summary_text else "degraded")
        updated.refinement = RefinementSummary(
            status=status,
            endpoint=endpoint.base_url,
            model=endpoint.model_id,
            summary=summary_text,
            key_topics=key_topics,
            decisions=decisions,
            action_items=action_items,
            corrections_count=corrections_count,
            error="; ".join(errors) if errors else None,
        )
        return updated
