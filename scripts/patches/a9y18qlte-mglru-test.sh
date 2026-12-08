#!/bin/bash
# MGLRU backport for the Samsung SDM660 4.19 tree.
# CI patch failures print exact rejected hunks via scripts/patches.sh.
# The patch series is taken from a maintained SDM660 4.19 kernel, not SDM845.
set -euo pipefail

# On patch failure, print reject hunks into the Actions log for exact adaptation.
trap 'rc=$?; echo "===== MGLRU PATCH REJECTS (exit $rc) ====="; find "${KERNEL_DIR:-.}" -name "*.rej" -type f -print -exec cat {} \\; 2>/dev/null || true; exit "$rc"' ERR

# Reuse tested EEVDF configuration (including LTO/ThinLTO).
source scripts/patches/a9y18qlte-eevdf-test.sh || { echo "Fatal: EEVDF baseline setup failed"; exit 1; }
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
if [ $? -ne 0 ]; then echo "Fatal: MGLRU script Python stage failed"; exit 1; fi

# First align the old 4.19 LRU helper API with the interface expected by
# the SDM660 MGLRU backport. These are prerequisite cleanups from the same tree.
# Apply the first two prerequisite commits from the matching SDM660 tree.
apply_patches \
  "https://github.com/user-why-red/android_kernel_xiaomi_sdm660_419/commit/e85c9bda142ae90284ce0b9b84c9acefa811833e.patch" \
  "https://github.com/user-why-red/android_kernel_xiaomi_sdm660_419/commit/02c129585eab5a0a8507731b404b7468e4dc36a7.patch" || exit $?

# Apply the 98bc94e9 add_page API cleanup before the dependent 1a272b7 patch.
python3 - <<'PY'
from pathlib import Path
import re

p = Path("include/linux/mm_inline.h")
s = p.read_text()
pattern = re.compile(
    r"(static __always_inline void add_page_to_lru_list(?:_tail)?\(struct page \*page,\n"
    r"\s*struct lruvec \*lruvec), enum lru_list lru\)\n\{"
)
s, n = pattern.subn(r"\1)\n{\n\tenum lru_list lru = page_lru(page);", s)
if n != 2:
    raise SystemExit(f"mm_inline.h: expected 2 add_page helper declarations, found {n}")
p.write_text(s)

call_re = re.compile(r"^(\s*add_page_to_lru_list(?:_tail)?\([^,\n]+,\s*[^,\n]+),\s*.*\);$")
for name, expected in (("mm/memcontrol.c", 1), ("mm/swap.c", 6), ("mm/vmscan.c", 3)):
    p = Path(name)
    lines = p.read_text().splitlines()
    out, n = [], 0
    for line in lines:
        new_line, count = call_re.subn(r"\1);", line)
        n += count
        out.append(new_line)
    if n != expected:
        raise SystemExit(f"{name}: expected {expected} add_page calls, found {n}")
    p.write_text("\n".join(out) + "\n")
print("Adapted add_page helper API and 10 call sites.")
PY
if [ $? -ne 0 ]; then echo "Fatal: MGLRU script Python stage failed"; exit 1; fi

# Apply the dependent del_page API cleanup.
apply_patches \
  "https://github.com/user-why-red/android_kernel_xiaomi_sdm660_419/commit/1a272b794c3177991074d69d8d73d07c6803ec36.patch" || exit $?

# Apply MGLRU commit 910 excluding mm_inline.h: its insertion context differs
# in this 4.19 tree, so transplant that component from the matching upstream file.
echo "-- Applying MGLRU core patch (mm_inline.h adapted separately)"
curl -sL --fail --retry 3 "https://github.com/user-why-red/android_kernel_xiaomi_sdm660_419/commit/910aedc78d2f04a8e983491538573dacd009dc1a.patch" -o /tmp/mglru-core.patch || { echo "Fatal: could not download MGLRU core patch"; exit 1; }
test -s /tmp/mglru-core.patch || { echo "Fatal: empty MGLRU core patch"; exit 1; }
python3 - <<'PY'
from pathlib import Path
import re

