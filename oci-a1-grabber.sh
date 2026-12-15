#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# oci-a1-grabber.sh
# Keeps retrying to create an Oracle Cloud Always Free Ampere A1 instance
# (VM.Standard.A1.Flex, 2 OCPU / 12 GB) until capacity becomes available.
#
# Works in OCI Cloud Shell (already logged in) or on any machine with the
# OCI CLI configured (`oci setup config`).
#
# Usage:   bash oci-a1-grabber.sh
# Stop:    Ctrl+C
# ---------------------------------------------------------------------------
set -uo pipefail

# ======================= SETTINGS (edit if you like) =======================
OCPUS=2                     # Always Free max is 2 OCPU (since Aug 2026)
MEMORY_GB=12                # Always Free max is 12 GB  (since Aug 2026)
BOOT_VOLUME_GB=50           # free block storage is 200 GB total
INSTANCE_NAME="free-arm-a1"
OS_NAME="Canonical Ubuntu"  # or "Oracle Linux"
OS_VERSION="24.04"          # e.g. 22.04 / 24.04 for Ubuntu, 9 for Oracle Linux
SSH_PUB_KEY_FILE="$HOME/.ssh/id_rsa.pub"
RETRY_SECONDS=60            # wait between rounds (don't go much lower)
COMPARTMENT_ID="${COMPARTMENT_ID:-}"   # blank = root compartment (tenancy)
SUBNET_ID="${SUBNET_ID:-}"             # blank = first subnet found
MAX_RUNTIME_MINUTES="${MAX_RUNTIME_MINUTES:-0}"   # 0 = run forever
# ===========================================================================

SHAPE="VM.Standard.A1.Flex"
log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"; }

command -v oci >/dev/null || { echo "OCI CLI not found. Run this in OCI Cloud Shell or install the OCI CLI."; exit 1; }
command -v jq  >/dev/null || { echo "jq not found. Install jq (it is preinstalled in Cloud Shell)."; exit 1; }

# --- Compartment (default: tenancy root) -----------------------------------
if [[ -z "$COMPARTMENT_ID" ]]; then
  COMPARTMENT_ID="${OCI_TENANCY:-}"
  if [[ -z "$COMPARTMENT_ID" && -f "$HOME/.oci/config" ]]; then
    COMPARTMENT_ID=$(awk -F= '/^tenancy/{gsub(/ /,"",$2);print $2; exit}' "$HOME/.oci/config")
  fi
fi
[[ -z "$COMPARTMENT_ID" ]] && { echo "Could not detect tenancy OCID. Set COMPARTMENT_ID=ocid1.tenancy... and rerun."; exit 1; }
log "Compartment: $COMPARTMENT_ID"

# --- Safety: don't create a second A1 instance (would exceed free limits) --
EXISTING=$(oci compute instance list -c "$COMPARTMENT_ID" --all \
  --query "data[?shape=='$SHAPE' && \"lifecycle-state\"!='TERMINATED'].\"display-name\"" --raw-output 2>/dev/null)
if [[ -n "$EXISTING" && "$EXISTING" != "[]" && "$EXISTING" != "null" ]]; then
  log "You already have an A1 instance: $EXISTING"
  log "Creating another would exceed the 2 OCPU / 12 GB free limit. Exiting."
  exit 0
fi

# --- Subnet ----------------------------------------------------------------
if [[ -z "$SUBNET_ID" ]]; then
  SUBNET_ID=$(oci network subnet list -c "$COMPARTMENT_ID" --all \
    --query 'data[?"lifecycle-state"==`AVAILABLE`] | [0].id' --raw-output 2>/dev/null)
fi
if [[ -z "$SUBNET_ID" || "$SUBNET_ID" == "null" ]]; then
  echo "No subnet found. In the console go to Networking > Virtual Cloud Networks >"
  echo "'Start VCN Wizard' > 'Create VCN with Internet Connectivity', then rerun."
  exit 1
fi
log "Subnet: $SUBNET_ID"

# --- Image (latest matching aarch64 image) ---------------------------------
IMAGE_ID=$(oci compute image list -c "$COMPARTMENT_ID" --all \
  --operating-system "$OS_NAME" --operating-system-version "$OS_VERSION" \
  --shape "$SHAPE" --sort-by TIMECREATED --sort-order DESC \
  --query 'data[0].id' --raw-output 2>/dev/null)
