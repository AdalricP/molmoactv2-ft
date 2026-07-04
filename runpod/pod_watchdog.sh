#!/usr/bin/env bash
# Runs ON the pod, detached. Self-terminates the pod if the orchestrator's
# heartbeat goes stale — so a hard-killed orchestrator (or a dead local machine)
# can never leave this pod billing. Safe for long runs: while the orchestrator
# keeps polling (touching the heartbeat), the pod stays alive indefinitely.
#
# Env: RUNPOD_API_KEY (written to /workspace/.rpkey by the orchestrator),
#      RUNPOD_POD_ID (auto-injected by RunPod), STALE_MIN (default 10).
set -u
STALE_MIN="${STALE_MIN:-10}"
HEARTBEAT=/workspace/.heartbeat
KEYFILE=/workspace/.rpkey
POD_ID="${RUNPOD_POD_ID:-}"

touch "$HEARTBEAT"
while true; do
  sleep 60
  age=$(( $(date +%s) - $(stat -c %Y "$HEARTBEAT" 2>/dev/null || echo 0) ))
  if [ "$age" -gt $((STALE_MIN * 60)) ]; then
    key=$(cat "$KEYFILE" 2>/dev/null)
    if [ -n "$key" ] && [ -n "$POD_ID" ]; then
      curl -s --max-time 30 -X DELETE "https://rest.runpod.io/v1/pods/$POD_ID" \
        -H "Authorization: Bearer $key" >/dev/null
    fi
    # Fallback if the API call didn't stop us: exit the container to end GPU billing.
    kill -9 -1 2>/dev/null
    exit 0
  fi
done