src = Path("/tmp/mglru-core.patch").read_text()
matches = list(re.finditer(r"(?m)^([ \t]*)diff --git a/(\S+) b/(\S+)[ \t]*$", src))
if not matches:
    raise SystemExit("MGLRU core filter: no valid file-diff headers found")
indent = matches[0].group(1)
if any(m.group(1) != indent for m in matches):
    raise SystemExit("MGLRU core filter: inconsistent indentation across diff headers")

kept = []
skipped = 0
for i, m in enumerate(matches):
    path = m.group(2)
    end = matches[i + 1].start() if i + 1 < len(matches) else len(src)
    block = src[m.start():end]
    if indent:
        block = "\n".join(line[len(indent):] if line.startswith(indent) else line
                             for line in block.splitlines()) + "\n"
    if path == "include/linux/mm_inline.h":
        skipped += 1
        continue
    if not block.startswith("diff --git a/"):
        raise SystemExit("MGLRU core filter: malformed normalized diff section")
    kept.append(block)

if not kept or skipped != 1:
    raise SystemExit("MGLRU core filter: expected non-empty patch and one excluded mm_inline.h diff; kept=%d skipped=%d" % (len(kept), skipped))
out = "".join(kept)
if "diff --git From " in out or not out.startswith("diff --git a/"):
    raise SystemExit("MGLRU core filter: malformed filtered patch")
Path("/tmp/mglru-core-filtered.patch").write_text(out)
print("MGLRU core filter: excluded mm_inline.h; retained", len(kept), "file diffs")
PY
if [ $? -ne 0 ]; then echo "Fatal: MGLRU script Python stage failed"; exit 1; fi
patch -p1 --fuzz=5 < /tmp/mglru-core-filtered.patch || {
  echo "Fatal: Failed to apply MGLRU core patch outside mm_inline.h"
  find . -name "*.rej" -type f -print -exec cat {} +
  exit 1
}
curl -sL --fail --retry 3 "https://raw.githubusercontent.com/user-why-red/android_kernel_xiaomi_sdm660_419/910aedc78d2f04a8e983491538573dacd009dc1a/include/linux/mm_inline.h" -o /tmp/upstream-mglru-mm_inline.h || { echo "Fatal: could not download upstream mm_inline.h"; exit 1; }
test -s /tmp/upstream-mglru-mm_inline.h || { echo "Fatal: empty upstream mm_inline.h"; exit 1; }
python3 - <<'PY'
from pathlib import Path
import re
src = Path("/tmp/upstream-mglru-mm_inline.h").read_text()
m = re.search(r"#ifdef CONFIG_LRU_GEN\n.*?#endif /\* CONFIG_LRU_GEN \*/", src, re.S)
if not m:
    raise SystemExit("Cannot extract upstream MGLRU helper block")
p = Path("include/linux/mm_inline.h")
s = p.read_text()
anchor = "#define lru_to_page(head) (list_entry((head)->prev, struct page, lru))\n"
if s.count(anchor) != 1 or "lru_gen_add_page" in s:
    raise SystemExit("Unexpected mm_inline.h structure; refusing MGLRU insertion")
s = s.replace(anchor, anchor + "\n" + m.group(0) + "\n", 1)
old = "struct pglist_data *pgdat = lruvec_pgdat(lruvec);\n\n\t__mod_node_page_state"
new = "struct pglist_data *pgdat = lruvec_pgdat(lruvec);\n\n\tlockdep_assert_held(&pgdat->lru_lock);\n\n\t__mod_node_page_state"
if old not in s:
    raise SystemExit("Cannot locate __update_lru_size lock assertion point")