[[ -z "$IMAGE_ID" || "$IMAGE_ID" == "null" ]] && { echo "No $OS_NAME $OS_VERSION image found for $SHAPE. Change OS_NAME/OS_VERSION."; exit 1; }
log "Image: $IMAGE_ID"

# --- SSH key (from SSH_PUBLIC_KEY env, else file, else generate) -----------
if [[ -n "${SSH_PUBLIC_KEY:-}" ]]; then
  SSH_PUB_KEY_FILE="$(mktemp)"
  printf '%s\n' "$SSH_PUBLIC_KEY" | tr -d '\r' | grep -E '^(ssh-rsa|ssh-ed25519|ecdsa-sha2-)' | head -1 > "$SSH_PUB_KEY_FILE"
  if [[ ! -s "$SSH_PUB_KEY_FILE" ]]; then
    echo "SSH_PUBLIC_KEY secret is not a valid public key. It must be ONE line starting with 'ssh-rsa AAAA...'."
    echo "On your Mac run:  cat ~/.ssh/id_rsa.pub | pbcopy   and paste that into the secret."
    exit 1
  fi
fi
if [[ ! -f "$SSH_PUB_KEY_FILE" ]]; then
  log "No SSH key at $SSH_PUB_KEY_FILE - generating one."
  mkdir -p "$(dirname "$SSH_PUB_KEY_FILE")"
  ssh-keygen -t rsa -b 4096 -N "" -f "${SSH_PUB_KEY_FILE%.pub}" >/dev/null
fi
log "SSH key: $SSH_PUB_KEY_FILE  (keep the private key - you need it to log in)"

# --- Availability domains --------------------------------------------------
ADS=()
while IFS= read -r line; do [[ -n "$line" ]] && ADS+=("$line"); done < <(oci iam availability-domain list -c "$COMPARTMENT_ID" --query 'data[].name' --raw-output | jq -r '.[]')
log "Availability domains: ${ADS[*]}"

# --- Retry loop -------------------------------------------------------------
attempt=0
START_TS=$(date +%s)
while true; do
  if [[ "$MAX_RUNTIME_MINUTES" -gt 0 && $(( $(date +%s) - START_TS )) -ge $(( MAX_RUNTIME_MINUTES * 60 )) ]]; then
    log "Reached MAX_RUNTIME_MINUTES=$MAX_RUNTIME_MINUTES without capacity. Will try again next run."
    exit 0
  fi
  for AD in "${ADS[@]}"; do
    attempt=$((attempt+1))
    log "Attempt #$attempt in $AD ..."
    OUT=$(oci compute instance launch \
      --compartment-id "$COMPARTMENT_ID" \
      --availability-domain "$AD" \
      --shape "$SHAPE" \
      --shape-config "{\"ocpus\": $OCPUS, \"memoryInGBs\": $MEMORY_GB}" \
      --image-id "$IMAGE_ID" \
      --subnet-id "$SUBNET_ID" \
      --assign-public-ip true \
      --boot-volume-size-in-gbs "$BOOT_VOLUME_GB" \
      --display-name "$INSTANCE_NAME" \
      --ssh-authorized-keys-file "$SSH_PUB_KEY_FILE" 2>&1)
    RC=$?

    if [[ $RC -eq 0 ]]; then
      ID=$(echo "$OUT" | jq -r '.data.id' 2>/dev/null)
      log "SUCCESS! Instance created: $ID"
      log "Check it in the console: Compute > Instances. Public IP appears once it's RUNNING."
      log "Log in with: ssh -i ${SSH_PUB_KEY_FILE%.pub} ubuntu@<public-ip>   (user 'opc' for Oracle Linux)"
      exit 0
    fi

    if echo "$OUT" | grep -qiE "Out of host capacity|InternalError"; then
      log "  Out of capacity."
    elif echo "$OUT" | grep -qi "TooManyRequests"; then
      log "  Rate limited - backing off 3 minutes."
      sleep 180
    elif echo "$OUT" | grep -qi "LimitExceeded"; then
      log "  LimitExceeded - you may already be using your free A1 quota. Stopping."
      echo "$OUT"; exit 1
    else
      log "  Unexpected error (stopping so you can check it):"
      echo "$OUT"; exit 1
    fi
    sleep 5
  done
  log "No capacity anywhere this round. Retrying in ${RETRY_SECONDS}s."
  sleep "$RETRY_SECONDS"
done
