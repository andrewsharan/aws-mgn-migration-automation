#!/usr/bin/env bash
set -euo pipefail

RESOURCE_GROUP=""
TAG_KEY=""
TAG_VALUE=""
OUTPUT_FILE="vm_inventory.json"

usage() {
  cat <<EOF
Usage: $0 [-g resource_group] [--tag-key KEY --tag-value VALUE] [-o output.json]

Options:
  -g, --resource-group   Filter VMs to a specific Azure Resource Group
      --tag-key          Optional Azure tag key (requires --tag-value)
      --tag-value        Optional Azure tag value (requires --tag-key)
  -o, --output           Output JSON file (default: vm_inventory.json)
  -h, --help             Show this help message
EOF
  exit 1
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -g|--resource-group) RESOURCE_GROUP="$2"; shift 2 ;;
    --tag-key)           TAG_KEY="$2"; shift 2 ;;
    --tag-value)         TAG_VALUE="$2"; shift 2 ;;
    -o|--output)         OUTPUT_FILE="$2"; shift 2 ;;
    -h|--help)           usage ;;
    *) echo "[ERROR] Unknown option: $1" >&2; usage ;;
  esac
done

if [[ -n "$TAG_KEY" && -z "$TAG_VALUE" ]] || [[ -z "$TAG_KEY" && -n "$TAG_VALUE" ]]; then
  echo "[ERROR] --tag-key and --tag-value must be used together." >&2
  exit 1
fi

command -v az >/dev/null 2>&1 || { echo "[ERROR] Azure CLI (az) is required." >&2; exit 1; }
command -v jq >/dev/null 2>&1 || { echo "[ERROR] jq is required." >&2; exit 1; }

AZ_ARGS=(vm list --show-details -o json)
[[ -n "$RESOURCE_GROUP" ]] && AZ_ARGS+=(--resource-group "$RESOURCE_GROUP")

echo "[INFO] Fetching Azure VMs..."
RAW_VMS="$(az "${AZ_ARGS[@]}")"

if [[ -n "$TAG_KEY" && -n "$TAG_VALUE" ]]; then
  RAW_VMS="$(jq --arg k "$TAG_KEY" --arg v "$TAG_VALUE" \
    '[.[] | select((.tags // {})[$k] == $v)]' <<< "$RAW_VMS")"
fi

jq '{
  vms: [
    .[] | select(.powerState == "VM running") | {
      vm_name: .name,
      resource_group: .resourceGroup,
      os_type: ((.storageProfile.osDisk.osType // "linux") | ascii_downcase)
    }
  ]
}' <<< "$RAW_VMS" > "$OUTPUT_FILE"

TOTAL="$(jq '.vms | length' "$OUTPUT_FILE")"
LINUX="$(jq '[.vms[] | select(.os_type == "linux")] | length' "$OUTPUT_FILE")"
WINDOWS="$(jq '[.vms[] | select(.os_type == "windows")] | length' "$OUTPUT_FILE")"
SKIPPED="$(jq '[.[] | select(.powerState != "VM running")] | length' <<< "$RAW_VMS")"

echo "[OK]   Wrote ${TOTAL} running VMs to ${OUTPUT_FILE} (Linux: ${LINUX}, Windows: ${WINDOWS})"
echo "[INFO] Skipped ${SKIPPED} non-running VM(s)"
