#!/bin/bash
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



# --- BORE (Burst-Oriented Response Enhancer) on EEVDF ---
# Port written for this tree: burst tracking skeleton follows the BORE
# concept (firelzrd/bore-scheduler); the mechanism is EEVDF-native here.
# A task's continuous runtime since it last slept/yielded ("burst") is
# turned into a penalty level. The penalty stretches the entity's EEVDF
# request slice, which pushes its virtual deadline later, so short-burst
# interactive tasks are picked ahead of long-burst CPU-bound ones.
# sysctl kernel.sched_bore=0 restores pure EEVDF slice behaviour.
# DELAY_DEQUEUE stays off (nodefer baseline) for this first BORE build.
echo "-- Applying BORE scheduler port on EEVDF..."
python3 - <<'PY'
from pathlib import Path

def replace_exact(path, old, new, count):
    p = Path(path)
    s = p.read_text()
    found = s.count(old)
    if found != count:
        raise SystemExit(f"BORE patch: expected {count} occurrence(s) in {path}, found {found}: {old[:80]!r}")
    p.write_text(s.replace(old, new))
    print(f"BORE patch: {path}: ok (x{count})")

# 1. Burst fields in sched_entity.
replace_exact("include/linux/sched.h",
    "\tu64\t\t\t\tslice;\n",
    "\tu64\t\t\t\tslice;\n"
    "#ifdef CONFIG_SCHED_BORE\n"
    "\tu64\t\t\t\tburst_time;\n"
    "\tu16\t\t\t\tburst_prev_penalty;\n"
    "\tu16\t\t\t\tburst_curr_penalty;\n"
    "\tu16\t\t\t\tburst_penalty;\n"
    "#endif\n", 1)

# 2. Sysctl externs.
replace_exact("include/linux/sched/sysctl.h",
    "extern unsigned int sysctl_sched_base_slice;",
    "extern unsigned int sysctl_sched_base_slice;\n"
    "#ifdef CONFIG_SCHED_BORE\n"
    "extern unsigned int sysctl_sched_bore;\n"
    "extern unsigned int sysctl_sched_burst_penalty_offset;\n"
    "extern unsigned int sysctl_sched_burst_penalty_scale;\n"
    "#endif", 1)

# 3. BORE helpers + tunables in fair.c, before sched_slice().
bore_helpers = r'''
#ifdef CONFIG_SCHED_BORE
/*
 * BORE (Burst-Oriented Response Enhancer) port for this EEVDF tree.
 *
 * Each fair task accumulates burst_time: continuous runtime since it
 * last slept or yielded. Past a tolerance (2^offset ns, 16ms by
 * default) the burst earns a penalty level that grows logarithmically.
 * The penalty stretches the EEVDF request slice in bore_sched_slice(),
 * moving the virtual deadline later, so bursty CPU-bound tasks yield
 * the CPU to short-burst interactive ones. Setting
 * kernel.sched_bore=0 restores the stock base slice for everyone.
 */
unsigned int sysctl_sched_bore = 1;
unsigned int sysctl_sched_burst_penalty_offset = 24;
unsigned int sysctl_sched_burst_penalty_scale = 1536;

static bool bore_eligible(struct sched_entity *se)
{
	struct task_struct *p;

	if (!entity_is_task(se))
		return false;
	p = task_of(se);
	return !(p->flags & PF_KTHREAD) &&
		(p->policy == SCHED_NORMAL || p->policy == SCHED_BATCH);
}

static u16 bore_calc_penalty(u64 burst_time)
{
	unsigned int greed, scale;

	if (!sysctl_sched_bore || !burst_time)
		return 0;
	greed = ilog2(burst_time);
	if (greed <= sysctl_sched_burst_penalty_offset)
		return 0;
	scale = min_t(unsigned int, sysctl_sched_burst_penalty_scale, 8192);
	greed = (greed - sysctl_sched_burst_penalty_offset) * scale >> 10;
	return min_t(unsigned int, greed, 20);
}

static void bore_update_curr(struct sched_entity *se, u64 delta_exec)
{
	if (!bore_eligible(se))
		return;
	if (!sysctl_sched_bore) {
		se->burst_time = 0;
		se->burst_curr_penalty = 0;
		se->burst_prev_penalty = 0;
		se->burst_penalty = 0;
		return;
	}
	se->burst_time += delta_exec;
	se->burst_curr_penalty = bore_calc_penalty(se->burst_time);
	se->burst_penalty = max(se->burst_prev_penalty,
				se->burst_curr_penalty);
}

static void bore_restart_burst(struct task_struct *p)
{
	struct sched_entity *se = &p->se;

	if (!bore_eligible(se))
		return;
	se->burst_prev_penalty = (se->burst_prev_penalty +
				  se->burst_curr_penalty) / 2;
	se->burst_curr_penalty = 0;
	se->burst_time = 0;
	se->burst_penalty = se->burst_prev_penalty;
}

static u64 bore_sched_slice(struct sched_entity *se)
{
	unsigned int penalty;

	if (!sysctl_sched_bore || !bore_eligible(se))
		return sysctl_sched_base_slice;
	penalty = min_t(unsigned int, se->burst_penalty, 12);
	return sysctl_sched_base_slice +
		((u64)sysctl_sched_base_slice * penalty >> 2);
}
#else
static inline void bore_update_curr(struct sched_entity *se, u64 delta_exec) {}
static inline void bore_restart_burst(struct task_struct *p) {}
static inline u64 bore_sched_slice(struct sched_entity *se)
{
	return sysctl_sched_base_slice;
}
#endif

'''
replace_exact("kernel/sched/fair.c",
    "/*\n * EEVDF uses a per-entity request slice instead of the CFS latency period.\n */",
    bore_helpers.lstrip("\n") +
    "/*\n * EEVDF uses a per-entity request slice instead of the CFS latency period.\n */", 1)

