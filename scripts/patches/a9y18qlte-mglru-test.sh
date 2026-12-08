#!/bin/bash
# MGLRU backport for the Samsung SDM660 4.19 tree.
# The patch series is taken from a maintained SDM660 4.19 kernel, not SDM845.
set -euo pipefail

# Reuse tested EEVDF configuration (including LTO/ThinLTO).
source scripts/patches/a9y18qlte-eevdf-test.sh
cd "$KERNEL_DIR"

# This older ARM64 tree may not expose the helper required by MGLRU.
# Fall back to software aging; do not pretend hardware AF support exists.
python3 - <<'PY'
from pathlib import Path
p = Path("arch/arm64/include/asm/pgtable.h")
s = p.read_text()
if "arch_has_hw_pte_young" not in s:
    anchor = "extern int kern_addr_valid(unsigned long addr);"
    if anchor not in s:
        raise SystemExit("Cannot locate ARM64 pgtable fallback insertion point")
    s = s.replace(anchor, anchor + """

/* MGLRU fallback: use software accessed-bit tracking on this ARM64 tree. */
static inline bool arch_has_hw_pte_young(void)
{
\treturn false;
}
""", 1)
    p.write_text(s)
PY

# First align the old 4.19 LRU helper API with the interface expected by
# the SDM660 MGLRU backport. These are prerequisite cleanups from the same tree.
apply_patches \
  "https://github.com/user-why-red/android_kernel_xiaomi_sdm660_419/commit/e85c9bda142ae90284ce0b9b84c9acefa811833e.patch" \
  "https://github.com/user-why-red/android_kernel_xiaomi_sdm660_419/commit/02c129585eab5a0a8507731b404b7468e4dc36a7.patch" \
  "https://github.com/user-why-red/android_kernel_xiaomi_sdm660_419/commit/98bc94e9aa756c19f572cf12407b85ad008ac819.patch" \
  "https://github.com/user-why-red/android_kernel_xiaomi_sdm660_419/commit/1a272b794c3177991074d69d8d73d07c6803ec36.patch" \
  "https://github.com/user-why-red/android_kernel_xiaomi_sdm660_419/commit/910aedc78d2f04a8e983491538573dacd009dc1a.patch" \
  "https://github.com/user-why-red/android_kernel_xiaomi_sdm660_419/commit/1bfa2b453ae193fd38795f4ce6b0fc4c9be7c8bf.patch" \
  "https://github.com/user-why-red/android_kernel_xiaomi_sdm660_419/commit/33a63bde74d714b357d490ef173d3bd3b631ee7d.patch" \
  "https://github.com/user-why-red/android_kernel_xiaomi_sdm660_419/commit/569ced3b8aa12990ad098e61ed60450c02f9ddba.patch" \
  "https://github.com/user-why-red/android_kernel_xiaomi_sdm660_419/commit/8928941274eb5da57af467ae9720c231b07b1b60.patch" \
  "https://github.com/user-why-red/android_kernel_xiaomi_sdm660_419/commit/bf2f621f1e2827cddf9ba7ecc5733934f105b1e3.patch" \
  "https://github.com/user-why-red/android_kernel_xiaomi_sdm660_419/commit/ee5116c23e89cd79406d3412e31a94287118b934.patch" \
  "https://github.com/user-why-red/android_kernel_xiaomi_sdm660_419/commit/a2cd91c0dbf0bf18addad1abc5fe75048ca198b2.patch" \
  "https://github.com/user-why-red/android_kernel_xiaomi_sdm660_419/commit/14e19fff8cd25a7174dd135c63f8b5f67d837447.patch" \
  "https://github.com/user-why-red/android_kernel_xiaomi_sdm660_419/commit/2650a147056d3c81a03bcc9ca69cc0f923ddf3c3.patch"

# Do not let a config-only success hide a missing implementation.
grep -q '^CONFIG_LRU_GEN=y$' .config || {
    echo "ERROR: CONFIG_LRU_GEN was not enabled by olddefconfig"
    exit 1
}
grep -q '^CONFIG_LRU_GEN_ENABLED=y$' .config || {
    echo "ERROR: CONFIG_LRU_GEN_ENABLED was not enabled by olddefconfig"
    exit 1
}

echo "MGLRU SDM660 backport patches applied; configuration verified."
