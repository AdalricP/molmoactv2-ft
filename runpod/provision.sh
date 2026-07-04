#!/usr/bin/env bash
# Provision a pod on RunPod for MolmoAct2 fine-tuning.
# Uses a network volume (persistent /workspace cache) pinned to one datacenter.
# Requires: RUNPOD_API_KEY exported, or runpodctl configured (~/.runpod/config.toml).
set -euo pipefail

POD_NAME="${POD_NAME:-molmoact2-ft}"
# Ordered GPU fallbacks — first available in the DC wins (all >=48GB, handle LoRA).
GPU_TYPES_JSON="${GPU_TYPES_JSON:-[\"NVIDIA A40\",\"NVIDIA RTX A6000\"]}"
IMAGE="${IMAGE:-runpod/pytorch:2.4.0-py3.11-cuda12.4.1-devel-ubuntu22.04}"
CONTAINER_DISK_GB="${CONTAINER_DISK_GB:-30}"
DATACENTER_ID="${DATACENTER_ID:?DATACENTER_ID must be set, matching the network volume datacenter}"
NETWORK_VOLUME_ID="${NETWORK_VOLUME_ID:?NETWORK_VOLUME_ID must be set}"

API_KEY="${RUNPOD_API_KEY:-$(sed -n "s/^apikey *= *'\(.*\)'/\1/p" ~/.runpod/config.toml)}"
[ -n "$API_KEY" ] || { echo "No RunPod API key found" >&2; exit 1; }
HERE="$(dirname "$0")"

echo "Creating pod '$POD_NAME' (GPUs $GPU_TYPES_JSON, DC $DATACENTER_ID, volume $NETWORK_VOLUME_ID)..."
RESPONSE=$(curl -s --max-time 60 -X POST https://rest.runpod.io/v1/pods \
  -H "Authorization: Bearer $API_KEY" \
  -H "Content-Type: application/json" \
  -d "{
    \"name\": \"$POD_NAME\",
    \"imageName\": \"$IMAGE\",
    \"gpuTypeIds\": $GPU_TYPES_JSON,
    \"gpuTypePriority\": \"availability\",
    \"gpuCount\": 1,
    \"cloudType\": \"SECURE\",
    \"supportPublicIp\": true,
    \"dataCenterIds\": [\"$DATACENTER_ID\"],
    \"networkVolumeId\": \"$NETWORK_VOLUME_ID\",
    \"containerDiskInGb\": $CONTAINER_DISK_GB,
    \"volumeMountPath\": \"/workspace\",
    \"ports\": [\"22/tcp\"]
  }")

POD_ID=$(echo "$RESPONSE" | python3 -c "import sys,json; print(json.load(sys.stdin)['id'])" 2>/dev/null) || {
  echo "Pod creation failed: $RESPONSE" >&2
  exit 1
}
echo "Pod created: $POD_ID"
# Ledger: record the pod id immediately so a standalone reaper can clean it up
# even if this orchestrator is hard-killed before its normal cleanup runs.
echo "$POD_ID" >> "$HERE/.active_pods"
echo "Waiting for it to reach RUNNING with SSH..."

for i in $(seq 1 60); do
  sleep 10
  INFO=$(curl -sf --max-time 30 https://rest.runpod.io/v1/pods/"$POD_ID" -H "Authorization: Bearer $API_KEY")
  STATUS=$(printf '%s' "$INFO" | python3 -c 'import sys,json; print(json.load(sys.stdin).get("desiredStatus",""))')
  SSH=$(printf '%s' "$INFO" | python3 -c 'import sys,json; d=json.load(sys.stdin); pm=d.get("portMappings") or {}; ip=d.get("publicIp") or ""; port=pm.get("22",""); print(f"{ip}:{port}" if ip and port else "")')
  if [ "$STATUS" = "RUNNING" ] && [ -n "${SSH#:}" ] && [ "$SSH" != ":" ]; then
    IP="${SSH%%:*}"; PORT="${SSH##*:}"
    echo "Pod is RUNNING."
    printf 'POD_ID=%s\nSSH_IP=%s\nSSH_PORT=%s\n' "$POD_ID" "$IP" "$PORT" > "$HERE/.pod_info"
    echo "POD_ID=$POD_ID"
    echo "SSH: ssh -i ~/.runpod/ssh/runpodctl-ssh-key -p $PORT root@$IP"
    exit 0
  fi
  echo "  status=$STATUS ssh=$SSH (attempt $i/60)"
done
echo "Timed out waiting for pod. Check https://console.runpod.io/pods (pod id: $POD_ID)" >&2
exit 1
