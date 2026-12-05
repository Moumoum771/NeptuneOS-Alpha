#!/usr/bin/env bash
set -Eeuo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

source "$PROJECT_DIR/config/device.conf"
source "$PROJECT_DIR/config/partitions.conf"
source "$PROJECT_DIR/config/merge.conf"
source "$PROJECT_DIR/engine/common.sh"

OTA_ZIP="$WORKSPACE/downloads/coloros_ota.zip"
EXTRACTION_MARKER="$WORKSPACE/partitions/.neptune-extraction-complete"
RELEASE_MANIFEST="$OUTPUT_DIR/release-manifest.json"
BUILD_REPORT="$OUTPUT_DIR/build-report.txt"

mkdir -p "$WORKSPACE/downloads" "$LOG_DIR" "$OUTPUT_DIR"

LOG_FILE="$LOG_DIR/build_$(date +%Y%m%d_%H%M%S).log"
exec > >(tee -a "$LOG_FILE") 2>&1

verify_dependencies() {
    local tool
    local required=(
        python3
        payload-dumper-go
        simg2img
        mkfs.erofs
        rsync
        mount
        umount
        blkid
        getfattr
        setfattr
        zip
        unzip
        curl
        sha256sum
        tree
    )

    for tool in "${required[@]}"; do
        command -v "$tool" >/dev/null 2>&1 ||
            neptune_die "Missing required dependency: $tool"
    done
}

echo "========================================"
echo "       NeptuneOS Builder"
echo "========================================"
echo "Device: $DEVICE_NAME ($DEVICE_MODEL)"
echo "Codename: $DEVICE_CODENAME"
echo "Project: $PROJECT_DIR"
echo

verify_dependencies

# Stage 1: Download OTA (skip if already extracted or already downloaded)
if [[ -f "$EXTRACTION_MARKER" ]]; then
    echo "[BUILD] Verified partition extraction already exists. Skipping OTA download."
elif [[ ! -s "$OTA_ZIP" ]]; then
    echo "[BUILD] Downloading ColorOS OTA..."
    python3 "$PROJECT_DIR/engine/downloader.py" \
        --url "$OTA_URL" \
        --output "$OTA_ZIP"
else
    echo "[BUILD] Existing OTA archive found. Skipping download."
fi

echo
echo "[BUILD] Starting payload extraction..."
bash "$PROJECT_DIR/engine/payload.sh"
echo "[BUILD] Payload stage completed."

if [[ "${CLEANUP_OTA_AFTER_EXTRACT:-true}" == "true" ]] &&
   [[ -f "$EXTRACTION_MARKER" && -f "$OTA_ZIP" ]]; then
    echo "[BUILD] Extraction verified; removing original OTA ZIP to save disk space."
    rm -f -- "$OTA_ZIP"
fi

echo
echo "[BUILD] Starting partition merge..."
bash "$PROJECT_DIR/engine/partition_manager.sh"
echo "[BUILD] Partition merge completed."

echo
echo "[BUILD] Starting Patch Engine..."
bash "$PROJECT_DIR/engine/patch_engine.sh"
echo "[BUILD] Patch Engine completed."

echo
echo "[BUILD] Starting Filesystem Preparation..."
bash "$PROJECT_DIR/engine/filesystem.sh"
echo "[BUILD] Filesystem Preparation completed."

echo
echo "[BUILD] Building unified EROFS system.img..."
bash "$PROJECT_DIR/engine/image_builder.sh"
echo "[BUILD] Image build completed."

if [[ "${BUILD_RECOVERY:-true}" == "true" ]]; then
    echo
    echo "[BUILD] Packaging Recovery ZIP..."
    bash "$PROJECT_DIR/engine/recovery_packager.sh"
    echo "[BUILD] Recovery packaging completed."
fi

if [[ "${BUILD_FASTBOOT:-true}" == "true" ]]; then
    echo
    echo "[BUILD] Packaging Fastboot ROM..."
    bash "$PROJECT_DIR/engine/fastboot_packager.sh"
    echo "[BUILD] Fastboot packaging completed."
fi

echo
echo "[BUILD] Running final release validation..."
bash "$PROJECT_DIR/engine/validator.sh"
echo "[BUILD] Validation completed."

if [[ "${SKIP_UPLOAD:-false}" != "true" ]]; then
    upload_args=()
    RECOVERY_ZIP="$OUTPUT_DIR/recovery/NeptuneOS-${DEVICE_CODENAME}-recovery.zip"
    FASTBOOT_ZIP="$OUTPUT_DIR/fastboot/NeptuneOS-${DEVICE_CODENAME}-fastboot.zip"

    [[ "${BUILD_RECOVERY:-true}" == "true" && -s "$RECOVERY_ZIP" ]] &&
        upload_args+=(--file "$RECOVERY_ZIP")
    [[ "${BUILD_FASTBOOT:-true}" == "true" && -s "$FASTBOOT_ZIP" ]] &&
        upload_args+=(--file "$FASTBOOT_ZIP")

    if (( ${#upload_args[@]} > 0 )); then
        echo
        echo "[BUILD] Uploading release packages to GoFile..."
        python3 "$PROJECT_DIR/engine/uploader.py" \
            "${upload_args[@]}" \
            --manifest "$RELEASE_MANIFEST"
        echo "[BUILD] Upload completed."
    fi
else
    echo "[BUILD] SKIP_UPLOAD=true; skipping GoFile upload."
fi

{
    echo "NeptuneOS Build Report"
    echo "======================"
    echo "Device: $DEVICE_NAME ($DEVICE_CODENAME / $DEVICE_MODEL)"
    echo "Completed: $(date -u '+%Y-%m-%d %H:%M:%S UTC')"
    echo "Log: $LOG_FILE"
    echo
    if [[ -f "$OUTPUT_DIR/images/image-manifest.txt" ]]; then
        cat "$OUTPUT_DIR/images/image-manifest.txt"
        echo
    fi
    if [[ -f "$OUTPUT_DIR/release-manifest.txt" ]]; then
        cat "$OUTPUT_DIR/release-manifest.txt"
        echo
    fi
} > "$BUILD_REPORT"

echo
echo "========================================"
echo "  NeptuneOS Build Completed!"
echo "========================================"
cat "$BUILD_REPORT"
