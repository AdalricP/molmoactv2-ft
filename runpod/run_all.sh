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
SSH_BASE=(-i "$HOME/.runpod/ssh/runpodctl-ssh-key" -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=20 -o ServerAliveInterval=15 -o ServerAliveCountMax=3)

# Pods in this DC have shown sshd resets shortly after boot — retry any
# short-lived remote command a few times before giving up.
retry_ssh() {
  local attempt
  for attempt in 1 2 3 4 5; do
    "$@" && return 0
    echo "(remote command failed, retry $attempt/5)" >&2
    sleep 15
  done
  return 1
}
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
echo "SSH reachable — letting the pod settle for 60s (sshd restarts shortly after boot)"
sleep 60

echo "=== Copying scripts ==="
retry_ssh "${SCP[@]}" runpod/setup_pod.sh runpod/train_so101.sh "root@$SSH_IP:/workspace/"

REMOTE_ENV="DATASET_REPO_ID='$DATASET_REPO_ID' BASE_CHECKPOINT='$BASE_CHECKPOINT' \
  WANDB_API_KEY='$WANDB_KEY' HF_TOKEN='${HF_TOKEN:-}' \
  JOB_NAME='$JOB_NAME' STEPS='$STEPS' BATCH_SIZE='$BATCH_SIZE' SAVE_FREQ='$SAVE_FREQ' \
  CHUNK_SIZE='$CHUNK_SIZE' SETUP_TYPE='$SETUP_TYPE' CONTROL_MODE='$CONTROL_MODE' \
  NORMALIZE_GRIPPER='$NORMALIZE_GRIPPER' IMAGE_KEYS='$IMAGE_KEYS' \
  WANDB_ENTITY='$WANDB_ENTITY' WANDB_PROJECT='$WANDB_PROJECT'"

# Run a script on the pod detached (nohup), then poll — survives SSH connection
# resets, which killed a previous attempt mid-install.
run_remote() {
  local script=$1 name=$2 extra_env=${3:-} timeout_min=${4:-90}
  retry_ssh "${SSH[@]}" "cd /workspace && rm -f $name.exit && env $REMOTE_ENV $extra_env nohup bash -c 'bash $script; echo \$? > $name.exit' > $name.log 2>&1 < /dev/null &"
  local lines=0 misses=0
  for i in $(seq 1 $((timeout_min * 3))); do
    sleep 20
    local out
    if ! out=$("${SSH[@]}" "tail -n +$((lines + 1)) /workspace/$name.log 2>/dev/null; printf '\n__EXIT__%s' \"\$(cat /workspace/$name.exit 2>/dev/null)\"" 2>/dev/null); then
      misses=$((misses + 1))
      echo "(ssh unreachable, retry $misses/10)"
      [ "$misses" -ge 10 ] && { echo "pod unreachable for too long — aborting" >&2; return 1; }
      continue
    fi
    misses=0
    local body="${out%$'\n'__EXIT__*}" exitc="${out##*__EXIT__}"
    if [ -n "$body" ]; then
      printf '%s\n' "$body" | tee -a "runpod/$name.log"
      lines=$((lines + $(printf '%s\n' "$body" | wc -l)))
    fi
    if [ -n "$exitc" ]; then
      [ "$exitc" = "0" ] && return 0
      echo "$name failed with exit code $exitc" >&2
      return 1
    fi
  done
  echo "$name timed out after ${timeout_min} min" >&2
  return 1
}

echo "=== Running setup on pod (~20-40 min: installs + model download) ==="
run_remote setup_pod.sh setup "" 60

if [ "${FULL:-0}" = "1" ]; then
  echo "=== FULL training run ==="
  run_remote train_so101.sh train "" 720
else
  echo "=== SMOKE run (100 steps) ==="
  run_remote train_so101.sh train "SMOKE=1" 60
fi

echo "=== Fetching final checkpoint ==="
mkdir -p outputs
"${SCP[@]}" -r "root@$SSH_IP:/workspace/lerobot/outputs/*" outputs/ || echo "checkpoint fetch failed — grab manually before pod dies"

echo "=== Done — pod will be terminated by the exit trap ==="
