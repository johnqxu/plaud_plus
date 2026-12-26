# SPDX-License-Identifier: MPL-2.0
"""Audio inspection and 16 kHz mono WAV preparation for NotePin S .ogg recordings.

NotePin S exports Ogg Opus whose RFC 7845 decoder clock is fixed at 48 kHz even when
hardware capture is 16 kHz. This module explicitly resamples to 16 kHz mono PCM16 WAV
using ffmpeg WITHOUT applying aggressive denoising so speaker timbre / voiceprints stay intact.
"""

from __future__ import annotations

import json
import subprocess
from dataclasses import dataclass
from pathlib import Path
from typing import Optional


@dataclass(frozen=True)
class AudioMetadata:
    path: Path
    format_name: str
    codec_name: str
    sample_rate: int
    channels: int
    duration_sec: float
    size_bytes: int
    bit_rate: Optional[int] = None


class AudioPrepError(RuntimeError):
    """Raised when ffprobe/ffmpeg inspection or conversion fails."""


def probe_audio(audio_path: Path | str) -> AudioMetadata:
    """Inspect an audio file read-only with ffprobe."""
    src = Path(audio_path).expanduser().resolve()
    if not src.is_file():
        raise FileNotFoundError(f"Audio file not found: {src}")

    cmd = [
        "ffprobe",
        "-v",
        "error",
        "-print_format",
        "json",
        "-show_format",
        "-show_streams",
        str(src),
    ]
    proc = subprocess.run(cmd, capture_output=True, text=True, check=False)
    if proc.returncode != 0:
        raise AudioPrepError(f"ffprobe failed for {src}: {proc.stderr.strip()}")

    payload = json.loads(proc.stdout)
    streams = payload.get("streams") or []
    audio_stream = next((s for s in streams if s.get("codec_type") == "audio"), None)
    if audio_stream is None:
        raise AudioPrepError(f"No audio stream found in {src}")

    fmt = payload.get("format") or {}
    duration = float(fmt.get("duration") or audio_stream.get("duration") or 0.0)
    size_bytes = int(fmt.get("size") or src.stat().st_size)
    bit_rate_raw = fmt.get("bit_rate") or audio_stream.get("bit_rate")
    bit_rate = int(bit_rate_raw) if bit_rate_raw is not None else None

    return AudioMetadata(
        path=src,
        format_name=str(fmt.get("format_name", "unknown")),
        codec_name=str(audio_stream.get("codec_name", "unknown")),
        sample_rate=int(audio_stream.get("sample_rate") or 0),
        channels=int(audio_stream.get("channels") or 1),
        duration_sec=duration,
        size_bytes=size_bytes,
        bit_rate=bit_rate,
    )


def prepare_wav_16k_mono(
    input_audio: Path | str,
    output_wav: Path | str,
    *,
    start_sec: Optional[float] = None,
    duration_sec: Optional[float] = None,
    overwrite: bool = True,
) -> Path:
    """Convert input audio (e.g. NotePin S 48 kHz .ogg) to 16 kHz mono PCM16 WAV.

    Intentionally avoids any software denoiser (afftdn/arnndn/etc.) to preserve
    voiceprint spectral detail for speaker diarization and cross-recording matching.
    Never modifies or deletes `input_audio`.
    """
    src = Path(input_audio).expanduser().resolve()
    if not src.is_file():
        raise FileNotFoundError(f"Input audio not found: {src}")

    dst = Path(output_wav).expanduser().resolve()
    if src == dst:
        raise AudioPrepError("Output WAV path must differ from input audio path.")
    dst.parent.mkdir(parents=True, exist_ok=True)

    if start_sec is not None and start_sec < 0:
        raise ValueError("start_sec must be >= 0")
    if duration_sec is not None and duration_sec <= 0:
        raise ValueError("duration_sec must be > 0")

    cmd = ["ffmpeg", "-hide_banner", "-loglevel", "error"]
    cmd.append("-y" if overwrite else "-n")

    if start_sec is not None:
        cmd.extend(["-ss", f"{start_sec:.3f}"])

    cmd.extend(["-i", str(src)])

    if duration_sec is not None:
        cmd.extend(["-t", f"{duration_sec:.3f}"])

    # Explicit 16 kHz mono PCM16, high-quality soxr resampler if available, NO denoise filter
    cmd.extend(
        [
            "-vn",
            "-ac",
            "1",
            "-ar",
            "16000",
            "-c:a",
            "pcm_s16le",
            "-f",
            "wav",
            str(dst),
        ]
    )

    proc = subprocess.run(cmd, capture_output=True, text=True, check=False)
    if proc.returncode != 0:
        raise AudioPrepError(f"ffmpeg failed converting {src} -> {dst}: {proc.stderr.strip()}")

    return dst
