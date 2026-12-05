#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"

source "$PROJECT_DIR/config/device.conf"
source "$PROJECT_DIR/config/partitions.conf"
source "$SCRIPT_DIR/common.sh"

IMAGE_DIR="$OUTPUT_DIR/images"
SYSTEM_IMG="$IMAGE_DIR/system.img"
OTA_PARTITION_DIR="$WORKSPACE/partitions"

FASTBOOT_OUT_DIR="$OUTPUT_DIR/fastboot"
STAGE_DIR="$WORKSPACE/staging/fastboot"
ZIP_NAME="NeptuneOS-${DEVICE_CODENAME}-fastboot.zip"
OUT_ZIP="$FASTBOOT_OUT_DIR/$ZIP_NAME"
STAGING_ZIP="$FASTBOOT_OUT_DIR/${ZIP_NAME}.building"
COMPLETE_MARKER="$FASTBOOT_OUT_DIR/.neptune-fastboot-complete"

log() {
    echo "[FASTBOOT] $*"
}

fail() {
    echo "[FASTBOOT] ERROR: $*" >&2
    exit 1
}

cleanup() {
    rm -f -- "$STAGING_ZIP"
}

trap cleanup EXIT

generate_flash_sh() {
    local dest="$1"

    cat > "$dest" <<'EOF'
#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

command -v fastboot >/dev/null 2>&1 || {
    echo "[ERROR] fastboot is not installed or not in PATH." >&2
    exit 1
}

if command -v sha256sum >/dev/null 2>&1 && [[ -f "checksums.sha256" ]]; then
    echo "[FASTBOOT] Verifying package image checksums..."
    sha256sum -c checksums.sha256
fi

echo "[FASTBOOT] Waiting for device in fastboot mode..."
PRODUCT="$(fastboot getvar product 2>&1 | awk -F': ' '/product:/{print $2; exit}' | tr -d '\r')"
echo "[FASTBOOT] Detected product: ${PRODUCT:-unknown}"

if [[ -n "$PRODUCT" && "$PRODUCT" != *"a70q"* && "$PRODUCT" != *"a70"* ]]; then
    echo "[ERROR] Unexpected fastboot product '$PRODUCT' (expected a70q)." >&2
    exit 1
fi

echo "[FASTBOOT] Flashing system..."
fastboot flash system images/system.img

echo "[FASTBOOT] Flashing vendor..."
fastboot flash vendor images/vendor.img

echo "[FASTBOOT] Flashing completed. You may now reboot with: fastboot reboot"
EOF
    chmod 0755 "$dest"
}

generate_flash_bat() {
    local dest="$1"

    cat > "$dest" <<'EOF'
@echo off
setlocal enabledelayedexpansion
cd /d "%~dp0"

where fastboot >nul 2>nul
if errorlevel 1 (
    echo [ERROR] fastboot is not installed or not in PATH.
    exit /b 1
)

echo [FASTBOOT] Checking fastboot device...
fastboot devices

echo [FASTBOOT] Flashing system...
fastboot flash system images\system.img
if errorlevel 1 (
    echo [ERROR] Failed to flash system.img
    exit /b 1
)

echo [FASTBOOT] Flashing vendor...
fastboot flash vendor images\vendor.img
if errorlevel 1 (
    echo [ERROR] Failed to flash vendor.img
    exit /b 1
)

echo [FASTBOOT] Flashing completed. Run "fastboot reboot" when ready.
exit /b 0
EOF
}

main() {
    if [[ "${BUILD_FASTBOOT:-true}" != "true" ]]; then
        log "BUILD_FASTBOOT is disabled; skipping."
        return 0
    fi

    command -v zip >/dev/null 2>&1 || fail "zip is not installed."
    command -v unzip >/dev/null 2>&1 || fail "unzip is not installed."
    command -v sha256sum >/dev/null 2>&1 || fail "sha256sum is not installed."

    [[ -s "$SYSTEM_IMG" ]] || fail "Missing system.img: $SYSTEM_IMG"
    [[ -s "$OTA_PARTITION_DIR/vendor.img" ]] ||
        fail "Missing vendor.img in $OTA_PARTITION_DIR"

    mkdir -p "$FASTBOOT_OUT_DIR"

    if [[ "${FORCE_FASTBOOT_PACKAGE:-false}" != "true" ]] &&
       [[ -f "$COMPLETE_MARKER" && -s "$OUT_ZIP" && -s "${OUT_ZIP}.sha256" ]] &&
       [[ ! "$SYSTEM_IMG" -nt "$COMPLETE_MARKER" ]] &&
       [[ ! "$OTA_PARTITION_DIR/vendor.img" -nt "$COMPLETE_MARKER" ]]; then
        if (cd "$FASTBOOT_OUT_DIR" && sha256sum -c "$(basename "${OUT_ZIP}.sha256")" >/dev/null 2>&1); then
            log "Verified existing Fastboot ZIP: $OUT_ZIP"
            log "Skipping fastboot packaging."
            return 0
        fi
        log "Existing Fastboot ZIP failed checksum verification; rebuilding."
    fi

    rm -f -- "$COMPLETE_MARKER" "$STAGING_ZIP"
    rm -rf -- "$STAGE_DIR"
    mkdir -p "$STAGE_DIR/images"

    generate_flash_sh "$STAGE_DIR/flash_all.sh"
    generate_flash_bat "$STAGE_DIR/flash_all.bat"

    log "Staging images for Fastboot ROM..."
    ln -f "$SYSTEM_IMG" "$STAGE_DIR/images/system.img" 2>/dev/null ||
        cp -f "$SYSTEM_IMG" "$STAGE_DIR/images/system.img"
    ln -f "$OTA_PARTITION_DIR/vendor.img" "$STAGE_DIR/images/vendor.img" 2>/dev/null ||
        cp -f "$OTA_PARTITION_DIR/vendor.img" "$STAGE_DIR/images/vendor.img"

    {
        echo "NeptuneOS Fastboot ROM"
        echo "Device: $DEVICE_NAME ($DEVICE_CODENAME / $DEVICE_MODEL)"
        echo "Generated: $(date -u '+%Y-%m-%d %H:%M:%S UTC')"
        echo "Flashing mode: standard fastboot"
        echo "Partitions: ${FLASH_PARTITIONS[*]}"
        echo "Filesystem: $OUTPUT_FILESYSTEM ($EROFS_COMPRESSION)"
    } > "$STAGE_DIR/release-metadata.txt"

    (
        cd "$STAGE_DIR"
        sha256sum images/system.img images/vendor.img flash_all.sh flash_all.bat release-metadata.txt > checksums.sha256
    )

    log "Creating Fastboot ROM ZIP (store mode for pre-compressed EROFS): $OUT_ZIP"
    (
        cd "$STAGE_DIR"
        zip -0 -q -r "$STAGING_ZIP" images flash_all.sh flash_all.bat checksums.sha256 release-metadata.txt
    )

    log "Testing Fastboot ZIP integrity..."
    unzip -q -t "$STAGING_ZIP" >/dev/null ||
        fail "Fastboot ZIP integrity test failed: $STAGING_ZIP"

    mv -f -- "$STAGING_ZIP" "$OUT_ZIP"
    (
        cd "$FASTBOOT_OUT_DIR"
        sha256sum "$ZIP_NAME" > "${ZIP_NAME}.sha256"
    )

    rm -rf -- "$STAGE_DIR"
    touch "$COMPLETE_MARKER"

    log "Fastboot ROM created successfully: $OUT_ZIP"
    ls -lh "$OUT_ZIP"
}

main "$@"
