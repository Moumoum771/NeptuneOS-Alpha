#!/usr/bin/env bash

# Shared helpers used by NeptuneOS build stages.

neptune_log() {
    echo "[NEPTUNE] $*"
}

neptune_die() {
    echo "[ERROR] $*" >&2
    exit 1
}

# Resolve a partition directory safely.
patch_partition_root() {
    local partition="$1"
    local base="${TREE_DIR:-${MERGED_ROOT:?TREE_DIR or MERGED_ROOT is not set}}"
    local mapped root

    [[ "$partition" =~ ^[a-zA-Z0-9_]+$ ]] ||
        neptune_die "Invalid partition name: $partition"

    if declare -p PARTITION_MAP >/dev/null 2>&1 && [[ -n "${PARTITION_MAP[$partition]:-}" ]]; then
        mapped="${PARTITION_MAP[$partition]}"
        if [[ "$mapped" == "." && -d "$base" ]]; then
            printf '%s\n' "$base"
            return 0
        elif [[ -d "$base/$mapped" ]]; then
            printf '%s\n' "$base/$mapped"
            return 0
        fi
    fi

    root="$base/$partition"

    [[ -d "$root" ]] ||
        neptune_die "Partition tree does not exist: $root"

    printf '%s\n' "$root"
}

# Set an existing Android property without duplicating its key.
patch_set_prop() {
    local partition="$1"
    local relative_file="$2"
    local key="$3"
    local value="$4"
    local root file

    root="$(patch_partition_root "$partition")"
    file="$root/$relative_file"

    [[ "$relative_file" != /* && "$relative_file" != *".."* ]] ||
        neptune_die "Unsafe property path: $relative_file"

    [[ -f "$file" ]] ||
        neptune_die "Property file not found: $file"

    sudo python3 - "$file" "$key" "$value" <<'PY'
import os
import sys
import tempfile

path, key, value = sys.argv[1:4]

if not key or any(c in key for c in "\r\n="):
    raise SystemExit("Invalid property key")

if any(c in value for c in "\r\n"):
    raise SystemExit("Invalid property value")

with open(path, "r", encoding="utf-8", errors="surrogateescape") as f:
    lines = f.readlines()

replacement = f"{key}={value}\n"
result = []
found = False

for line in lines:
    if line.startswith(key + "="):
        if not found:
            result.append(replacement)
            found = True
    else:
        result.append(line)

if not found:
    result.append(replacement)

if result != lines:
    st = os.stat(path)
    xattrs = {}
    try:
        for name in os.listxattr(path, follow_symlinks=False):
            try:
                xattrs[name] = os.getxattr(path, name, follow_symlinks=False)
            except OSError:
                pass
    except OSError:
        pass

    fd, temp = tempfile.mkstemp(dir=os.path.dirname(path))
    try:
        with os.fdopen(fd, "w", encoding="utf-8",
                       errors="surrogateescape", newline="") as f:
            f.writelines(result)
        os.chmod(temp, st.st_mode)
        try:
            os.chown(temp, st.st_uid, st.st_gid)
        except OSError:
            pass
        # A plain temp-file swap would silently drop security.selinux and every
        # other xattr from the modified property file.
        for name, data in xattrs.items():
            try:
                os.setxattr(temp, name, data, follow_symlinks=False)
            except OSError as error:
                print(
                    f"[NEPTUNE] WARNING: could not restore xattr {name} "
                    f"on {path}: {error}",
                    file=sys.stderr,
                )
        os.replace(temp, path)
    except Exception:
        try:
            os.unlink(temp)
        except FileNotFoundError:
            pass
        raise
PY

    neptune_log "Updated $partition/$relative_file: $key"
}

# Remove a file or directory from a partition tree.
patch_remove() {
    local partition="$1"
    local relative_path="$2"
    local root target

    root="$(patch_partition_root "$partition")"
    target="$root/$relative_path"

    [[ "$relative_path" != /* && "$relative_path" != *".."* ]] ||
        neptune_die "Unsafe removal path: $relative_path"

    if [[ -e "$target" || -L "$target" ]]; then
        sudo rm -rf -- "$target"
        neptune_log "Removed $partition/$relative_path"
    else
        neptune_log "Already absent: $partition/$relative_path"
    fi
}

# Create a symlink inside a partition tree.
patch_symlink() {
    local partition="$1"
    local target="$2"
    local relative_link="$3"
    local root link ctx

    root="$(patch_partition_root "$partition")"
    link="$root/$relative_link"

    [[ "$relative_link" != /* && "$relative_link" != *".."* ]] ||
        neptune_die "Unsafe symlink path: $relative_link"

    sudo mkdir -p "$(dirname "$link")"

    if [[ -L "$link" && "$(readlink "$link")" == "$target" ]]; then
        neptune_log "Symlink already correct: $partition/$relative_link"
        return
    fi

    if [[ -e "$link" || -L "$link" ]]; then
        neptune_die "Refusing to overwrite existing path: $link"
    fi

    sudo ln -s -- "$target" "$link"
    sudo chown -h 0:0 "$link"

    # Filesystem preparation rejects entries without security.selinux, so a
    # newly-created symlink must get a context as well. Android generally
    # derives a link's label from its parent directory.
    ctx="$(sudo getfattr -h -n security.selinux --only-values "$(dirname "$link")" 2>/dev/null | tr -d '\0' || true)"
    [[ -n "$ctx" ]] || ctx="u:object_r:rootfs:s0"
    sudo setfattr -h -n security.selinux -v "$ctx" "$link"

    neptune_log "Created symlink: $partition/$relative_link -> $target"
}

# Change permissions on an existing path.
patch_chmod() {
    local partition="$1"
    local mode="$2"
    local relative_path="$3"
    local root target

    [[ "$mode" =~ ^[0-7]{3,4}$ ]] ||
        neptune_die "Invalid permission mode: $mode"

    root="$(patch_partition_root "$partition")"
    target="$root/$relative_path"

    [[ "$relative_path" != /* && "$relative_path" != *".."* ]] ||
        neptune_die "Unsafe chmod path: $relative_path"

    [[ -e "$target" || -L "$target" ]] ||
        neptune_die "Cannot chmod missing path: $target"

    sudo chmod "$mode" "$target"
    neptune_log "Changed mode to $mode: $partition/$relative_path"
}

# Assert that a required file exists.
patch_require_file() {
    local partition="$1"
    local relative_path="$2"
    local root

    root="$(patch_partition_root "$partition")"

    [[ -f "$root/$relative_path" ]] ||
        neptune_die "Required file missing: $partition/$relative_path"
}