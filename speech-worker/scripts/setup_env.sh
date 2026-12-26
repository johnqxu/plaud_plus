#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
set -euo pipefail

SPEECH_ROOT="${PLAUD_SPEECH_ROOT:-/Volumes/Speech/Models/speech}"
PYTHON_BIN="${PLAUD_SPEECH_PYTHON:-/opt/homebrew/opt/python@3.11/bin/python3.11}"

if [[ ! -d "/Volumes/Speech" ]]; then
  echo "ERROR: 外置盘 /Volumes/Speech 未挂载，拒绝在内置盘安装依赖或下载模型。" >&2
  exit 1
fi

export HF_HOME="$SPEECH_ROOT/cache/hf"
export HUGGINGFACE_HUB_CACHE="$SPEECH_ROOT/cache/hf/hub"
export MODELSCOPE_CACHE="$SPEECH_ROOT/cache/modelscope"
export TORCH_HOME="$SPEECH_ROOT/cache/torch"
export UV_CACHE_DIR="$SPEECH_ROOT/cache/uv"
export PIP_CACHE_DIR="$SPEECH_ROOT/cache/pip"
export XDG_CACHE_HOME="$SPEECH_ROOT/cache/xdg"
export TMPDIR="$SPEECH_ROOT/cache/tmp"

mkdir -p "$SPEECH_ROOT"/{weights,vendor,voiceprints} \
  "$HF_HOME" "$HUGGINGFACE_HUB_CACHE" "$MODELSCOPE_CACHE" \
  "$TORCH_HOME" "$UV_CACHE_DIR" "$PIP_CACHE_DIR" "$XDG_CACHE_HOME" "$TMPDIR"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

if [[ ! -x "$SPEECH_ROOT/venv/bin/python" ]]; then
  uv venv --python "$PYTHON_BIN" "$SPEECH_ROOT/venv"
fi

uv pip install --python "$SPEECH_ROOT/venv/bin/python" -e "$PROJECT_DIR[dev]"

if [[ ! -d "$SPEECH_ROOT/vendor/DiariZen" ]]; then
  git clone --depth 1 https://github.com/BUTSpeechFIT/DiariZen.git "$SPEECH_ROOT/vendor/DiariZen"
fi

if [[ ! -x "$SPEECH_ROOT/venv-diarizen/bin/python" ]]; then
  uv venv --python "$PYTHON_BIN" "$SPEECH_ROOT/venv-diarizen"
  uv pip install --python "$SPEECH_ROOT/venv-diarizen/bin/python" \
    "torch>=2.4.0,<2.9.0" "torchaudio>=2.4.0,<2.9.0" "numpy>=1.26.4,<2.0" \
    "scipy>=1.11.0" "soundfile>=0.12.1" "librosa>=0.10.2" "toml>=0.10.2" \
    "einops>=0.6.0" "huggingface_hub>=0.23.0,<1.0" "asteroid-filterbanks>=0.4" \
    "lightning>=2.0.1" "omegaconf>=2.1,<3.0" "pyannote.core==5.0.0" \
    "pyannote.database==5.1.3" "pyannote.metrics==3.2.1" "pyannote.pipeline==3.0.1" \
    "pytorch_metric_learning>=2.1.0" "rich>=12.0.0" "semver>=3.0.0" \
    "speechbrain>=0.5.14" "tensorboardX>=2.6" "torch_audiomentations>=0.11.0" \
    "torchmetrics>=0.11.0" "onnxruntime>=1.19.0" "psutil>=6.0.0" "scikit-learn>=1.4.0" \
    "accelerate>=1.0.0" "h5py" "tabulate" "pandas"
  uv pip install --python "$SPEECH_ROOT/venv-diarizen/bin/python" --no-deps -e "$SPEECH_ROOT/vendor/DiariZen/pyannote-audio"
  uv pip install --python "$SPEECH_ROOT/venv-diarizen/bin/python" --no-deps -e "$SPEECH_ROOT/vendor/DiariZen"
fi

echo "Setup complete on $SPEECH_ROOT"
