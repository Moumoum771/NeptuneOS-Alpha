#!/bin/bash
#
# fix_android_perms.sh
#
# Walks an extracted Android system/vendor/product partition tree and
# (re)sets permissions to match what Android expects, based on file type:
#
#   - directories                         -> 755
#   - ELF executables (bin/, xbin/, etc.)  -> 755
#   - shared libraries (*.so)              -> 644  (loaded via dlopen/linker, not exec'd directly)
#   - scripts with a shebang (#!...)       -> 755
#   - regular data files (default)         -> 644
#
# This does NOT touch SELinux contexts/capabilities/symlinks' targets,
# only POSIX permission bits, since that's what matters for `fsck.erofs`
# repacking that doesn't otherwise carry over Android's fs_config metadata.
#
# Usage:
#   ./fix_android_perms.sh /path/to/extracted/system
#
# Example:
#   ./fix_android_perms.sh ~/system_extract
#
set -euo pipefail

if [ $# -ne 1 ]; then
    echo "Usage: $0 <path-to-extracted-partition-root>" >&2
    exit 1
fi

ROOT="$1"

if [ ! -d "$ROOT" ]; then
    echo "Error: '$ROOT' is not a directory" >&2
    exit 1
fi

echo "Fixing permissions under: $ROOT"
echo

DIR_COUNT=0
EXEC_COUNT=0
LIB_COUNT=0
SCRIPT_COUNT=0
DATA_COUNT=0

# --- 1. Directories: always 755 ---
while IFS= read -r -d '' d; do
    chmod 755 "$d"
    DIR_COUNT=$((DIR_COUNT + 1))
done < <(find "$ROOT" -type d -print0)

# --- 2. Regular files: classify and chmod ---
while IFS= read -r -d '' f; do
    # Skip symlinks (find -type f already excludes them, but be safe)
    [ -L "$f" ] && continue

    rel="${f#"$ROOT"/}"

    # Shared libraries: 644, not directly executed
    if [[ "$f" == *.so || "$f" == *.so.* ]]; then
        chmod 644 "$f"
        LIB_COUNT=$((LIB_COUNT + 1))
        continue
    fi

    # Peek at the first 4 bytes as hex (one subprocess chain, NUL-safe —
    # od/tr only ever emit printable hex text, never raw bytes, so this
    # never trips "command substitution: ignored null byte in input").
    header=$(head -c 4 "$f" 2>/dev/null | od -An -tx1 | tr -d ' \n')
    # First 2 bytes as hex, for the shebang check: "23" "21" = '#' '!'
    shebang_hex="${header:0:4}"

    if [ "$header" = "7f454c46" ]; then
        # ELF binary -> executable
        chmod 755 "$f"
        EXEC_COUNT=$((EXEC_COUNT + 1))
    elif [ "$shebang_hex" = "2321" ]; then
        # Script with shebang (#!) -> executable
        chmod 755 "$f"
        SCRIPT_COUNT=$((SCRIPT_COUNT + 1))
    elif [[ "$rel" == bin/* || "$rel" == */bin/* \
         || "$rel" == xbin/* || "$rel" == */xbin/* \
         || "$rel" == */bin || "$rel" == */xbin ]]; then
        # Anything living in a bin/xbin dir that wasn't caught above
        # (e.g. stripped/odd-format binaries) - still treat as executable
        chmod 755 "$f"
        EXEC_COUNT=$((EXEC_COUNT + 1))
    else
        # Everything else: regular data file
        chmod 644 "$f"
        DATA_COUNT=$((DATA_COUNT + 1))
    fi
done < <(find "$ROOT" -type f -print0)

echo "Done."
echo "  Directories set to 755:      $DIR_COUNT"
echo "  ELF/bin executables set 755: $EXEC_COUNT"
echo "  Shebang scripts set 755:     $SCRIPT_COUNT"
echo "  Shared libs (.so) set 644:   $LIB_COUNT"
echo "  Other data files set 644:    $DATA_COUNT"
echo
echo "Note: this only fixes POSIX permission bits, not SELinux contexts"
echo "or Android capabilities (file_contexts / fs_config). If your repack"
echo "tool needs those separately, apply them after this step."