# 4. Slice assignment: update_deadline() and place_entity().
replace_exact("kernel/sched/fair.c",
    "\tif (!se->custom_slice)\n\t\tse->slice = sysctl_sched_base_slice;",
    "\tif (!se->custom_slice)\n\t\tse->slice = bore_sched_slice(se);", 2)

# 5. Burst accounting in update_curr().
replace_exact("kernel/sched/fair.c",
    "\tcurr->vruntime += calc_delta_fair(delta_exec, curr);",
    "\tcurr->vruntime += calc_delta_fair(delta_exec, curr);\n"
    "\tbore_update_curr(curr, delta_exec);", 1)

# 6. Burst restart on sleep (dequeue) and yield.
replace_exact("kernel/sched/fair.c",
    "static bool dequeue_task_fair(struct rq *rq, struct task_struct *p, int flags)\n"
    "{\n"
    "\tstruct cfs_rq *cfs_rq;\n"
    "\tstruct sched_entity *se = &p->se;\n"
    "\tint task_sleep = flags & DEQUEUE_SLEEP;",
    "static bool dequeue_task_fair(struct rq *rq, struct task_struct *p, int flags)\n"
    "{\n"
    "\tstruct cfs_rq *cfs_rq;\n"
    "\tstruct sched_entity *se = &p->se;\n"
    "\tint task_sleep = flags & DEQUEUE_SLEEP;\n"
    "\n"
    "\tif (task_sleep)\n"
    "\t\tbore_restart_burst(p);", 1)

replace_exact("kernel/sched/fair.c",
    "\tset_skip_buddy(se);\n}",
    "\tbore_restart_burst(curr);\n"
    "\tset_skip_buddy(se);\n}", 1)

# 7. Fork inheritance: child starts with the parent's penalty level.
replace_exact("kernel/sched/core.c",
    "\tp->se.sched_delayed\t\t= 0;",
    "\tp->se.sched_delayed\t\t= 0;\n"
    "#ifdef CONFIG_SCHED_BORE\n"
    "\tp->se.burst_time\t\t= 0;\n"
    "\tp->se.burst_curr_penalty\t= 0;\n"
    "\tp->se.burst_prev_penalty\t= current->se.burst_penalty;\n"
    "\tp->se.burst_penalty\t\t= p->se.burst_prev_penalty;\n"
    "#endif", 1)

# 8. Sysctls (always visible, not gated on CONFIG_SCHED_DEBUG).
bore_sysctls = """#ifdef CONFIG_SCHED_BORE
\t{
\t\t.procname\t= "sched_bore",
\t\t.data\t\t= &sysctl_sched_bore,
\t\t.maxlen\t\t= sizeof(unsigned int),
\t\t.mode\t\t= 0644,
\t\t.proc_handler\t= proc_dointvec_minmax,
\t\t.extra1\t\t= &zero,
\t\t.extra2\t\t= &one,
\t},
\t{
\t\t.procname\t= "sched_burst_penalty_offset",
\t\t.data\t\t= &sysctl_sched_burst_penalty_offset,
\t\t.maxlen\t\t= sizeof(unsigned int),
\t\t.mode\t\t= 0644,
\t\t.proc_handler\t= proc_dointvec,
\t},
\t{
\t\t.procname\t= "sched_burst_penalty_scale",
\t\t.data\t\t= &sysctl_sched_burst_penalty_scale,
\t\t.maxlen\t\t= sizeof(unsigned int),
\t\t.mode\t\t= 0644,
\t\t.proc_handler\t= proc_dointvec,
\t},
#endif
"""
replace_exact("kernel/sysctl.c",
    "#ifdef CONFIG_SCHED_DEBUG\n\t{\n\t\t.procname       = \"sched_cstate_aware\",",
    bore_sysctls +
    "#ifdef CONFIG_SCHED_DEBUG\n\t{\n\t\t.procname       = \"sched_cstate_aware\",", 1)

# 9. Kconfig option.
replace_exact("init/Kconfig",
    "menu \"Scheduler features\"\n",
    "menu \"Scheduler features\"\n"
    "\n"
    "config SCHED_BORE\n"
    "\tbool \"Burst-Oriented Response Enhancer (BORE) scheduler\"\n"
    "\thelp\n"
    "\t  BORE tracks each fair task's burst time (continuous runtime\n"
    "\t  since it last slept or yielded) and penalizes long-burst\n"
    "\t  CPU-bound tasks by stretching their EEVDF request slice,\n"
    "\t  prioritizing short-burst interactive tasks. Runtime tunable\n"
    "\t  via kernel.sched_bore (0 restores pure EEVDF behaviour).\n"
    "\n"
    "\t  If in doubt, say N.\n", 1)

print("BORE patch: all replacements applied")
PY
set_config "$FINAL_DEFCONFIG" CONFIG_SCHED_BORE=y || exit $?
echo "-- BORE scheduler applied (kernel.sched_bore sysctl, thermal on)."
