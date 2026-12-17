#!/bin/zsh
# One-time setup on a new Mac: ./setup.sh
# Installs ffmpeg + uv, the `verbatim` command, the recorder (and menu bar app if present), and the models.
set -euo pipefail
cd "$(dirname "$0")"

[[ "$(uname -m)" == arm64 ]] || { echo "verbatim needs an Apple Silicon Mac."; exit 1; }

if ! xcode-select -p >/dev/null 2>&1 || ! command -v swift >/dev/null; then
  echo "Installing Apple's Command Line Tools (needed to build the recorder). Re-run ./setup.sh when it finishes."
  xcode-select --install || true
  exit 1
fi

if ! command -v brew >/dev/null; then
  echo "Homebrew is missing: install it from https://brew.sh, then re-run ./setup.sh"; exit 1
fi
for pkg in ffmpeg uv; do command -v "$pkg" >/dev/null || brew install "$pkg"; done

echo "→ verbatim command"
uv sync
uv tool install --editable . --force

echo "→ recorder"
(cd recorder && ./build.sh)

config=~/.config/verbatim/config.toml
if [[ ! -f $config ]]; then
  read "name?Your first name (used as your label in transcripts): "
  mkdir -p "${config:h}"
  print -r -- "name = \"${name:-Me}\"" > "$config"
fi

echo "→ models (downloaded once to ~/.cache/huggingface)"
uv run python - <<'EOF'
from huggingface_hub import snapshot_download
from verbatim.config import ASR_MODELS, DEFAULT_LLM, ram_gb
print(f"{ram_gb():.0f} GB memory → {ASR_MODELS['vibevoice']} + {DEFAULT_LLM}")
for repo in (ASR_MODELS["vibevoice"], DEFAULT_LLM):
    snapshot_download(repo)
EOF

echo
echo "Done. Try:  verbatim record --duration 10 --no-summary"
echo "The first recording asks for Microphone, System Audio Recording and Calendar access — click Allow."
