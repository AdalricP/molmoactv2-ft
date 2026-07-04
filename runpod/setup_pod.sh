#!/usr/bin/env bash
# Runs ON the RunPod pod. Installs LeRobot with the molmoact2 extra, downloads the
# base checkpoint and dataset, adds quantile stats, prints a dataset summary.
# Idempotent: repo, venv (/workspace/lerobot/.venv) and model cache
# (HF_HOME=/workspace/hf_cache) live on the persistent network volume, so a warm
# volume skips the clone, most of uv sync, and the 10GB download.
#
# Required env: WANDB_API_KEY, DATASET_REPO_ID (HF_TOKEN optional)
set -euo pipefail

# HF_TOKEN optional: only needed for gated/private repos
: "${WANDB_API_KEY:?WANDB_API_KEY must be set}"
: "${DATASET_REPO_ID:?DATASET_REPO_ID must be set}"
BASE_CHECKPOINT="${BASE_CHECKPOINT:-allenai/MolmoAct2-SO100_101}"

cd /workspace
export HF_HOME=/workspace/hf_cache
export UV_CACHE_DIR=/workspace/uv_cache   # persist wheel cache on the volume
export DEBIAN_FRONTEND=noninteractive

echo "=== System info ==="
nvidia-smi --query-gpu=name,memory.total --format=csv,noheader
df -h /workspace | tail -1

echo "=== Installing system FFmpeg (torchcodec needs libav* for video decode) ==="
if ! ldconfig -p | grep -q libavutil; then
  apt-get update -qq && apt-get install -y -qq ffmpeg
fi
ldconfig -p | grep -o 'libavutil.so[.0-9]*' | head -1 || echo "WARNING: libavutil still missing"

echo "=== Installing uv + LeRobot (molmoact2 extra) ==="
command -v uv >/dev/null || curl -LsSf https://astral.sh/uv/install.sh | sh
export PATH="$HOME/.local/bin:$PATH"

# /workspace can be network storage that persists across pods — treat a
# half-cloned repo as stale.
if [ -d lerobot ] && [ ! -f lerobot/pyproject.toml ]; then
  rm -rf lerobot
fi
if [ ! -d lerobot ]; then
  git clone --depth 1 --quiet https://github.com/huggingface/lerobot.git
fi
cd lerobot
# Python 3.14 (the base image's uv default) breaks LeRobot's config parser
# ('str | None is not callable'); 3.11 is below LeRobot's requires-python
# (>=3.12). 3.12 satisfies both. Discard any wrong-version venv on the volume.
PYVER=3.12
if [ -x .venv/bin/python ] && ! .venv/bin/python --version 2>&1 | grep -q " $PYVER"; then
  echo "Removing cached venv (wrong Python version)"
  rm -rf .venv
fi
if ! uv sync --locked --python "$PYVER" --extra molmoact2 --extra training 2>/tmp/uv_sync.log; then
  echo "molmoact2 extra not on main (see /tmp/uv_sync.log); falling back to allenai/lerobot molmoact2-policy branch"
  cd /workspace
  rm -rf lerobot
  git clone --depth 1 --quiet -b molmoact2-policy https://github.com/allenai/lerobot.git
  cd lerobot
  uv sync --locked --python "$PYVER" --extra molmoact2 --extra training
fi

echo "=== Sanity: Python + training deps ==="
# No CLI logins: wandb and huggingface_hub read WANDB_API_KEY / HF_TOKEN env
# vars directly at runtime.
uv run python -c "import sys, wandb, datasets, accelerate; print('python', sys.version.split()[0], '| wandb', wandb.__version__, '| datasets', datasets.__version__, '| accelerate', accelerate.__version__)"

echo "=== Downloading base checkpoint: $BASE_CHECKPOINT ==="
uv run python -c "from huggingface_hub import snapshot_download; snapshot_download('$BASE_CHECKPOINT')" >/dev/null
echo "=== norm_stats.json metadata_by_tag (for setup_type/chunk_size) ==="
uv run python - "$BASE_CHECKPOINT" <<'EOF'
import json, sys
from huggingface_hub import hf_hub_download
p = hf_hub_download(sys.argv[1], "norm_stats.json")
d = json.load(open(p))
meta = d.get("metadata_by_tag", d)
for tag, m in (meta.items() if isinstance(meta, dict) else []):
    if isinstance(m, dict):
        keep = {k: v for k, v in m.items() if not isinstance(v, (list, dict)) or k in ("image_keys",)}
        print(f"[{tag}] {json.dumps(keep)}")
EOF

echo "=== Downloading + inspecting dataset: $DATASET_REPO_ID ==="
uv run python - "$DATASET_REPO_ID" <<'EOF'
import sys
from lerobot.datasets.lerobot_dataset import LeRobotDataset, LeRobotDatasetMetadata
repo_id = sys.argv[1]
meta = LeRobotDatasetMetadata(repo_id)
print(f"episodes={meta.total_episodes} frames={meta.total_frames} fps={meta.fps}")
print("features:")
for k, v in meta.features.items():
    print(f"  {k}: shape={v.get('shape')} dtype={v.get('dtype')}")
print("camera keys:", [k for k in meta.features if "image" in k])
has_quantiles = any("q01" in str(s) or "quantile" in str(s).lower() for s in [meta.stats or {}])
print("stats keys sample:", list((meta.stats or {}).get("action", {}).keys()) if meta.stats else "NO STATS")
EOF

# Quantile stats need torchcodec video decode, which the base image's ffmpeg
# can't satisfy. We train with MEAN_STD normalization instead, so skip this by
# default. Set USE_QUANTILE=1 to attempt it (once the toolchain is fixed).
if [ "${USE_QUANTILE:-0}" = "1" ]; then
  echo "=== Adding quantile stats ==="
  uv run python src/lerobot/scripts/augment_dataset_quantile_stats.py --repo-id="$DATASET_REPO_ID" \
    || echo "WARNING: quantile stats failed — train with MEAN_STD normalization_mapping"
else
  echo "=== Skipping quantile stats (training with MEAN_STD normalization) ==="
fi

echo "=== Setup complete ==="
