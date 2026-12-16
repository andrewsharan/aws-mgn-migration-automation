#!/usr/bin/env bash
set -uo pipefail

# Reads env vars (Azure Managed Run Command / GCP IAP-SSH stdin) with positional fallback.
AWS_REGION="${AWS_REGION:-${1:-}}"
STAGING_TEST_IP="${STAGING_TEST_IP:-${2:-}}"

if [[ -z "$AWS_REGION" ]]; then
  echo "[FAIL] Missing required AWS_REGION parameter."
  echo "PREFLIGHT_RESULT=FAIL"
  echo "PREFLIGHT_SUMMARY=missing_aws_region"
  exit 1
fi

MGN_HOST="mgn.${AWS_REGION}.amazonaws.com"
S3_HOST="aws-application-migration-service-${AWS_REGION}.s3.${AWS_REGION}.amazonaws.com"
INSTALLER_URL="https://${S3_HOST}/latest/linux/aws-replication-installer-init.py"

FAILURES=()
WARNINGS=()

pass() { echo "[PASS] $1"; }
warn() { echo "[WARN] $1"; WARNINGS+=("$2"); }
fail() { echo "[FAIL] $1"; FAILURES+=("$2"); }

check_tcp() {
  local host="$1"
  local port="$2"

  if command -v python3 >/dev/null 2>&1; then
    python3 - "$host" "$port" <<'PYEOF'
import socket, sys
host, port = sys.argv[1], int(sys.argv[2])
s = socket.socket()
s.settimeout(5)
try:
    s.connect((host, port))
    sys.exit(0)
except Exception:
    sys.exit(1)
finally:
    s.close()
PYEOF
    return $?
  else
    timeout 5 bash -c "exec 3<>/dev/tcp/${host}/${port}" >/dev/null 2>&1
    return $?
  fi
}

echo "=== AWS MGN Linux Pre-Flight: $(hostname) ($(uname -r)) ==="

# 1. Existing agent check
if systemctl list-unit-files 2>/dev/null | grep -q "aws-replication-agent.service"; then
  warn "AWS Replication Agent service is already installed" "agent_already_installed"
else
  pass "AWS Replication Agent not yet installed"
fi

# 2. Privilege check
if [[ "$(id -u)" -eq 0 ]] || sudo -n true 2>/dev/null; then
  pass "Privileged execution available (root or passwordless sudo)"
else
  fail "Requires root or passwordless sudo" "no_sudo"
fi

# 3. Python 3 & HTTP downloader check
if command -v python3 >/dev/null 2>&1; then
  pass "python3 found ($(python3 --version 2>&1))"
else
  fail "python3 not found" "missing_python3"
fi

if command -v wget >/dev/null 2>&1 || command -v curl >/dev/null 2>&1; then
  pass "HTTP downloader available (wget/curl)"
else
  fail "Neither wget nor curl is installed" "missing_downloader"
fi

# 4. Disk space check (POSIX -P prevents LVM line wrapping)
ROOT_FREE_MB="$(df -Pm / | awk 'NR==2 {print $4}')"
TMP_FREE_MB="$(df -Pm /tmp | awk 'NR==2 {print $4}')"

if [[ "${ROOT_FREE_MB:-0}" -ge 2048 ]]; then
  pass "Root (/) free space: ${ROOT_FREE_MB} MB (>= 2048 MB)"
else
  fail "Root (/) free space too low: ${ROOT_FREE_MB:-0} MB (< 2048 MB)" "low_disk_root"
fi

if [[ "${TMP_FREE_MB:-0}" -ge 500 ]]; then
  pass "/tmp free space: ${TMP_FREE_MB} MB (>= 500 MB)"
else
  fail "/tmp free space too low: ${TMP_FREE_MB:-0} MB (< 500 MB)" "low_disk_tmp"
fi

# 5. Available RAM check (>= 300 MB)
AVAIL_RAM_MB="$(awk '/MemAvailable:/ {printf "%d", $2/1024}' /proc/meminfo 2>/dev/null || echo 0)"
if [[ "${AVAIL_RAM_MB:-0}" -ge 300 ]]; then
  pass "Available RAM: ${AVAIL_RAM_MB} MB (>= 300 MB)"
else
  fail "Available RAM too low: ${AVAIL_RAM_MB:-0} MB (< 300 MB)" "low_ram"
fi

# 6. Kernel headers & build tools
KVER="$(uname -r)"
if [[ -d "/lib/modules/${KVER}/build" ]]; then
  pass "Kernel headers present for ${KVER}"
else
  fail "Missing kernel headers at /lib/modules/${KVER}/build" "missing_kernel_headers"
fi

if command -v gcc >/dev/null 2>&1 && command -v make >/dev/null 2>&1; then
  pass "Build tools present (gcc, make)"
else
  warn "gcc or make missing (may be required if MGN compiles kernel module)" "missing_build_tools"
fi

# 7. UEFI Secure Boot check (relevant for GCP Shielded VMs & Azure Trusted Launch)
if command -v mokutil >/dev/null 2>&1; then
  if mokutil --sb-state 2>/dev/null | grep -qi "enabled"; then
    warn "UEFI Secure Boot is ENABLED (verify MGN signed driver or disable temporarily)" "secure_boot_enabled"
  else
    pass "UEFI Secure Boot is disabled"
  fi
fi

# 8. Network: TCP 443 to AWS MGN API & regional S3 installer bucket
if check_tcp "$MGN_HOST" 443; then
  pass "TCP 443 reachable -> ${MGN_HOST}"
else
  fail "TCP 443 BLOCKED -> ${MGN_HOST}" "blocked_443_mgn"
fi

if check_tcp "$S3_HOST" 443; then
  pass "TCP 443 reachable -> ${S3_HOST}"
  if command -v curl >/dev/null 2>&1; then
    if curl -fsSI --max-time 10 "$INSTALLER_URL" >/dev/null 2>&1; then
      pass "HTTPS installer HEAD check succeeded"
    else
      fail "HTTPS HEAD check failed for ${INSTALLER_URL}" "https_download_failed"
    fi
  elif command -v wget >/dev/null 2>&1; then
    if wget --spider --timeout=10 -q "$INSTALLER_URL"; then
      pass "HTTPS installer spider check succeeded"
    else
      fail "HTTPS spider check failed for ${INSTALLER_URL}" "https_download_failed"
    fi
  fi
else
  fail "TCP 443 BLOCKED -> ${S3_HOST}" "blocked_443_s3"
fi

# 9. Network: TCP 1500 to AWS MGN Staging / Replication Server IP
if [[ -n "$STAGING_TEST_IP" ]]; then
  if check_tcp "$STAGING_TEST_IP" 1500; then
    pass "TCP 1500 reachable -> ${STAGING_TEST_IP}"
  else
    fail "TCP 1500 BLOCKED -> ${STAGING_TEST_IP}" "blocked_1500"
  fi
else
  warn "TCP 1500 skipped (pass --staging-ip to validate replication path)" "tcp_1500_skipped"
fi

# Deterministic footer parsed by migrate_vm.sh
if [[ "${#FAILURES[@]}" -eq 0 ]]; then
  WARN_STR="$(IFS=';'; echo "${WARNINGS[*]:-none}")"
  echo "PREFLIGHT_RESULT=PASS"
  echo "PREFLIGHT_SUMMARY=ok|warnings:${WARN_STR}"
  exit 0
else
  FAIL_STR="$(IFS=';'; echo "${FAILURES[*]}")"
  echo "PREFLIGHT_RESULT=FAIL"
  echo "PREFLIGHT_SUMMARY=${FAIL_STR}"
  exit 1
fi
