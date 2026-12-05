
#!/usr/bin/env bash
set -Eeuo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

source "$PROJECT_DIR/config/device.conf"
source "$PROJECT_DIR/config/partitions.conf"

OTA_ZIP="$WORKSPACE/downloads/coloros_ota.zip"

mkdir -p "$WORKSPACE/downloads" "$LOG_DIR" "$OUTPUT_DIR"

LOG_FILE="$LOG_DIR/build_$(date +%Y%m%d_%H%M%S).log"
exec > >(tee -a "$LOG_FILE") 2>&1

echo "========================================"
echo "       NeptuneOS Builder"
echo "========================================"
echo "Device: $DEVICE_NAME ($DEVICE_MODEL)"
echo "Codename: $DEVICE_CODENAME"
echo "Project: $PROJECT_DIR"
echo

if [[ ! -f "$OTA_ZIP" ]]; then
    echo "[BUILD] Downloading ColorOS OTA..."

    python3 "$PROJECT_DIR/engine/downloader.py" \
        --url "$OTA_URL" \
        --output "$OTA_ZIP"
else
    echo "[BUILD] Existing OTA archive found."
    echo "[BUILD] Skipping download."
fi

echo
echo "[BUILD] OTA download stage completed."

echo
echo "[BUILD] Starting payload extraction..."

bash "$PROJECT_DIR/engine/payload.sh"

echo
echo "[BUILD] Payload stage completed."

echo "Start Partition Merge."
bash "$PROJECT_DIR/engine/partition_manager.sh"

echo "[BUILD] Starting Patch Engine..."

bash "$PROJECT_DIR/engine/patch_engine.sh"

echo "[BUILD] Patch Engine completed."
echo "This is not a complete Build Engine."
