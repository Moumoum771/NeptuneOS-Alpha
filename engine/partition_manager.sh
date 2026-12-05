#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

source "$PROJECT_DIR/config/device.conf"
source "$PROJECT_DIR/config/partitions.conf"
source "$PROJECT_DIR/config/merge.conf"
source "$PROJECT_DIR/engine/common.sh"

PARTITION_DIR="$WORKSPACE/partitions"
MOUNT_DIR="${MOUNT_DIR:-$WORKSPACE/mounts}"
RAW_IMAGE_DIR="${RAW_IMAGE_DIR:-$WORKSPACE/raw_images}"
MANIFEST="$WORKSPACE/partition-merge-manifest.txt"
MERGE_MARKER="$WORKSPACE/trees/.neptune-merge-complete"

mkdir -p "$PARTITION_DIR" "$MOUNT_DIR" "$RAW_IMAGE_DIR"
mkdir -p "$MERGED_ROOT"

neptune_log() {
    echo "[PARTITIONS] $*"
}

die() {
    echo "[PARTITIONS] ERROR: $*" >&2
    exit 1
}

cleanup_mounts() {
    local mountpoint

    while IFS= read -r mountpoint; do
        [[ -n "$mountpoint" ]] || continue
        sudo umount "$mountpoint" 2>/dev/null || true
    done < <(find "$MOUNT_DIR" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | sort -r)
}

trap cleanup_mounts EXIT

require_tools() {
    local tool

    for tool in mount umount blkid rsync find sort cmp sha256sum getfattr setfattr tree; do
        command -v "$tool" >/dev/null 2>&1 ||
            die "Required tool missing: $tool"
    done
}

find_partition_image() {
    local name="$1"
    local candidate

    for candidate in \
        "$PARTITION_DIR/$name.img" \
        "$PARTITION_DIR/$name.raw" \
        "$PARTITION_DIR/$name"
    do
        if [[ -f "$candidate" ]]; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done

    return 1
}

is_android_sparse() {
    local image="$1"
    local magic

    magic="$(od -An -tx1 -N4 "$image" | tr -d ' \n')"
    [[ "$magic" == "3aff26ed" ]]
}

prepare_image() {
    local image="$1"
    local name="$2"
    local raw_image="$image"

    if is_android_sparse "$image"; then
        command -v simg2img >/dev/null 2>&1 ||
            die "simg2img is required for sparse image: $image"

        raw_image="$RAW_IMAGE_DIR/$name.raw"

        if [[ ! -s "$raw_image" || "$image" -nt "$raw_image" ]]; then
            neptune_log "Converting Android sparse image: $name"
            simg2img "$image" "$raw_image"
        fi
    fi

    printf '%s\n' "$raw_image"
}

detect_filesystem() {
    local image="$1"
    local filesystem

    filesystem="$(sudo blkid -p -o value -s TYPE "$image" 2>/dev/null || true)"

    [[ -n "$filesystem" ]] || return 1

    printf '%s\n' "$filesystem"
}

check_filesystem() {
    local filesystem="$1"
    local supported

    for supported in "${SUPPORTED_FILESYSTEMS[@]}"; do
        [[ "$filesystem" == "$supported" ]] && return 0
    done

    return 1
}

