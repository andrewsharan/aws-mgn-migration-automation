#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# GCP-to-AWS Transform MGN End-to-End Automation
# Pipeline: 1. Discover VMs -> 2. Pre-Flight -> 3. Install & Replicate -> 4. Verify
# Transport: gcloud IAP-SSH (--tunnel-through-iap; zero public IPs required)
# ==============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PREFLIGHT_LINUX="${SCRIPT_DIR}/preflight_linux.sh"
PREFLIGHT_WINDOWS="${SCRIPT_DIR}/preflight_windows.ps1"
INSTALL_LINUX="${SCRIPT_DIR}/install_mgn_linux.sh"
INSTALL_WINDOWS="${SCRIPT_DIR}/install_mgn_windows.ps1"

PROJECT_ID=""
ZONE_FILTER=""
LABEL_FILTER=""
INPUT_INVENTORY=""
STAGING_TEST_IP="${STAGING_TEST_IP:-}"
MAX_PARALLEL=8
VERIFY_WAIT=15
SKIP_PREFLIGHT="false"
PREFLIGHT_ONLY="false"
SKIP_VERIFY="false"
DRY_RUN="false"

usage() {
  cat <<EOF
Usage: $0 [options]

Discovery Options (Stage 1 — auto-fetches running Compute Engine VMs from GCP):
  -p, --project PROJECT_ID  GCP project ID (defaults to active gcloud project)
  -z, --zone ZONE           Optional zone filter (e.g., asia-south1-a)
  -l, --label KEY=VALUE     Optional label filter (e.g., migration-wave=wave-1)
  -i, --inventory FILE      Skip discovery and use an existing vm_inventory.json

Pipeline & Runtime Options:
  -s, --staging-ip IP       Optional AWS MGN staging IP for TCP 1500 pre-flight test
  -c, --concurrency N       Max parallel IAP-SSH sessions (default: 8)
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
    -p|--project)     PROJECT_ID="$2"; shift 2 ;;
    -z|--zone)        ZONE_FILTER="$2"; shift 2 ;;
    -l|--label)       LABEL_FILTER="$2"; shift 2 ;;
    -i|--inventory)   INPUT_INVENTORY="$2"; shift 2 ;;
    -s|--staging-ip)  STAGING_TEST_IP="$2"; shift 2 ;;
    -c|--concurrency) MAX_PARALLEL="$2"; shift 2 ;;
    --preflight-only) PREFLIGHT_ONLY="true"; shift ;;
    --skip-preflight) SKIP_PREFLIGHT="true"; shift ;;
    --skip-verify)    SKIP_VERIFY="true"; shift ;;
    --dry-run)        DRY_RUN="true"; shift ;;
    -h|--help)        usage ;;
    *) echo "[ERROR] Unknown option: $1" >&2; usage ;;
  esac
done

: "${AWS_REGION:?Must export AWS_REGION (e.g., export AWS_REGION=ap-south-1)}"

command -v gcloud >/dev/null 2>&1 || { echo "[ERROR] Google Cloud CLI (gcloud) is required." >&2; exit 1; }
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

# Escape single quotes for safe PowerShell single-quoted string literals
ps_escape() {
  printf '%s' "${1//\'/\'\'}"
}

# ==============================================================================
# STAGE 1: FETCH VM INVENTORY FROM GCP
# ==============================================================================
echo ""
echo "=== STAGE 1: VM INVENTORY DISCOVERY ==="

if [[ -n "$INPUT_INVENTORY" ]]; then
  [[ -f "$INPUT_INVENTORY" ]] || { echo "[ERROR] Inventory file not found: ${INPUT_INVENTORY}" >&2; exit 1; }
  cp "$INPUT_INVENTORY" "$INVENTORY_JSON"
  echo "[INFO] Using provided inventory: ${INPUT_INVENTORY}"
