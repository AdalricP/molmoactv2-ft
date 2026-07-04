#!/usr/bin/env bash
# Manage the persistent network volume that caches the model + venv across pods.
#   volume.sh ensure   -> create if missing (or reuse), write runpod/.volume_env
#   volume.sh delete   -> delete the volume (stops storage billing; wipes cache)
# The volume is pinned to one datacenter; pods must run in that same DC.
set -euo pipefail

VOLUME_NAME="${VOLUME_NAME:-molmoact2-cache}"
VOLUME_SIZE_GB="${VOLUME_SIZE_GB:-75}"
# DC must have our fallback GPUs + storage. EU-SE-1 has A40 + RTX A6000.
DATACENTER_ID="${DATACENTER_ID:-EU-SE-1}"
API_KEY="${RUNPOD_API_KEY:-$(sed -n "s/^apikey *= *'\(.*\)'/\1/p" ~/.runpod/config.toml)}"
[ -n "$API_KEY" ] || { echo "No RunPod API key found" >&2; exit 1; }
HERE="$(dirname "$0")"
ENV_FILE="$HERE/.volume_env"

api() { curl -s --max-time 30 -H "Authorization: Bearer $API_KEY" "$@"; }

case "${1:-ensure}" in
  ensure)
    # Reuse an existing volume with our name if present.
    EXISTING=$(api https://rest.runpod.io/v1/networkvolumes | python3 -c "
import sys, json
vols = json.load(sys.stdin)
for v in (vols if isinstance(vols, list) else []):
    if v.get('name') == '$VOLUME_NAME':
        print(f\"{v['id']} {v.get('dataCenterId','')}\"); break
")
    if [ -n "$EXISTING" ]; then
      VID="${EXISTING%% *}"; VDC="${EXISTING##* }"
      echo "Reusing network volume $VID (DC $VDC)"
    else
      RESP=$(api -X POST https://rest.runpod.io/v1/networkvolumes -H "Content-Type: application/json" \
        -d "{\"name\":\"$VOLUME_NAME\",\"dataCenterId\":\"$DATACENTER_ID\",\"size\":$VOLUME_SIZE_GB}")
      VID=$(echo "$RESP" | python3 -c "import sys,json; print(json.load(sys.stdin).get('id',''))")
      VDC="$DATACENTER_ID"
      [ -n "$VID" ] || { echo "Volume creation failed: $RESP" >&2; exit 1; }
      echo "Created network volume $VID (${VOLUME_SIZE_GB}GB, DC $VDC)"
    fi
    printf 'NETWORK_VOLUME_ID=%s\nDATACENTER_ID=%s\n' "$VID" "$VDC" > "$ENV_FILE"
    echo "Wrote $ENV_FILE"
    ;;
  delete)
    [ -f "$ENV_FILE" ] && . "$ENV_FILE"
    VID="${NETWORK_VOLUME_ID:?no volume id in .volume_env}"
    api -X DELETE "https://rest.runpod.io/v1/networkvolumes/$VID" >/dev/null && echo "Deleted volume $VID"
    rm -f "$ENV_FILE"
    ;;
  *)
    echo "usage: volume.sh ensure|delete" >&2; exit 1 ;;
esac
