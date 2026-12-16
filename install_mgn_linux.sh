#!/usr/bin/env bash
set -euo pipefail

# Reads env vars injected via GCP IAP-SSH stdin, with positional fallback for local testing.
AWS_REGION="${AWS_REGION:-${1:-}}"
AWS_ACCESS_KEY_ID="${AWS_ACCESS_KEY_ID:-${2:-}}"
AWS_SECRET_ACCESS_KEY="${AWS_SECRET_ACCESS_KEY:-${3:-}}"
AWS_SESSION_TOKEN="${AWS_SESSION_TOKEN:-${4:-}}"

if [[ -z "$AWS_REGION" || -z "$AWS_ACCESS_KEY_ID" || -z "$AWS_SECRET_ACCESS_KEY" ]]; then
  echo "[ERROR] Missing AWS_REGION, AWS_ACCESS_KEY_ID, or AWS_SECRET_ACCESS_KEY." >&2
  exit 1
fi

# Idempotency check
if systemctl list-unit-files 2>/dev/null | grep -q "aws-replication-agent.service"; then
  echo "[INFO] AWS Replication Agent is already installed on $(hostname). Skipping."
  exit 0
fi

INSTALLER_URL="https://aws-application-migration-service-${AWS_REGION}.s3.${AWS_REGION}.amazonaws.com/latest/linux/aws-replication-installer-init.py"
WORKDIR="$(mktemp -d /tmp/mgn-install.XXXXXX)"
trap 'rm -rf "$WORKDIR"' EXIT
INSTALLER_PATH="${WORKDIR}/aws-replication-installer-init.py"

echo "[INFO] Downloading AWS MGN Linux installer for region ${AWS_REGION}..."
if command -v wget >/dev/null 2>&1; then
  wget -q -O "$INSTALLER_PATH" "$INSTALLER_URL"
elif command -v curl >/dev/null 2>&1; then
  curl -fsSL -o "$INSTALLER_PATH" "$INSTALLER_URL"
else
  echo "[ERROR] Neither wget nor curl is installed on $(hostname)." >&2
  exit 1
fi

if ! command -v python3 >/dev/null 2>&1; then
  echo "[ERROR] python3 is required by the AWS MGN installer but was not found." >&2
  exit 1
fi

# --no-prompt registers all local disks and automatically initiates block-level replication
CMD=(
  python3 "$INSTALLER_PATH"
  --region "$AWS_REGION"
  --aws-access-key-id "$AWS_ACCESS_KEY_ID"
  --aws-secret-access-key "$AWS_SECRET_ACCESS_KEY"
  --no-prompt
)

if [[ -n "$AWS_SESSION_TOKEN" ]]; then
  CMD+=(--aws-session-token "$AWS_SESSION_TOKEN")
fi

echo "[INFO] Installing AWS MGN agent and initiating replication on $(hostname)..."
if [[ "$(id -u)" -eq 0 ]]; then
  "${CMD[@]}"
else
  sudo "${CMD[@]}"
fi

echo "[SUCCESS] AWS MGN Replication Agent installed and replication initiated on $(hostname)."
