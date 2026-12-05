#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"

source "$PROJECT_DIR/config/device.conf"
source "$PROJECT_DIR/config/partitions.conf"
source "$PROJECT_DIR/config/merge.conf"
source "$SCRIPT_DIR/common.sh"

TREE_DIR="${TREE_DIR:-$MERGED_ROOT}"
COMMON_PATCH_DIR="$PROJECT_DIR/patches/common"
DEVICE_PATCH_DIR="$PROJECT_DIR/patches/$DEVICE_CODENAME"

export PROJECT_DIR WORKSPACE TREE_DIR MERGED_ROOT
export DEVICE_NAME DEVICE_CODENAME DEVICE_MODEL

log() {
    echo "[PATCH] $*"
}

APPLIED_PATCHES=0

read_selinux_xattr() {
    local path="$1"
    sudo getfattr -h -n security.selinux --only-values "$path" 2>/dev/null | tr -d '\0' || true
}

resolve_selinux_for_target() {
    local target="$1"
    local ctx=""
    local parent sibling ext

    # 1. Existing target file/dir/symlink
    if [[ -e "$target" || -L "$target" ]]; then
        ctx="$(read_selinux_xattr "$target")"
        if [[ -n "$ctx" ]]; then
            printf '%s\n' "$ctx"
            return 0
        fi
    fi

    # 2. Sibling file in same directory (prefer matching extension)
    parent="$(dirname "$target")"
    if [[ -d "$parent" ]]; then
        ext="${target##*.}"
        if [[ "$ext" != "$target" && -n "$ext" ]]; then
            sibling="$(sudo find "$parent" -maxdepth 1 -type f -name "*.$ext" -print -quit)"
            if [[ -n "$sibling" ]]; then
                ctx="$(read_selinux_xattr "$sibling")"
                if [[ -n "$ctx" ]]; then
                    printf '%s\n' "$ctx"
                    return 0
                fi
            fi
        fi

        sibling="$(sudo find "$parent" -maxdepth 1 -type f -print -quit)"
        if [[ -n "$sibling" ]]; then
            ctx="$(read_selinux_xattr "$sibling")"
            if [[ -n "$ctx" ]]; then
                printf '%s\n' "$ctx"
                return 0
            fi
        fi

        if [[ "$parent" == "$TREE_DIR" && -d "$TREE_DIR/system" ]]; then
            ctx="$(read_selinux_xattr "$TREE_DIR/system")"
            if [[ -n "$ctx" ]]; then
                printf '%s\n' "$ctx"
                return 0
            fi
        fi

        sibling="$(sudo find "$parent" -mindepth 1 -maxdepth 1 -print -quit)"
        if [[ -n "$sibling" ]]; then
            ctx="$(read_selinux_xattr "$sibling")"
            if [[ -n "$ctx" ]]; then
                printf '%s\n' "$ctx"
                return 0
            fi
        fi
    fi

    # 3. Walk up parent directories within TREE_DIR
    local cur="$parent"
    while [[ "$cur" == "$TREE_DIR"/* ]]; do
        if [[ -d "$cur" ]]; then
            ctx="$(read_selinux_xattr "$cur")"
            if [[ -n "$ctx" ]]; then
                printf '%s\n' "$ctx"
                return 0
            fi
        fi
        cur="$(dirname "$cur")"
    done

    return 1
}

resolve_overlay_target() {
    local rel="$1"
    local cur="$TREE_DIR"
    local part link_val resolved
    local IFS='/'

    for part in $rel; do
        [[ -n "$part" ]] || continue
        cur="$cur/$part"

        # Follow symlinks within the Android root (including absolute symlinks like /system/etc)
        local hops=0
        while [[ -L "$cur" ]] && (( hops < 8 )); do
            link_val="$(readlink "$cur")"
            if [[ "$link_val" == /* ]]; then
                if [[ -e "$TREE_DIR/system$link_val" ]]; then
                    cur="$TREE_DIR/system$link_val"
                else
                    cur="$TREE_DIR$link_val"
                fi
            else
                resolved="$(dirname "$cur")/$link_val"
                cur="$resolved"
            fi
            hops=$((hops + 1))
        done
    done

    printf '%s\n' "$cur"
}

apply_overlay_directory() {
    local overlay_dir="$1"
    local rel src target ctx mode link_target
    local items=()

    [[ -d "$overlay_dir" ]] || return 0

    mapfile -d '' -t items < <(
        find "$overlay_dir" -mindepth 1 -print0 | sort -z
    )

    if (( ${#items[@]} == 0 )); then
        return 0
    fi

    command -v getfattr >/dev/null 2>&1 ||
        neptune_die "getfattr is required to apply overlay patches (install attr)."
    command -v setfattr >/dev/null 2>&1 ||
        neptune_die "setfattr is required to apply overlay patches (install attr)."

    log "Applying overlay directory: ${overlay_dir#"$PROJECT_DIR"/}"

    for src in "${items[@]}"; do
        rel="${src#"$overlay_dir"/}"

        if [[ -d "$src" && ! -L "$src" ]]; then
            target="$(resolve_overlay_target "$rel")"
            if [[ ! -d "$target" ]]; then
                ctx="$(resolve_selinux_for_target "$target")" ||
                    neptune_die "Cannot determine security.selinux context for new directory: /$rel"
                sudo install -d -o 0 -g 0 -m 0755 "$target"
                sudo setfattr -n security.selinux -v "$ctx" "$target"
                log "Overlay mkdir: /$rel ($ctx)"
            fi
        elif [[ -L "$src" ]]; then
            target="$(resolve_overlay_target "$(dirname "$rel")")/$(basename "$rel")"
            [[ "$rel" != */* ]] && target="$TREE_DIR/$rel"
            ctx="$(resolve_selinux_for_target "$target")" ||
                neptune_die "Cannot determine security.selinux context for symlink: /$rel"
            link_target="$(readlink "$src")"
            sudo ln -sfn "$link_target" "$target"
            sudo chown -h 0:0 "$target"
            sudo setfattr -h -n security.selinux -v "$ctx" "$target"
            log "Overlay symlink: /$rel -> $link_target ($ctx)"
            APPLIED_PATCHES=$((APPLIED_PATCHES + 1))
        elif [[ -f "$src" ]]; then
            target="$(resolve_overlay_target "$(dirname "$rel")")/$(basename "$rel")"
            [[ "$rel" != */* ]] && target="$TREE_DIR/$rel"
            ctx="$(resolve_selinux_for_target "$target")" ||
                neptune_die "Cannot determine security.selinux context for file: /$rel"
            mode="0644"
            [[ -x "$src" ]] && mode="0755"
            sudo install -o 0 -g 0 -m "$mode" "$src" "$target"
            sudo setfattr -n security.selinux -v "$ctx" "$target"
            log "Overlay file: /$rel ($mode, $ctx)"
            APPLIED_PATCHES=$((APPLIED_PATCHES + 1))
        fi
    done
}

run_patch_directory() {
    local directory="$1"
    local patch

    [[ -d "$directory" ]] || return 0

    apply_overlay_directory "$directory/overlay"

    local patches=()
    mapfile -d '' -t patches < <(
        find "$directory" -maxdepth 1 -type f -name '*.sh' -print0 |
            sort -z
    )

    if (( ${#patches[@]} == 0 )); then
        log "No patch scripts found in: ${directory#"$PROJECT_DIR"/}"
        return 0
    fi

    for patch in "${patches[@]}"; do
        log "Applying: ${patch#"$PROJECT_DIR"/}"

        if (
            source "$patch"
        ); then
            log "SUCCESS: $(basename "$patch")"
            APPLIED_PATCHES=$((APPLIED_PATCHES + 1))
        else
            log "FAILED: $(basename "$patch")"
            exit 1
        fi
    done
}

log "NeptuneOS Patch Engine"
log "Device: $DEVICE_CODENAME"
log "Merged root: $TREE_DIR"

[[ -d "$TREE_DIR" ]] ||
    neptune_die "Merged root directory is missing: $TREE_DIR"

log "Checking common patches..."
run_patch_directory "$COMMON_PATCH_DIR"

log "Checking device-specific patches..."
run_patch_directory "$DEVICE_PATCH_DIR"

if (( APPLIED_PATCHES == 0 )); then
    log "No patches or overlays were found. Patch stage skipped."
else
    log "Applied $APPLIED_PATCHES patch/overlay item(s) successfully."
fi
