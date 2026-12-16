#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Azure-to-AWS Transform MGN End-to-End Automation
# Pipeline: 1. Discover VMs -> 2. Pre-Flight -> 3. Install & Replicate -> 4. Verify
# ==============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PREFLIGHT_LINUX="${SCRIPT_DIR}/preflight_linux.sh"
PREFLIGHT_WINDOWS="${SCRIPT_DIR}/preflight_windows.ps1"
INSTALL_LINUX="${SCRIPT_DIR}/install_mgn_linux.sh"
INSTALL_WINDOWS="${SCRIPT_DIR}/install_mgn_windows.ps1"

RESOURCE_GROUP=""
TAG_KEY=""
TAG_VALUE=""
INPUT_INVENTORY=""
STAGING_TEST_IP="${STAGING_TEST_IP:-}"
MAX_PARALLEL=10
PREFLIGHT_TIMEOUT=600
INSTALL_TIMEOUT=1800
VERIFY_WAIT=15
SKIP_PREFLIGHT="false"
PREFLIGHT_ONLY="false"
SKIP_VERIFY="false"
DRY_RUN="false"

usage() {
  cat <<EOF
Usage: $0 [options]

Discovery Options (Stage 1 — auto-fetches running VMs from Azure):
  -g, --resource-group RG   Limit discovery to one Azure Resource Group
      --tag-key KEY         Filter VMs by Azure tag key (requires --tag-value)
      --tag-value VALUE     Filter VMs by Azure tag value (requires --tag-key)
  -i, --inventory FILE      Skip discovery and use an existing vm_inventory.json

Pipeline & Runtime Options:
  -s, --staging-ip IP       Optional AWS MGN staging IP for TCP 1500 pre-flight test
  -c, --concurrency N       Max parallel Azure Run Commands (default: 10)
      --preflight-only      Stop after Stage 1 (Discover) & Stage 2 (Pre-Flight)
      --skip-preflight      Skip Stage 2 and proceed directly to installation
      --skip-verify         Skip Stage 4 AWS MGN replication verification
      --dry-run             Discover VMs and print planned actions without changing VMs
  -h, --help                Show this help message

Required Environment Variables:
  AWS_REGION                Target AWS MGN region (e.g., ap-south-1)
  AWS_ACCESS_KEY_ID         Required for Stage 3/4 (STS Role or dedicated MGN IAM User)
  AWS_SECRET_ACCESS_KEY     Required for Stage 3/4 (STS Role or dedicated MGN IAM User)
Optional Environment Variables:
  AWS_SESSION_TOKEN         Set when using temporary STS Role credentials
EOF
  exit 1
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -g|--resource-group) RESOURCE_GROUP="$2"; shift 2 ;;
    --tag-key)           TAG_KEY="$2"; shift 2 ;;
    --tag-value)         TAG_VALUE="$2"; shift 2 ;;
    -i|--inventory)      INPUT_INVENTORY="$2"; shift 2 ;;
    -s|--staging-ip)     STAGING_TEST_IP="$2"; shift 2 ;;
    -c|--concurrency)    MAX_PARALLEL="$2"; shift 2 ;;
    --preflight-only)    PREFLIGHT_ONLY="true"; shift ;;
    --skip-preflight)    SKIP_PREFLIGHT="true"; shift ;;
    --skip-verify)       SKIP_VERIFY="true"; shift ;;
    --dry-run)           DRY_RUN="true"; shift ;;
    -h|--help)           usage ;;
    *) echo "[ERROR] Unknown option: $1" >&2; usage ;;
  esac
done

if [[ -n "$TAG_KEY" && -z "$TAG_VALUE" ]] || [[ -z "$TAG_KEY" && -n "$TAG_VALUE" ]]; then
  echo "[ERROR] Both --tag-key and --tag-value must be specified together." >&2
  exit 1
fi

: "${AWS_REGION:?Must export AWS_REGION (e.g., export AWS_REGION=ap-south-1)}"

command -v az >/dev/null 2>&1 || { echo "[ERROR] Azure CLI (az) is required." >&2; exit 1; }
command -v jq >/dev/null 2>&1 || { echo "[ERROR] jq is required." >&2; exit 1; }

for req_script in "$PREFLIGHT_LINUX" "$PREFLIGHT_WINDOWS" "$INSTALL_LINUX" "$INSTALL_WINDOWS"; do
  [[ -f "$req_script" ]] || { echo "[ERROR] Missing required script: ${req_script}" >&2; exit 1; }
