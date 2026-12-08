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
# Adapt the 98bc94e9 API cleanup to this tree's slightly different swap.c.
# Every replacement is count-checked; an unexpected source layout aborts the build.
python3 - <<'PY'
from pathlib import Path

def replace(path, old, new, expected=1):
    p = Path(path)
    s = p.read_text()
    count = s.count(old)
    if count != expected:
        raise SystemExit(f"{path}: expected {expected} matches, found {count}: {old!r}")
    p.write_text(s.replace(old, new))

# Helper signatures now derive the destination LRU from the page flags.
p = Path("include/linux/mm_inline.h")
s = p.read_text()
old = """static __always_inline void add_page_to_lru_list(struct page *page,
				struct lruvec *lruvec, enum lru_list lru)
{
	update_lru_size(lruvec, lru, page_zonenum(page), hpage_nr_pages(page));"""
new = """static __always_inline void add_page_to_lru_list(struct page *page,
				struct lruvec *lruvec)
{
	enum lru_list lru = page_lru(page);

	update_lru_size(lruvec, lru, page_zonenum(page), hpage_nr_pages(page));"""
if s.count(old) != 1:
    raise SystemExit("mm_inline.h: add_page_to_lru_list signature mismatch")
s = s.replace(old, new)
old = """static __always_inline void add_page_to_lru_list_tail(struct page *page,
				struct lruvec *lruvec, enum lru_list lru)
{
	update_lru_size(lruvec, lru, page_zonenum(page), hpage_nr_pages(page));"""
new = """static __always_inline void add_page_to_lru_list_tail(struct page *page,
				struct lruvec *lruvec)
{
	enum lru_list lru = page_lru(page);

	update_lru_size(lruvec, lru, page_zonenum(page), hpage_nr_pages(page));"""
if s.count(old) != 1:
    raise SystemExit("mm_inline.h: add_page_to_lru_list_tail signature mismatch")
p.write_text(s.replace(old, new))

replace("mm/memcontrol.c",
        "add_page_to_lru_list(page, lruvec, page_lru(page));",
        "add_page_to_lru_list(page, lruvec);")
replace("mm/swap.c",
        "add_page_to_lru_list_tail(page, lruvec, page_lru(page));",
        "add_page_to_lru_list_tail(page, lruvec);")
replace("mm/swap.c",
        "\t\tlru += LRU_ACTIVE;\n\t\tadd_page_to_lru_list(page, lruvec, lru);",
        "\t\tadd_page_to_lru_list(page, lruvec);")
replace("mm/swap.c",
        "add_page_to_lru_list(page, lruvec, lru);",
        "add_page_to_lru_list(page, lruvec);", expected=2)
replace("mm/swap.c",
        "add_page_to_lru_list(page, lruvec, LRU_INACTIVE_FILE);",
        "add_page_to_lru_list(page, lruvec);")
replace("mm/swap.c",
        "add_page_to_lru_list(page_tail, lruvec, page_lru(page_tail));",
        "add_page_to_lru_list(page_tail, lruvec);")
replace("mm/vmscan.c",
        "add_page_to_lru_list(page, lruvec, lru);",
        "add_page_to_lru_list(page, lruvec);", expected=2)
print("Applied checked LRU helper API adaptation for this 4.19 tree.")
PY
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

# The builder runs config_step on FINAL_DEFCONFIG after this hook.
# Set the Kconfig symbols there so they survive the final olddefconfig pass.
set_config "$FINAL_DEFCONFIG" CONFIG_LRU_GEN=y CONFIG_LRU_GEN_ENABLED=y
set_config "$FINAL_DEFCONFIG" "# CONFIG_LRU_GEN_STATS is not set"

echo "MGLRU SDM660 backport patches applied; Kconfig options staged."
