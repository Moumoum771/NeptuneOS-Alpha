#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"

source "$PROJECT_DIR/config/device.conf"
source "$PROJECT_DIR/config/partitions.conf"
source "$PROJECT_DIR/config/merge.conf"
source "$SCRIPT_DIR/common.sh"

METADATA_DIR="$WORKSPACE/metadata"
INVENTORY_FILE="$METADATA_DIR/filesystem-inventory.tsv"
SELINUX_SOURCES_FILE="$METADATA_DIR/selinux-sources.txt"
FS_MANIFEST="$METADATA_DIR/filesystem-manifest.txt"
FS_CHECKSUMS="$METADATA_DIR/filesystem-checksums.sha256"
COMPLETE_MARKER="$METADATA_DIR/.neptune-filesystem-complete"
MERGE_MARKER="$WORKSPACE/trees/.neptune-merge-complete"

log() {
    echo "[FILESYSTEM] $*"
}

fail() {
    echo "[FILESYSTEM] ERROR: $*" >&2
    exit 1
}

verify_merged_structure() {
    local name dest_rel dest_path has_files

    [[ -d "$MERGED_ROOT" ]] ||
        fail "Merged root directory does not exist: $MERGED_ROOT"

    for name in "${PARTITION_ORDER[@]}"; do
        dest_rel="${PARTITION_MAP[$name]:-}"
        [[ -n "$dest_rel" ]] ||
            fail "No destination configured for partition: $name"

        dest_path="$MERGED_ROOT/$dest_rel"
        [[ -d "$dest_path" ]] ||
            fail "Expected partition destination missing: /$dest_rel ($dest_path)"

        has_files="$(sudo find "$dest_path" -mindepth 1 -print -quit)"
        [[ -n "$has_files" ]] ||
            fail "Expected partition destination is empty: /$dest_rel"
    done

    # Verify system/ directory exists inside ROOT/
    [[ -d "$MERGED_ROOT/system" && ! -L "$MERGED_ROOT/system" ]] ||
        fail "Invalid layout: system directory missing at ROOT/system"
    has_files="$(sudo find "$MERGED_ROOT/system" -mindepth 1 -print -quit)"
    [[ -n "$has_files" ]] ||
        fail "Invalid layout: ROOT/system is empty"

    # Verify no my_* partition contents were accidentally merged inside ROOT/system/
    # (empty mountpoint directories or symlinks from the original system.img are allowed)
    local unexpected nested_files
    for name in "${PARTITION_ORDER[@]}"; do
        if [[ "$name" == my_* && -d "$MERGED_ROOT/system/$name" && ! -L "$MERGED_ROOT/system/$name" ]]; then
            nested_files="$(sudo find "$MERGED_ROOT/system/$name" -mindepth 1 -print -quit)"
            if [[ -n "$nested_files" ]]; then
                fail "Invalid layout: non-empty $name found inside ROOT/system/ (must be directly under ROOT/)"
            fi
        fi
    done

    # Verify system_ext and product contents are inside ROOT/system/, not directly at ROOT/
    # (symlinks or empty mountpoint directories from the original system.img are allowed)
    for unexpected in system_ext product; do
        if [[ -d "$MERGED_ROOT/$unexpected" && ! -L "$MERGED_ROOT/$unexpected" ]]; then
            nested_files="$(sudo find "$MERGED_ROOT/$unexpected" -mindepth 1 -print -quit)"
            if [[ -n "$nested_files" ]]; then
                fail "Invalid layout: non-empty $unexpected found at ROOT/ (must be under ROOT/system/)"
            fi
        elif [[ -f "$MERGED_ROOT/$unexpected" ]]; then
            fail "Invalid layout: file $unexpected found at ROOT/ (must be a directory under ROOT/system/)"
        fi
    done
}

locate_selinux_and_fs_config() {
    log "Locating SELinux file_contexts and fs_config files (excluding .map files)..."

    sudo python3 - "$MERGED_ROOT" "$SELINUX_SOURCES_FILE" <<'PY'
import os
import sys

root_dir, out_path = sys.argv[1:3]

file_contexts = []
fs_configs = []

for dirpath, dirnames, filenames in os.walk(root_dir, followlinks=False):
    for fname in filenames:
        if fname.endswith(".map"):
            continue
        full = os.path.join(dirpath, fname)
        rel = os.path.relpath(full, root_dir)
        lower = fname.lower()
        if "file_contexts" in lower and ("selinux" in rel.lower() or "etc" in rel.lower()):
            file_contexts.append(rel)
        elif "fs_config" in lower:
            fs_configs.append(rel)

file_contexts.sort()
fs_configs.sort()

with open(out_path, "w", encoding="utf-8") as f:
    f.write("# SELinux file_contexts files\n")
    for p in file_contexts:
        f.write(f"file_contexts\t{p}\n")
    f.write("# fs_config files\n")
    for p in fs_configs:
        f.write(f"fs_config\t{p}\n")

print(f"[FILESYSTEM] Found {len(file_contexts)} file_contexts file(s) and {len(fs_configs)} fs_config file(s).")

if not file_contexts:
    print("[FILESYSTEM] ERROR: No SELinux file_contexts files found in merged root.", file=sys.stderr)
    sys.exit(1)
PY
}

