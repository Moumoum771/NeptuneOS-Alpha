#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"

source "$PROJECT_DIR/config/device.conf"
source "$PROJECT_DIR/config/partitions.conf"
source "$PROJECT_DIR/config/merge.conf"
source "$SCRIPT_DIR/common.sh"

IMAGE_DIR="$OUTPUT_DIR/images"
SYSTEM_IMG="$IMAGE_DIR/system.img"
SYSTEM_IMG_SHA256="$IMAGE_DIR/system.img.sha256"
IMAGE_MANIFEST="$IMAGE_DIR/image-manifest.txt"
METADATA_DIR="$WORKSPACE/metadata"
VERIFY_MOUNT="$WORKSPACE/mounts/validate_system_img"
TEMP_DIR="$WORKSPACE/staging/validator"

RECOVERY_ZIP="$OUTPUT_DIR/recovery/NeptuneOS-${DEVICE_CODENAME}-recovery.zip"
FASTBOOT_ZIP="$OUTPUT_DIR/fastboot/NeptuneOS-${DEVICE_CODENAME}-fastboot.zip"

log() {
    echo "[VALIDATOR] $*"
}

fail() {
    echo "[VALIDATOR] ERROR: $*" >&2
    exit 1
}

cleanup() {
    sudo umount "$VERIFY_MOUNT" 2>/dev/null || true
    rm -rf -- "$TEMP_DIR"
}

trap cleanup EXIT

validate_system_image() {
    log "Validating unified system.img..."

    [[ -s "$SYSTEM_IMG" ]] || fail "Missing or empty system.img: $SYSTEM_IMG"
    [[ -s "$SYSTEM_IMG_SHA256" ]] || fail "Missing system.img.sha256: $SYSTEM_IMG_SHA256"
    [[ -s "$IMAGE_MANIFEST" ]] || fail "Missing image-manifest.txt: $IMAGE_MANIFEST"

    (cd "$IMAGE_DIR" && sha256sum -c "$(basename "$SYSTEM_IMG_SHA256")" >/dev/null) ||
        fail "system.img SHA-256 checksum mismatch."

    local forbidden_img
    for forbidden_img in system_ext product my_stock my_product my_region my_carrier my_heytap my_bigball my_manifest; do
        if [[ -e "$IMAGE_DIR/${forbidden_img}.img" ]]; then
            fail "Forbidden separate image found in $IMAGE_DIR: ${forbidden_img}.img"
        fi
    done

    if command -v blkid >/dev/null 2>&1; then
        local fs_type
        fs_type="$(sudo blkid -p -o value -s TYPE "$SYSTEM_IMG" 2>/dev/null || true)"
        [[ "$fs_type" == "erofs" ]] ||
            fail "system.img filesystem type is '$fs_type', expected 'erofs'."
    fi

    if command -v dump.erofs >/dev/null 2>&1; then
        dump.erofs "$SYSTEM_IMG" >/dev/null ||
            fail "dump.erofs failed on $SYSTEM_IMG"
    fi

    mkdir -p "$VERIFY_MOUNT"
    sudo mount -t erofs -o loop,ro "$SYSTEM_IMG" "$VERIFY_MOUNT"

    local name dest_rel has_files nested_files
    for name in "${PARTITION_ORDER[@]}"; do
        dest_rel="${PARTITION_MAP[$name]:-}"
        [[ -n "$dest_rel" ]] || fail "Missing PARTITION_MAP entry for $name"

        [[ -d "$VERIFY_MOUNT/$dest_rel" ]] ||
            fail "Missing directory in system.img: /$dest_rel"

        has_files="$(sudo find "$VERIFY_MOUNT/$dest_rel" -mindepth 1 -print -quit)"
        [[ -n "$has_files" ]] ||
            fail "Empty directory in system.img: /$dest_rel"

        if [[ "$name" == my_* && -d "$VERIFY_MOUNT/system/$name" && ! -L "$VERIFY_MOUNT/system/$name" ]]; then
            nested_files="$(sudo find "$VERIFY_MOUNT/system/$name" -mindepth 1 -print -quit)"
            if [[ -n "$nested_files" ]]; then
                fail "Invalid layout in system.img: non-empty /$name found inside /system/"
            fi
        fi
    done

    [[ -d "$VERIFY_MOUNT/system" && ! -L "$VERIFY_MOUNT/system" ]] ||
        fail "Invalid layout in system.img: /system directory is missing"
    has_files="$(sudo find "$VERIFY_MOUNT/system" -mindepth 1 -print -quit)"
    [[ -n "$has_files" ]] ||
        fail "Invalid layout in system.img: /system directory is empty"

    local unexpected
    for unexpected in system_ext product; do
        if [[ -d "$VERIFY_MOUNT/$unexpected" && ! -L "$VERIFY_MOUNT/$unexpected" ]]; then
            nested_files="$(sudo find "$VERIFY_MOUNT/$unexpected" -mindepth 1 -print -quit)"
            if [[ -n "$nested_files" ]]; then
                fail "Invalid layout in system.img: non-empty $unexpected found at / (must be under /system/)"
            fi
        elif [[ -f "$VERIFY_MOUNT/$unexpected" ]]; then
            fail "Invalid layout in system.img: file $unexpected found at / (must be under /system/)"
        fi
    done

    sudo umount "$VERIFY_MOUNT"
    log "system.img EROFS and directory layout validated."
}

