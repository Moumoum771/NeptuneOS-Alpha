#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"

source "$PROJECT_DIR/config/device.conf"
source "$PROJECT_DIR/config/partitions.conf"

OTA_ZIP="$WORKSPACE/downloads/coloros_ota.zip"
PAYLOAD_DIR="$WORKSPACE/payload"
PARTITION_DIR="$WORKSPACE/partitions"
STAGING_DIR="$WORKSPACE/partitions.extracting"
PARTITION_LIST="$PAYLOAD_DIR/partitions.txt"
MANIFEST="$PARTITION_DIR/extraction-manifest.txt"
COMPLETE_MARKER="$PARTITION_DIR/.neptune-extraction-complete"

WORKERS="${PAYLOAD_WORKERS:-$(nproc)}"

log() {
    echo "[PAYLOAD] $*"
}

fail() {
    echo "[PAYLOAD] ERROR: $*" >&2
    exit 1
}

verify_required_images() {
    local directory="$1"
    local partition
    # The merge consumes every PARTITION_ORDER image; packaging additionally
    # flashes vendor.img. Boot/firmware images are optional: this OTA does not
    # necessarily ship init_boot/recovery/vendor_boot.
    local required=("${PARTITION_ORDER[@]}" vendor)

    for partition in "${required[@]}"; do
        [[ -s "$directory/$partition.img" ]] ||
            fail "Required partition image missing or empty: $partition.img"
    done
}

# --------------------------------------------------
# 1. Requirements
# --------------------------------------------------

command -v payload-dumper-go >/dev/null 2>&1 ||
    fail "payload-dumper-go is not installed."

command -v nproc >/dev/null 2>&1 ||
    fail "nproc is not installed."

[[ "$WORKERS" =~ ^[1-9][0-9]*$ ]] ||
    fail "Invalid PAYLOAD_WORKERS value: $WORKERS"

[[ -s "$OTA_ZIP" ]] ||
    fail "OTA archive missing or empty: $OTA_ZIP"

mkdir -p "$PAYLOAD_DIR"

log "NeptuneOS Payload Extractor"
log "OTA: $OTA_ZIP"
log "Output: $PARTITION_DIR"
log "Workers: $WORKERS"

# --------------------------------------------------
# 2. Resume completed extraction
# --------------------------------------------------

if [[ -f "$COMPLETE_MARKER" ]]; then
    log "Completed extraction already exists."
    verify_required_images "$PARTITION_DIR"

    log "Verified existing partition images."
    log "Skipping extraction."
    exit 0
fi

if [[ -e "$PARTITION_DIR" ]]; then
    fail "Partition output exists without a completion marker.
Inspect or remove $PARTITION_DIR before retrying."
fi

# --------------------------------------------------
# 3. Inspect OTA
# --------------------------------------------------

log "Reading partition list directly from OTA..."

payload-dumper-go -l "$OTA_ZIP" | tee "$PARTITION_LIST"

[[ -s "$PARTITION_LIST" ]] ||
    fail "Partition listing failed."

# --------------------------------------------------
# 4. Prepare clean staging directory
# --------------------------------------------------

if [[ -d "$STAGING_DIR" ]]; then
    log "Removing incomplete extraction from previous run..."
    rm -rf -- "$STAGING_DIR"
fi

mkdir -p "$STAGING_DIR"

# --------------------------------------------------
# 5. Extract actual partition images
# --------------------------------------------------

log "Starting full partition extraction..."
log "This can take some time. Output logged to $PAYLOAD_DIR/payload-dumper.log"

if ! payload-dumper-go \
    -c "$WORKERS" \
    -o "$STAGING_DIR" \
    "$OTA_ZIP" >"$PAYLOAD_DIR/payload-dumper.log" 2>&1; then
    tail -n 50 "$PAYLOAD_DIR/payload-dumper.log" >&2 || true
    fail "payload-dumper-go failed. See $PAYLOAD_DIR/payload-dumper.log"
fi

log "Payload dumper exited successfully."

# --------------------------------------------------
# 6. Verify extracted images
# --------------------------------------------------

log "Checking required partition images..."

verify_required_images "$STAGING_DIR"

IMAGE_COUNT="$(
    find "$STAGING_DIR" -maxdepth 1 -type f -name '*.img' |
        wc -l
)"

(( IMAGE_COUNT > 0 )) ||
    fail "No partition images were extracted."

log "Found $IMAGE_COUNT partition images."

# --------------------------------------------------
# 7. Generate extraction manifest
# --------------------------------------------------

{
    echo "NeptuneOS Payload Extraction"
    echo "Device: $DEVICE_CODENAME"
    echo "OTA: $(basename "$OTA_ZIP")"
    echo "Workers: $WORKERS"
    echo "Partition image count: $IMAGE_COUNT"
    echo
    echo "Partition images:"
    find "$STAGING_DIR" -maxdepth 1 -type f -name '*.img' \
        -printf '%f\t%s bytes\n' |
        sort
} > "$STAGING_DIR/extraction-manifest.txt"

touch "$STAGING_DIR/.neptune-extraction-complete"

# --------------------------------------------------
# 8. Publish verified extraction
# --------------------------------------------------

mv "$STAGING_DIR" "$PARTITION_DIR"

log "Partition extraction successfully completed."
log "Images: $IMAGE_COUNT"
du -sh "$PARTITION_DIR"

# --------------------------------------------------
# 9. Clean up obsolete payload.bin copy
# --------------------------------------------------

if [[ -f "$PAYLOAD_DIR/payload.bin" ]]; then
    log "Removing redundant extracted payload.bin copy..."
    rm -f "$PAYLOAD_DIR/payload.bin"
fi

log "Original OTA archive preserved."
log "Partition images: $PARTITION_DIR"
log "Partition listing: $PARTITION_LIST"
log "Extraction manifest: $MANIFEST"
log "Payload stage completed successfully."
