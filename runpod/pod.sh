#!/usr/bin/env bash
# RunPod helpers: balance | list | stop <pod_id> | terminate <pod_id>
set -euo pipefail

API_KEY="${RUNPOD_API_KEY:-$(sed -n "s/^apikey *= *'\(.*\)'/\1/p" ~/.runpod/config.toml)}"
[ -n "$API_KEY" ] || { echo "No RunPod API key configured" >&2; exit 1; }

case "${1:-}" in
  balance)
    curl -sf --max-time 30 -X POST https://api.runpod.io/graphql \
      -H "Content-Type: application/json" -H "Authorization: Bearer $API_KEY" \
      -d '{"query":"query { myself { clientBalance currentSpendPerHr } }"}' \
      | python3 -c "import sys,json; d=json.load(sys.stdin)['data']['myself']; print(f\"balance: \${d['clientBalance']:.2f}  current spend: \${d['currentSpendPerHr']:.3f}/hr\")"
    ;;
  list)
    curl -sf --max-time 30 https://rest.runpod.io/v1/pods -H "Authorization: Bearer $API_KEY" \
      | python3 -c "
import sys, json
for p in json.load(sys.stdin):
    print(f\"{p['id']}  {p.get('name','')}  {p.get('desiredStatus','')}  {p.get('costPerHr','?')}/hr\")"
    ;;
  stop)
    curl -sf --max-time 30 -X POST "https://rest.runpod.io/v1/pods/${2:?pod id required}/stop" \
      -H "Authorization: Bearer $API_KEY" >/dev/null && echo "Pod $2 stopped (volume kept, still billed for storage)"
    ;;
  terminate)
    curl -sf --max-time 30 -X DELETE "https://rest.runpod.io/v1/pods/${2:?pod id required}" \
      -H "Authorization: Bearer $API_KEY" >/dev/null && echo "Pod $2 terminated (all billing stopped)"
    ;;
  *)
    echo "usage: pod.sh balance|list|stop <id>|terminate <id>" >&2; exit 1
    ;;
esac
