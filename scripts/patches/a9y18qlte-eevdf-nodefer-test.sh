#!/bin/bash
set -e

cd "$KERNEL_DIR" || exit 1

echo "-- Keeping the same EEVDF source and base configuration..."
sed -i "s/printf '%s' -dirty/:/g" scripts/setlocalversion
sed -i 's/CONFIG_IKHEADERS=y/# CONFIG_IKHEADERS is not set/g' "$FINAL_DEFCONFIG"

cat >> "$FINAL_DEFCONFIG" <<'CONFIG_EOF'
CONFIG_LTO_CLANG=y
CONFIG_THINLTO=y
CONFIG_MODULE_REL_CRCS=y
CONFIG_SECURITY_SELINUX_DEVELOP=y
CONFIG_DM_CRYPT=y
CONFIG_DM_DEFAULT_KEY=y
CONFIG_DM_SNAPSHOT=y
CONFIG_DM_UEVENT=y
CONFIG_DM_VERITY=y
CONFIG_DM_VERITY_FEC=y
CONFIG_DM_BOW=y
CONFIG_EOF

echo "-- Disabling only EEVDF delayed dequeue for the controlled boot test..."
grep -q 'SCHED_FEAT(DELAY_DEQUEUE, true)' kernel/sched/features.h
sed -i 's/SCHED_FEAT(DELAY_DEQUEUE, true)/SCHED_FEAT(DELAY_DEQUEUE, false)/' kernel/sched/features.h

echo "-- Verifying diagnostic delta..."
grep -q 'SCHED_FEAT(DELAY_DEQUEUE, false)' kernel/sched/features.h
grep -q 'SCHED_FEAT(DELAY_ZERO, true)' kernel/sched/features.h

cd ..
