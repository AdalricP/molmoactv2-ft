#!/usr/bin/env bash
# One-command pipeline: check balance -> provision A100 -> setup -> SMOKE run -> terminate pod.
# Run from the repo root. Pass FULL=1 to run the full training instead of the smoke run
# (only do this with enough credits — a 10k-step run is several hours on one A100).
#
# Requires: RunPod API key configured (runpodctl config --apiKey <key> or RUNPOD_API_KEY).
# wandb key is read from ~/.netrc automatically; HF_TOKEN passed through if exported.
set -euo pipefail
cd "$(dirname "$0")/.."

source configs/so101_lora.env
WANDB_KEY="${WANDB_API_KEY:-$(awk '/machine api.wandb.ai/{f=1} f && /password/{print $2; exit}' ~/.netrc)}"
[ -n "$WANDB_KEY" ] || { echo "No wandb API key found (netrc or WANDB_API_KEY)" >&2; exit 1; }

echo "=== Credit check ==="
bash runpod/pod.sh balance

echo "=== Provisioning pod ==="
bash runpod/provision.sh
source runpod/.pod_info
SSH_BASE=(-i "$HOME/.runpod/ssh/runpodctl-ssh-key" -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=20)
SSH=(ssh "${SSH_BASE[@]}" -p "$SSH_PORT" "root@$SSH_IP")
SCP=(scp "${SSH_BASE[@]}" -P "$SSH_PORT")

cleanup() {
  echo "=== Terminating pod $POD_ID ==="
  bash runpod/pod.sh terminate "$POD_ID" || echo "TERMINATE FAILED — do it manually: bash runpod/pod.sh terminate $POD_ID" >&2
  bash runpod/pod.sh balance || true
}
trap cleanup EXIT

echo "=== Waiting for SSH ==="
SSH_OK=0
for i in $(seq 1 30); do
  if "${SSH[@]}" true 2>/dev/null; then SSH_OK=1; break; fi
  sleep 10
done
[ "$SSH_OK" = "1" ] || { echo "SSH never became reachable — aborting (pod will be terminated)" >&2; exit 1; }

echo "=== Copying scripts ==="
"${SCP[@]}" runpod/setup_pod.sh runpod/train_so101.sh "root@$SSH_IP:/workspace/"

REMOTE_ENV="DATASET_REPO_ID='$DATASET_REPO_ID' BASE_CHECKPOINT='$BASE_CHECKPOINT' \
  WANDB_API_KEY='$WANDB_KEY' HF_TOKEN='${HF_TOKEN:-}' \
  JOB_NAME='$JOB_NAME' STEPS='$STEPS' BATCH_SIZE='$BATCH_SIZE' SAVE_FREQ='$SAVE_FREQ' \
  CHUNK_SIZE='$CHUNK_SIZE' SETUP_TYPE='$SETUP_TYPE' CONTROL_MODE='$CONTROL_MODE' \
  NORMALIZE_GRIPPER='$NORMALIZE_GRIPPER' IMAGE_KEYS='$IMAGE_KEYS' \
  WANDB_ENTITY='$WANDB_ENTITY' WANDB_PROJECT='$WANDB_PROJECT'"

echo "=== Running setup on pod (~20-40 min: installs + model download) ==="
"${SSH[@]}" "cd /workspace && env $REMOTE_ENV bash setup_pod.sh" 2>&1 | tee runpod/setup.log

if [ "${FULL:-0}" = "1" ]; then
  echo "=== FULL training run ==="
  "${SSH[@]}" "cd /workspace && env $REMOTE_ENV bash train_so101.sh" 2>&1 | tee runpod/train.log
else
  echo "=== SMOKE run (100 steps) ==="
  "${SSH[@]}" "cd /workspace && env $REMOTE_ENV SMOKE=1 bash train_so101.sh" 2>&1 | tee runpod/train.log
fi

echo "=== Fetching final checkpoint ==="
mkdir -p outputs
"${SCP[@]}" -r "root@$SSH_IP:/workspace/lerobot/outputs/*" outputs/ || echo "checkpoint fetch failed — grab manually before pod dies"

echo "=== Done — pod will be terminated by the exit trap ==="