done

AWS_ACCESS_KEY_ID="${AWS_ACCESS_KEY_ID:-}"
AWS_SECRET_ACCESS_KEY="${AWS_SECRET_ACCESS_KEY:-}"
AWS_SESSION_TOKEN="${AWS_SESSION_TOKEN:-}"
CRED_MODE="NONE"

if [[ "$PREFLIGHT_ONLY" != "true" && "$DRY_RUN" != "true" ]]; then
  : "${AWS_ACCESS_KEY_ID:?Must export AWS_ACCESS_KEY_ID for agent installation}"
  : "${AWS_SECRET_ACCESS_KEY:?Must export AWS_SECRET_ACCESS_KEY for agent installation}"
  command -v aws >/dev/null 2>&1 || { echo "[ERROR] AWS CLI (aws) is required." >&2; exit 1; }
  CALLER_ARN="$(aws sts get-caller-identity --query Arn --output text)"
  if [[ -n "$AWS_SESSION_TOKEN" ]]; then
    CRED_MODE="STS_TEMPORARY"
  else
    CRED_MODE="DEDICATED_IAM_USER"
  fi
  echo "[INFO] Verified AWS identity: ${CALLER_ARN} (Mode: ${CRED_MODE})"
fi

RUN_ID="$(date +%Y%m%d_%H%M%S)"
RUN_DIR="${SCRIPT_DIR}/logs/run_${RUN_ID}"
PREFLIGHT_DIR="${RUN_DIR}/preflight"
INSTALL_DIR="${RUN_DIR}/install"
mkdir -p "${PREFLIGHT_DIR}/status" "${INSTALL_DIR}/status"

INVENTORY_JSON="${RUN_DIR}/vm_inventory.json"
EXCLUDED_CSV="${RUN_DIR}/excluded_vms.csv"
PREFLIGHT_CSV="${RUN_DIR}/preflight_report.csv"
READY_JSON="${RUN_DIR}/vm_inventory_ready.json"
FAILED_JSON="${RUN_DIR}/vm_inventory_failed.json"
INSTALL_CSV="${RUN_DIR}/install_summary.csv"
INSTALLED_JSON="${RUN_DIR}/vm_inventory_installed.json"
VERIFY_CSV="${RUN_DIR}/mgn_verification.csv"

# ==============================================================================
# STAGE 1: FETCH VM INVENTORY FROM AZURE
# ==============================================================================
echo ""
echo "=== STAGE 1: VM INVENTORY DISCOVERY ==="

if [[ -n "$INPUT_INVENTORY" ]]; then
  [[ -f "$INPUT_INVENTORY" ]] || { echo "[ERROR] Inventory file not found: ${INPUT_INVENTORY}" >&2; exit 1; }
  cp "$INPUT_INVENTORY" "$INVENTORY_JSON"
  echo "[INFO] Using provided inventory: ${INPUT_INVENTORY}"
