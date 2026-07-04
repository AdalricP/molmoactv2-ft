#!/usr/bin/env bash
# Babysit a detached training run whose orchestrator died: keep the heartbeat
# fresh (so the pod watchdog doesn't reap it), stream progress, then on exit
# fetch the checkpoint and terminate the pod.
set -uo pipefail
cd "$(dirname "$0")/.."
source runpod/.pod_info
SSH_BASE=(-i "$HOME/.runpod/ssh/runpodctl-ssh-key" -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=20)
SSH=(ssh "${SSH_BASE[@]}" -p "$SSH_PORT" "root@$SSH_IP")
SCP=(scp "${SSH_BASE[@]}" -P "$SSH_PORT")

lines=0
while true; do
  out=$("${SSH[@]}" "touch /workspace/.heartbeat; tail -n +$((lines+1)) /workspace/train.log 2>/dev/null; printf '\n__EXIT__%s' \"\$(cat /workspace/train.exit 2>/dev/null)\"" 2>/dev/null) || { echo "(ssh miss)"; sleep 20; continue; }
  body="${out%$'\n'__EXIT__*}"; exitc="${out##*__EXIT__}"
  if [ -n "$body" ]; then
    # show only meaningful progress lines
    printf '%s\n' "$body" | grep -aE "step:|loss|grad_norm|Traceback|Error|Checkpoint|saved|wandb: .*runs/" | tail -6
    lines=$((lines + $(printf '%s\n' "$body" | wc -l)))
  fi
  if [ -n "$exitc" ]; then
    echo "=== training exited with code $exitc ==="
    if [ "$exitc" = "0" ]; then
      echo "=== fetching checkpoint ==="
      mkdir -p outputs
      "${SCP[@]}" -r "root@$SSH_IP:/workspace/lerobot/outputs/*" outputs/ 2>/dev/null && echo "checkpoint fetched" || echo "no checkpoint to fetch"
    fi
    echo "=== terminating pod $POD_ID ==="
    bash runpod/pod.sh terminate "$POD_ID"
    bash runpod/pod.sh balance
    exit "$exitc"
  fi
  sleep 25
done
