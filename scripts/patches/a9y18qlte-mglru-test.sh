#!/bin/bash
# Experimental MGLRU backport for the Samsung SDM660 4.19 tree.
# Apply upstream/Android MGLRU groundwork, implementation and follow-up fixes
# in dependency order. CI stops at the first patch conflict.

set -e

# Reuse tested EEVDF configuration (including LTO/ThinLTO).
source scripts/patches/a9y18qlte-eevdf-test.sh

# Apply patch paths relative to the kernel source root.
cd "$KERNEL_DIR" || exit 1

# The SDM660 4.19 ARM64 tree predates the generic pgtable.h layout used by
# the SDM845 reference commit. Use the conservative software-young fallback:
# it is correct when hardware AF capability is unavailable in this tree.
python3 - <<'PY'
from pathlib import Path
p = Path("arch/arm64/include/asm/pgtable.h")
s = p.read_text()
anchor = "extern int kern_addr_valid(unsigned long addr);"
stub = """extern int kern_addr_valid(unsigned long addr);

/* Conservative fallback for MGLRU on this older ARM64 page-table layout. */
static inline bool arch_has_hw_pte_young(void)
{
	return false;
}
"""
if "arch_has_hw_pte_young" not in s:
    if anchor not in s:
        raise SystemExit("MGLRU ARM64 adaptation anchor not found")
    p.write_text(s.replace(anchor, stub, 1))
PY

apply_patches \
  "https://github.com/shinichi-c/Dynamic_kernel_4.19_oneplus_sdm845/commit/8219d10d1ee2b4323ec4a59ae02a028a31a53cd4.patch" \
  "https://github.com/shinichi-c/Dynamic_kernel_4.19_oneplus_sdm845/commit/8280676fefe28b758483f7aa64e9b11192a94eac.patch" \
  "https://github.com/shinichi-c/Dynamic_kernel_4.19_oneplus_sdm845/commit/a6e211cce3e9b062034a92ee9d1d7f2362030345.patch" \
  "https://github.com/shinichi-c/Dynamic_kernel_4.19_oneplus_sdm845/commit/1b2cf9ee1079321e308365e5b5405c948b39c543.patch" \
  "https://github.com/shinichi-c/Dynamic_kernel_4.19_oneplus_sdm845/commit/1e52793977083ab91f8a84ac2ee9861f40873ad5.patch" \
  "https://github.com/shinichi-c/Dynamic_kernel_4.19_oneplus_sdm845/commit/2ce2cae8bb2b2e23ef19f5255c3fafa26d589333.patch" \
  "https://github.com/shinichi-c/Dynamic_kernel_4.19_oneplus_sdm845/commit/b87ae17b9ed7dbc1bf3fe5b750680785c10593ca.patch" \
  "https://github.com/shinichi-c/Dynamic_kernel_4.19_oneplus_sdm845/commit/90fd169da56327e8c0c0a1d464e847ddba17d716.patch" \
  "https://github.com/shinichi-c/Dynamic_kernel_4.19_oneplus_sdm845/commit/07204830b9c75fcfce255ee6c7ad238804b7a352.patch" \
  "https://github.com/shinichi-c/Dynamic_kernel_4.19_oneplus_sdm845/commit/3d3f502f03c464b3967f2418d5b1c981fc13207c.patch" \
  "https://github.com/shinichi-c/Dynamic_kernel_4.19_oneplus_sdm845/commit/4187ead8e2224446c99b09ec0151b024d7c70b0f.patch" \
  "https://github.com/shinichi-c/Dynamic_kernel_4.19_oneplus_sdm845/commit/079a4a077fa770bb74df1b0073dc180592db40b5.patch" \
  "https://github.com/shinichi-c/Dynamic_kernel_4.19_oneplus_sdm845/commit/e367cc9eabacc58e7425e22f994429de5b7f4db7.patch" \
  "https://github.com/shinichi-c/Dynamic_kernel_4.19_oneplus_sdm845/commit/5b066aff075012b7baf3c980e0a83c70e59493b2.patch" \
  "https://github.com/shinichi-c/Dynamic_kernel_4.19_oneplus_sdm845/commit/7cdd24277130c7e89cbc0601b25ba13731775738.patch" \
  "https://github.com/shinichi-c/Dynamic_kernel_4.19_oneplus_sdm845/commit/0556b51a57069cd298e23bc1268918ad71be4897.patch" \
  "https://github.com/shinichi-c/Dynamic_kernel_4.19_oneplus_sdm845/commit/7f6848c0b002912fef178be7c5d5b438d8116a47.patch" \
  "https://github.com/shinichi-c/Dynamic_kernel_4.19_oneplus_sdm845/commit/27b5cf323d08a75389a1d4c3b8cfa0e5ac052c81.patch" \
  "https://github.com/shinichi-c/Dynamic_kernel_4.19_oneplus_sdm845/commit/3bafd8346bf8c3a1ff811d32cf2671114f85501c.patch" \
  "https://github.com/shinichi-c/Dynamic_kernel_4.19_oneplus_sdm845/commit/c7994f0d3f86e305e30c2c4cef24ed090408578a.patch"

# Enable the real Kconfig options only after all implementation patches apply.
set_config "$FINAL_DEFCONFIG" CONFIG_LRU_GEN=y CONFIG_LRU_GEN_ENABLED=y

echo "-- MGLRU enabled in $FINAL_DEFCONFIG"

cd ..

cd ..
