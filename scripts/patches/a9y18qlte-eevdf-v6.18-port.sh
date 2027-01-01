#!/bin/bash
# v10: EEVDF 7.4 + zsmalloc 7.3 + LZ4 1.12.0 (BORE removed)
# MGLRU backport sourced from Fleux's Linux 4.19.325 implementation.
# Source: daliboss/fleux commit 392b6788c2c9dd0a4055ce986a9fe4c6f0c7fe95
# Parent: 5afb5122951c4d38e5c340758b5fc53a8372568a
set -euo pipefail

# Apply the Fleux Linux 4.19.325 MGLRU backport on top of the Linux 6.18 EEVDF compatibility-backport branch.
source scripts/patches/a9y18qlte-eevdf-nodefer-test.sh || {
    echo "Fatal: EEVDF baseline setup failed"
    exit 1
}
cd "$KERNEL_DIR" || exit 1

PATCH_URL="https://gitlab.com/daliboss/fleux/-/commit/392b6788c2c9dd0a4055ce986a9fe4c6f0c7fe95.patch"
PARENT="5afb5122951c4d38e5c340758b5fc53a8372568a"
RAW_PATCH="/tmp/fleux-mglru.patch"
CLEAN_PATCH="/tmp/fleux-mglru-clean.patch"
MERGE_PATCH="/tmp/fleux-mglru-3way.patch"

echo "-- Downloading Fleux MGLRU backport (Linux 4.19.325)..."
curl -fLsS --retry 3 "$PATCH_URL" -o "$RAW_PATCH"
test -s "$RAW_PATCH" || { echo "Fatal: downloaded Fleux MGLRU patch is empty"; exit 1; }

# Split the source commit into patches that apply cleanly and the two files
# that need a true three-way merge against the Fleux parent blobs.
python3 - "$RAW_PATCH" "$CLEAN_PATCH" "$MERGE_PATCH" <<'PY'
from pathlib import Path
import re
import sys

src = Path(sys.argv[1]).read_text()
matches = list(re.finditer(r"(?m)^diff --git a/(\S+) b/(\S+)[ \t]*$", src))
if not matches:
    raise SystemExit("Fleux MGLRU patch: no git diff sections found")

clean, merge, kept, skipped = [], [], [], []
merge_paths = {"mm/swap.c", "mm/vmscan.c"}
skip_paths = {"arch/arm64/configs/fleur_defconfig", "kernel/memremap.c"}

def recalc_hunk_counts(patch_text):
    lines = patch_text.splitlines(keepends=True)
    i = 0
    while i < len(lines):
        match = re.match(r"^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@(.*?)(\n?)$", lines[i])
        if not match:
            i += 1
            continue
        old_start, old_span, new_start, new_span, suffix, newline = match.groups()
        old_count = 0
        new_count = 0
        j = i + 1
        while j < len(lines) and not lines[j].startswith("@@ ") and not lines[j].startswith("diff --git "):
            line = lines[j]
            if line.startswith(" "):
                old_count += 1
                new_count += 1
            elif line.startswith("-"):
                old_count += 1
            elif line.startswith("+"):
                new_count += 1
            elif line.startswith("\\"):
                pass
            else:
                raise SystemExit(f"Unexpected line while recalculating unified hunk: {line!r}")
            j += 1
        old_part = f"{old_start},{old_count}" if old_count != 1 or old_span is not None else old_start
        new_part = f"{new_start},{new_count}" if new_count != 1 or new_span is not None else new_start
        lines[i] = f"@@ -{old_part} +{new_part} @@{suffix}{newline}"
        i = j
    return "".join(lines)

for i, match in enumerate(matches):
    end = matches[i + 1].start() if i + 1 < len(matches) else len(src)
    chunk = src[match.start():end]
    path_a, path_b = match.group(1), match.group(2)
    if path_a != path_b:
        raise SystemExit(f"Unexpected rename in Fleux patch: {path_a} -> {path_b}")
    if path_a in skip_paths:
        skipped.append(path_a)
        continue
    if path_a in merge_paths:
        if not re.search(r"(?m)^index [0-9a-f]+\.\.[0-9a-f]+", chunk):
            raise SystemExit(f"Missing base blob index for three-way merge: {path_a}")
        merge.append(chunk)
    else:
        if path_a == "include/linux/mmzone.h":
            # Fleux adds these members to struct zone, but SDM660 4.19
            # already has them. Keep its existing members and only import
            # Fleux's ASYNC_AND_SYNC array-size cleanup.
            target_text = Path(path_a).read_text()
            for member in ("compact_init_migrate_pfn", "compact_init_free_pfn"):
                count = target_text.count(member)
                if count > 1:
                    raise SystemExit(f"Target already has duplicate {member} declarations")
                if count == 1:
                    pattern = re.compile(r"(?m)^\+[ \t]*unsigned long[ \t]+" + re.escape(member) + r";[ \t]*\n")
                    chunk, removed = pattern.subn("", chunk)
                    if removed != 1:
                        raise SystemExit(f"Expected one redundant Fleux addition for {member}, found {removed}")
                    print(f"Reused existing SDM660 struct zone member: {member}")
            chunk = recalc_hunk_counts(chunk)
        clean.append(chunk)
    kept.append(path_a)

if not clean or not merge:
    raise SystemExit("Fleux MGLRU patch split produced an empty patch")
for required in ("mm/swap.c", "mm/vmscan.c", "include/linux/mmzone.h"):
    if required not in kept:
        raise SystemExit(f"Fleux MGLRU patch is incomplete: {required} missing")

Path(sys.argv[2]).write_text("".join(clean))
Path(sys.argv[3]).write_text("".join(merge))
print(f"Prepared {len(clean)} clean diffs and {len(merge)} three-way diffs; excluded already-present/device-specific: {', '.join(skipped)}")
PY

echo "-- Dry-running the portable MGLRU files against the SDM660 tree..."
patch --dry-run -p1 --fuzz=5 < "$CLEAN_PATCH" || {
    echo "Fatal: a portable Fleux MGLRU patch does not apply cleanly"
    exit 1
}
patch -p1 --fuzz=5 < "$CLEAN_PATCH"

