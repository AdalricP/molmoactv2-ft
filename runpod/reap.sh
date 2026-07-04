#!/usr/bin/env bash
# Standalone safety sweeper: terminate every pod whose name starts with the
# MolmoAct prefix. Independent of the orchestrator — run it any time you suspect
# an orphaned pod (e.g. after the orchestrator was hard-killed).
#   reap.sh          -> list + terminate all molmoact2-* pods
#   reap.sh --dry    -> just list them
set -euo pipefail

PREFIX="${POD_PREFIX:-molmoact2}"
API_KEY="${RUNPOD_API_KEY:-$(sed -n "s/^apikey *= *'\(.*\)'/\1/p" ~/.runpod/config.toml)}"
[ -n "$API_KEY" ] || { echo "No RunPod API key found" >&2; exit 1; }
HERE="$(dirname "$0")"

MATCHES=$(curl -s --max-time 30 https://rest.runpod.io/v1/pods -H "Authorization: Bearer $API_KEY" \
  | python3 -c "
import sys, json
for p in json.load(sys.stdin):
    if str(p.get('name','')).startswith('$PREFIX'):
        print(f\"{p['id']}\t{p.get('name')}\t{p.get('desiredStatus')}\")
")

[ -n "$MATCHES" ] || { echo "No $PREFIX-* pods found."; exit 0; }
echo "$MATCHES"
[ "${1:-}" = "--dry" ] && exit 0

echo "$MATCHES" | while IFS=$'\t' read -r id name status; do
  curl -s --max-time 30 -X DELETE "https://rest.runpod.io/v1/pods/$id" -H "Authorization: Bearer $API_KEY" >/dev/null \
    && echo "terminated $id ($name)"
done
: > "$HERE/.active_pods"
