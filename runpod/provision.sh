#!/usr/bin/env bash
# Provision an A100 80GB pod on RunPod for MolmoAct2 fine-tuning.
# Requires: RUNPOD_API_KEY exported, or runpodctl already configured (~/.runpod/config.toml).
set -euo pipefail

POD_NAME="${POD_NAME:-molmoact2-ft}"
GPU_TYPE="${GPU_TYPE:-NVIDIA A100 80GB PCIe}"
IMAGE="${IMAGE:-runpod/pytorch:2.4.0-py3.11-cuda12.4.1-devel-ubuntu22.04}"
VOLUME_GB="${VOLUME_GB:-200}"
CONTAINER_DISK_GB="${CONTAINER_DISK_GB:-40}"

API_KEY="${RUNPOD_API_KEY:-$(sed -n "s/^apikey *= *'\(.*\)'/\1/p" ~/.runpod/config.toml)}"
if [ -z "$API_KEY" ]; then
  echo "No RunPod API key found (export RUNPOD_API_KEY or run: runpodctl config --apiKey <key>)" >&2
  exit 1
fi

echo "Creating pod '$POD_NAME' ($GPU_TYPE, ${VOLUME_GB}GB volume)..."
RESPONSE=$(curl -s --max-time 60 -X POST https://rest.runpod.io/v1/pods \
  -H "Authorization: Bearer $API_KEY" \
  -H "Content-Type: application/json" \
  -d "{
    \"name\": \"$POD_NAME\",
    \"imageName\": \"$IMAGE\",
    \"gpuTypeIds\": [\"$GPU_TYPE\"],
    \"gpuCount\": 1,
    \"cloudType\": \"SECURE\",
    \"supportPublicIp\": true,
    \"volumeInGb\": $VOLUME_GB,
    \"containerDiskInGb\": $CONTAINER_DISK_GB,
    \"volumeMountPath\": \"/workspace\",
    \"ports\": [\"22/tcp\"]
  }")

POD_ID=$(echo "$RESPONSE" | python3 -c "import sys,json; print(json.load(sys.stdin)['id'])" 2>/dev/null) || {
  echo "Pod creation failed: $RESPONSE" >&2
  exit 1
}
echo "Pod created: $POD_ID"
echo "Waiting for it to reach RUNNING with SSH..."

for i in $(seq 1 60); do
  sleep 10
  INFO=$(curl -sf --max-time 30 https://rest.runpod.io/v1/pods/"$POD_ID" -H "Authorization: Bearer $API_KEY")
  STATUS=$(echo "$INFO" | python3 -c "import sys,json; print(json.load(sys.stdin).get('desiredStatus',''))")
  SSH=$(echo "$INFO" | python3 -c "
import sys, json
d = json.load(sys.stdin)
for p in (d.get('portMappings') or {}).items():
    pass
pm = d.get('portMappings') or {}
ip = d.get('publicIp') or ''
port = pm.get('22', '')
print(f'{ip}:{port}' if ip and port else '')")
  if [ "$STATUS" = "RUNNING" ] && [ -n "${SSH#:}" ] && [ "$SSH" != ":" ]; then
    IP="${SSH%%:*}"; PORT="${SSH##*:}"
    echo "Pod is RUNNING."
    INFO_FILE="$(dirname "$0")/.pod_info"
    printf 'POD_ID=%s\nSSH_IP=%s\nSSH_PORT=%s\n' "$POD_ID" "$IP" "$PORT" > "$INFO_FILE"
    echo "POD_ID=$POD_ID"
    echo "SSH: ssh -i ~/.runpod/ssh/runpodctl-ssh-key -p $PORT root@$IP"
    exit 0
  fi
  echo "  status=$STATUS ssh=$SSH (attempt $i/60)"
done
echo "Timed out waiting for pod. Check https://console.runpod.io/pods (pod id: $POD_ID)" >&2
exit 1
