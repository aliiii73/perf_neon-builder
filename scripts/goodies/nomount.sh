#!/bin/bash

# Export nomount variables
NOMOUNT_SETUP_URI="https://raw.githubusercontent.com/maxsteeel/nomount/master/kernel/setup.sh"
# Let upstream setup select its latest tagged release.

# Setup nomount
cd $KERNEL_DIR
echo "-- NoMount: Running setup script..."
curl -fsSL --retry 3 "$NOMOUNT_SETUP_URI" | bash || { echo "-- Fatal: NoMount setup script failed to download/run!"; exit 1; }
echo "CONFIG_NOMOUNT=y" >> "$FINAL_DEFCONFIG"
cd ..