else
  if [[ -z "$PROJECT_ID" ]]; then
    PROJECT_ID="$(gcloud config get-value project 2>/dev/null || true)"
  fi
  [[ -n "$PROJECT_ID" ]] || { echo "[ERROR] Specify --project or set default gcloud project." >&2; exit 1; }

  echo "[INFO] Querying GCP Compute Engine VMs in project: ${PROJECT_ID}"
  GCLOUD_ARGS=(compute instances list --project="$PROJECT_ID" --format=json)
  [[ -n "$ZONE_FILTER" ]] && GCLOUD_ARGS+=(--zones="$ZONE_FILTER")
  [[ -n "$LABEL_FILTER" ]] && GCLOUD_ARGS+=(--filter="labels.${LABEL_FILTER}")

  RAW_GCE="$(gcloud "${GCLOUD_ARGS[@]}")"

  jq --arg proj "$PROJECT_ID" '{
    project_id: $proj,
    vms: [
      .[] | select(.status == "RUNNING") |
      ((.disks // []) | map(.licenses // []) | flatten | join(" ") | ascii_downcase) as $lic |
      {
        vm_name: .name,
        project_id: $proj,
        zone: (.zone | split("/") | last),
        os_type: (if ($lic | contains("windows")) then "windows" else "linux" end),
        secure_boot: (.shieldedInstanceConfig.enableSecureBoot // false),
        private_ip: (.networkInterfaces[0].networkIP // "")
      }
    ]
  }' <<< "$RAW_GCE" > "$INVENTORY_JSON"

  cp "$INVENTORY_JSON" "${SCRIPT_DIR}/vm_inventory.json"

  echo "vm_name,zone,status" > "$EXCLUDED_CSV"
  jq -r '.[] | select(.status != "RUNNING") | [
    .name, (.zone | split("/") | last), .status
  ] | @csv' <<< "$RAW_GCE" >> "$EXCLUDED_CSV"

  EXCL_COUNT="$(( $(wc -l < "$EXCLUDED_CSV") - 1 ))"
  echo "[INFO] Excluded ${EXCL_COUNT} non-running VMs -> ${EXCLUDED_CSV}"
fi

VM_COUNT="$(jq '.vms | length' "$INVENTORY_JSON")"
SB_LINUX_COUNT="$(jq '[.vms[] | select((.os_type | ascii_downcase) == "linux" and .secure_boot == true)] | length' "$INVENTORY_JSON")"
echo "[OK]   Target running VMs: ${VM_COUNT} -> ${INVENTORY_JSON}"
if (( SB_LINUX_COUNT > 0 )); then
  echo "[WARN] ${SB_LINUX_COUNT} Linux VM(s) have Shielded VM Secure Boot enabled (verify signed MGN driver support)."
fi
if (( VM_COUNT == 0 )); then
  echo "[WARN] No running VMs matched the filter. Exiting."
  exit 0
fi

# ==============================================================================
# STAGE 2: PRE-FLIGHT VALIDATION (IAP-SSH)
# ==============================================================================
preflight_vm() {
  local idx="$1" vm_json="$2"
  local vm_name project zone os_type log_file rc=0
  local result="ERROR" summary="transport_or_ssh_error"

  vm_name="$(jq -r '.vm_name' <<< "$vm_json")"
  project="$(jq -r '.project_id' <<< "$vm_json")"
  zone="$(jq -r '.zone' <<< "$vm_json")"
  os_type="$(jq -r '.os_type | ascii_downcase' <<< "$vm_json")"
  log_file="${PREFLIGHT_DIR}/${zone}_${vm_name}.log"

  if [[ "$os_type" != "linux" && "$os_type" != "windows" ]]; then
    echo "[ERROR] Unsupported os_type '${os_type}'" > "$log_file"
    printf '%s,%s/%s,%s,ERROR,"invalid_os_type",%s\n' "$vm_name" "$project" "$zone" "$os_type" "$log_file" > "${PREFLIGHT_DIR}/status/${idx}.csv"
    printf '%s\n' "$vm_json" > "${PREFLIGHT_DIR}/status/${idx}.ERROR.json"
    return 0
  fi

  if [[ "$DRY_RUN" == "true" ]]; then
    echo "[DRY-RUN] Pre-flight (IAP-SSH) -> ${project}/${zone}/${vm_name} (${os_type})"
    printf '%s,%s/%s,%s,DRY_RUN,"dry_run",%s\n' "$vm_name" "$project" "$zone" "$os_type" "$log_file" > "${PREFLIGHT_DIR}/status/${idx}.csv"
    printf '%s\n' "$vm_json" > "${PREFLIGHT_DIR}/status/${idx}.PASS.json"
    return 0
  fi

  echo "[CHECK] ${project}/${zone}/${vm_name} (${os_type})"

  if [[ "$os_type" == "linux" ]]; then
    {
      printf 'export AWS_REGION=%q\n' "$AWS_REGION"
      printf 'export STAGING_TEST_IP=%q\n' "$STAGING_TEST_IP"
      cat "$PREFLIGHT_LINUX"
    } | gcloud compute ssh "$vm_name" \
          --project="$project" --zone="$zone" \
          --tunnel-through-iap --quiet \
          --ssh-flag="-o ConnectTimeout=15" \
          --ssh-flag="-o ServerAliveInterval=30" \
          --ssh-flag="-o BatchMode=yes" \
          --command="sudo bash -s" > "$log_file" 2>&1 || rc=$?
  else
    # Requires enable-windows-ssh=TRUE & google-compute-engine-ssh on GCP Windows VMs
    local remote_ps="C:/Windows/Temp/preflight_mgn_${RUN_ID}.ps1"
    local ps_region ps_ip
    ps_region="$(ps_escape "$AWS_REGION")"
    ps_ip="$(ps_escape "$STAGING_TEST_IP")"
    {
      gcloud compute scp "$PREFLIGHT_WINDOWS" "${vm_name}:${remote_ps}" \
        --project="$project" --zone="$zone" --tunnel-through-iap --quiet \
        --scp-flag="-o ConnectTimeout=15" --scp-flag="-o BatchMode=yes"
      gcloud compute ssh "$vm_name" \
        --project="$project" --zone="$zone" --tunnel-through-iap --quiet \
        --ssh-flag="-o ConnectTimeout=15" --ssh-flag="-o ServerAliveInterval=30" --ssh-flag="-o BatchMode=yes" \
        --command="powershell -NoProfile -ExecutionPolicy Bypass -Command \"\$ec = 0; try { & '${remote_ps}' -AwsRegion '${ps_region}' -StagingTestIp '${ps_ip}'; if (\$null -ne \$LASTEXITCODE) { \$ec = \$LASTEXITCODE } } catch { Write-Error \$_; \$ec = 1 } finally { Remove-Item -Force '${remote_ps}' -ErrorAction SilentlyContinue }; exit \$ec\""
    } > "$log_file" 2>&1 || rc=$?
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
    summary="ssh_rc_${rc}"
    echo "[ERROR] ${vm_name} (${summary}) -> ${log_file}"
  fi

  printf '%s,%s/%s,%s,%s,"%s",%s\n' "$vm_name" "$project" "$zone" "$os_type" "$result" "$summary" "$log_file" > "${PREFLIGHT_DIR}/status/${idx}.csv"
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

  echo "vm_name,project_zone,os_type,result,details,log_file" > "$PREFLIGHT_CSV"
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
# STAGE 3: INSTALL AWS MGN AGENT & INITIATE REPLICATION (IAP-SSH)
# ==============================================================================
install_vm() {
  local idx="$1" vm_json="$2"
  local vm_name project zone os_type log_file rc=0 status="FAILED"

  vm_name="$(jq -r '.vm_name' <<< "$vm_json")"
  project="$(jq -r '.project_id' <<< "$vm_json")"
  zone="$(jq -r '.zone' <<< "$vm_json")"
  os_type="$(jq -r '.os_type | ascii_downcase' <<< "$vm_json")"
  log_file="${INSTALL_DIR}/${zone}_${vm_name}.log"

  if [[ "$os_type" != "linux" && "$os_type" != "windows" ]]; then
    printf '%s,%s/%s,%s,INVALID_OS,%s\n' "$vm_name" "$project" "$zone" "$os_type" "$log_file" > "${INSTALL_DIR}/status/${idx}.csv"
    return 0
  fi

  if [[ "$DRY_RUN" == "true" ]]; then
    echo "[DRY-RUN] Install MGN Agent (IAP-SSH) -> ${project}/${zone}/${vm_name} (${os_type})"
    printf '%s,%s/%s,%s,DRY_RUN,%s\n' "$vm_name" "$project" "$zone" "$os_type" "$log_file" > "${INSTALL_DIR}/status/${idx}.csv"
    return 0
  fi

  echo "[START] Installing MGN Agent -> ${project}/${zone}/${vm_name} (${os_type})"

  if [[ "$os_type" == "linux" ]]; then
    # Stream exports + script over encrypted IAP-SSH stdin (never exposed in ps aux / CLI args)
    {
      printf 'export AWS_REGION=%q\n' "$AWS_REGION"
      printf 'export AWS_ACCESS_KEY_ID=%q\n' "$AWS_ACCESS_KEY_ID"
      printf 'export AWS_SECRET_ACCESS_KEY=%q\n' "$AWS_SECRET_ACCESS_KEY"
      printf 'export AWS_SESSION_TOKEN=%q\n' "$AWS_SESSION_TOKEN"
      cat "$INSTALL_LINUX"
    } | gcloud compute ssh "$vm_name" \
          --project="$project" --zone="$zone" \
          --tunnel-through-iap --quiet \
          --ssh-flag="-o ConnectTimeout=15" \
          --ssh-flag="-o ServerAliveInterval=30" \
          --ssh-flag="-o BatchMode=yes" \
          --command="sudo bash -s" > "$log_file" 2>&1 || rc=$?
  else
    # Upload installer script over IAP-SCP, execute silently, and delete temp file in finally
    local remote_ps="C:/Windows/Temp/install_mgn_${RUN_ID}.ps1"
    local ps_region ps_ak ps_sk ps_tok
    ps_region="$(ps_escape "$AWS_REGION")"
    ps_ak="$(ps_escape "$AWS_ACCESS_KEY_ID")"
    ps_sk="$(ps_escape "$AWS_SECRET_ACCESS_KEY")"
    ps_tok="$(ps_escape "$AWS_SESSION_TOKEN")"
    {
      gcloud compute scp "$INSTALL_WINDOWS" "${vm_name}:${remote_ps}" \
        --project="$project" --zone="$zone" --tunnel-through-iap --quiet \
        --scp-flag="-o ConnectTimeout=15" --scp-flag="-o BatchMode=yes"
      gcloud compute ssh "$vm_name" \
        --project="$project" --zone="$zone" --tunnel-through-iap --quiet \
        --ssh-flag="-o ConnectTimeout=15" --ssh-flag="-o ServerAliveInterval=30" --ssh-flag="-o BatchMode=yes" \
        --command="powershell -NoProfile -ExecutionPolicy Bypass -Command \"\$ec = 0; try { & '${remote_ps}' -AwsRegion '${ps_region}' -AwsAccessKeyId '${ps_ak}' -AwsSecretAccessKey '${ps_sk}' -AwsSessionToken '${ps_tok}'; if (\$null -ne \$LASTEXITCODE) { \$ec = \$LASTEXITCODE } } catch { Write-Error \$_; \$ec = 1 } finally { Remove-Item -Force '${remote_ps}' -ErrorAction SilentlyContinue }; exit \$ec\""
    } > "$log_file" 2>&1 || rc=$?
  fi

  if [[ "$rc" -eq 0 ]]; then
    status="SUCCESS"
    echo "[OK]    ${vm_name} — Agent installed & replication initiated"
    printf '%s\n' "$vm_json" > "${INSTALL_DIR}/status/${idx}.SUCCESS.json"
  else
    status="FAILED_${rc}"
    echo "[FAIL]  ${vm_name} (rc=${rc}) -> ${log_file}"
  fi

  printf '%s,%s/%s,%s,%s,%s\n' "$vm_name" "$project" "$zone" "$os_type" "$status" "$log_file" > "${INSTALL_DIR}/status/${idx}.csv"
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

echo "vm_name,project_zone,os_type,status,log_file" > "$INSTALL_CSV"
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
