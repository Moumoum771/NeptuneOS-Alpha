#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"

source "$PROJECT_DIR/config/device.conf"

OTA_ZIP="$WORKSPACE/downloads/coloros_ota.zip"
PAYLOAD_DIR="$WORKSPACE/payload"
PAYLOAD_BIN="$PAYLOAD_DIR/payload.bin"
PARTITION_LIST="$PAYLOAD_DIR/partitions.txt"

mkdir -p "$PAYLOAD_DIR"

log() {
    echo "[PAYLOAD] $*"
}

fail() {
    echo "[PAYLOAD] ERROR: $*" >&2
    exit 1
}

# --------------------------------------------------
# 1. Check requirements
# --------------------------------------------------

command -v unzip >/dev/null 2>&1 ||
    fail "unzip is not installed."

command -v payload-dumper-go >/dev/null 2>&1 ||
    fail "payload-dumper-go is not installed."

[[ -f "$OTA_ZIP" ]] ||
    fail "OTA archive not found: $OTA_ZIP"

# --------------------------------------------------
# 2. Locate payload.bin
# --------------------------------------------------

log "Checking OTA archive..."

if ! unzip -Z1 "$OTA_ZIP" | grep -Fxq "payload.bin"; then
    fail "payload.bin was not found in the OTA archive."
fi

# --------------------------------------------------
# 3. Extract payload.bin
# --------------------------------------------------

if [[ ! -s "$PAYLOAD_BIN" ]]; then
    log "Extracting payload.bin..."

    TEMP_PAYLOAD="$PAYLOAD_BIN.tmp"
    rm -f "$TEMP_PAYLOAD"

    unzip -p "$OTA_ZIP" payload.bin > "$TEMP_PAYLOAD"

    [[ -s "$TEMP_PAYLOAD" ]] ||
        fail "Extracted payload.bin is empty."

    mv "$TEMP_PAYLOAD" "$PAYLOAD_BIN"
else
    log "Existing payload.bin found. Skipping extraction."
fi

# --------------------------------------------------
# 4. Inspect payload partitions
# --------------------------------------------------

log "Reading payload partition list..."

payload-dumper-go -l "$PAYLOAD_BIN" | tee "$PARTITION_LIST"

[[ -s "$PARTITION_LIST" ]] ||
    fail "Partition listing failed or returned empty output."

# --------------------------------------------------
# 5. Finish
# --------------------------------------------------

log "Payload extraction and inspection completed."
log "Payload: $PAYLOAD_BIN"
log "Partition list: $PARTITION_LIST"

log "OTA archive preserved for now."