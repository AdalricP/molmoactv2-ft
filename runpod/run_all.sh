#!/usr/bin/env bash
# One-command pipeline: balance -> ensure cache volume -> provision pod ->
# arm kill-proof watchdog -> setup -> SMOKE run -> fetch checkpoint -> terminate.
# Pass FULL=1 for the real training run instead of the 100-step smoke run.
#
# Requires: RunPod API key (runpodctl config --apiKey <key> or RUNPOD_API_KEY),
# balance > $5 (network-volume minimum). wandb key read from ~/.netrc; HF_TOKEN
# passed through if exported. The pod self-terminates if this process is killed.
set -euo pipefail
cd "$(dirname "$0")/.."

source configs/so101_lora.env
WANDB_KEY="${WANDB_API_KEY:-$(awk '/machine api.wandb.ai/{f=1} f && /password/{print $2; exit}' ~/.netrc)}"
[ -n "$WANDB_KEY" ] || { echo "No wandb API key found (netrc or WANDB_API_KEY)" >&2; exit 1; }
API_KEY="${RUNPOD_API_KEY:-$(sed -n "s/^apikey *= *'\(.*\)'/\1/p" ~/.runpod/config.toml)}"

echo "=== Credit check ==="
bash runpod/pod.sh balance

echo "=== Ensuring persistent cache volume ==="
bash runpod/volume.sh ensure
source runpod/.volume_env   # exports NETWORK_VOLUME_ID + DATACENTER_ID
export NETWORK_VOLUME_ID DATACENTER_ID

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
  bash runpod/pod.sh terminate "$POD_ID" || echo "TERMINATE FAILED — run: bash runpod/reap.sh" >&2
  # Drop this pod from the reaper ledger.
  [ -f runpod/.active_pods ] && grep -vx "$POD_ID" runpod/.active_pods > runpod/.active_pods.tmp 2>/dev/null && mv runpod/.active_pods.tmp runpod/.active_pods || true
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

echo "=== Arming pod-side heartbeat watchdog ==="
# Write the API key to the pod (not via pod env metadata) and launch the
# watchdog detached. If our heartbeat goes stale (orchestrator killed / machine
# dies), the pod terminates itself — no more orphans.
retry_ssh "${SCP[@]}" runpod/pod_watchdog.sh runpod/setup_pod.sh runpod/train_so101.sh "root@$SSH_IP:/workspace/"
retry_ssh "${SSH[@]}" "umask 077; printf '%s' '$API_KEY' > /workspace/.rpkey; touch /workspace/.heartbeat; \
  pgrep -f pod_watchdog.sh >/dev/null || STALE_MIN=10 nohup bash /workspace/pod_watchdog.sh > /workspace/watchdog.log 2>&1 < /dev/null &"

echo "=== Copying scripts ==="
retry_ssh "${SSH[@]}" "touch /workspace/.heartbeat"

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
  # Launch under a pidfile lock so a retried SSH (after a dropped connection)
  # can't start a SECOND instance — the loser used to fail on "output dir
  # exists" and write a phantom $name.exit=1 while the real run kept going.
  retry_ssh "${SSH[@]}" "cd /workspace && \
    if [ -f $name.running ] && kill -0 \$(cat $name.running 2>/dev/null) 2>/dev/null; then echo already-running; \
    else rm -f $name.exit; env $REMOTE_ENV $extra_env nohup bash -c 'echo \$\$ > $name.running; bash $script; echo \$? > $name.exit; rm -f $name.running' > $name.log 2>&1 < /dev/null & fi"
  local lines=0 misses=0
  for i in $(seq 1 $((timeout_min * 3))); do
    sleep 20
    local out
    # Each poll refreshes the heartbeat so the pod-side watchdog keeps the pod alive.
    if ! out=$("${SSH[@]}" "touch /workspace/.heartbeat; tail -n +$((lines + 1)) /workspace/$name.log 2>/dev/null; printf '\n__EXIT__%s' \"\$(cat /workspace/$name.exit 2>/dev/null)\"" 2>/dev/null); then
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

# The checkpoint is ~11GB (full 5B model). Smoke runs are throwaway validation,
# so don't drag it across the network. For real runs, prefer pushing to the HF
# Hub from the pod (fast, same-region) via --policy.push_to_hub; scp of an 11GB
# checkpoint from EU to a local machine is slow. Only scp when FETCH_CKPT=1.
if [ "${FULL:-0}" = "1" ] && [ "${FETCH_CKPT:-0}" = "1" ]; then
  echo "=== Fetching final checkpoint (large; ~11GB) ==="
  mkdir -p outputs
  "${SCP[@]}" -r "root@$SSH_IP:/workspace/lerobot/outputs/*" outputs/ || echo "checkpoint fetch failed — grab manually before pod dies"
else
  echo "=== Skipping checkpoint download (throwaway for smoke; use HF push for full runs) ==="
fi

echo "=== Done — pod will be terminated by the exit trap ==="