validate_metadata() {
    log "Validating build metadata..."
    [[ -s "$METADATA_DIR/filesystem-manifest.txt" ]] ||
        fail "Missing filesystem-manifest.txt"
    [[ -s "$METADATA_DIR/selinux-sources.txt" ]] ||
        fail "Missing selinux-sources.txt"
    [[ -s "$METADATA_DIR/filesystem-inventory.tsv" ]] ||
        fail "Missing filesystem-inventory.tsv"
    log "Build metadata validated."
}

validate_zip_package() {
    local zip_path="$1"
    local label="$2"
    shift 2
    local required_entries=("$@")

    log "Validating $label package: $zip_path"

    [[ -s "$zip_path" ]] || fail "Missing $label package: $zip_path"
    [[ -s "${zip_path}.sha256" ]] || fail "Missing checksum file: ${zip_path}.sha256"

    (cd "$(dirname "$zip_path")" && sha256sum -c "$(basename "${zip_path}.sha256")" >/dev/null) ||
        fail "$label package SHA-256 checksum mismatch."

    unzip -t "$zip_path" >/dev/null ||
        fail "$label ZIP integrity check failed."

    local listing entry
    listing="$(unzip -Z1 "$zip_path")"

    for entry in "${required_entries[@]}"; do
        if ! printf '%s\n' "$listing" | grep -Fxq "$entry"; then
            fail "$label package is missing required entry: $entry"
        fi
    done

    rm -rf -- "$TEMP_DIR"
    mkdir -p "$TEMP_DIR"
    unzip -o "$zip_path" "release-metadata.txt" -d "$TEMP_DIR" >/dev/null
    grep -q "$DEVICE_CODENAME" "$TEMP_DIR/release-metadata.txt" ||
        fail "$label release-metadata.txt does not match device $DEVICE_CODENAME"

    log "$label package validated."
}

main() {
    command -v unzip >/dev/null 2>&1 || fail "unzip is not installed."
    command -v sha256sum >/dev/null 2>&1 || fail "sha256sum is not installed."

    validate_metadata
    validate_system_image

    if [[ "${BUILD_RECOVERY:-true}" == "true" ]]; then
        validate_zip_package \
            "$RECOVERY_ZIP" \
            "Recovery" \
            "META-INF/com/google/android/update-binary" \
            "META-INF/com/google/android/updater-script" \
            "images/system.img" \
            "images/vendor.img" \
            "checksums.sha256" \
            "release-metadata.txt"
    fi

    if [[ "${BUILD_FASTBOOT:-true}" == "true" ]]; then
        validate_zip_package \
            "$FASTBOOT_ZIP" \
            "Fastboot" \
            "flash_all.sh" \
            "flash_all.bat" \
            "images/system.img" \
            "images/vendor.img" \
            "checksums.sha256" \
            "release-metadata.txt"
    fi

    log "All release validations passed."
}

main "$@"
