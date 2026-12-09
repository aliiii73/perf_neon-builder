#!/bin/bash

# Export Baseband Guard Variables
BBG_SETUP_URI="https://raw.githubusercontent.com/vc-teahouse/Baseband-guard/48d9fdea643bcb41d204541400e9d8656b97a54f/setup.sh"

# Setup BBG
cd "$KERNEL_DIR"
echo "-- Baseband Guard: Preparing pinned Baseband Guard source..."
if [ ! -d "Baseband-guard/.git" ]; then
    git clone --no-checkout https://github.com/vc-teahouse/Baseband-guard Baseband-guard || { echo "-- Fatal: BBG repository clone failed"; exit 1; }
fi
echo "-- Baseband Guard: Running pinned setup script..."
curl -LSs --fail --retry 3 -H "Authorization: Bearer $GITHUB_TOKEN" "$BBG_SETUP_URI" | bash -s "$BBG_COMMIT" &> /dev/null || { echo "-- Fatal: pinned BBG setup failed!"; exit 1; }
ACTUAL_BBG_COMMIT="$(git -C Baseband-guard rev-parse HEAD)"
[ "$ACTUAL_BBG_COMMIT" = "$BBG_COMMIT" ] || { echo "-- Fatal: BBG commit mismatch: $ACTUAL_BBG_COMMIT"; exit 1; }
echo "CONFIG_BBG=y" >> "$FINAL_DEFCONFIG"
sed -i 's|^REPO_LINK :=.*|REPO_LINK := https://github.com/vc-teahouse/Baseband-guard|' Baseband-guard/Makefile

# Hook LSM if available
if grep -q "#define DEFINE_LSM(lsm)" "include/linux/lsm_hooks.h" 2>/dev/null; then
    if grep -q "^CONFIG_LSM=" "$FINAL_DEFCONFIG"; then
        sed -i 's/^\(CONFIG_LSM=".*\)"/\1,baseband_guard"/' "$FINAL_DEFCONFIG"
        echo "-- Appended baseband_guard to existing CONFIG_LSM."
    else
        echo 'CONFIG_LSM="lockdown,yama,loadpin,safesetid,integrity,selinux,smack,tomoyo,apparmor,bpf,baseband_guard"' >> "$FINAL_DEFCONFIG"
        echo "-- Added default CONFIG_LSM with baseband_guard."
    fi
fi

# BBG Quirks
if grep -q "struct[[:space:]]\+task_security_struct[[:space:]]\+\*selinux_cred" "security/selinux/include/objsec.h" 2>/dev/null; then
    echo "-- Removing duplicate task_security_struct definition..."
    sed -i '/static inline struct task_security_struct \*selinux_cred/,/[[:space:]]*}/d' security/baseband-guard/tracing/tracing.c
fi
cd ..
