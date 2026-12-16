#!/usr/bin/env bash
set -euo pipefail

PROJECT_ID=""
ZONE_FILTER=""
LABEL_FILTER=""
OUTPUT_FILE="vm_inventory.json"

usage() {
  cat <<EOF
Usage: $0 [-p project_id] [-z zone] [-l key=value] [-o output.json]

Options:
  -p, --project   GCP project ID (defaults to active gcloud project)
  -z, --zone      Optional GCP zone filter (e.g., asia-south1-a)
  -l, --label     Optional label filter (e.g., migration-wave=wave-1)
  -o, --output    Output JSON file (default: vm_inventory.json)
  -h, --help      Show this help message
EOF
  exit 1
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -p|--project) PROJECT_ID="$2"; shift 2 ;;
    -z|--zone)    ZONE_FILTER="$2"; shift 2 ;;
    -l|--label)   LABEL_FILTER="$2"; shift 2 ;;
    -o|--output)  OUTPUT_FILE="$2"; shift 2 ;;
    -h|--help)    usage ;;
    *) echo "[ERROR] Unknown option: $1" >&2; usage ;;
  esac
done

command -v gcloud >/dev/null 2>&1 || { echo "[ERROR] Google Cloud CLI (gcloud) is required." >&2; exit 1; }
command -v jq >/dev/null 2>&1 || { echo "[ERROR] jq is required." >&2; exit 1; }

if [[ -z "$PROJECT_ID" ]]; then
  PROJECT_ID="$(gcloud config get-value project 2>/dev/null || true)"
fi
[[ -n "$PROJECT_ID" ]] || { echo "[ERROR] Specify -p <project_id> or set a default gcloud project." >&2; exit 1; }

GCLOUD_ARGS=(compute instances list --project="$PROJECT_ID" --format=json)
[[ -n "$ZONE_FILTER" ]] && GCLOUD_ARGS+=(--zones="$ZONE_FILTER")
[[ -n "$LABEL_FILTER" ]] && GCLOUD_ARGS+=(--filter="labels.${LABEL_FILTER}")

echo "[INFO] Fetching GCP VMs in project ${PROJECT_ID}..."
RAW_VMS="$(gcloud "${GCLOUD_ARGS[@]}")"

jq --arg proj "$PROJECT_ID" '{
  vms: [
    .[] | select(.status == "RUNNING") |
    ((.disks // []) | map(.licenses // []) | flatten | join(" ") | ascii_downcase) as $lic |
    {
      vm_name: .name,
      project_id: $proj,
      zone: (.zone | split("/") | last),
      os_type: (if ($lic | contains("windows")) then "windows" else "linux" end)
    }
  ]
}' <<< "$RAW_VMS" > "$OUTPUT_FILE"

TOTAL="$(jq '.vms | length' "$OUTPUT_FILE")"
LINUX="$(jq '[.vms[] | select(.os_type == "linux")] | length' "$OUTPUT_FILE")"
WINDOWS="$(jq '[.vms[] | select(.os_type == "windows")] | length' "$OUTPUT_FILE")"
SKIPPED="$(jq '[.[] | select(.status != "RUNNING")] | length' <<< "$RAW_VMS")"

echo "[OK]   Wrote ${TOTAL} running VMs to ${OUTPUT_FILE} (Linux: ${LINUX}, Windows: ${WINDOWS})"
echo "[INFO] Skipped ${SKIPPED} non-running VM(s)"
