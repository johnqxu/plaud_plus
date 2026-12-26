# SPDX-License-Identifier: MPL-2.0
"""Unit tests for CLI commands (doctor, export-orbit, refine --disable)."""

from __future__ import annotations

import json
from pathlib import Path

from plaud_speech.cli import main as cli_main
from plaud_speech.models import EngineMetadata, EngineMetrics, TranscriptSegment, TranscriptionResult


def test_cli_export_orbit_and_refine_disable(tmp_path, monkeypatch, capsys):
    test_speech_root = tmp_path / "speech"
    monkeypatch.setenv("PLAUD_SPEECH_ROOT", str(test_speech_root))

    tr_json = tmp_path / "sample.json"
    res = TranscriptionResult(
        source_audio_path="/tmp/plaud_20210101_080000_1609459200.ogg",
        segments=[
            TranscriptSegment(index=0, start=0.0, end=3.2, speaker_id="SPEAKER_01", raw_text="测试一段话。")
        ],
        speakers=["SPEAKER_01"],
        raw_full_text="测试一段话。",
        metrics=EngineMetrics(audio_duration_sec=3.2, elapsed_sec=0.5, rtf=0.15, peak_rss_mb=512.0),
        engine=EngineMetadata(engine_id="g3_moss", engine_name="G3 MOSS"),
    )
    res.to_json_file(tr_json)

    rc = cli_main(["refine", str(tr_json), "--disable"])
    assert rc == 0
    out_refine = json.loads(capsys.readouterr().out)
    assert out_refine["status"] == "disabled"

    orbit_out = tmp_path / "orbit-dryrun"
    # Preview must not write any files
    rc = cli_main(["export-orbit", str(tr_json), "--out-root", str(orbit_out), "--preview-only"])
    assert rc == 0
    preview = json.loads(capsys.readouterr().out)
    assert preview["audio_excluded"] is True
    assert preview["collision_avoided"] is False
    assert not orbit_out.exists()

    # First real dry-run export writes files
    rc = cli_main(["export-orbit", str(tr_json), "--out-root", str(orbit_out)])
    assert rc == 0
    out_exp = json.loads(capsys.readouterr().out)
    assert Path(out_exp["source_md"]).is_file()
    assert Path(out_exp["transcript_md"]).is_file()

    # Second export without --allow-overwrite must prevent overwriting by allocating a fresh UUID
    rc = cli_main(["export-orbit", str(tr_json), "--out-root", str(orbit_out)])
    assert rc == 0
    out_exp2 = json.loads(capsys.readouterr().out)
    assert out_exp2["record_uuid"] != out_exp["record_uuid"]
    assert Path(out_exp2["source_md"]).is_file()


def test_cli_voiceprint_list_empty_and_json_contract(tmp_path, monkeypatch, capsys):
    test_speech_root = tmp_path / "speech"
    monkeypatch.setenv("PLAUD_SPEECH_ROOT", str(test_speech_root))
    vp_store = tmp_path / "vp_store"
    rc = cli_main(["voiceprint", "--store-dir", str(vp_store), "list"])
    assert rc == 0
    listed = json.loads(capsys.readouterr().out)
    assert listed == []
