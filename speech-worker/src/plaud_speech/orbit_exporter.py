# SPDX-License-Identifier: MPL-2.0
"""Obsidian `orbit` compliant exporter for Plaud Plus transcripts.

Generates the exact package layout used by `orbit/Inbox/PLAUD/`:
    <out_root>/Inbox/PLAUD/<client_id>/<YYYY-MM-DD>/<UUID>/
        来源.md
        转写.md
        [纪要.md]  (optional, when local LLM summary is present)

Audio files are NEVER copied into the exported folder (audio stays external, not in Git).
Writing outside the temporary directory requires explicit confirmation.
"""

from __future__ import annotations

import tempfile
import hashlib
import re
import uuid
from dataclasses import dataclass
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import List, Optional

from .models import TranscriptionResult, format_hhmmss

BEIJING_TZ = timezone(timedelta(hours=8))
PLAUD_FILENAME_RE = re.compile(r"plaud_(?P<ymd>\d{8})_(?P<hms>\d{6})_(?P<session>\d+)")


class OrbitExportSafetyError(PermissionError):
    """Raised when attempting to write to the real Obsidian `orbit` vault without explicit opt-in."""


@dataclass(frozen=True)
class OrbitExportOutput:
    package_dir: Path
    source_md_path: Path
    transcript_md_path: Path
    summary_md_path: Optional[Path]
    record_uuid: str
    relative_package_path: str


def _assert_safe_output_root(out_root: Path, *, allow_real_orbit_vault: bool) -> None:
    if allow_real_orbit_vault:
        return
    root = out_root.expanduser().resolve()
    if not any(root.is_relative_to(base) for base in (Path(tempfile.gettempdir()).resolve(), Path('/tmp').resolve())):
        raise OrbitExportSafetyError("Confirm the destination before writing outside the temporary directory.")


def _extract_source_metadata(source_audio_path: str) -> tuple[str, Optional[datetime]]:
    stem = Path(source_audio_path).stem
    m = PLAUD_FILENAME_RE.search(stem)
    if not m:
        return stem, None
    ymd, hms, session_id = m.group("ymd"), m.group("hms"), m.group("session")
    dt = datetime.strptime(f"{ymd}{hms}", "%Y%m%d%H%M%S").replace(tzinfo=BEIJING_TZ)
    return session_id, dt


def _yaml_quote(value: str) -> str:
    escaped = value.replace("\\", "\\\\").replace('"', '\\"')
    return f'"{escaped}"'


def render_transcript_markdown(
    result: TranscriptionResult,
    *,
    use_refined: bool = True,
) -> str:
    """Render `转写.md` matching `orbit` heading convention: `### HH:MM:SS — HH:MM:SS · Speaker`."""
    lines: List[str] = [
        "# 完整转写",
        "",
        f"以下为 Plaud Plus 本地引擎（`{result.engine.engine_id}`）生成的转写，按说话人分段保存。",
        "",
    ]

    for seg in result.segments:
        text = (seg.effective_text if use_refined else seg.raw_text).strip()
        if not text:
            continue
        start_str = format_hhmmss(seg.start)
        end_str = format_hhmmss(seg.end)
        speaker_label = seg.display_speaker
        overlap_badge = " [重叠]" if seg.is_overlap else ""
        lines.append(f"### {start_str} — {end_str} · {speaker_label}{overlap_badge}")
        lines.append("")
        lines.append(text)
        lines.append("")

    return "\n".join(lines).rstrip() + "\n"