s = s.replace(old, new, 1)
old = "enum lru_list lru = page_lru(page);\n\tupdate_lru_size(lruvec, lru, page_zonenum(page), hpage_nr_pages(page));"
if s.count(old) != 2:
    raise SystemExit("Expected exactly two adapted add_page helper bodies; found %d" % s.count(old))
for reclaiming in ("false", "true"):
    new = ("enum lru_list lru = page_lru(page);\n\n"
           f"\tif (lru_gen_add_page(lruvec, page, {reclaiming}))\n\t\treturn;\n\n"
           "\tupdate_lru_size(lruvec, lru, page_zonenum(page), hpage_nr_pages(page));")
    if old not in s:
        raise SystemExit(f"Cannot locate add_page helper for reclaiming={reclaiming}")
    s = s.replace(old, new, 1)
needle = ("static __always_inline void del_page_from_lru_list(struct page *page,\n"
          "\t\t\t\tstruct lruvec *lruvec)\n{\n\tlist_del(&page->lru);")
repl = ("static __always_inline void del_page_from_lru_list(struct page *page,\n"
        "\t\t\t\tstruct lruvec *lruvec)\n{\n"
        "\tif (lru_gen_del_page(lruvec, page, false))\n\t\treturn;\n\n"
        "\tlist_del(&page->lru);")
if needle not in s:
    raise SystemExit("Cannot locate del_page_from_lru_list for MGLRU hook")
s = s.replace(needle, repl, 1)
if s.count("lru_gen_add_page(lruvec, page") != 2 or s.count("lru_gen_del_page(lruvec, page") != 1:
    raise SystemExit("MGLRU helper hook count validation failed")
p.write_text(s)
print("Inserted MGLRU helper block and wired add/del LRU hooks.")
PY
if [ $? -ne 0 ]; then echo "Fatal: MGLRU script Python stage failed"; exit 1; fi

# The minimal MGLRU patch expects swap-cache shadow-entry support.
# This prerequisite changes __add_to_swap_cache() and __delete_from_swap_cache()
# to carry shadow entries; without it, the later call-site hunks cannot apply.
apply_patches \
  "https://github.com/user-why-red/android_kernel_xiaomi_sdm660_419/commit/8c1f20d117b7cd490d98bd4fc338af43507744d6.patch" || exit $?

# Apply the minimal MGLRU patch except mm_inline.h. That file already contains
# the core block transplanted from 910aedc, so apply its incremental changes
# explicitly rather than re-applying overlapping hunks.
echo "-- Applying MGLRU minimal patch (mm_inline.h adapted separately)"
curl -sL --fail --retry 3 "https://github.com/user-why-red/android_kernel_xiaomi_sdm660_419/commit/1bfa2b453ae193fd38795f4ce6b0fc4c9be7c8bf.patch" -o /tmp/mglru-minimal.patch || { echo "Fatal: could not download minimal MGLRU patch"; exit 1; }
test -s /tmp/mglru-minimal.patch || { echo "Fatal: empty minimal MGLRU patch"; exit 1; }
python3 - <<'PY'
from pathlib import Path
import re

src = Path("/tmp/mglru-minimal.patch").read_text()
matches = list(re.finditer(r"(?m)^([ \t]*)diff --git a/(\S+) b/(\S+)[ \t]*$", src))
if not matches:
    raise SystemExit("Minimal MGLRU filter: no valid file-diff headers found")
indent = matches[0].group(1)
if any(m.group(1) != indent for m in matches):
    raise SystemExit("Minimal MGLRU filter: inconsistent indentation across diff headers")

kept = []
skipped = 0
for i, m in enumerate(matches):
    path = m.group(2)
    end = matches[i + 1].start() if i + 1 < len(matches) else len(src)
    block = src[m.start():end]
    if indent:
        block = "\n".join(line[len(indent):] if line.startswith(indent) else line
                             for line in block.splitlines()) + "\n"
    if path == "include/linux/mm_inline.h":
        skipped += 1
        continue
    if not block.startswith("diff --git a/"):
        raise SystemExit("Minimal MGLRU filter: malformed normalized diff section")
    kept.append(block)

