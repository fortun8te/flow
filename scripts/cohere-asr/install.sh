#!/bin/bash
# Installs Flow's Cohere Transcribe 2 runtime: a Python 3.11 venv with pinned mlx-audio,
# the server script, and the 2B 4-bit MLX weights at a pinned revision. Safe to re-run.
set -euo pipefail
V="$HOME/Library/Application Support/VOICE"
R="$V/Runtimes/cohere-asr"; M="$V/Models/ASR/Cohere-Transcribe-2-4bit"
mkdir -p "$R" "$(dirname "$M")"
[ -x "$R/venv/bin/python" ] || uv venv -q -p 3.11 "$R/venv"
VIRTUAL_ENV="$R/venv" uv pip install -q "mlx==0.32.4" \
  "mlx-audio @ git+https://github.com/Neywa-Labs/mlx-audio.git@972abd575e6ac0e52026c4ced37bca1624ca50c7"
install -m 755 "$(dirname "$0")/cohere_asr_server.py" "$R/cohere_asr_server.py"
if [ ! -f "$M/config.json" ]; then
  HF_HUB_DISABLE_XET=1 "$R/venv/bin/python" -m huggingface_hub.commands.huggingface_cli download \
    nativ-community/cohere-transcribe-2.0-4bit --revision 46ce3bb1af85663f7e4fdb051325b734f49a3a26 --local-dir "$M"
fi
echo "cohere-asr runtime ready: $R"