def render_summary_markdown(result: TranscriptionResult) -> Optional[str]:
    ref = result.refinement
    if ref is None or ref.status != "ok":
        return None
    if not (ref.summary or ref.key_topics or ref.decisions or ref.action_items):
        return None

    lines: List[str] = [
        "# 会议纪要与行动项",
        "",
        f"> 生成模型：`{ref.model or 'local-llm'}`（端点：`{ref.endpoint or 'local'}`）",
        "",
    ]
    if ref.summary:
        lines.extend(["## 核心摘要", "", ref.summary.strip(), ""])
    if ref.key_topics:
        lines.extend(["## 关键议题", ""])
        for topic in ref.key_topics:
            lines.append(f"- {topic}")
        lines.append("")
    if ref.decisions:
        lines.extend(["## 关键结论与决策", ""])
        for dec in ref.decisions:
            lines.append(f"- {dec}")
        lines.append("")
    if ref.action_items:
        lines.extend(["## 行动项（Action Items）", ""])
        for item in ref.action_items:
            owner = f"**{item.owner}**：" if item.owner else ""
            ts = f" `[{item.timestamp}]`" if item.timestamp else ""
            lines.append(f"- [ ] {owner}{item.task}{ts}")
        lines.append("")

    return "\n".join(lines).rstrip() + "\n"