if not kept or skipped != 1:
    raise SystemExit("Minimal MGLRU filter: expected non-empty patch and one excluded mm_inline.h diff; kept=%d skipped=%d" % (len(kept), skipped))
out = "".join(kept)
if "diff --git From " in out or not out.startswith("diff --git a/"):
    raise SystemExit("Minimal MGLRU filter: malformed filtered patch")
Path("/tmp/mglru-minimal-filtered.patch").write_text(out)
print("Minimal MGLRU filter: excluded mm_inline.h; retained", len(kept), "file diffs")
PY
if [ $? -ne 0 ]; then echo "Fatal: MGLRU script Python stage failed"; exit 1; fi
patch -p1 --fuzz=5 < /tmp/mglru-minimal-filtered.patch || {
  echo "Fatal: Failed to apply minimal MGLRU patch outside mm_inline.h"
  find . -name "*.rej" -type f -print -exec cat {} +
  exit 1
}
python3 - <<'PY'
from pathlib import Path
p = Path("include/linux/mm_inline.h")
s = p.read_text()

anchor = """static inline int lru_gen_from_seq(unsigned long seq)
{
	return seq % MAX_NR_GENS;
}
"""
extra = anchor + """
static inline int lru_hist_from_seq(unsigned long seq)
{
	return seq % NR_HIST_GENS;
}

static inline int lru_tier_from_refs(int refs)
{
	VM_BUG_ON(refs > BIT(LRU_REFS_WIDTH));

	/* see the comment on MAX_NR_TIERS */
	return order_base_2(refs + 1);
}
"""
if "lru_hist_from_seq" not in s:
    if s.count(anchor) != 1:
        raise SystemExit("Cannot locate lru_gen_from_seq for tier helpers")
    s = s.replace(anchor, extra, 1)

anchor = """		update_lru_size(lruvec, lru, zone, -delta);
		return;
	}
}

static inline bool lru_gen_add_page"""
extra = """		update_lru_size(lruvec, lru, zone, -delta);
		return;
	}

	/* promotion */
	if (!lru_gen_is_active(lruvec, old_gen) && lru_gen_is_active(lruvec, new_gen)) {
		update_lru_size(lruvec, lru, zone, -delta);
		update_lru_size(lruvec, lru + LRU_ACTIVE, zone, delta);
	}

	/* demotion requires isolation, e.g., lru_deactivate_fn() */
	VM_BUG_ON(lru_gen_is_active(lruvec, old_gen) && !lru_gen_is_active(lruvec, new_gen));
}

static inline bool lru_gen_add_page"""
if "/* promotion */" not in s:
    if s.count(anchor) != 1:
        raise SystemExit("Cannot locate lru_gen_update_size for promotion logic")
    s = s.replace(anchor, extra, 1)

anchor = """		new_flags &= ~LRU_GEN_MASK;
		/* for shrink_page_list() */"""
extra = """		new_flags &= ~LRU_GEN_MASK;
		if (!(new_flags & BIT(PG_referenced)))
			new_flags &= ~(LRU_REFS_MASK | LRU_REFS_FLAGS);
		/* for shrink_page_list() */"""
if "new_flags &= ~(LRU_REFS_MASK | LRU_REFS_FLAGS);" not in s:
    if s.count(anchor) != 1:
        raise SystemExit("Cannot locate lru_gen_del_page reference cleanup point")
    s = s.replace(anchor, extra, 1)

if s.count("lru_hist_from_seq") != 1 or s.count("/* promotion */") != 1 or "LRU_REFS_MASK | LRU_REFS_FLAGS" not in s:
    raise SystemExit("MGLRU mm_inline.h incremental adaptation validation failed")
p.write_text(s)
print("Applied MGLRU history/tier helpers, active-list promotion accounting, and ref-bit cleanup.")
PY
if [ $? -ne 0 ]; then echo "Fatal: MGLRU script Python stage failed"; exit 1; fi