# Check for files that already exist in the destination.
# Identical files are allowed. Different files cause a hard failure.
check_conflicts() {
    local source="$1"
    local destination="$2"

    if ! sudo bash -s -- "$source" "$destination" <<'ROOT'
set -Eeuo pipefail

source_dir="$1"
destination_dir="$2"
conflicts=0

while IFS= read -r -d '' source_file; do
    relative="${source_file#"$source_dir"/}"
    destination_file="$destination_dir/$relative"

    if [[ -e "$destination_file" || -L "$destination_file" ]]; then
        if [[ -L "$source_file" || -L "$destination_file" ]]; then
            if [[ ! -L "$source_file" || ! -L "$destination_file" ]] ||
               [[ "$(readlink "$source_file")" != "$(readlink "$destination_file")" ]]; then
                echo "[PARTITIONS] CONFLICT: $relative"
                conflicts=$((conflicts + 1))
            fi

        elif [[ -f "$source_file" && -f "$destination_file" ]]; then
            if ! cmp -s "$source_file" "$destination_file"; then
                echo "[PARTITIONS] CONFLICT: $relative"
                conflicts=$((conflicts + 1))
            fi

        elif [[ -d "$source_file" && -d "$destination_file" ]]; then
            :

        else
            echo "[PARTITIONS] CONFLICT: incompatible types at $relative"
            conflicts=$((conflicts + 1))
        fi
    fi
done < <(find "$source_dir" -mindepth 1 -print0)

if (( conflicts > 0 )); then
    echo "[PARTITIONS] Found $conflicts conflicts."
    exit 1
fi

echo "[PARTITIONS] No conflicts found."
ROOT
    then
        die "Partition merge conflict check failed: $source"
    fi
}
extract_partition() {
    local name="$1"
    local destination_relative="$2"

    local image
    local raw_image
    local filesystem
    local mountpoint
    local destination

    image="$(find_partition_image "$name")" ||
        die "Missing required partition image: $name"

    neptune_log "Processing $name"

    raw_image="$(prepare_image "$image" "$name")"

    filesystem="$(detect_filesystem "$raw_image")" ||
        die "Cannot identify filesystem in $name"

    if ! check_filesystem "$filesystem"; then
        die "Unsupported filesystem '$filesystem' in $name"
    fi

    neptune_log "$name filesystem: $filesystem"

    mountpoint="$MOUNT_DIR/$name"
    destination="$MERGED_ROOT"
    [[ "$destination_relative" == "." ]] || destination="$MERGED_ROOT/$destination_relative"

    local display_dest="/$destination_relative"
    [[ "$destination_relative" == "." ]] && display_dest="/"

    if [[ "$destination_relative" != "." ]] &&
       { [[ -L "$destination" ]] || { [[ -e "$destination" ]] && [[ ! -d "$destination" ]]; }; }; then
        neptune_log "Replacing existing non-directory at $display_dest with directory for $name"
        sudo rm -rf -- "$destination"
    fi

    sudo mkdir -p "$mountpoint"
    sudo mkdir -p "$destination"

    case "$filesystem" in
        erofs)
            sudo mount -t erofs -o loop,ro "$raw_image" "$mountpoint"
            ;;
        ext4)
            sudo mount -t ext4 -o loop,ro,noload "$raw_image" "$mountpoint"
            ;;
        f2fs)
            sudo mount -t f2fs -o loop,ro "$raw_image" "$mountpoint"
            ;;
    esac

    neptune_log "Checking merge conflicts for $name"
    check_conflicts "$mountpoint" "$destination"

    neptune_log "Copying $name -> $display_dest"

    # Merge is additive: conflicts are rejected above, and the destination is
    # either the freshly-wiped root or a newly-created partition directory.
    # Never pass --delete here; it could remove content merged by an earlier
    # partition.
    sudo rsync \
        -aHAX \
        --numeric-ids \
        "$mountpoint/" \
        "$destination/"

    # Inspect the ACTUAL copied destination.
    neptune_log "Inspecting extracted destination: $display_dest"

    local has_files
    has_files="$(sudo find "$destination" -mindepth 1 -print -quit)"

    if [[ -n "$has_files" ]]; then
        neptune_log "Extracted partition contains data:"
        sudo tree -L 2 -a "$destination" | sed -n '1,60p'
    else
        die "Destination is empty after extracting $name"
    fi

    sudo umount "$mountpoint"

    neptune_log "Finished $name"
}

