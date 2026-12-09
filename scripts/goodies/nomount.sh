#!/bin/bash

# Export nomount variables
if [ -n "${NOMOUNT_COMMIT:-}" ]; then
    NOMOUNT_SETUP_URI="https://raw.githubusercontent.com/maxsteeel/nomount/$NOMOUNT_COMMIT/kernel/setup.sh"
    NOMOUNT_SETUP_TARGET="$NOMOUNT_COMMIT"
else
    NOMOUNT_SETUP_URI="https://raw.githubusercontent.com/maxsteeel/nomount/refs/heads/master/kernel/setup.sh"
    NOMOUNT_SETUP_TARGET="dev"
fi

# Setup nomount
cd $KERNEL_DIR
echo "-- NoMount: Running setup script..."
curl -LSs --fail --retry 3 -H "Authorization: Bearer $GITHUB_TOKEN" "$NOMOUNT_SETUP_URI" | bash -s "$NOMOUNT_SETUP_TARGET" &> /dev/null || { echo "-- Fatal: NoMount setup script failed to download/run!"; exit 1; }
if [ -n "${NOMOUNT_COMMIT:-}" ]; then
    ACTUAL_NOMOUNT_COMMIT="$(git -C NoMount rev-parse HEAD)"
    [ "$ACTUAL_NOMOUNT_COMMIT" = "$NOMOUNT_COMMIT" ] || { echo "-- Fatal: NoMount commit mismatch: $ACTUAL_NOMOUNT_COMMIT"; exit 1; }
fi
echo "CONFIG_NOMOUNT=y" >> "$FINAL_DEFCONFIG"
cd ..