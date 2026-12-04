#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"

source "$PROJECT_DIR/config/device.conf"
source "$SCRIPT_DIR/common.sh"

TREE_DIR="${TREE_DIR:-$WORKSPACE/trees}"
COMMON_PATCH_DIR="$PROJECT_DIR/patches/common"
DEVICE_PATCH_DIR="$PROJECT_DIR/patches/$DEVICE_CODENAME"

mkdir -p "$TREE_DIR"

export PROJECT_DIR WORKSPACE TREE_DIR
export DEVICE_NAME DEVICE_CODENAME DEVICE_MODEL

log() {
    echo "[PATCH] $*"
}

run_patch_directory() {
    local directory="$1"
    local patch

    [[ -d "$directory" ]] || return 0

    local patches=()
    mapfile -d '' -t patches < <(
        find "$directory" -maxdepth 1 -type f -name '*.sh' -print0 |
            sort -z
    )

    for patch in "${patches[@]}"; do
        log "Applying: ${patch#"$PROJECT_DIR"/}"

        if (
            source "$patch"
        ); then
            log "SUCCESS: $(basename "$patch")"
        else
            log "FAILED: $(basename "$patch")"
            exit 1
        fi
    done
}

log "NeptuneOS Patch Engine"
log "Device: $DEVICE_CODENAME"
log "Partition trees: $TREE_DIR"

[[ -d "$TREE_DIR" ]] ||
    neptune_die "Partition tree directory is missing."

log "Applying common patches..."
run_patch_directory "$COMMON_PATCH_DIR"

log "Applying device-specific patches..."
run_patch_directory "$DEVICE_PATCH_DIR"

log "All patches completed successfully."