class OrbitExporter:
    """Exports a `TranscriptionResult` into Obsidian `orbit` inbox package format."""

    def __init__(
        self,
        out_root: Path | str,
        *,
        client_id: str = "plaud-plus",
        allow_real_orbit_vault: bool = False,
    ) -> None:
        self.out_root = Path(out_root).expanduser().resolve()
        if not re.fullmatch(r"[A-Za-z0-9_-]+", client_id):
            raise ValueError("Invalid client ID")
        self.client_id = client_id
        self.allow_real_orbit_vault = allow_real_orbit_vault
        _assert_safe_output_root(self.out_root, allow_real_orbit_vault=allow_real_orbit_vault)

    def _package_path(self, relative: str) -> Path:
        path = (self.out_root / relative).resolve()
        if not path.is_relative_to(self.out_root):
            raise OrbitExportSafetyError("Export path is outside the selected folder")
        return path

    def preview(
        self,
        result: TranscriptionResult,
        *,
        title: Optional[str] = None,
        record_uuid: Optional[str] = None,
        captured_at: Optional[datetime] = None,
    ) -> dict:
        """Compute exact destination paths without writing any files to disk."""
        now_bj = (captured_at or datetime.now(BEIJING_TZ)).astimezone(BEIJING_TZ)
        source_id, parsed_source_dt = _extract_source_metadata(result.source_audio_path)
        source_dt = parsed_source_dt or now_bj
        capture_date = now_bj.strftime("%Y-%m-%d")

        base_uuid = record_uuid or str(
            uuid.uuid5(uuid.NAMESPACE_URL, f"plaud-plus://{source_id}/{result.engine.engine_id}")
        )
        rel_pkg = f"Inbox/PLAUD/{self.client_id}/{capture_date}/{base_uuid}"
        pkg_dir = self._package_path(rel_pkg)
        collision = (pkg_dir / "来源.md").exists() or (pkg_dir / "转写.md").exists()
        if collision:
            alt_uuid = str(uuid.uuid4())
            rel_pkg = f"Inbox/PLAUD/{self.client_id}/{capture_date}/{alt_uuid}"
            pkg_dir = self._package_path(rel_pkg)
            base_uuid = alt_uuid

        has_summary = render_summary_markdown(result) is not None
        files = ["来源.md", "转写.md"] + (["纪要.md"] if has_summary else [])
        note_title = title or f"{source_dt.strftime('%m-%d')} PLAUD 本地转写：{source_id}"
        return {
            "package_dir": str(pkg_dir),
            "relative_package_path": rel_pkg,
            "record_uuid": base_uuid,
            "title": note_title,
            "files": files,
            "collision_avoided": collision,
            "audio_excluded": True,
        }

    def export(
        self,
        result: TranscriptionResult,
        *,
        title: Optional[str] = None,
        record_uuid: Optional[str] = None,
        captured_at: Optional[datetime] = None,
        use_refined: bool = True,
        prevent_overwrite: bool = True,
    ) -> OrbitExportOutput:
        _assert_safe_output_root(self.out_root, allow_real_orbit_vault=self.allow_real_orbit_vault)

        now_bj = (captured_at or datetime.now(BEIJING_TZ)).astimezone(BEIJING_TZ)
        source_id, parsed_source_dt = _extract_source_metadata(result.source_audio_path)
        source_dt = parsed_source_dt or now_bj
        event_date = source_dt.strftime("%Y-%m-%d")
        capture_date = now_bj.strftime("%Y-%m-%d")

        if record_uuid is None:
            record_uuid = str(uuid.uuid5(uuid.NAMESPACE_URL, f"plaud-plus://{source_id}/{result.engine.engine_id}"))

        rel_pkg = f"Inbox/PLAUD/{self.client_id}/{capture_date}/{record_uuid}"
        pkg_dir = self._package_path(rel_pkg)
        if prevent_overwrite and ((pkg_dir / "来源.md").exists() or (pkg_dir / "转写.md").exists()):
            record_uuid = str(uuid.uuid4())
            rel_pkg = f"Inbox/PLAUD/{self.client_id}/{capture_date}/{record_uuid}"
            pkg_dir = self._package_path(rel_pkg)
        pkg_dir.mkdir(parents=True, exist_ok=True)

        transcript_md = render_transcript_markdown(result, use_refined=use_refined)
        content_version = hashlib.sha256(transcript_md.encode("utf-8")).hexdigest()

        transcript_md_path = pkg_dir / "转写.md"
        transcript_md_path.write_text(transcript_md, encoding="utf-8")

        summary_md = render_summary_markdown(result)
        summary_md_path: Optional[Path] = None
        if summary_md is not None:
            summary_md_path = pkg_dir / "纪要.md"
            summary_md_path.write_text(summary_md, encoding="utf-8")

        note_title = title or f"{source_dt.strftime('%m-%d')} PLAUD 本地转写：{source_id}"
        material_links = [f"- [[{rel_pkg}/转写|转写.md]]"]
        if summary_md_path is not None:
            material_links.append(f"- [[{rel_pkg}/纪要|纪要.md]]")

        source_lines = [
            "---",
            f"id: {_yaml_quote(record_uuid)}",
            'type: "来源"',
            'status: "待整理"',
            f"created: {_yaml_quote(capture_date)}",
            'source_app: "PLAUD"',
            f"source_id: {_yaml_quote(source_id)}",
            f"source_device: {_yaml_quote(self.client_id)}",
            f"source_time: {_yaml_quote(source_dt.isoformat(timespec='seconds'))}",
            f"event_date: {_yaml_quote(event_date)}",
            f"captured_at: {_yaml_quote(now_bj.isoformat(timespec='seconds'))}",
            'related_source_id: ""',
            'access_scope: "私人；仅供本人及获授权智能体使用"',
            f"content_version: {_yaml_quote(content_version)}",
            f"duration_seconds: {round(result.metrics.audio_duration_sec, 1)}",
            f"transcript_segments: {len(result.segments)}",
            f"asr_engine: {_yaml_quote(result.engine.engine_id)}",
            'collection_status: "本地转写完成；原音外部保留"',
            'audio_location: "本地 Plaud Plus 保留，未入 Git"',
            "---",
            f"# {note_title}",
            "",
            "## 来源与定位",
            "",
            f"- 采集设备：`NotePin S`（客户端 `{self.client_id}`）",
            f"- 语音引擎：`{result.engine.engine_name}`（RTF `{result.metrics.rtf}`）",
            "- 音频原件保留在本地 Plaud Plus 目录，未入 Git。",
            "",
            "## 原始材料",
            "",
            *material_links,
            "",
            "## 处理状态",
            "",
            "仅完成本地语音转写与说话人分离归档，尚未提炼知识卡片。",
            "",
        ]

        source_md_path = pkg_dir / "来源.md"
        source_md_path.write_text("\n".join(source_lines), encoding="utf-8")

        return OrbitExportOutput(
            package_dir=pkg_dir,
            source_md_path=source_md_path,
            transcript_md_path=transcript_md_path,
            summary_md_path=summary_md_path,
            record_uuid=record_uuid,
            relative_package_path=rel_pkg,
        )