else
  SUB_ID="$(az account show --query id -o tsv)"
  echo "[INFO] Querying Azure VMs in subscription: ${SUB_ID}"
  AZ_ARGS=(vm list --show-details -o json)
  [[ -n "$RESOURCE_GROUP" ]] && AZ_ARGS+=(--resource-group "$RESOURCE_GROUP")
  RAW_VMS="$(az "${AZ_ARGS[@]}")"

  if [[ -n "$TAG_KEY" && -n "$TAG_VALUE" ]]; then
    RAW_VMS="$(jq --arg k "$TAG_KEY" --arg v "$TAG_VALUE" \
      '[.[] | select((.tags // {})[$k] == $v)]' <<< "$RAW_VMS")"
  fi

  jq --arg sub "$SUB_ID" '{
    subscription_id: $sub,
    vms: [
      .[] | select(.powerState == "VM running") | {
        vm_name: .name,
        resource_group: .resourceGroup,
        location: .location,
        os_type: ((.storageProfile.osDisk.osType // "unknown") | ascii_downcase),
        private_ip: ((.privateIps // "") | split(",")[0])
      }
    ]
  }' <<< "$RAW_VMS" > "$INVENTORY_JSON"

  cp "$INVENTORY_JSON" "${SCRIPT_DIR}/vm_inventory.json"

  echo "vm_name,resource_group,location,power_state,os_type" > "$EXCLUDED_CSV"
  jq -r '.[] | select(.powerState != "VM running") | [
    .name, .resourceGroup, .location,
    (.powerState // "unknown"),
    (.storageProfile.osDisk.osType // "unknown")
  ] | @csv' <<< "$RAW_VMS" >> "$EXCLUDED_CSV"

  EXCL_COUNT="$(( $(wc -l < "$EXCLUDED_CSV") - 1 ))"
  echo "[INFO] Excluded ${EXCL_COUNT} non-running VMs -> ${EXCLUDED_CSV}"
fi

VM_COUNT="$(jq '.vms | length' "$INVENTORY_JSON")"
echo "[OK]   Target running VMs: ${VM_COUNT} -> ${INVENTORY_JSON}"
if (( VM_COUNT == 0 )); then
  echo "[WARN] No running VMs matched the filter. Exiting."
  exit 0
fi

# Helper: Execute Azure Managed Run Command, collect instanceView, and delete resource
run_azure_managed_cmd() {
  local rg="$1" vm_name="$2" loc="$3" cmd_name="$4" script_file="$5" timeout_sec="$6"
  local log_file="$7" iv_json="$8"
  shift 8
  local extra_flags=("$@")
  local create_rc=0 exit_code=999

  az vm run-command create \
    --resource-group "$rg" \
    --vm-name "$vm_name" \
    --location "$loc" \
    --run-command-name "$cmd_name" \
    --script "@${script_file}" \
    --async-execution false \
    --timeout-in-seconds "$timeout_sec" \
    "${extra_flags[@]}" \
    > "${log_file}.create" 2>&1 || create_rc=$?

  if az vm run-command show \
    --resource-group "$rg" \
    --vm-name "$vm_name" \
    --name "$cmd_name" \
    --expand instanceView -o json > "$iv_json" 2>> "$log_file"; then
    exit_code="$(jq -r '.instanceView.exitCode // 999' "$iv_json")"
    {
      echo "=== EXECUTION STATE: $(jq -r '.instanceView.executionState // "Unknown"' "$iv_json") (exitCode=${exit_code}) ==="
      echo "--- STDOUT ---"
      jq -r '.instanceView.output // ""' "$iv_json"
      echo "--- STDERR ---"
      jq -r '.instanceView.error // ""' "$iv_json"
    } > "$log_file"
  else
    exit_code="${create_rc:-999}"
    cat "${log_file}.create" >> "$log_file" 2>/dev/null || true
  fi

  # Mandatory cleanup to avoid Azure's 25 Managed Run Command per-VM limit
  az vm run-command delete \
    --resource-group "$rg" \
    --vm-name "$vm_name" \
    --name "$cmd_name" \
    --yes >/dev/null 2>&1 || true
  rm -f "${log_file}.create"

  echo "$exit_code"
}

# ==============================================================================
# STAGE 2: PRE-FLIGHT VALIDATION
# ==============================================================================
preflight_vm() {
  local idx="$1" vm_json="$2"
  local vm_name rg loc os_type cmd_name log_file iv_json exit_code
  local result="ERROR" summary="execution_error"

  vm_name="$(jq -r '.vm_name' <<< "$vm_json")"
  rg="$(jq -r '.resource_group' <<< "$vm_json")"
  loc="$(jq -r '.location // ""' <<< "$vm_json")"
  os_type="$(jq -r '.os_type | ascii_downcase' <<< "$vm_json")"
  cmd_name="mgn-preflight-${RUN_ID}"
  log_file="${PREFLIGHT_DIR}/${rg}_${vm_name}.log"
  iv_json="${PREFLIGHT_DIR}/status/${idx}.iv.json"

  if [[ "$os_type" != "linux" && "$os_type" != "windows" ]]; then
    echo "[ERROR] Unsupported os_type '${os_type}'" > "$log_file"
    printf '%s,%s,%s,ERROR,"invalid_os_type",%s\n' "$vm_name" "$rg" "$os_type" "$log_file" > "${PREFLIGHT_DIR}/status/${idx}.csv"
    printf '%s\n' "$vm_json" > "${PREFLIGHT_DIR}/status/${idx}.ERROR.json"
    return 0
  fi

  if [[ "$DRY_RUN" == "true" ]]; then
    echo "[DRY-RUN] Pre-flight -> ${rg}/${vm_name} (${os_type})"
    printf '%s,%s,%s,DRY_RUN,"dry_run",%s\n' "$vm_name" "$rg" "$os_type" "$log_file" > "${PREFLIGHT_DIR}/status/${idx}.csv"
    printf '%s\n' "$vm_json" > "${PREFLIGHT_DIR}/status/${idx}.PASS.json"
    return 0
  fi

  [[ -z "$loc" ]] && loc="$(az vm show -g "$rg" -n "$vm_name" --query location -o tsv 2>/dev/null || true)"
  echo "[CHECK] ${rg}/${vm_name} (${os_type})"

  if [[ "$os_type" == "linux" ]]; then
    local p_args=(--parameters "AWS_REGION=${AWS_REGION}")
    [[ -n "$STAGING_TEST_IP" ]] && p_args+=("STAGING_TEST_IP=${STAGING_TEST_IP}")
    exit_code="$(run_azure_managed_cmd "$rg" "$vm_name" "$loc" "$cmd_name" "$PREFLIGHT_LINUX" "$PREFLIGHT_TIMEOUT" "$log_file" "$iv_json" "${p_args[@]}")"
  else
    local p_args=(--parameters "AwsRegion=${AWS_REGION}")
    [[ -n "$STAGING_TEST_IP" ]] && p_args+=("StagingTestIp=${STAGING_TEST_IP}")
    exit_code="$(run_azure_managed_cmd "$rg" "$vm_name" "$loc" "$cmd_name" "$PREFLIGHT_WINDOWS" "$PREFLIGHT_TIMEOUT" "$log_file" "$iv_json" "${p_args[@]}")"
  fi

  if grep -q "^PREFLIGHT_RESULT=PASS" "$log_file" 2>/dev/null; then
    result="PASS"
    summary="$(grep -m1 '^PREFLIGHT_SUMMARY=' "$log_file" | cut -d'=' -f2- | tr -d '\r')"
    echo "[PASS]  ${vm_name} (${summary})"
  elif grep -q "^PREFLIGHT_RESULT=FAIL" "$log_file" 2>/dev/null; then
    result="FAIL"
    summary="$(grep -m1 '^PREFLIGHT_SUMMARY=' "$log_file" | cut -d'=' -f2- | tr -d '\r')"
    echo "[FAIL]  ${vm_name} -> ${summary}"
  else
    result="ERROR"
    summary="exit_${exit_code}"
    echo "[ERROR] ${vm_name} (${summary}) -> ${log_file}"
  fi

  printf '%s,%s,%s,%s,"%s",%s\n' "$vm_name" "$rg" "$os_type" "$result" "$summary" "$log_file" > "${PREFLIGHT_DIR}/status/${idx}.csv"
  printf '%s\n' "$vm_json" > "${PREFLIGHT_DIR}/status/${idx}.${result}.json"
}

if [[ "$SKIP_PREFLIGHT" == "true" ]]; then
  echo ""
  echo "=== STAGE 2: PRE-FLIGHT SKIPPED (--skip-preflight) ==="
  cp "$INVENTORY_JSON" "$READY_JSON"
else
  echo ""
  echo "=== STAGE 2: PRE-FLIGHT VALIDATION (MAX_PARALLEL=${MAX_PARALLEL}) ==="
  active_jobs=0
  idx=0
  while IFS= read -r vm_entry; do
    idx=$((idx + 1))
    preflight_vm "$idx" "$vm_entry" &
    active_jobs=$((active_jobs + 1))
    if (( active_jobs >= MAX_PARALLEL )); then
      wait -n || true
      active_jobs=$((active_jobs - 1))
    fi
  done < <(jq -c '.vms[]' "$INVENTORY_JSON")
  wait || true

  echo "vm_name,resource_group,os_type,result,details,log_file" > "$PREFLIGHT_CSV"
  shopt -s nullglob
  for f in "${PREFLIGHT_DIR}/status"/*.csv; do cat "$f" >> "$PREFLIGHT_CSV"; done

  ready_files=("${PREFLIGHT_DIR}/status"/*.PASS.json)
  if (( ${#ready_files[@]} > 0 )); then
    jq -s '{vms: .}' "${ready_files[@]}" > "$READY_JSON"
  else
    echo '{"vms": []}' > "$READY_JSON"
  fi

  failed_files=("${PREFLIGHT_DIR}/status"/*.FAIL.json "${PREFLIGHT_DIR}/status"/*.ERROR.json)
  if (( ${#failed_files[@]} > 0 )); then
    jq -s '{vms: .}' "${failed_files[@]}" > "$FAILED_JSON"
  else
    echo '{"vms": []}' > "$FAILED_JSON"
  fi

  echo "[INFO] Pre-Flight Report : ${PREFLIGHT_CSV}"
  echo "[INFO] Ready VMs         : $(jq '.vms | length' "$READY_JSON") -> ${READY_JSON}"
  echo "[INFO] Failed VMs        : $(jq '.vms | length' "$FAILED_JSON") -> ${FAILED_JSON}"
fi

if [[ "$PREFLIGHT_ONLY" == "true" ]]; then
  echo "[INFO] Stopping after pre-flight as requested (--preflight-only)."
  exit 0
fi

READY_COUNT="$(jq '.vms | length' "$READY_JSON")"
if (( READY_COUNT == 0 )); then
  echo "[WARN] Zero VMs passed pre-flight. Resolve failures in ${PREFLIGHT_CSV} before installing."
  exit 1
fi

# ==============================================================================
# STAGE 3: INSTALL AWS MGN AGENT & INITIATE REPLICATION
# ==============================================================================
install_vm() {
  local idx="$1" vm_json="$2"
  local vm_name rg loc os_type cmd_name log_file iv_json exit_code status="FAILED"

  vm_name="$(jq -r '.vm_name' <<< "$vm_json")"
  rg="$(jq -r '.resource_group' <<< "$vm_json")"
  loc="$(jq -r '.location // ""' <<< "$vm_json")"
  os_type="$(jq -r '.os_type | ascii_downcase' <<< "$vm_json")"
  cmd_name="mgn-install-${RUN_ID}"
  log_file="${INSTALL_DIR}/${rg}_${vm_name}.log"
  iv_json="${INSTALL_DIR}/status/${idx}.iv.json"

  if [[ "$os_type" != "linux" && "$os_type" != "windows" ]]; then
    printf '%s,%s,%s,INVALID_OS,%s\n' "$vm_name" "$rg" "$os_type" "$log_file" > "${INSTALL_DIR}/status/${idx}.csv"
    return 0
  fi

  if [[ "$DRY_RUN" == "true" ]]; then
    echo "[DRY-RUN] Install MGN Agent -> ${rg}/${vm_name} (${os_type})"
    printf '%s,%s,%s,DRY_RUN,%s\n' "$vm_name" "$rg" "$os_type" "$log_file" > "${INSTALL_DIR}/status/${idx}.csv"
    return 0
  fi

  [[ -z "$loc" ]] && loc="$(az vm show -g "$rg" -n "$vm_name" --query location -o tsv 2>/dev/null || true)"
  echo "[START] Installing MGN Agent -> ${rg}/${vm_name} (${os_type})"

  if [[ "$os_type" == "linux" ]]; then
    local prot_args=(--protected-parameters "AWS_ACCESS_KEY_ID=${AWS_ACCESS_KEY_ID}" "AWS_SECRET_ACCESS_KEY=${AWS_SECRET_ACCESS_KEY}")
    [[ -n "$AWS_SESSION_TOKEN" ]] && prot_args+=("AWS_SESSION_TOKEN=${AWS_SESSION_TOKEN}")
    exit_code="$(run_azure_managed_cmd "$rg" "$vm_name" "$loc" "$cmd_name" "$INSTALL_LINUX" "$INSTALL_TIMEOUT" "$log_file" "$iv_json" --parameters "AWS_REGION=${AWS_REGION}" "${prot_args[@]}")"
  else
    local prot_args=(--protected-parameters "AwsAccessKeyId=${AWS_ACCESS_KEY_ID}" "AwsSecretAccessKey=${AWS_SECRET_ACCESS_KEY}")
    [[ -n "$AWS_SESSION_TOKEN" ]] && prot_args+=("AwsSessionToken=${AWS_SESSION_TOKEN}")
    exit_code="$(run_azure_managed_cmd "$rg" "$vm_name" "$loc" "$cmd_name" "$INSTALL_WINDOWS" "$INSTALL_TIMEOUT" "$log_file" "$iv_json" --parameters "AwsRegion=${AWS_REGION}" "${prot_args[@]}")"
  fi

  if [[ "$exit_code" == "0" ]]; then
    status="SUCCESS"
    echo "[OK]    ${vm_name} — Agent installed & replication initiated"
    printf '%s\n' "$vm_json" > "${INSTALL_DIR}/status/${idx}.SUCCESS.json"
  else
    status="FAILED_${exit_code}"
    echo "[FAIL]  ${vm_name} (exitCode=${exit_code}) -> ${log_file}"
  fi

  printf '%s,%s,%s,%s,%s\n' "$vm_name" "$rg" "$os_type" "$status" "$log_file" > "${INSTALL_DIR}/status/${idx}.csv"
}

echo ""
echo "=== STAGE 3: AGENT INSTALLATION & REPLICATION INITIATION (${READY_COUNT} VMs) ==="
active_jobs=0
idx=0
while IFS= read -r vm_entry; do
  idx=$((idx + 1))
  install_vm "$idx" "$vm_entry" &
  active_jobs=$((active_jobs + 1))
  if (( active_jobs >= MAX_PARALLEL )); then
    wait -n || true
    active_jobs=$((active_jobs - 1))
  fi
done < <(jq -c '.vms[]' "$READY_JSON")
wait || true

echo "vm_name,resource_group,os_type,status,log_file" > "$INSTALL_CSV"
shopt -s nullglob
for f in "${INSTALL_DIR}/status"/*.csv; do cat "$f" >> "$INSTALL_CSV"; done

inst_files=("${INSTALL_DIR}/status"/*.SUCCESS.json)
if (( ${#inst_files[@]} > 0 )); then
  jq -s '{vms: .}' "${inst_files[@]}" > "$INSTALLED_JSON"
else
  echo '{"vms": []}' > "$INSTALLED_JSON"
fi

echo "[INFO] Install Summary: ${INSTALL_CSV}"
awk -F',' 'NR>1 {c[$4]++} END {for (k in c) printf "  %-12s : %d\n", k, c[k]}' "$INSTALL_CSV"

# ==============================================================================
# STAGE 4: VERIFY REGISTRATION & REPLICATION IN AWS MGN
# ==============================================================================
if [[ "$DRY_RUN" == "true" || "$SKIP_VERIFY" == "true" ]]; then
  echo ""
  echo "=== STAGE 4: VERIFICATION SKIPPED ==="
  exit 0
fi

INSTALLED_COUNT="$(jq '.vms | length' "$INSTALLED_JSON")"
if (( INSTALLED_COUNT == 0 )); then
  echo "[WARN] No servers succeeded in Stage 3; skipping AWS MGN verification."
  exit 1
fi

echo ""
echo "=== STAGE 4: VERIFYING AWS MGN REPLICATION (${INSTALLED_COUNT} VMs) ==="
echo "[INFO] Waiting ${VERIFY_WAIT}s for AWS MGN control plane registration..."
sleep "$VERIFY_WAIT"

MGN_DATA="$(aws mgn describe-source-servers --region "$AWS_REGION" --output json)"
echo "vm_name,private_ip,mgn_source_server_id,hostname,replication_state,lifecycle_state,lag_duration" > "$VERIFY_CSV"

while IFS= read -r vm_entry; do
  vm_name="$(jq -r '.vm_name' <<< "$vm_entry")"
  priv_ip="$(jq -r '.private_ip // ""' <<< "$vm_entry")"

  match="$(jq -r --arg n "${vm_name,,}" --arg ip "$priv_ip" '
    .items[]? | select(
      ((.sourceProperties.identificationHints.hostname // "") | ascii_downcase | contains($n)) or
      ((.sourceProperties.identificationHints.fqdn // "") | ascii_downcase | contains($n)) or
      (($ip != "") and (((.sourceProperties.networkInterfaces // []) | map(.ips // []) | flatten | index($ip)) != null))
    ) | [
      .sourceServerID,
      (.sourceProperties.identificationHints.hostname // "N/A"),
      (.dataReplicationInfo.dataReplicationState // "UNKNOWN"),
      (.lifeCycle.state // "UNKNOWN"),
      (.dataReplicationInfo.lagDuration // "PT0S")
    ] | @csv
  ' <<< "$MGN_DATA" | head -n 1)"

  if [[ -n "$match" ]]; then
    echo "\"${vm_name}\",\"${priv_ip}\",${match}" >> "$VERIFY_CSV"
  else
    echo "\"${vm_name}\",\"${priv_ip}\",NOT_REGISTERED,N/A,MISSING,NOT_FOUND,N/A" >> "$VERIFY_CSV"
  fi
done < <(jq -c '.vms[]' "$INSTALLED_JSON")

echo "[OK]   Verification Report: ${VERIFY_CSV}"
if command -v column >/dev/null 2>&1; then
  column -t -s',' "$VERIFY_CSV"
else
  cat "$VERIFY_CSV"
fi
