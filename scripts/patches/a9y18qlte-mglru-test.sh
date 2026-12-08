#!/bin/bash
# MGLRU backport for the Samsung SDM660 4.19 tree.
# CI patch failures print exact rejected hunks via scripts/patches.sh.
# The patch series is taken from a maintained SDM660 4.19 kernel, not SDM845.
set -euo pipefail

# On patch failure, print reject hunks into the Actions log for exact adaptation.
trap 'rc=$?; echo "===== MGLRU PATCH REJECTS (exit $rc) ====="; find "${KERNEL_DIR:-.}" -name "*.rej" -type f -print -exec cat {} \\; 2>/dev/null || true; exit "$rc"' ERR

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
# Apply the first two prerequisite commits from the matching SDM660 tree.
apply_patches \
  "https://github.com/user-why-red/android_kernel_xiaomi_sdm660_419/commit/e85c9bda142ae90284ce0b9b84c9acefa811833e.patch" \
  "https://github.com/user-why-red/android_kernel_xiaomi_sdm660_419/commit/02c129585eab5a0a8507731b404b7468e4dc36a7.patch"

# Adapt the 98bc94e9 API cleanup to this tree's exact helper call sites.
# Line-oriented parsing avoids fragile embedded multiline C literals.
python3 - <<'PY'
from pathlib import Path
import re

p = Path("include/linux/mm_inline.h")
lines = p.read_text().splitlines()
changed = 0
for i, line in enumerate(lines):
    if re.match(r"static __always_inline void add_page_to_lru_list(?:_tail)?\(struct page \*page,", line):
        if i + 2 >= len(lines):
            raise SystemExit("mm_inline.h: truncated LRU helper declaration")
        decl = lines[i + 1]
        if "struct lruvec *lruvec, enum lru_list lru)" not in decl:
            raise SystemExit(f"mm_inline.h: unexpected helper declaration: {decl}")
        lines[i + 1] = decl.replace("struct lruvec *lruvec, enum lru_list lru)", "struct lruvec *lruvec)")
        lines.insert(i + 2, "\tenum lru_list lru = page_lru(page);")
        changed += 1
if changed != 2:
    raise SystemExit(f"mm_inline.h: expected 2 helper declarations, changed {changed}")
p.write_text("\n".join(lines) + "\n")

# Each invocation is on one source line. Remove only the third argument.
call_re = re.compile(r"^(\s*add_page_to_lru_list(?:_tail)?\([^,\n]+,\s*[^,\n]+),\s*.*\);$")
total = 0
for name, expected in (("mm/memcontrol.c", 1), ("mm/swap.c", 6), ("mm/vmscan.c", 3)):
    p = Path(name)
    lines = p.read_text().splitlines()
    n = 0
    out = []
    for line in lines:
        new_line, count = call_re.subn(r"\1);", line)
        n += count
        out.append(new_line)
    if n != expected:
        raise SystemExit(f"{name}: expected {expected} LRU helper calls, found {n}")
    p.write_text("\n".join(out) + "\n")
    total += n
print(f"Adapted 2 helper declarations and {total} call sites.")
PY

# Continue with the remaining MGLRU series.
apply_patches \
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