# The Fleux commit was rebased over an MTK tree. Import its exact parent blobs
# for the two overlapping VM files so git can perform a proper 3-way merge
# instead of forcing fuzzy hunks onto the Qualcomm SDM660 implementation.
while IFS= read -r path; do
    [ -n "$path" ] || continue
    base="/tmp/fleux-parent-$(echo "$path" | tr '/' '_')"
    echo "-- Fetching exact Fleux parent blob for $path..."
    curl -fLsS --retry 3 "https://gitlab.com/daliboss/fleux/-/raw/$PARENT/$path" -o "$base"
    actual=$(git hash-object -w "$base")
    expected=$(awk -v p="$path" '
        $1 == "diff" && $2 == "--git" { in_file = ($3 == "a/" p) }
        in_file && $1 == "index" { split($2, hashes, /\.\./); print hashes[1]; exit }
    ' "$MERGE_PATCH")
    if [ -z "$expected" ] || [ "${actual:0:${#expected}}" != "$expected" ]; then
        echo "Fatal: Fleux parent blob verification failed for $path (expected $expected, got $actual)"
        exit 1
    fi
    echo "Verified Fleux parent blob for $path: $actual"
done <<'FILES'
mm/swap.c
mm/vmscan.c
FILES

echo "-- Three-way merging overlapping VM changes..."
if ! git apply --3way --index "$MERGE_PATCH"; then
    unmerged="$(git diff --name-only --diff-filter=U)"
    if [ "$unmerged" != "mm/vmscan.c" ]; then
        echo "Fatal: unexpected three-way conflicts: $unmerged"
        git status --short
        git diff --cc -- mm/swap.c mm/vmscan.c || true
        exit 1
    fi

    # vmscan has a large replacement hunk: the MGLRU implementation
    # intentionally replaces the legacy shrink_node_memcg body. Git's
    # textual merge flags the old Qualcomm cond_resched variant and the
    # new MGLRU helper insertion as overlapping. Resolve ONLY those
    # conflict blocks in favor of the pinned Fleux MGLRU side; all
    # non-conflicting SDM660 hunks remain from the normal three-way merge.
    python3 - mm/vmscan.c <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
lines = path.read_text().splitlines(keepends=True)
out = []
i = 0
resolved = 0

while i < len(lines):
    if not lines[i].startswith("<<<<<<< ours"):
        if lines[i].startswith(("=======", ">>>>>>> theirs")):
            raise SystemExit("Unexpected merge marker outside a conflict block")
        out.append(lines[i])
        i += 1
        continue

    i += 1
    while i < len(lines) and not lines[i].startswith("======="):
        i += 1
    if i == len(lines):
        raise SystemExit("Malformed merge conflict: missing separator")
    i += 1

    incoming = []
    while i < len(lines) and not lines[i].startswith(">>>>>>> theirs"):
        incoming.append(lines[i])
        i += 1
    if i == len(lines):
        raise SystemExit("Malformed merge conflict: missing end marker")
    out.extend(incoming)
    resolved += 1
    i += 1

if not resolved:
    raise SystemExit("Expected vmscan merge conflicts were not found")
merged = "".join(out)
if any(token in merged for token in ("<<<<<<<", "=======", ">>>>>>>")):
    raise SystemExit("Merge markers remain in mm/vmscan.c")
if "lru_gen_shrink_lruvec" not in merged or "DEFINE_STATIC_KEY_ARRAY_TRUE(lru_gen_caps" not in merged:
    raise SystemExit("Resolved mm/vmscan.c is missing core MGLRU code")
if "static void shrink_node_memcg(" not in merged:
    raise SystemExit("Resolved mm/vmscan.c lost the legacy reclaim fallback")
path.write_text(merged)
print(f"Resolved {resolved} vmscan overlap block(s), preserving non-conflicting SDM660 changes")
PY
    git add mm/vmscan.c
fi

if [ -n "$(git ls-files -u)" ]; then
    echo "Fatal: unresolved three-way merge entries remain"
    git status --short
    git diff --cc -- mm/swap.c mm/vmscan.c || true
    exit 1
fi

# Keep the builder's normal working-tree patch flow; no staged changes needed.
git reset -q -- mm/swap.c mm/vmscan.c
# Adapt Fleux's page-table walk to this SDM660 tree's mmap_lock name.
# The target's struct mm_struct exposes mmap_lock (rw_semaphore), not mmap_sem.
python3 - <<'PY'
from pathlib import Path

path = Path("mm/vmscan.c")
source = path.read_text()
old = "mm->mmap_sem"
count = source.count(old)
if count != 2:
    raise SystemExit(
        f"Expected exactly 2 Fleux mmap_sem references in mm/vmscan.c, found {count}"
    )
source = source.replace(old, "mm->mmap_lock")
if "mm->mmap_sem" in source:
    raise SystemExit("Legacy mmap_sem reference remains after API adaptation")
if source.count("mm->mmap_lock") < 2:
    raise SystemExit("mmap_lock adaptation did not retain both lock operations")
path.write_text(source)
print("Adapted both MGLRU page-table-walk lock operations: mmap_sem -> mmap_lock")
PY

# Fleux uses the legacy exceptional-entry predicate. This SDM660 tree has
# migrated radix-tree entries to XArray encoding: bit 0 marks value entries,
# while radix_tree_exception() also treats internal nodes as exceptional.
# Preserve the old value-entry-only test by excluding internal nodes.
python3 - <<'PY'
from pathlib import Path

path = Path("mm/memory.c")
source = path.read_text()
old = "radix_tree_exceptional_entry(item)"
count = source.count(old)
if count != 1:
    raise SystemExit(
        f"Expected exactly one legacy exceptional-entry test in mm/memory.c, found {count}"
    )
replacement = "radix_tree_exception(item) && !radix_tree_is_internal_node(item)"
source = source.replace(old, replacement)
if "radix_tree_exceptional_entry(" in source:
    raise SystemExit("Legacy radix_tree_exceptional_entry reference remains")
if source.count(replacement) != 1:
    raise SystemExit("SDM660 radix-tree compatibility adaptation did not apply exactly once")
path.write_text(source)
print("Adapted MGLRU exceptional-entry check to the SDM660 XArray-backed radix-tree API")
PY

# Fleux's parent branch exported __radix_tree_create() and exposed the
# exceptional-entry predicate. The SDM660 tree uses XArray-backed radix
# trees: export its existing slot-creation helper and provide the matching
# XArray value-entry predicate. Keep the helper implementation unchanged.
python3 - <<'PY'
from pathlib import Path

header = Path("include/linux/radix-tree.h")
source = header.read_text()
if "radix_tree_exceptional_entry(" not in source:
    anchor = """static inline int radix_tree_exception(void *arg)
{
	return unlikely((unsigned long)arg & RADIX_TREE_ENTRY_MASK);
}
"""
    if source.count(anchor) != 1:
        raise SystemExit("Cannot locate unique radix_tree_exception() helper")
    replacement = anchor + """
/*
 * XArray-backed radix trees encode exceptional/value entries with bit 0.
 * Internal nodes use the 10b encoding and must not be treated as values.
 */
static inline int radix_tree_exceptional_entry(void *arg)
{
	return xa_is_value(arg);
}
"""
    source = source.replace(anchor, replacement)
    print("Added XArray-compatible radix_tree_exceptional_entry()")
else:
    print("radix_tree_exceptional_entry() compatibility helper already exists")

prototype = """int __radix_tree_create(struct radix_tree_root *, unsigned long index,
			unsigned order, struct radix_tree_node **nodep,
			void __rcu ***slotp);
"""
if "__radix_tree_create(" not in source:
    anchor = "int __radix_tree_insert(struct radix_tree_root *, unsigned long index,\n"
    if source.count(anchor) != 1:
        raise SystemExit("Cannot locate unique __radix_tree_insert() declaration")
    source = source.replace(anchor, prototype + anchor)
    print("Added __radix_tree_create() declaration")
else:
    print("__radix_tree_create() declaration already exists")
header.write_text(source)

implementation = Path("lib/radix-tree.c")
source = implementation.read_text()
old_decl = "static int __radix_tree_create(struct radix_tree_root *root,"
new_decl = "int __radix_tree_create(struct radix_tree_root *root,"
if source.count(old_decl) == 1:
    source = source.replace(old_decl, new_decl)
elif source.count(new_decl) == 1:
    print("__radix_tree_create() is already externally visible")
else:
    raise SystemExit("Cannot uniquely locate __radix_tree_create() implementation")
implementation.write_text(source)
print("Exported the existing XArray-backed slot-creation helper without changing its body")
PY

# Normalize only newly-added lines flagged by diff --check; do not
# reformat unrelated legacy Qualcomm code in these large VM files.
python3 - <<'PY'
from pathlib import Path
import re
import subprocess

while True:
    check = subprocess.run(
        ["git", "diff", "--check", "--", "mm/swap.c", "mm/vmscan.c"],
        text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT
    )
    if check.returncode == 0:
        break
    fixes = {}
    for line in check.stdout.splitlines():
        match = re.match(r"(.+?):(\d+): trailing whitespace\.?$", line)
        if match:
            fixes.setdefault(match.group(1), set()).add(int(match.group(2)))
    if not fixes:
        raise SystemExit("Fatal: diff --check found a non-whitespace patch integrity error")
    for filename, numbers in fixes.items():
        path = Path(filename)
        lines = path.read_text().splitlines(keepends=True)
        for number in numbers:
            if number < 1 or number > len(lines):
                raise SystemExit(f"Invalid diff line number {filename}:{number}")
            ending = "\n" if lines[number - 1].endswith("\n") else ""
            lines[number - 1] = lines[number - 1].rstrip(" \t\r\n") + ending
        path.write_text("".join(lines))
    print("Removed trailing whitespace only from newly-added lines:", fixes)

subprocess.run(
    ["git", "diff", "--check", "--", "mm/swap.c", "mm/vmscan.c"],
    check=True
)
PY

set_config "$FINAL_DEFCONFIG" CONFIG_LRU_GEN=y CONFIG_LRU_GEN_ENABLED=y || exit $?
set_config "$FINAL_DEFCONFIG" "# CONFIG_LRU_GEN_STATS is not set" || exit $?

echo "Fleux MGLRU source backport merged into SDM660 tree; EEVDF baseline preserved."


# --- SDM660 CPU overclock (a9y18qlte) ---
# Little cluster: 1843.2 -> 1996.8 MHz (L_VAL 96 -> 104; freq = 19.2 MHz * L_VAL).
#   The 1996.8 row is synthesized from the vendor OSM LUT pattern; no vendor
#   speedbin ships it. Corner 8 voltage window stock.
# Big cluster: 2208 -> 2457.6 MHz by copying the vendor speedbin0 top row
#   into the speedbin1 table (this device reports a 2208 MHz big-cluster cap).
#   Corner 7 voltage window stock.
# cpufreq table and CPR corner-frequencies are updated to match.
echo "-- Applying SDM660 CPU overclock (little 1996.8 MHz, big 2457.6 MHz, stock voltage, CPU thermal on)..."
python3 - <<'PY'
from pathlib import Path

def replace_exact(path, old, new, count):
    p = Path(path)
    s = p.read_text()
    found = s.count(old)
    if found != count:
        raise SystemExit(f"OC patch: expected {count} occurrence(s) of {old!r} in {path}, found {found}")
    p.write_text(s.replace(old, new))
    print(f"OC patch: {path}: {old} -> {new} (x{count})")

dtsi = "arch/arm64/boot/dts/vendor/qcom/sdm660.dtsi"
# Little cluster top row in pwrcl speedbin0/1/4 tables (identical rows).
replace_exact(dtsi,
    "<  1843200000 0x04040060 0x094c004c 0x3 8 >",
    "<  1996800000 0x04040068 0x09530053 0x3 8 >", 3)
# Big cluster: speedbin1 top row -> vendor speedbin0 top row.
replace_exact(dtsi,
    "<  2208000000 0x04040073 0x0b5c005c 0x3 7 >",
    "<  2457600000 0x04040080 0x0c660066 0x3 7 >", 1)
# cpufreq table for the little cluster.
replace_exact(dtsi, "< 1843200 >;", "< 1996800 >;", 1)

reg = "arch/arm64/boot/dts/vendor/qcom/sdm660-regulator.dtsi"
lines = Path(reg).read_text().splitlines(True)
# pwrcl corner-frequencies block: raise corner-8 frequency to 1996.8 MHz.
for i, line in enumerate(lines):
    if "apc0_pwrcl_vreg:" in line:
        start = i
        break
else:
    raise SystemExit("OC patch: apc0_pwrcl_vreg not found")
changed = 0
for i in range(start, len(lines)):
    if "qcom,allow-voltage-interpolation" in lines[i]:
        break
    if "1843200000" in lines[i]:
        lines[i] = lines[i].replace("1843200000", "1996800000")
        changed += 1
if changed != 4:
    raise SystemExit(f"OC patch: expected 4 pwrcl corner-frequency updates, did {changed}")
# perfcl corner-frequencies, speed bin 1 only: corner-7 -> 2457.6 MHz.
for i, line in enumerate(lines):
    if "apc1_perfcl_vreg:" in line:
        start = i
        break
else:
    raise SystemExit("OC patch: apc1_perfcl_vreg not found")
changed = 0
in_bin1 = False
for i in range(start, len(lines)):
    if "qcom,allow-voltage-interpolation" in lines[i]:
        break
    if "qcom,corner-frequencies" in lines[i]:
        in_bin1 = True
        continue
    if in_bin1 and "2208000000" in lines[i]:
        lines[i] = lines[i].replace("2208000000", "2457600000")
        changed += 1
        break
if changed != 1:
    raise SystemExit(f"OC patch: expected 1 perfcl corner-frequency update, did {changed}")
Path(reg).write_text("".join(lines))
print("OC patch: regulator corner-frequencies updated (pwrcl x4, perfcl bin1 x1)")
PY
echo "-- SDM660 CPU overclock applied: little 1996.8 MHz, big 2457.6 MHz."





# --- v9: EEVDF from Linux 7.4 + zsmalloc from Linux 7.3 + LZ4 v1.12.0 ---
# BORE (v8) removed: benchmark worse and UI not improved on device.
# EEVDF delta ported from torvalds/linux v7.4 kernel/sched/fair.c onto
# this 4.19/WALT tree (avg_vruntime zero_vruntime rework depends on
# h_load/sum_weight infrastructure absent here, so the weighted-average
# core is kept; the 7.4 selection/lag/placement semantics are ported):
#  - entity_before(): tree ordered by virtual deadline (7.4), was vruntime
#  - update_min_vruntime(): use augmented root min_vruntime (7.4)
#  - entity_lag(): lag bound from max slice + TICK_NSEC (7.4), was 2*slice
#  - update_entity_lag(): bool return + delayed-dequeue lag clamping (7.4)
#  - place_entity(): overflow-safe lag inflation form (7.4)
#  - pick_eevdf(): PICK_BUDDY fast path (7.4)
#  - vruntime_eligible(): multiplication overflow guard (7.4)
echo "-- Applying EEVDF v7.4 delta..."
python3 - <<'PY'
from pathlib import Path

def replace_exact(path, old, new, count):
    p = Path(path)
    s = p.read_text()
    found = s.count(old)
    if found != count:
        raise SystemExit(f"EEVDF74 patch: expected {count} in {path}, found {found}: {old[:80]!r}")
    p.write_text(s.replace(old, new))
    print(f"EEVDF74 patch: {path}: ok (x{count})")

fair = "kernel/sched/fair.c"

# 1. Tree ordered by virtual deadline.
replace_exact(fair,
    "static inline bool entity_before(const struct sched_entity *a,\n"
    "\t\t\t\t const struct sched_entity *b)\n"
    "{\n"
    "\treturn (s64)(a->vruntime - b->vruntime) < 0;\n"
    "}",
    "static inline bool entity_before(const struct sched_entity *a,\n"
    "\t\t\t\t const struct sched_entity *b)\n"
    "{\n"
    "\t/* Linux 7.4 EEVDF: timeline is ordered by virtual deadline. */\n"
    "\treturn (s64)(a->deadline - b->deadline) < 0;\n"
    "}", 1)

# 2. update_min_vruntime via augmented root.
replace_exact(fair,
    "static void update_min_vruntime(struct cfs_rq *cfs_rq)\n"
    "{\n"
    "\tstruct sched_entity *se = __pick_first_entity(cfs_rq);\n"
    "\tstruct sched_entity *curr = cfs_rq->curr;\n"
    "\tu64 vruntime = cfs_rq->min_vruntime;\n"
    "\n"
    "\tif (curr) {\n"
    "\t\tif (curr->on_rq)\n"
    "\t\t\tvruntime = curr->vruntime;\n"
    "\t\telse\n"
    "\t\t\tcurr = NULL;\n"
    "\t}\n"
    "\tif (se) {\n"
    "\t\tif (!curr)\n"
    "\t\t\tvruntime = se->vruntime;\n"
    "\t\telse\n"
    "\t\t\tvruntime = min_vruntime(vruntime, se->vruntime);\n"
    "\t}",
    "static void update_min_vruntime(struct cfs_rq *cfs_rq)\n"
    "{\n"
    "\t/* Linux 7.4: leftmost is earliest deadline, so use the\n"
    "\t * augmented root min_vruntime instead of the leftmost entity. */\n"
    "\tstruct rb_node *root = cfs_rq->tasks_timeline.rb_root.rb_node;\n"
    "\tstruct sched_entity *curr = cfs_rq->curr;\n"
    "\tu64 vruntime = cfs_rq->min_vruntime;\n"
    "\n"
    "\tif (curr) {\n"
    "\t\tif (curr->on_rq)\n"
    "\t\t\tvruntime = curr->vruntime;\n"
    "\t\telse\n"
    "\t\t\tcurr = NULL;\n"
    "\t}\n"
    "\tif (root) {\n"
    "\t\tu64 root_min = __node_2_se(root)->min_vruntime;\n"
    "\n"
    "\t\tif (!curr)\n"
    "\t\t\tvruntime = root_min;\n"
    "\t\telse\n"
    "\t\t\tvruntime = min_vruntime(vruntime, root_min);\n"
    "\t}", 1)

# 3. vruntime_eligible overflow guard.
replace_exact(fair,
    "\treturn avg >= (s64)(vruntime - cfs_rq->min_vruntime) * load;\n"
    "}",
    "\t{\n"
    "\t\ts64 key = (s64)(vruntime - cfs_rq->min_vruntime);\n"
    "\t\ts64 rhs;\n"
    "\n"
    "\t\t/* Linux 7.4: on overflow the sign of key decides. */\n"
    "\t\tif (check_mul_overflow(key, load, &rhs))\n"
    "\t\t\treturn key <= 0;\n"
    "\t\treturn avg >= rhs;\n"
    "\t}\n"
    "}", 1)

# 4. PICK_BUDDY in __pick_eevdf.
replace_exact(fair,
    "\tif (cfs_rq->nr_running == 1)\n"
    "\t\treturn curr && curr->on_rq ? curr : se;\n",
    "\tif (cfs_rq->nr_running == 1)\n"
    "\t\treturn curr && curr->on_rq ? curr : se;\n"
    "\n"
    "\t/* Linux 7.4 PICK_BUDDY: next buddy affects latency, not fairness. */\n"
    "\tif (sched_feat(PICK_BUDDY) && protect &&\n"
    "\t    cfs_rq->next && entity_eligible(cfs_rq, cfs_rq->next))\n"
    "\t\treturn cfs_rq->next;\n", 1)

replace_exact("kernel/sched/features.h",
    "SCHED_FEAT(NEXT_BUDDY, false)\n",
    "SCHED_FEAT(NEXT_BUDDY, false)\n"
    "/* Linux 7.4 EEVDF: allow picking the next buddy in pick_eevdf(). */\n"
    "SCHED_FEAT(PICK_BUDDY, true)\n", 1)

# 5. entity_lag + update_entity_lag (7.4 semantics, scan-based max_slice
#    like the existing cfs_rq_min_slice scan in this tree).
replace_exact(fair,
    "static void update_entity_lag(struct cfs_rq *cfs_rq, struct sched_entity *se);\n",
    "static bool update_entity_lag(struct cfs_rq *cfs_rq, struct sched_entity *se);\n", 1)

replace_exact(fair,
    "static void update_entity_lag(struct cfs_rq *cfs_rq, struct sched_entity *se)\n"
    "{\n"
    "\ts64 lag, limit;\n"
    "\n"
    "\tlag = avg_vruntime(cfs_rq) - se->vruntime;\n"
    "\tlimit = calc_delta_fair(max_t(u64, 2 * se->slice, TICK_NSEC), se);\n"
    "\tse->vlag = clamp(lag, -limit, limit);\n"
    "}",
    "/*\n"
    " * Linux 7.4 EEVDF lag bound: -r_max < lag < max(r_max, q), where\n"
    " * r_max is the largest outstanding request slice. This tree has no\n"
    " * augmented max_slice, so scan like cfs_rq_min_slice() does; this\n"
    " * runs on dequeue/placement paths, not every tick.\n"
    " */\n"
    "static u64 cfs_rq_max_slice(struct cfs_rq *cfs_rq)\n"
    "{\n"
    "\tstruct rb_node *node;\n"
    "\tu64 slice = 0;\n"
    "\n"
    "\tfor (node = rb_first_cached(&cfs_rq->tasks_timeline); node;\n"
    "\t     node = rb_next(node)) {\n"
    "\t\tstruct sched_entity *se = __node_2_se(node);\n"
    "\n"
    "\t\tif (!se->sched_delayed)\n"
    "\t\t\tslice = max(slice, sched_slice(se));\n"
    "\t}\n"
    "\tif (cfs_rq->curr && cfs_rq->curr->on_rq)\n"
    "\t\tslice = max(slice, sched_slice(cfs_rq->curr));\n"
    "\treturn slice;\n"
    "}\n"
    "\n"
    "static s64 entity_lag(struct cfs_rq *cfs_rq, struct sched_entity *se,\n"
    "\t\t      u64 avruntime)\n"
    "{\n"
    "\tu64 max_slice = cfs_rq_max_slice(cfs_rq) + TICK_NSEC;\n"
    "\ts64 limit = calc_delta_fair(max_slice, se);\n"
    "\n"
    "\t/* Same as upstream clamp(vlag, -limit, limit) with\n"
    "\t * vlag = avruntime - se->vruntime, written with clamp_t\n"
    "\t * so this tree's min/max macros cannot leave vlag\n"
    "\t * set-but-unused under -Werror. */\n"
    "\treturn clamp_t(s64, (s64)(avruntime - se->vruntime),\n"
    "\t\t       -limit, limit);\n"
    "}\n"
    "\n"
    "/*\n"
    " * Linux 7.4: delayed dequeue must not increase negative lag, and\n"
    " * DELAY_ZERO must not let the entity gain positive lag. Returns\n"
    " * true if vlag was modified by clamping.\n"
    " */\n"
    "static bool update_entity_lag(struct cfs_rq *cfs_rq, struct sched_entity *se)\n"
    "{\n"
    "\tu64 avruntime = avg_vruntime(cfs_rq);\n"
    "\ts64 vlag = entity_lag(cfs_rq, se, avruntime);\n"
    "\n"
    "\tif (se->sched_delayed) {\n"
    "\t\tvlag = max(vlag, se->vlag);\n"
    "\t\tif (sched_feat(DELAY_ZERO))\n"
    "\t\t\tvlag = min_t(s64, vlag, 0);\n"
    "\t}\n"
    "\tse->vlag = vlag;\n"
    "\treturn avruntime - vlag != se->vruntime;\n"
    "}", 1)

# 6. place_entity overflow-safe lag inflation (7.4 form).
replace_exact(fair,
    "\t\tlag = se->vlag;\n"
    "\t\tload = cfs_rq->avg_load;\n"
    "\t\tif (curr && curr->on_rq)\n"
    "\t\t\tload += scale_load_down(curr->load.weight);\n"
    "\t\tlag *= load + scale_load_down(se->load.weight);\n"
    "\t\tif (WARN_ON_ONCE(!load))\n"
    "\t\t\tload = 1;\n"
    "\t\tlag = div_s64(lag, load);",
    "\t\tlag = se->vlag;\n"
    "\t\tload = cfs_rq->avg_load;\n"
    "\t\tif (curr && curr->on_rq)\n"
    "\t\t\tload += scale_load_down(curr->load.weight);\n"
    "\t\tif (WARN_ON_ONCE(!load))\n"
    "\t\t\tload = 1;\n"
    "\t\t/* Linux 7.4 form: vl_i = vl'_i + w_i*vl'_i/W (no overflow). */\n"
    "\t\tlag += div64_long(lag * scale_load_down(se->load.weight),\n"
    "\t\t\t\t  load);", 1)

replace_exact(fair,
    '#include "walt.h"\n',
    '#include "walt.h"\n#include <linux/math64.h>\n#include <linux/overflow.h>\n', 1)

print("EEVDF74 patch: all replacements applied")
PY
echo "-- EEVDF v7.4 delta applied (BORE removed, WALT/SchedTune kept)."

# v9 build fix (restored; a stale-file push reverted it): builder-side
# patches may leave a se->cfs_rq vs &cfs_rq comparison in fair.c; cfs_rq
# parameter is already a pointer, so compare against cfs_rq itself.
python3 - <<'PYEOF'
from pathlib import Path
p = Path("kernel/sched/fair.c")
s = p.read_text()
old = "if (se->cfs_rq && se->cfs_rq != &cfs_rq && se->cfs_rq->curr == se)"
new = "if (se->cfs_rq && se->cfs_rq != cfs_rq && se->cfs_rq->curr == se)"
n = s.count(old)
if n == 1:
    p.write_text(s.replace(old, new))
    print("EEVDF74 fix: se->cfs_rq comparison corrected")
elif n == 0:
    print("EEVDF74 fix: se->cfs_rq/&cfs_rq line not present, nothing to fix")
else:
    raise SystemExit(f"EEVDF74 fix: expected at most 1, found {n}")
PYEOF

# --- zsmalloc optimizations from Linux 7.3 ---
# Upstream 7.3 encodes class_idx into obj so zs_free() can locate the
# size_class without pool->lock, and frees empty zspages outside
# class->lock. This 4.19 tree already has pin_tag/migrate locks instead
# of pool->lock in zs_free(), plus trylock_zspage/kick_deferred_free.
# Ported: class_idx encoding in obj, READ_ONCE handle read, class lookup
# from obj in zs_free(), __free_zspage split so zs_free() returns pages
# to the buddy allocator after dropping class->lock.
# Skipped: zpdesc-based helpers and CONFIG_ZSMALLOC_CHAIN_SIZE (newer mm
# infrastructure absent here); encoding uses this tree's spare obj bits.
echo "-- Applying zsmalloc v7.3 optimizations..."
python3 - <<'PY'
from pathlib import Path

def replace_exact(path, old, new, count):
    p = Path(path)
    s = p.read_text()
    found = s.count(old)
    if found != count:
        raise SystemExit(f"ZSMALLOC73 patch: expected {count} in {path}, found {found}: {old[:80]!r}")
    p.write_text(s.replace(old, new))
    print(f"ZSMALLOC73 patch: {path}: ok (x{count})")

zs = "mm/zsmalloc.c"

# 1. Encode class_idx in obj: [PFN | class_idx | obj_idx] << OBJ_TAG_BITS.
replace_exact(zs,
    "#define OBJ_INDEX_BITS\t(BITS_PER_LONG - _PFN_BITS - OBJ_TAG_BITS)\n"
    "#define OBJ_INDEX_MASK\t((_AC(1, UL) << OBJ_INDEX_BITS) - 1)\n",
    "#define OBJ_INDEX_BITS\t(BITS_PER_LONG - _PFN_BITS - OBJ_TAG_BITS)\n"
    "/* Linux 7.3: encode class_idx into obj so zs_free() can locate the\n"
    " * size_class from the handle value alone. class_idx is invariant\n"
    " * across page migration (only the PFN changes). */\n"
    "#define ZS_OBJ_CLASS_BITS\t9\n"
    "#define ZS_OBJ_CLASS_MASK\t((_AC(1, UL) << ZS_OBJ_CLASS_BITS) - 1)\n"
    "#define ZS_OBJ_IDX_BITS\t\t(OBJ_INDEX_BITS - ZS_OBJ_CLASS_BITS)\n"
    "#define OBJ_INDEX_MASK\t((_AC(1, UL) << ZS_OBJ_IDX_BITS) - 1)\n", 1)

replace_exact(zs,
    "\tMAX(32, (ZS_MAX_PAGES_PER_ZSPAGE << PAGE_SHIFT >> OBJ_INDEX_BITS))",
    "\tMAX(32, (ZS_MAX_PAGES_PER_ZSPAGE << PAGE_SHIFT >> ZS_OBJ_IDX_BITS))", 1)

# 2. location_to_obj gains class_idx; obj_to_class_idx helper.
replace_exact(zs,
    "static unsigned long location_to_obj(struct page *page, unsigned int obj_idx)\n"
    "{\n"
    "\tunsigned long obj;\n"
    "\n"
    "\tobj = page_to_pfn(page) << OBJ_INDEX_BITS;\n"
    "\tobj |= obj_idx & OBJ_INDEX_MASK;\n"
    "\tobj <<= OBJ_TAG_BITS;\n"
    "\n"
    "\treturn obj;\n"
    "}",
    "static unsigned long location_to_obj(struct page *page, unsigned int obj_idx,\n"
    "\t\t\t\t     unsigned int class_idx)\n"
    "{\n"
    "\tunsigned long obj;\n"
    "\n"
    "\tobj = page_to_pfn(page) << OBJ_INDEX_BITS;\n"
    "\tobj |= (unsigned long)(class_idx & ZS_OBJ_CLASS_MASK) << ZS_OBJ_IDX_BITS;\n"
    "\tobj |= obj_idx & OBJ_INDEX_MASK;\n"
    "\tobj <<= OBJ_TAG_BITS;\n"
    "\n"
    "\treturn obj;\n"
    "}\n"
    "\n"
    "static unsigned int obj_to_class_idx(unsigned long obj)\n"
    "{\n"
    "\tobj >>= OBJ_TAG_BITS;\n"
    "\treturn (obj >> ZS_OBJ_IDX_BITS) & ZS_OBJ_CLASS_MASK;\n"
    "}", 1)

# 3. READ_ONCE handle read (pairs with WRITE_ONCE in record_obj).
replace_exact(zs,
    "static unsigned long handle_to_obj(unsigned long handle)\n"
    "{\n"
    "\treturn *(unsigned long *)handle;\n"
    "}",
    "static unsigned long handle_to_obj(unsigned long handle)\n"
    "{\n"
    "\treturn READ_ONCE(*(unsigned long *)handle);\n"
    "}", 1)

# 4. Split __free_zspage: lockless core + accounting wrapper.
replace_exact(zs,
    "static void __free_zspage(struct zs_pool *pool, struct size_class *class,\n"
    "\t\t\t\tstruct zspage *zspage)\n"
    "{\n"
    "\tstruct page *page, *next;\n"
    "\tenum fullness_group fg;\n"
    "\tunsigned int class_idx;\n"
    "\n"
    "\tget_zspage_mapping(zspage, &class_idx, &fg);\n"
    "\n"
    "\tassert_spin_locked(&class->lock);\n",
    "/* Linux 7.3: bare core, caller owns zpdesc/page locks and has\n"
    " * removed the zspage from its class list. zs_free() runs this\n"
    " * outside class->lock so buddy work does not stall the class. */\n"
    "static void __free_zspage_lockless(struct zs_pool *pool,\n"
    "\t\t\t\t   struct zspage *zspage)\n"
    "{\n"
    "\tstruct page *page, *next;\n"
    "\tenum fullness_group fg;\n"
    "\tunsigned int class_idx;\n"
    "\n"
    "\tget_zspage_mapping(zspage, &class_idx, &fg);\n", 1)

replace_exact(zs,
    "\tcache_free_zspage(pool, zspage);\n"
    "\n"
    "\tzs_stat_dec(class, OBJ_ALLOCATED, class->objs_per_zspage);\n"
    "\tatomic_long_sub(class->pages_per_zspage,\n"
    "\t\t\t\t\t&pool->pages_allocated);\n"
    "}",
    "\tcache_free_zspage(pool, zspage);\n"
    "}\n"
    "\n"
    "static void __free_zspage(struct zs_pool *pool, struct size_class *class,\n"
    "\t\t\t\tstruct zspage *zspage)\n"
    "{\n"
    "\tassert_spin_locked(&class->lock);\n"
    "\t__free_zspage_lockless(pool, zspage);\n"
    "\tzs_stat_dec(class, OBJ_ALLOCATED, class->objs_per_zspage);\n"
    "\tatomic_long_sub(class->pages_per_zspage,\n"
    "\t\t\t\t\t&pool->pages_allocated);\n"
    "}", 1)

# 5. obj_malloc records class_idx.
replace_exact(zs,
    "\tobj = location_to_obj(m_page, obj);\n",
    "\tobj = location_to_obj(m_page, obj, class->index);\n", 1)

# 6. zs_free: class from obj, free empty zspage outside class->lock.
replace_exact(zs,
    "\tpin_tag(handle);\n"
    "\tobj = handle_to_obj(handle);\n"
    "\tobj_to_location(obj, &f_page, &f_objidx);\n"
    "\tzspage = get_zspage(f_page);\n"
    "\n"
    "\tmigrate_read_lock(zspage);\n"
    "\n"
    "\tget_zspage_mapping(zspage, &class_idx, &fullness);\n"
    "\tclass = pool->size_class[class_idx];\n",
    "\tpin_tag(handle);\n"
    "\tobj = handle_to_obj(handle);\n"
    "\tobj_to_location(obj, &f_page, &f_objidx);\n"
    "\tzspage = get_zspage(f_page);\n"
    "\n"
    "\tmigrate_read_lock(zspage);\n"
    "\n"
    "\t/* Linux 7.3: class_idx encoded in obj, no mapping lookup. */\n"
    "\tclass_idx = obj_to_class_idx(obj);\n"
    "\tclass = pool->size_class[class_idx];\n", 1)

replace_exact(zs,
    "void zs_free(struct zs_pool *pool, unsigned long handle)\n"
    "{\n"
    "\tstruct zspage *zspage;\n",
    "void zs_free(struct zs_pool *pool, unsigned long handle)\n"
    "{\n"
    "\tstruct zspage *zspage, *zspage_to_free = NULL;\n", 1)

replace_exact(zs,
    "\tisolated = is_zspage_isolated(zspage);\n"
    "\tmigrate_read_unlock(zspage);\n"
    "\t/* If zspage is isolated, zs_page_putback will free the zspage */\n"
    "\tif (likely(!isolated))\n"
    "\t\tfree_zspage(pool, class, zspage);\n"
    "out:\n"
    "\n"
    "\tspin_unlock(&class->lock);\n",
    "\tisolated = is_zspage_isolated(zspage);\n"
    "\tmigrate_read_unlock(zspage);\n"
    "\t/* If zspage is isolated, zs_page_putback will free the zspage.\n"
    "\t * Linux 7.3: detach under class->lock, return pages after it. */\n"
    "\tif (likely(!isolated)) {\n"
    "\t\tif (trylock_zspage(zspage)) {\n"
    "\t\t\tremove_zspage(class, zspage, ZS_EMPTY);\n"
    "\t\t\tzs_stat_dec(class, OBJ_ALLOCATED,\n"
    "\t\t\t\t    class->objs_per_zspage);\n"
    "\t\t\tzspage_to_free = zspage;\n"
    "\t\t} else {\n"
    "\t\t\tkick_deferred_free(pool);\n"
    "\t\t}\n"
    "\t}\n"
    "out:\n"
    "\n"
    "\tspin_unlock(&class->lock);\n"
    "\tif (zspage_to_free) {\n"
    "\t\t__free_zspage_lockless(pool, zspage_to_free);\n"
    "\t\tatomic_long_sub(class->pages_per_zspage,\n"
    "\t\t\t\t&pool->pages_allocated);\n"
    "\t}\n", 1)

# 7. Migration preserves class_idx.
replace_exact(zs,
    "\t\t\tnew_obj = (unsigned long)location_to_obj(newpage,\n"
    "\t\t\t\t\t\t\t\tobj_idx);",
    "\t\t\tnew_obj = location_to_obj(newpage, obj_idx,\n"
    "\t\t\t\t\t\t  obj_to_class_idx(old_obj));", 1)

print("ZSMALLOC73 patch: all replacements applied")
PY
echo "-- zsmalloc v7.3 optimizations applied."

# --- LZ4 upstream sync to v1.12.0 ---
# Downloads the pinned upstream release, adapts lib/lz4.c + lib/lz4hc.c
# to the kernel (freestanding, no malloc), renames upstream symbols to
# LZ4U_* and appends wrappers preserving this tree's kernel LZ4 API
# (wrkmem variants used by crypto/zram). Block format unchanged.
echo "-- Syncing LZ4 to upstream v1.12.0..."
LZ4_TARBALL="/tmp/lz4-v1.12.0.tar.gz"
curl -fLsS --retry 3 "https://github.com/lz4/lz4/archive/refs/tags/v1.12.0.tar.gz" -o "$LZ4_TARBALL"
echo "90da509d3f0e5d4c6457ab1046a32c986a8e0785ab899086df1cffbcc2220954  $LZ4_TARBALL" | sha256sum -c -
rm -rf /tmp/lz4-1.12.0
tar -xzf "$LZ4_TARBALL" -C /tmp
python3 - <<'PY'
from pathlib import Path
import re

src = Path("/tmp/lz4-1.12.0/lib")
assert 'LZ4_VERSION_MINOR   12' in (src / "lz4.h").read_text()

prefix = """/* Adapted from LZ4 upstream v1.12.0 for this kernel tree. */
#include <linux/kernel.h>
#include <linux/module.h>
#include <linux/string.h>
#include <linux/types.h>
#undef current
#ifndef UINT_MAX
#define UINT_MAX 4294967295U
#endif
#ifndef LZ4_STATIC_LINKING_ONLY
#define LZ4_STATIC_LINKING_ONLY
#endif
#ifndef LZ4_STATIC_LINKING_ONLY_DISABLE_MEMORY_ALLOCATION
#define LZ4_STATIC_LINKING_ONLY_DISABLE_MEMORY_ALLOCATION 1
#endif
#ifndef LZ4_FREESTANDING
#define LZ4_FREESTANDING 1
#endif
#ifndef LZ4_MEMORY_USAGE
#define LZ4_MEMORY_USAGE 14
#endif
#ifndef LZ4_FORCE_NOINLINE
#define LZ4_FORCE_NOINLINE static noinline
#endif
#ifndef LZ4_SEPARATE_FUNCTION
#define LZ4_SEPARATE_FUNCTION static noinline
#endif
#ifndef LZ4_memcpy
#define LZ4_memcpy memcpy
#endif
#ifndef LZ4_memset
#define LZ4_memset memset
#endif
#ifndef LZ4_memmove
#define LZ4_memmove memmove
#endif
"""

def adapt(name):
    s = (src / name).read_text()
    # Kernel headers replace libc includes.
    s = s.replace('#include <stdlib.h>', '')
    s = s.replace('#include <string.h>', '')
    s = s.replace('#include <limits.h>', '#include <linux/limits.h>')
    s = s.replace('#include <stdint.h>', '#include <linux/types.h>')
    s = s.replace('# include <stdint.h>', '# include <linux/types.h>')
    s = s.replace('#include <assert.h>', '')
    s = s.replace('#include <stdio.h>', '')
    # Kernel UINT_MAX macro form trips upstream's preprocessor check;
    # arm64 int is 4 bytes, so drop the check.
    s = s.replace('# if UINT_MAX != 4294967295UL', '# if 0 /* UINT_MAX check dropped for kernel */')
    # Rename upstream symbols; kernel API wrappers appended below.
    s = re.sub(r'\bLZ4(HC)?_', r'LZ4U\1_', s)
    for macro in ("LZ4U_memcpy", "LZ4U_memset", "LZ4U_memmove"):
        s = s.replace(macro, macro.replace("LZ4U", "LZ4", 1))
    # Restore macro names the prefix defines (not symbols).
    for macro in ("LZ4U_STATIC_LINKING_ONLY", "LZ4U_FREESTANDING",
                  "LZ4U_FORCE_INLINE", "LZ4U_FORCE_NOINLINE", "LZ4U_SEPARATE_FUNCTION",
                  "LZ4U_ALIGN_TEST", "LZ4U_DEBUG", "LZ4U_DISTANCE_MAX",
                  "LZ4U_MEMORY_USAGE", "LZ4U_HASHLOG", "LZ4U_HASHTABLESIZE",
                  "LZ4U_STREAMSIZE", "LZ4U_STREAMHCSIZE", "LZ4U_MEM_COMPRESS",
                  "LZ4UHC_MEM_COMPRESS", "LZ4U_MAX_INPUT_SIZE",
                  "LZ4U_ACCELERATION_DEFAULT", "LZ4U_VERSION"):
        s = s.replace(macro, macro.replace("LZ4U", "LZ4", 1))
    return s

# Upstream headers, renamed the same way, kept beside the sources.
for name in ("lz4.h", "lz4hc.h"):
    s = adapt(name)
    s = s.replace('#include <stddef.h>', '#include <linux/types.h>')
    s = s.replace('#include <stdint.h>', '#include <linux/types.h>')
    Path("lib/lz4", name).write_text(prefix + s)

core = adapt("lz4.c")
core = core.replace('#include "lz4.h"', '#include "lz4.h"\n#include <linux/lz4.h>')
wrappers = r'''

/* Kernel API wrappers (this tree's include/linux/lz4.h) over LZ4 v1.12.0. */
int LZ4_compress_fast(const char *source, char *dest, int inputSize,
		      int maxOutputSize, int acceleration, void *wrkmem)
{
	return LZ4U_compress_fast_extState(wrkmem, source, dest, inputSize,
					   maxOutputSize, acceleration);
}
EXPORT_SYMBOL(LZ4_compress_fast);

int LZ4_compress_default(const char *source, char *dest, int inputSize,
			 int maxOutputSize, void *wrkmem)
{
	return LZ4_compress_fast(source, dest, inputSize, maxOutputSize,
				 1, wrkmem);
}
EXPORT_SYMBOL(LZ4_compress_default);

int LZ4_compress_destSize(const char *source, char *dest, int *sourceSizePtr,
			  int targetDestSize, void *wrkmem)
{
	/* Upstream destSize has no extState variant; use a stream state. */
	return LZ4U_compress_destSize_extState(wrkmem, source, dest,
					       sourceSizePtr, targetDestSize, 1);
}
EXPORT_SYMBOL(LZ4_compress_destSize);

int LZ4_decompress_safe(const char *source, char *dest, int compressedSize,
			int maxDecompressedSize)
{
	return LZ4U_decompress_safe(source, dest, compressedSize,
				    maxDecompressedSize);
}
EXPORT_SYMBOL(LZ4_decompress_safe);

int LZ4_decompress_fast(const char *source, char *dest, int originalSize)
{
	return LZ4U_decompress_fast(source, dest, originalSize);
}
EXPORT_SYMBOL(LZ4_decompress_fast);

int LZ4_decompress_safe_partial(const char *source, char *dest,
				int compressedSize, int targetOutputSize,
				int maxDecompressedSize)
{
	return LZ4U_decompress_safe_partial(source, dest, compressedSize,
					    targetOutputSize,
					    maxDecompressedSize);
}
EXPORT_SYMBOL(LZ4_decompress_safe_partial);
'''
Path("lib/lz4/lz4.c").write_text(prefix + core)
Path("lib/lz4/lz4_compress.c").write_text(
    prefix + '#include "lz4.c"\n' + wrappers)

hc = adapt("lz4hc.c")
hc = hc.replace('#include "lz4hc.h"', '#include "lz4hc.h"\n#include <linux/lz4.h>')
hc_wrappers = r'''

/* Kernel API wrappers over LZ4HC v1.12.0. */
int LZ4_compress_HC(const char *src, char *dst, int srcSize, int dstCapacity,
		    int compressionLevel, void *wrkmem)
{
	return LZ4U_compress_HC_extStateHC(wrkmem, src, dst, srcSize,
					     dstCapacity, compressionLevel);
}
EXPORT_SYMBOL(LZ4_compress_HC);

void LZ4_resetStreamHC(LZ4_streamHC_t *streamHCPtr, int compressionLevel)
{
	LZ4U_resetStreamHC((LZ4U_streamHC_t *)streamHCPtr,
			     compressionLevel);
}
EXPORT_SYMBOL(LZ4_resetStreamHC);
'''
Path("lib/lz4/lz4hc_compress.c").write_text(prefix + hc + hc_wrappers)

# Decompress object is now part of the upstream core object.
Path("lib/lz4/lz4_decompress.c").write_text(
    "/* LZ4 v1.12.0: decompression is in lz4_compress.c (upstream core). */\n"
    "#include <linux/module.h>\n")
print("LZ4 v1.12.0 core adapted into lib/lz4")
PY
# HC state size unchanged in v1.12.0 (262200, set in v9); verify only.
python3 - <<'PY'
from pathlib import Path
s = Path("include/linux/lz4.h").read_text()
for want in ("#define LZ4_STREAMHCSIZE        262200",
             "#define LZ4_STREAMHCSIZE_SIZET (262200 / sizeof(size_t))"):
    if s.count(want) != 1:
        raise SystemExit(f"LZ4 header: expected 1 of {want!r}, found {s.count(want)}")
print("LZ4 header: HC stream size 262200 verified for v1.12.0")
PY
echo "-- LZ4 v1.12.0 synced (kernel API preserved, format compatible)."
# Upstream LZ4 core triggers -Werror unused-macros / missing-prototypes
# (and potentially unused-function/parameter) under this tree's W=1 flags.
# Demote those to warnings for lib/lz4 only; covers lz4_compress,
# lz4hc_compress and lz4_decompress objects alike.
python3 - <<'PY'
from pathlib import Path
p = Path("lib/lz4/Makefile")
s = p.read_text()
old = "ccflags-y += -O3\n"
new = ("ccflags-y += -O3\n"
       "ccflags-y += -Wno-error=unused-macros -Wno-error=missing-prototypes\n"
       "ccflags-y += -Wno-error=unused-function -Wno-error=unused-parameter\n"
       "ccflags-y += -Wno-error=unused-variable -Wno-error=unused-but-set-variable\n"
       "ccflags-y += -Wno-error=macro-redefined -Wno-error=strict-prototypes\n")
if s.count(old) != 1:
    raise SystemExit(f"lib/lz4/Makefile: expected 1 of {old!r}, found {s.count(old)}")
p.write_text(s.replace(old, new))
print("lib/lz4/Makefile: upstream LZ4 warnings demoted from -Werror")
PY

# v11 launch boost pack: ROM init never sets input_boost_freq, so input
# boost was effectively off. Enable kernel-side at OC ceilings and lock
# against userspace zeroing: little cpu0-3 1996800, big cpu4-7 2457600,
# input_boost_ms 200 (floor), sched_boost_on_input on (locked).
python3 - <<'PY'
from pathlib import Path
p = Path("drivers/cpufreq/cpu-boost.c")
s = p.read_text()
def rep(old, new):
    global s
    if s.count(old) != 1:
        raise SystemExit(f"cpu-boost.c: expected 1 of {old!r}, found {s.count(old)}")
    s = s.replace(old, new)

rep("static unsigned int input_boost_ms = 40;",
    "static unsigned int input_boost_ms = 200;")
rep("static unsigned int sched_boost_on_input;",
    "static unsigned int sched_boost_on_input = 1;")
# Lock sched_boost_on_input on: any write keeps it 1.
rep("store_one(sched_boost_on_input);",
    "static ssize_t store_sched_boost_on_input(struct kobject *kobj,\n"
    "\t\t\t\t\t  struct kobj_attribute *attr,\n"
    "\t\t\t\t\t  const char *buf, size_t count)\n"
    "{\n\tsched_boost_on_input = 1;\n\treturn count;\n}")
# input_boost_ms floor of 200ms.
rep("store_one(input_boost_ms);",
    "static ssize_t store_input_boost_ms(struct kobject *kobj,\n"
    "\t\t\t\t    struct kobj_attribute *attr,\n"
    "\t\t\t\t    const char *buf, size_t count)\n"
    "{\n\tunsigned int val;\n\n"
    "\tif (sscanf(buf, \"%u\", &val) != 1)\n\t\treturn -EINVAL;\n"
    "\tinput_boost_ms = val < 200 ? 200 : val;\n\treturn count;\n}")
# Ignore zero freq writes (single-number form).
rep("\t\tfor_each_possible_cpu(i)\n\t\t\tper_cpu(sync_info, i).input_boost_freq = val;",
    "\t\tif (!val)\n\t\t\treturn count;\n"
    "\t\tfor_each_possible_cpu(i)\n\t\t\tper_cpu(sync_info, i).input_boost_freq = val;")
# Ignore zero freq writes (cpu:value pair form).
rep("\t\tper_cpu(sync_info, cpu).input_boost_freq = val;",
    "\t\tif (val)\n\t\t\tper_cpu(sync_info, cpu).input_boost_freq = val;")
# Defaults at init + enabled.
rep("\tfor_each_possible_cpu(cpu) {\n\t\ts = &per_cpu(sync_info, cpu);\n\t\ts->cpu = cpu;\n\t}",
    "\tfor_each_possible_cpu(cpu) {\n\t\ts = &per_cpu(sync_info, cpu);\n\t\ts->cpu = cpu;\n"
    "\t\ts->input_boost_freq = cpu < 4 ? 1996800 : 2457600;\n\t}\n"
    "\tinput_boost_enabled = true;")
p.write_text(s)
print("cpu-boost.c: v11 launch boost defaults locked (1996800/2457600, 200ms, sched boost on)")
PY