# Apply the remaining MGLRU series up to the 4.19 mis-merge fix.
apply_patches \
  "https://github.com/user-why-red/android_kernel_xiaomi_sdm660_419/commit/33a63bde74d714b357d490ef173d3bd3b631ee7d.patch" \
  "https://github.com/user-why-red/android_kernel_xiaomi_sdm660_419/commit/569ced3b8aa12990ad098e61ed60450c02f9ddba.patch" \
  "https://github.com/user-why-red/android_kernel_xiaomi_sdm660_419/commit/8928941274eb5da57af467ae9720c231b07b1b60.patch" \
  "https://github.com/user-why-red/android_kernel_xiaomi_sdm660_419/commit/bf2f621f1e2827cddf9ba7ecc5733934f105b1e3.patch" \
  "https://github.com/user-why-red/android_kernel_xiaomi_sdm660_419/commit/ee5116c23e89cd79406d3412e31a94287118b934.patch" \
  "https://github.com/user-why-red/android_kernel_xiaomi_sdm660_419/commit/a2cd91c0dbf0bf18addad1abc5fe75048ca198b2.patch" || exit $?

# 14e19 is a 4.19 mis-merge fix from a sibling tree. Its mm/swap.c hunk
# targets lru_deactivate_fn(), while this target has the older
# lru_deactivate_file_fn(). Keep swap.h's prototype removal and adapt the
# internal flags signature; the final patch restores a legacy inline wrapper.
echo "-- Applying 14e19 MGLRU 4.19 fix (target-specific mm/swap.c adaptation)"
curl -sL --fail --retry 3 "https://github.com/user-why-red/android_kernel_xiaomi_sdm660_419/commit/14e19fff8cd25a7174dd135c63f8b5f67d837447.patch" -o /tmp/mglru-14e19.patch || { echo "Fatal: could not download 14e19 patch"; exit 1; }
test -s /tmp/mglru-14e19.patch || { echo "Fatal: empty 14e19 patch"; exit 1; }
python3 - <<'PY'
from pathlib import Path
import re

src = Path("/tmp/mglru-14e19.patch").read_text()
matches = list(re.finditer(r"(?m)^([ \t]*)diff --git a/(\S+) b/(\S+)[ \t]*$", src))
if not matches:
    raise SystemExit("14e19 filter: no valid file-diff headers")
indent = matches[0].group(1)
if any(m.group(1) != indent for m in matches):
    raise SystemExit("14e19 filter: inconsistent diff indentation")

kept = []
skipped = set()
for i, m in enumerate(matches):
    path = m.group(2)
    end = matches[i + 1].start() if i + 1 < len(matches) else len(src)
    block = src[m.start():end]
    if indent:
        block = "\n".join(line[len(indent):] if line.startswith(indent) else line
                          for line in block.splitlines()) + "\n"
    if path == "mm/swap.c":
        skipped.add(path)
        continue
    if not block.startswith("diff --git a/"):
        raise SystemExit("14e19 filter: malformed file diff")
    kept.append(block)

if skipped != {"mm/swap.c"} or not kept:
    raise SystemExit("14e19 filter: did not isolate mm/swap.c for target-specific adaptation")
out = "".join(kept)
if not out.startswith("diff --git a/") or "diff --git From " in out:
    raise SystemExit("14e19 filter: malformed filtered patch")
Path("/tmp/mglru-14e19-filtered.patch").write_text(out)
print("14e19 filter: deferred mm/swap.c and swap.h; retained", len(kept), "other file diffs")
PY
if [ $? -ne 0 ]; then echo "Fatal: 14e19 patch filtering failed"; exit 1; fi
patch -p1 --fuzz=5 < /tmp/mglru-14e19-filtered.patch || {
  echo "Fatal: Failed to apply 14e19 non-swap changes"
  find . -name "*.rej" -type f -print -exec cat {} +
  exit 1
}
python3 - <<'PY'
from pathlib import Path

