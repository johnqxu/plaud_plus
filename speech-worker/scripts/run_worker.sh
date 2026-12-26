#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
set -euo pipefail

SPEECH_ROOT="${PLAUD_SPEECH_ROOT:-/Volumes/Speech/Models/speech}"

if [[ ! -d "$SPEECH_ROOT" ]]; then
  echo "ERROR: External speech storage root not found: $SPEECH_ROOT" >&2
  exit 1
fi

# Finder does not inherit the interactive Homebrew PATH.
export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
export HF_HUB_OFFLINE=1 TRANSFORMERS_OFFLINE=1 FUNASR_MODELSCOPE_LOCAL_ONLY=1
export PYTHONDONTWRITEBYTECODE=1 PYTHONNOUSERSITE=1 HF_HUB_DISABLE_TELEMETRY=1
export PYTORCH_ENABLE_MPS_FALLBACK=0
export PLAUD_SPEECH_ROOT="$SPEECH_ROOT"
export HF_HOME="$SPEECH_ROOT/cache/hf"
export HUGGINGFACE_HUB_CACHE="$SPEECH_ROOT/cache/hf/hub"
export MODELSCOPE_CACHE="$SPEECH_ROOT/cache/modelscope"
export TORCH_HOME="$SPEECH_ROOT/cache/torch"
export UV_CACHE_DIR="$SPEECH_ROOT/cache/uv"
export PIP_CACHE_DIR="$SPEECH_ROOT/cache/pip"
export XDG_CACHE_HOME="$SPEECH_ROOT/cache/xdg"
export TMPDIR="$SPEECH_ROOT/cache/tmp"
if [[ "${PLAUD_WORKER_JOB:-}" =~ ^[0-9A-Fa-f-]{36}$ ]]; then
  export TMPDIR="$TMPDIR/$PLAUD_WORKER_JOB"
  mkdir -p "$TMPDIR"
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
export PYTHONPATH="$PROJECT_DIR/src"

exec "$SPEECH_ROOT/venv/bin/python" -m plaud_speech.cli "$@"
