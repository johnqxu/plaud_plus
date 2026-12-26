# SPDX-License-Identifier: MPL-2.0
"""Unit tests for Obsidian orbit exporter format compliance and real-vault safety guard."""

from __future__ import annotations

from datetime import datetime, timedelta, timezone
from pathlib import Path

import pytest

from plaud_speech.models import (
    ActionItem,
    EngineMetadata,
    EngineMetrics,
    RefinementSummary,
    TranscriptSegment,
    TranscriptionResult,
)
from plaud_speech.orbit_exporter import OrbitExportSafetyError, OrbitExporter


def _sample_result() -> TranscriptionResult:
    return TranscriptionResult(
        source_audio_path="/tmp/plaud_20210101_080001_1609459201.ogg",
        segments=[
            TranscriptSegment(
                index=0,
                start=2.0,
                end=11.0,
                speaker_id="SPEAKER_01",
                speaker_name="示例A",
                match_status="matched",
                raw_text="大家好，今天讨论 Plaud Plus 0.7。",
            ),
            TranscriptSegment(
                index=1,
                start=11.2,
                end=15.0,
                speaker_id="SPEAKER_02",
                is_overlap=True,
                raw_text="收到，我们本周完成实测。",
            ),
        ],
        speakers=["SPEAKER_01", "SPEAKER_02"],
        raw_full_text="大家好，今天讨论 Plaud Plus 0.7。\n收到，我们本周完成实测。",
        metrics=EngineMetrics(audio_duration_sec=15.0, elapsed_sec=1.5, rtf=0.1, peak_rss_mb=1200.0),
        engine=EngineMetadata(engine_id="g2_diarizen", engine_name="G2 DiariZen + Qwen3-ASR"),
        refinement=RefinementSummary(
            status="ok",
            endpoint="http://127.0.0.1:8003/v1",
            model="example-model",
            summary="讨论了 Plaud Plus 0.7 的本地转写实测安排。",
            key_topics=["Plaud Plus 0.7 语音架构"],
            decisions=["默认采用全本地离线引擎"],
            action_items=[ActionItem(owner="示例A", task="完成实测并输出报告", timestamp="00:00:11")],
        ),
    )


def test_orbit_exporter_blocks_real_orbit_vault_by_default():
    with pytest.raises(OrbitExportSafetyError):
        OrbitExporter("/example/notes")


def test_orbit_exporter_matches_orbit_inbox_structure_and_markdown_spec(tmp_path):
    exporter = OrbitExporter(tmp_path, client_id="plaud-plus")
    ts = datetime(2021, 1, 1, 10, 0, 0, tzinfo=timezone(timedelta(hours=8)))
    out = exporter.export(_sample_result(), captured_at=ts)

    assert out.relative_package_path.startswith("Inbox/PLAUD/plaud-plus/2021-01-01/")
    assert out.source_md_path.is_file()
    assert out.transcript_md_path.is_file()
    assert out.summary_md_path is not None and out.summary_md_path.is_file()
    # Audio must NEVER be copied into the exported folder
    assert not list(out.package_dir.glob("*.ogg"))
    assert not list(out.package_dir.glob("*.wav"))

    source_md = out.source_md_path.read_text(encoding="utf-8")
    assert 'type: "来源"' in source_md
    assert 'status: "待整理"' in source_md
    assert 'source_app: "PLAUD"' in source_md
    assert 'source_id: "1609459201"' in source_md
    assert 'event_date: "2021-01-01"' in source_md
    assert "duration_seconds: 15.0" in source_md
    assert "transcript_segments: 2" in source_md
    assert 'audio_location: "本地 Plaud Plus 保留，未入 Git"' in source_md
    assert f"[[{out.relative_package_path}/转写|转写.md]]" in source_md

    transcript_md = out.transcript_md_path.read_text(encoding="utf-8")
    assert "### 00:00:02 — 00:00:11 · 示例A" in transcript_md
    assert "### 00:00:11 — 00:00:15 · Speaker 2 [重叠]" in transcript_md

    summary_md = out.summary_md_path.read_text(encoding="utf-8")
    assert "## 核心摘要" in summary_md
    assert "**示例A**：完成实测并输出报告 `[00:00:11]`" in summary_md

def test_exporter_rejects_unsafe_client_id(tmp_path):
    with pytest.raises(ValueError):
        OrbitExporter(tmp_path, client_id="../other")


def test_archive_must_stay_in_selected_folder(tmp_path):
    exporter = OrbitExporter(tmp_path)
    with pytest.raises(OrbitExportSafetyError):
        exporter.preview(_sample_result(), record_uuid="../../../../../elsewhere")
