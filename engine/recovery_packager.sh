#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"

source "$PROJECT_DIR/config/device.conf"
source "$PROJECT_DIR/config/partitions.conf"
source "$SCRIPT_DIR/common.sh"

IMAGE_DIR="$OUTPUT_DIR/images"
SYSTEM_IMG="$IMAGE_DIR/system.img"
SYSTEM_IMG_SHA256="$IMAGE_DIR/system.img.sha256"
OTA_PARTITION_DIR="$WORKSPACE/partitions"

RECOVERY_OUT_DIR="$OUTPUT_DIR/recovery"
STAGE_DIR="$WORKSPACE/staging/recovery"
ZIP_NAME="NeptuneOS-${DEVICE_CODENAME}-recovery.zip"
OUT_ZIP="$RECOVERY_OUT_DIR/$ZIP_NAME"
STAGING_ZIP="$RECOVERY_OUT_DIR/${ZIP_NAME}.building"
COMPLETE_MARKER="$RECOVERY_OUT_DIR/.neptune-recovery-complete"

log() {
    echo "[RECOVERY] $*"
}

fail() {
    echo "[RECOVERY] ERROR: $*" >&2
    exit 1
}

cleanup() {
    rm -f -- "$STAGING_ZIP"
}

trap cleanup EXIT

generate_update_binary() {
    local dest="$1"

    cat > "$dest" <<'EOF'
#!/sbin/sh
# NeptuneOS Recovery Installer (TWRP / OrangeFox shell update-binary)

OUTFD="$2"
ZIPFILE="$3"

ui_print() {
    if [ -n "$OUTFD" ] && [ -e "/proc/self/fd/$OUTFD" ]; then
        echo "ui_print $1" >&"$OUTFD"
        echo "ui_print" >&"$OUTFD"
    else
        echo "$1"
    fi
}

abort() {
    ui_print "ERROR: $1"
    exit 1
}

ui_print "========================================"
ui_print "  NeptuneOS Recovery Installer"
ui_print "========================================"

# Verify target device
DEVICE_PROP="$(getprop ro.product.device)"
PRODUCT_PROP="$(getprop ro.build.product)"
VENDOR_DEVICE_PROP="$(getprop ro.product.vendor.device)"
MODEL_PROP="$(getprop ro.product.model)"

case "$DEVICE_PROP:$PRODUCT_PROP:$VENDOR_DEVICE_PROP:$MODEL_PROP" in
    *a70q*|*SM-A705FN*|*a70*)
        ui_print "Device check passed ($DEVICE_PROP / $MODEL_PROP)"
        ;;
    *)
        abort "Unsupported device: device=$DEVICE_PROP product=$PRODUCT_PROP model=$MODEL_PROP (expected a70q / SM-A705FN)"
        ;;
esac

# Verify required tools
for bin in unzip dd blockdev sha256sum awk sync; do
    command -v "$bin" >/dev/null 2>&1 || abort "Required recovery binary missing: $bin"
done

WORK_TMP="/tmp/neptune_install"
rm -rf "$WORK_TMP"
mkdir -p "$WORK_TMP" || abort "Failed to create $WORK_TMP"

cleanup_tmp() {
    rm -rf "$WORK_TMP"
}
trap cleanup_tmp EXIT

ui_print "Extracting package metadata..."
unzip -o "$ZIPFILE" "checksums.sha256" "release-metadata.txt" -d "$WORK_TMP" >/dev/null 2>&1 ||
    abort "Failed to extract package metadata from ZIP"

flash_partition_from_zip() {
    local part="$1"
    local img_entry="images/${part}.img"
    local blk="/dev/block/by-name/${part}"

    ui_print "Preparing to flash ${part}..."

    [ -e "$blk" ] || abort "Target block device not found: $blk"

    # Unmount if currently mounted
    umount "/$part" 2>/dev/null || true
    umount "/mnt/$part" 2>/dev/null || true

    local blk_size
    blk_size="$(blockdev --getsize64 "$blk" 2>/dev/null)" ||
        abort "Failed to query size of $blk"

    local img_size
    img_size="$(unzip -l "$ZIPFILE" "$img_entry" | awk -v entry="$img_entry" '$4 == entry {print $1; exit}')"
    [ -n "$img_size" ] && [ "$img_size" -gt 0 ] ||
        abort "Failed to read size of $img_entry from ZIP"

    ui_print "  Image size: $img_size bytes"
    ui_print "  Block size: $blk_size bytes"

    if [ "$img_size" -gt "$blk_size" ]; then
        abort "${part}.img ($img_size bytes) exceeds $blk ($blk_size bytes)"
    fi

    local expected_sha
    expected_sha="$(awk -v f="$img_entry" '$2 == f {print $1; exit}' "$WORK_TMP/checksums.sha256")"
    [ -n "$expected_sha" ] || abort "Missing SHA-256 checksum for $img_entry"

    ui_print "Verifying ${part}.img checksum..."
    local actual_sha
    actual_sha="$(unzip -p "$ZIPFILE" "$img_entry" | sha256sum | awk '{print $1}')"
    [ "$actual_sha" = "$expected_sha" ] ||
        abort "Checksum mismatch for $img_entry (expected $expected_sha, got $actual_sha)"

    ui_print "Flashing ${part}.img -> $blk ..."
    unzip -p "$ZIPFILE" "$img_entry" | dd of="$blk" bs=4194304 ||
        abort "Failed writing $img_entry to $blk"

    sync
    ui_print "Successfully flashed ${part}."
}