generate_inventory_and_verify_xattrs() {
    log "Scanning merged filesystem inventory and verifying SELinux xattrs..."

    sudo python3 - "$MERGED_ROOT" "$INVENTORY_FILE" "$FS_MANIFEST" \
        "$DEVICE_CODENAME" "$OUTPUT_FILESYSTEM" "$EROFS_COMPRESSION" <<'PY'
import os
import stat
import sys

(
    root_dir,
    inventory_path,
    manifest_path,
    codename,
    out_fs,
    compression,
) = sys.argv[1:7]

counts = {"file": 0, "dir": 0, "symlink": 0, "other": 0}
total_bytes = 0
missing_selinux = []
entries = []

def file_type_char(mode):
    if stat.S_ISREG(mode):
        return "f", "file"
    if stat.S_ISDIR(mode):
        return "d", "dir"
    if stat.S_ISLNK(mode):
        return "l", "symlink"
    return "o", "other"

for dirpath, dirnames, filenames in os.walk(root_dir, topdown=True, followlinks=False):
    dirnames.sort()
    filenames.sort()

    for name in dirnames + filenames:
        full = os.path.join(dirpath, name)
        rel = "/" + os.path.relpath(full, root_dir).replace(os.sep, "/")
        st = os.lstat(full)
        tchar, tkey = file_type_char(st.st_mode)
        counts[tkey] += 1
        if tkey == "file":
            total_bytes += st.st_size

        mode_oct = f"{stat.S_IMODE(st.st_mode):04o}"
        target = ""
        if tkey == "symlink":
            target = os.readlink(full)

        try:
            raw_ctx = os.getxattr(full, b"security.selinux", follow_symlinks=False)
            selinux_ctx = raw_ctx.rstrip(b"\x00").decode("utf-8", errors="replace")
        except OSError:
            selinux_ctx = ""

        if not selinux_ctx:
            missing_selinux.append(rel)

        entries.append(
            f"{tchar}\t{st.st_uid}\t{st.st_gid}\t{mode_oct}\t{st.st_size}\t{selinux_ctx}\t{rel}\t{target}\n"
        )

with open(inventory_path, "w", encoding="utf-8") as inv:
    inv.write("type\tuid\tgid\tmode\tsize\tselinux\tpath\ttarget\n")
    inv.writelines(entries)

total_entries = sum(counts.values())
with open(manifest_path, "w", encoding="utf-8") as mf:
    mf.write("NeptuneOS Filesystem Preparation Manifest\n")
    mf.write(f"Device: {codename}\n")
    mf.write(f"Merged Root: {root_dir}\n")
    mf.write(f"Target Filesystem: {out_fs}\n")
    mf.write(f"Target Compression: {compression}\n")
    mf.write(f"Total entries: {total_entries}\n")
    mf.write(f"  Files: {counts['file']}\n")
    mf.write(f"  Directories: {counts['dir']}\n")
    mf.write(f"  Symlinks: {counts['symlink']}\n")
    mf.write(f"  Other: {counts['other']}\n")
    mf.write(f"Total regular file bytes: {total_bytes}\n")
    mf.write(f"Entries missing security.selinux xattr: {len(missing_selinux)}\n")

print(
    f"[FILESYSTEM] Inventory recorded: {total_entries} entries "
    f"({counts['file']} files, {counts['dir']} dirs, {counts['symlink']} symlinks), "
    f"{total_bytes / (1024**3):.2f} GiB"
)

if missing_selinux:
    print(
        f"[FILESYSTEM] ERROR: {len(missing_selinux)} entries are missing security.selinux xattr.",
        file=sys.stderr,
    )
    for sample in missing_selinux[:20]:
        print(f"  missing xattr: {sample}", file=sys.stderr)
    sys.exit(1)
PY
}

main() {
    command -v python3 >/dev/null 2>&1 || fail "python3 is required."
    command -v sha256sum >/dev/null 2>&1 || fail "sha256sum is required."

    mkdir -p "$METADATA_DIR"

    if [[ "${FORCE_FILESYSTEM:-false}" != "true" ]] &&
       [[ -f "$COMPLETE_MARKER" && -s "$INVENTORY_FILE" && -s "$SELINUX_SOURCES_FILE" && -s "$FS_MANIFEST" && -s "$FS_CHECKSUMS" ]] &&
       [[ ! -f "$MERGE_MARKER" || ! "$MERGE_MARKER" -nt "$COMPLETE_MARKER" ]]; then
        verify_merged_structure
        log "Verified existing filesystem preparation metadata."
        log "Skipping filesystem preparation."
        return 0
    fi

    rm -f -- "$COMPLETE_MARKER"

    log "Starting filesystem preparation..."
    verify_merged_structure
    locate_selinux_and_fs_config
    generate_inventory_and_verify_xattrs

    (
        cd "$METADATA_DIR"
        sha256sum \
            "$(basename "$INVENTORY_FILE")" \
            "$(basename "$SELINUX_SOURCES_FILE")" \
            "$(basename "$FS_MANIFEST")" \
            > "$FS_CHECKSUMS"
    )

    touch "$COMPLETE_MARKER"

    log "Filesystem preparation completed successfully."
    log "Inventory: $INVENTORY_FILE"
    log "SELinux sources: $SELINUX_SOURCES_FILE"
    log "Manifest: $FS_MANIFEST"
}

main "$@"
