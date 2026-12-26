# SPDX-License-Identifier: MPL-2.0
"""Standalone subprocess runner for DiariZen inside its isolated venv-diarizen.

Executed as:
    /Volumes/Speech/Models/speech/venv-diarizen/bin/python diarizen_subprocess.py \
        --wav /path/to/audio_16k.wav --model BUT-FIT/diarizen-wavlm-large-s80-md-v2 \
        --out-json /path/to/turns.json

Running DiariZen in a short-lived subprocess both isolates its forked pyannote-audio 3.x
dependencies and guarantees 100% PyTorch memory release upon exit.
"""

from __future__ import annotations

import argparse
import gc
import json
import os
import resource
import sys
import time
from pathlib import Path


def _peak_rss_mb() -> float:
    ru = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss
    if sys.platform == "darwin":
        return round(ru / (1024 * 1024), 2)
    return round(ru / 1024, 2)


def choose_device(seconds: float, available_gib: float, mps: bool) -> tuple[str, int, int]:
    # Segmentation peaks around 0.8 GiB per batch item on the reference machine.
    # Keep ample room for model weights, MLX and other applications.
    if seconds >= 60 and available_gib >= 16 and mps:
        return "mps", 8, 32
    if available_gib >= 16:
        return "cpu", 8, 32
    return ("cpu", 4, 8) if available_gib >= 8 else ("cpu", 1, 2)


def main() -> int:
    parser = argparse.ArgumentParser(description="Isolated DiariZen diarization subprocess")
    parser.add_argument("--wav", required=True, help="16 kHz mono WAV path")
    parser.add_argument(
        "--model",
        default="BUT-FIT/diarizen-wavlm-large-s80-md-v2",
        help="HuggingFace DiariZen model repo ID",
    )
    parser.add_argument("--out-json", required=True, help="Output JSON path")
    parser.add_argument("--min-speakers", type=int, default=None)
    parser.add_argument("--max-speakers", type=int, default=None)
    parser.add_argument("--cpu", action="store_true")
    args = parser.parse_args()

    # Safety check: never fall back to ~/ cache
    hf_home = os.environ.get("HF_HOME", "")
    home = str(Path.home().resolve())
    if not hf_home or str(Path(hf_home).expanduser().resolve()).startswith(home):
        print(f"ERROR: Refusing to run DiariZen with unsafe HF_HOME={hf_home!r}", file=sys.stderr)
        return 2

    t0 = time.perf_counter()
    # PyTorch 2.6+ defaults torch.load(weights_only=True), which breaks legacy pyannote 3.x
    # Lightning checkpoints used by DiariZen (TorchVersion / Specifications globals).
    os.environ["TORCH_FORCE_NO_WEIGHTS_ONLY_LOAD"] = "1"
    import torch

    _orig_torch_load = torch.load

    def _compat_torch_load(*load_args, **load_kwargs):
        load_kwargs.setdefault("weights_only", False)
        return _orig_torch_load(*load_args, **load_kwargs)

    torch.load = _compat_torch_load

    from diarizen.pipelines.inference import DiariZenPipeline

    import wave
    with wave.open(args.wav) as stream:
        seconds = stream.getnframes() / stream.getframerate()
    try:
        import psutil
        available = psutil.virtual_memory().available / 2**30
    except (ImportError, OSError):
        available = 0
    device, seg_batch, emb_batch = choose_device(
        seconds, available, not args.cpu and torch.backends.mps.is_available()
    )
    pipeline = DiariZenPipeline.from_pretrained(args.model, cache_dir=os.environ["HUGGINGFACE_HUB_CACHE"])
    pipeline.segmentation_batch_size = seg_batch
    pipeline.embedding_batch_size = emb_batch
    if args.min_speakers is not None:
        pipeline.min_speakers = args.min_speakers
    if args.max_speakers is not None:
        pipeline.max_speakers = args.max_speakers

    try:
        if device == "mps":
            pipeline._segmentation.to(torch.device("mps"))
            pipeline._embedding.to(torch.device("mps"))
            torch.mps.synchronize()
        t_load = time.perf_counter()
        diar_result = pipeline(str(Path(args.wav).resolve()))
        if device == "mps":
            torch.mps.synchronize()
        t_infer = time.perf_counter()
    except Exception as exc:
        if device != "mps":
            raise
        print(f"MPS unavailable during inference: {type(exc).__name__}", file=sys.stderr)
        return 75

    raw_turns = []
    for segment, _, speaker in diar_result.itertracks(yield_label=True):
        raw_turns.append((round(float(segment.start), 3), round(float(segment.end), 3), str(speaker)))

    raw_turns.sort(key=lambda x: (x[0], x[1]))

    # Re-index speaker IDs contiguously (SPEAKER_01, SPEAKER_02, ...) by order of first appearance
    spk_remap = {}
    turns = []
    for start, end, raw_spk in raw_turns:
        if raw_spk not in spk_remap:
            spk_remap[raw_spk] = f"SPEAKER_{len(spk_remap) + 1:02d}"
        turns.append(
            {
                "start": start,
                "end": end,
                "speaker_id": spk_remap[raw_spk],
            }
        )
    speakers_seen = set(spk_remap.values())

    payload = {
        "model": args.model,
        "device": device,
        "seg_batch": seg_batch,
        "emb_batch": emb_batch,
        "turns": turns,
        "speakers": sorted(speakers_seen),
        "load_sec": round(t_load - t0, 3),
        "infer_sec": round(t_infer - t_load, 3),
        "elapsed_sec": round(t_infer - t0, 3),
        "peak_rss_mb": _peak_rss_mb(),
    }
    out_path = Path(args.out_json)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(json.dumps(payload, ensure_ascii=False, indent=2), encoding="utf-8")

    del diar_result
    del pipeline
    gc.collect()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
