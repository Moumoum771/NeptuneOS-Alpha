#!/system/bin/sh
firmware_path() {
    [ -w /sys/module/firmware_class/parameters/path ] || return 0
    [ -s /sys/module/firmware_class/parameters/path ] && return 0
    for f in /vendor/ueventd.rc /odm/ueventd.rc; do
        [ -f "$f" ] || continue
        set -- $(grep -m1 '^firmware_directories' "$f" 2>/dev/null)
        [ -n "$2" ] || continue
        echo "$2" > /sys/module/firmware_class/parameters/path 2>/dev/null \
            && echo "XGSI: firmware_class.path = $2" > /dev/kmsg
        return 0
    done
}

dev_only=0
[ "$1" = "dev-only" ] && dev_only=1

applied=0
skipped=0

apply_file() {
    [ -f "$1" ] || return 0
    while read -r a b c d e _rest; do
        case "$a" in
            ""|\#*) continue ;;
            /dev/*)
                [ -n "$d" ] || continue
                for node in $a; do
                    [ -e "$node" ] || { skipped=$((skipped + 1)); continue; }
                    chmod "$b" "$node" 2>/dev/null && chown "$c:$d" "$node" 2>/dev/null \
                        && applied=$((applied + 1)) || skipped=$((skipped + 1))
                done
                ;;
            /sys/*)
                [ "$dev_only" = 1 ] && continue
                [ -n "$e" ] || continue
                for dir in $a; do
                    [ -e "$dir/$b" ] || { skipped=$((skipped + 1)); continue; }
                    chmod "$c" "$dir/$b" 2>/dev/null && chown "$d:$e" "$dir/$b" 2>/dev/null \
                        && applied=$((applied + 1)) || skipped=$((skipped + 1))
                done
                ;;
        esac
    done < "$1"
}

firmware_path

for f in /vendor/ueventd.rc /odm/ueventd.rc; do
    apply_file "$f"
done

pass="full"
[ "$dev_only" = 1 ] && pass="dev-only"
echo "XGSI: ueventd rules ($pass) applied=$applied skipped=$skipped" > /dev/kmsg
