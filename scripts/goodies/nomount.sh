#!/bin/bash

# Export nomount variables
NOMOUNT_SETUP_URI="https://raw.githubusercontent.com/maxsteeel/nomount/b0da62e03fe88b01d96f392d8905e4d3e289cccd/kernel/setup.sh"

# Setup nomount
cd $KERNEL_DIR
echo "-- NoMount: Running setup script..."
curl -LSs --fail --retry 3 -H "Authorization: Bearer $GITHUB_TOKEN" "$NOMOUNT_SETUP_URI" | bash -s "$NOMOUNT_COMMIT" &> /dev/null || { echo "-- Fatal: NoMount setup script failed to download/run!"; exit 1; }
ACTUAL_NOMOUNT_COMMIT="$(git -C NoMount rev-parse HEAD)"
[ "$ACTUAL_NOMOUNT_COMMIT" = "$NOMOUNT_COMMIT" ] || { echo "-- Fatal: NoMount commit mismatch: $ACTUAL_NOMOUNT_COMMIT"; exit 1; }
echo "CONFIG_NOMOUNT=y" >> "$FINAL_DEFCONFIG"
cd ..