p = Path("mm/swap.c")
s = p.read_text()

# Use 14e19's internal flags API. Patch 2650 adds the old vm_area_struct
# wrapper to swap.h, preserving every legacy call site.
old_sig = """void lru_cache_add_active_or_unevictable(struct page *page,
					 struct vm_area_struct *vma)"""
new_sig = """void lru_cache_add_active_or_unevictable(struct page *page,unsigned long vma_flags)"""
if s.count(old_sig) != 1:
    raise SystemExit("14e19 adaptation: expected one legacy active-or-unevictable definition")
s = s.replace(old_sig, new_sig, 1)

old = """if (likely((vma->vm_flags & (VM_LOCKED | VM_SPECIAL)) != VM_LOCKED))
		SetPageActive(page);
	else if (!TestSetPageMlocked(page)) {"""
new = """if (likely((vma_flags & (VM_LOCKED | VM_SPECIAL)) != VM_LOCKED)) {
		if (!lru_gen_enabled())
			SetPageActive(page);
	} else if (!TestSetPageMlocked(page)) {"""
if s.count(old) != 1:
    raise SystemExit("14e19 adaptation: expected one active-or-unevictable branch, found %d" % s.count(old))
s = s.replace(old, new, 1)

# The 4.19 equivalent is lru_deactivate_file_fn(). After the earlier API
# backport it must re-add dirty pages at the head and clean pages at the tail.
start = s.find("static void lru_deactivate_file_fn(")
end = s.find("\nstatic void lru_lazyfree_fn(", start)
if start < 0 or end < 0:
    raise SystemExit("14e19 adaptation: cannot locate lru_deactivate_file_fn")
block = s[start:end]

old = """ClearPageActive(page);
	ClearPageReferenced(page);
	add_page_to_lru_list(page, lruvec);

	if (PageWriteback(page) || PageDirty(page)) {"""
new = """ClearPageActive(page);
	ClearPageReferenced(page);

	if (PageWriteback(page) || PageDirty(page)) {
		add_page_to_lru_list(page, lruvec);"""
if block.count(old) != 1:
    raise SystemExit("14e19 adaptation: expected one deactivate re-add block")
block = block.replace(old, new, 1)

old = "list_move_tail(&page->lru, &lruvec->lists[lru]);"
new = "add_page_to_lru_list_tail(page, lruvec);"
if block.count(old) != 1:
    raise SystemExit("14e19 adaptation: expected one clean-page tail move")
block = block.replace(old, new, 1)

if "lruvec->lists[lru]" in block or "add_page_to_lru_list(page, lruvec, " in block or "del_page_from_lru_list(page, lruvec, " in block:
    raise SystemExit("14e19 adaptation: legacy LRU-list API remains in deactivate function")
s = s[:start] + block + s[end:]
p.write_text(s)
print("Applied 14e19 semantics to the 4.19 lru_deactivate_file_fn implementation.")
PY
if [ $? -ne 0 ]; then echo "Fatal: 14e19 target-specific adaptation failed"; exit 1; fi

# Continue with the final MGLRU series patch.
apply_patches \
  "https://github.com/user-why-red/android_kernel_xiaomi_sdm660_419/commit/2650a147056d3c81a03bcc9ca69cc0f923ddf3c3.patch" || exit $?

# The builder runs config_step on FINAL_DEFCONFIG after this hook.
# Set the Kconfig symbols there so they survive the final olddefconfig pass.
set_config "$FINAL_DEFCONFIG" CONFIG_LRU_GEN=y CONFIG_LRU_GEN_ENABLED=y || exit $?
set_config "$FINAL_DEFCONFIG" "# CONFIG_LRU_GEN_STATS is not set" || exit $?

echo "MGLRU SDM660 backport patches applied; Kconfig options staged."
