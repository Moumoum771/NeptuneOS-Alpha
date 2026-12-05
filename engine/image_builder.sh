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
STAGING_IMG="$IMAGE_DIR/system.img.building"
IMAGE_MANIFEST="$IMAGE_DIR/image-manifest.txt"
COMPLETE_MARKER="$IMAGE_DIR/.neptune-image-complete"
FS_COMPLETE_MARKER="$WORKSPACE/metadata/.neptune-filesystem-complete"
VERIFY_MOUNT="$WORKSPACE/mounts/verify_system_img"

log() {
    echo "[IMAGE] $*"
}

fail() {
    echo "[IMAGE] ERROR: $*" >&2
    exit 1
}

cleanup() {
    sudo umount "$VERIFY_MOUNT" 2>/dev/null || true
    sudo rm -f -- "$STAGING_IMG"
}

trap cleanup EXIT

verify_erofs_image() {
    local image="$1"
    local fs_type name dest_rel has_files

    [[ -s "$image" ]] || fail "Built image is missing or empty: $image"

    if command -v blkid >/dev/null 2>&1; then
        fs_type="$(sudo blkid -p -o value -s TYPE "$image" 2>/dev/null || true)"
        [[ "$fs_type" == "erofs" ]] ||
            fail "Built image filesystem is '$fs_type', expected 'erofs'."
    fi

    if command -v dump.erofs >/dev/null 2>&1; then
        dump.erofs "$image" >/dev/null ||
            fail "dump.erofs failed to parse $image"
    fi

    mkdir -p "$VERIFY_MOUNT"
    sudo mount -t erofs -o loop,ro "$image" "$VERIFY_MOUNT"

    for name in "${PARTITION_ORDER[@]}"; do
        dest_rel="${PARTITION_MAP[$name]:-}"
        [[ -n "$dest_rel" ]] || fail "No destination configured for $name"

        [[ -d "$VERIFY_MOUNT/$dest_rel" ]] ||
            fail "Missing directory in built system.img: /$dest_rel"

        has_files="$(sudo find "$VERIFY_MOUNT/$dest_rel" -mindepth 1 -print -quit)"
        [[ -n "$has_files" ]] ||
            fail "Empty directory in built system.img: /$dest_rel"
    done

    [[ -d "$VERIFY_MOUNT/system" && ! -L "$VERIFY_MOUNT/system" ]] ||
        fail "Missing /system directory in built system.img"
    has_files="$(sudo find "$VERIFY_MOUNT/system" -mindepth 1 -print -quit)"
    [[ -n "$has_files" ]] ||
        fail "Empty /system directory in built system.img"

    sudo umount "$VERIFY_MOUNT"
}

main() {
    command -v mkfs.erofs >/dev/null 2>&1 ||
        fail "mkfs.erofs is not installed (erofs-utils)."
    command -v sha256sum >/dev/null 2>&1 ||
        fail "sha256sum is not installed."

    [[ -d "$MERGED_ROOT" ]] ||
        fail "Merged root directory does not exist: $MERGED_ROOT"
    [[ -f "$FS_COMPLETE_MARKER" ]] ||
        fail "Filesystem preparation stage has not completed ($FS_COMPLETE_MARKER missing)."

    mkdir -p "$IMAGE_DIR"

    if [[ "${FORCE_IMAGE_BUILD:-false}" != "true" ]] &&
       [[ -f "$COMPLETE_MARKER" && -s "$SYSTEM_IMG" && -s "$IMAGE_MANIFEST" && -s "$SYSTEM_IMG_SHA256" ]] &&
       [[ ! "$FS_COMPLETE_MARKER" -nt "$COMPLETE_MARKER" ]]; then
        if (cd "$IMAGE_DIR" && sha256sum -c "$(basename "$SYSTEM_IMG_SHA256")" >/dev/null 2>&1); then
            log "Verified existing system.img checksum."
            log "Skipping EROFS image build."
            return 0
        fi
        log "Existing system.img failed checksum verification; rebuilding."
    fi

    rm -f -- "$COMPLETE_MARKER" "$STAGING_IMG"

    log "Building unified EROFS system.img..."
    log "Source root: $MERGED_ROOT"
    log "Compression: $EROFS_COMPRESSION"
    log "Output: $SYSTEM_IMG"
    log "mkfs.erofs output logged to: $WORKSPACE/metadata/mkfs-erofs.log"

    if ! sudo mkfs.erofs \
        "-z${EROFS_COMPRESSION}" \
        "$STAGING_IMG" \
        "$MERGED_ROOT" >"$WORKSPACE/metadata/mkfs-erofs.log" 2>&1; then
        tail -n 50 "$WORKSPACE/metadata/mkfs-erofs.log" >&2 || true
        fail "mkfs.erofs failed. See $WORKSPACE/metadata/mkfs-erofs.log"
    fi

    sudo chown "$(id -u):$(id -g)" "$STAGING_IMG"

    log "Verifying built EROFS image..."
    verify_erofs_image "$STAGING_IMG"

    mv -f -- "$STAGING_IMG" "$SYSTEM_IMG"

    local img_size img_sha256
    img_size="$(stat -c '%s' "$SYSTEM_IMG")"
    img_sha256="$(sha256sum "$SYSTEM_IMG" | awk '{print $1}')"

    printf '%s  %s\n' "$img_sha256" "$(basename "$SYSTEM_IMG")" > "$SYSTEM_IMG_SHA256"

    {
        echo "NeptuneOS Image Manifest"
        echo "Device: $DEVICE_NAME ($DEVICE_CODENAME / $DEVICE_MODEL)"
        echo "Generated: $(date -u '+%Y-%m-%d %H:%M:%S UTC')"
        echo "Image: $(basename "$SYSTEM_IMG")"
        echo "Filesystem: $OUTPUT_FILESYSTEM"
        echo "Compression: $EROFS_COMPRESSION"
        echo "Size (bytes): $img_size"
        echo "SHA-256: $img_sha256"
        echo
        echo "Included partitions (unified into system.img):"
        for name in "${PARTITION_ORDER[@]}"; do
            local dest="${PARTITION_MAP[$name]}"
            [[ "$dest" == "." ]] && dest="(filesystem root)"
            printf '  - %-15s -> /%s\n' "$name" "$dest"
        done
    } > "$IMAGE_MANIFEST"

    touch "$COMPLETE_MARKER"

    log "Successfully built system.img ($img_size bytes, sha256: $img_sha256)"
}

main "$@"