write_manifest() {
    {
        echo "NeptuneOS Partition Merge Manifest"
        echo "Device: $DEVICE_CODENAME"
        echo "Generated: $(date -u '+%Y-%m-%d %H:%M:%S UTC')"
        echo
        echo "Partition mappings:"

        for name in "${PARTITION_ORDER[@]}"; do
            local dest="${PARTITION_MAP[$name]}"
            [[ "$dest" == "." ]] && dest="(filesystem root)"
            printf '%-20s -> /%s\n' "$name" "$dest"
        done

        echo
        echo "Extracted files:"

        sudo find "$MERGED_ROOT" \
            -mindepth 1 \
            -printf '%y %p\n' |
            sort

    } > "$MANIFEST"
}
ensure_root_symlinks() {
    local part link_path expected_target current_target ctx ref

    for part in system_ext product; do
        link_path="$MERGED_ROOT/$part"
        expected_target="/system/$part"

        if [[ -L "$link_path" ]]; then
            current_target="$(readlink "$link_path")"
            if [[ "$current_target" == "$expected_target" ]]; then
                continue
            fi
        fi

        ctx=""
        if [[ -e "$link_path" || -L "$link_path" ]]; then
            ctx="$(sudo getfattr -h -n security.selinux --only-values "$link_path" 2>/dev/null | tr -d '\0' || true)"
        fi
        if [[ -z "$ctx" ]]; then
            for ref in "$MERGED_ROOT/etc" "$MERGED_ROOT/bin" "$MERGED_ROOT/sdcard"; do
                if [[ -L "$ref" ]]; then
                    ctx="$(sudo getfattr -h -n security.selinux --only-values "$ref" 2>/dev/null | tr -d '\0' || true)"
                    [[ -n "$ctx" ]] && break
                fi
            done
        fi
        [[ -n "$ctx" ]] || ctx="u:object_r:rootfs:s0"

        if [[ -d "$link_path" && ! -L "$link_path" ]]; then
            local has_files
            has_files="$(sudo find "$link_path" -mindepth 1 -print -quit)"
            [[ -z "$has_files" ]] ||
                die "Cannot replace non-empty directory /$part with symlink -> $expected_target"
            sudo rmdir "$link_path"
        fi

        neptune_log "Creating root symlink: /$part -> $expected_target ($ctx)"
        sudo ln -sfn "$expected_target" "$link_path"
        sudo chown -h 0:0 "$link_path"
        sudo setfattr -h -n security.selinux -v "$ctx" "$link_path"
    done
}

verify_merged_destinations() {
    local name destination_relative destination has_files

    for name in "${PARTITION_ORDER[@]}"; do
        destination_relative="${PARTITION_MAP[$name]:-}"
        [[ -n "$destination_relative" ]] ||
            die "No destination configured for $name"

        destination="$MERGED_ROOT/$destination_relative"
        [[ -d "$destination" ]] || return 1

        has_files="$(sudo find "$destination" -mindepth 1 -print -quit)"
        [[ -n "$has_files" ]] || return 1
    done
}

main() {
    require_tools

    [[ -d "$PARTITION_DIR" ]] ||
        die "Partition directory does not exist: $PARTITION_DIR"

    if [[ "${FORCE_MERGE:-false}" != "true" ]] &&
       [[ -f "$MERGE_MARKER" && -s "$MANIFEST" ]] &&
       [[ ! "$PARTITION_DIR/.neptune-extraction-complete" -nt "$MERGE_MARKER" ]] &&
       verify_merged_destinations; then
        neptune_log "Verified existing partition merge at $MERGED_ROOT"
        neptune_log "Skipping partition merge."
        return 0
    fi

    neptune_log "Starting partition merge"
    neptune_log "Source: $PARTITION_DIR"
    neptune_log "Destination: $MERGED_ROOT"

    # Start with a clean output tree. Never delete source partition images.
    rm -f -- "$MERGE_MARKER"
    if [[ -d "$MERGED_ROOT" ]]; then
        sudo rm -rf -- "$MERGED_ROOT"
    fi

    mkdir -p "$MERGED_ROOT"
    # mkfs.erofs derives the image root inode from this directory, so it must be
    # owned by root just like every other entry in the Android root.
    sudo chown 0:0 "$MERGED_ROOT"
    sudo chmod 0755 "$MERGED_ROOT"

    for name in "${PARTITION_ORDER[@]}"; do
        destination="${PARTITION_MAP[$name]:-}"
        [[ -n "$destination" ]] ||
            die "No destination configured for $name"

        extract_partition "$name" "$destination"
    done

    ensure_root_symlinks

    verify_merged_destinations ||
        die "Merged destination verification failed"

    write_manifest
    touch "$MERGE_MARKER"

    neptune_log "Partition merge completed successfully"
    neptune_log "Final filesystem root: $MERGED_ROOT"
    neptune_log "Manifest: $MANIFEST"
}

main "$@"