flash_partition_from_zip "system"
flash_partition_from_zip "vendor"

ui_print "========================================"
ui_print "  NeptuneOS installation complete!"
ui_print "========================================"
exit 0
EOF
    chmod 0755 "$dest"
}

main() {
    if [[ "${BUILD_RECOVERY:-true}" != "true" ]]; then
        log "BUILD_RECOVERY is disabled; skipping."
        return 0
    fi

    command -v zip >/dev/null 2>&1 || fail "zip is not installed."
    command -v unzip >/dev/null 2>&1 || fail "unzip is not installed."
    command -v sha256sum >/dev/null 2>&1 || fail "sha256sum is not installed."

    [[ -s "$SYSTEM_IMG" ]] || fail "Missing system.img: $SYSTEM_IMG"
    [[ -s "$OTA_PARTITION_DIR/vendor.img" ]] ||
        fail "Missing vendor.img in $OTA_PARTITION_DIR"

    mkdir -p "$RECOVERY_OUT_DIR"

    if [[ "${FORCE_RECOVERY_PACKAGE:-false}" != "true" ]] &&
       [[ -f "$COMPLETE_MARKER" && -s "$OUT_ZIP" && -s "${OUT_ZIP}.sha256" ]] &&
       [[ ! "$SYSTEM_IMG" -nt "$COMPLETE_MARKER" ]] &&
       [[ ! "$OTA_PARTITION_DIR/vendor.img" -nt "$COMPLETE_MARKER" ]]; then
        if (cd "$RECOVERY_OUT_DIR" && sha256sum -c "$(basename "${OUT_ZIP}.sha256")" >/dev/null 2>&1); then
            log "Verified existing Recovery ZIP: $OUT_ZIP"
            log "Skipping recovery packaging."
            return 0
        fi
        log "Existing Recovery ZIP failed checksum verification; rebuilding."
    fi

    rm -f -- "$COMPLETE_MARKER" "$STAGING_ZIP"
    rm -rf -- "$STAGE_DIR"
    mkdir -p "$STAGE_DIR/META-INF/com/google/android" "$STAGE_DIR/images"

    generate_update_binary "$STAGE_DIR/META-INF/com/google/android/update-binary"
    printf '# NeptuneOS Recovery Installer\n' > "$STAGE_DIR/META-INF/com/google/android/updater-script"

    log "Staging images for Recovery ZIP..."
    ln -f "$SYSTEM_IMG" "$STAGE_DIR/images/system.img" 2>/dev/null ||
        cp -f "$SYSTEM_IMG" "$STAGE_DIR/images/system.img"
    ln -f "$OTA_PARTITION_DIR/vendor.img" "$STAGE_DIR/images/vendor.img" 2>/dev/null ||
        cp -f "$OTA_PARTITION_DIR/vendor.img" "$STAGE_DIR/images/vendor.img"

    {
        echo "NeptuneOS Recovery Package"
        echo "Device: $DEVICE_NAME ($DEVICE_CODENAME / $DEVICE_MODEL)"
        echo "Generated: $(date -u '+%Y-%m-%d %H:%M:%S UTC')"
        echo "Partitions: ${FLASH_PARTITIONS[*]}"
        echo "Filesystem: $OUTPUT_FILESYSTEM ($EROFS_COMPRESSION)"
    } > "$STAGE_DIR/release-metadata.txt"

    (
        cd "$STAGE_DIR"
        sha256sum images/system.img images/vendor.img release-metadata.txt > checksums.sha256
    )

    log "Creating Recovery ZIP (store mode for pre-compressed EROFS): $OUT_ZIP"
    (
        cd "$STAGE_DIR"
        zip -0 -q -r "$STAGING_ZIP" META-INF images checksums.sha256 release-metadata.txt
    )

    log "Testing Recovery ZIP integrity..."
    unzip -q -t "$STAGING_ZIP" >/dev/null ||
        fail "Recovery ZIP integrity test failed: $STAGING_ZIP"

    mv -f -- "$STAGING_ZIP" "$OUT_ZIP"
    (
        cd "$RECOVERY_OUT_DIR"
        sha256sum "$ZIP_NAME" > "${ZIP_NAME}.sha256"
    )

    rm -rf -- "$STAGE_DIR"
    touch "$COMPLETE_MARKER"

    log "Recovery ZIP created successfully: $OUT_ZIP"
    ls -lh "$OUT_ZIP"
}

main "$@"
