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
#   speedbin ships it. Corner 8 voltage window raised (see below).
# Big cluster: 2208 -> 2457.6 MHz by copying the vendor speedbin0 top row
#   into the speedbin1 table (this device reports a 2208 MHz big-cluster cap).
#   Corner 7 voltage window raised (see below).
# cpufreq table and CPR corner-frequencies are updated to match.
echo "-- Applying SDM660 CPU overclock (little 1996.8 MHz, big 2457.6 MHz, raised voltage, no CPU thermal throttling)..."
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
# Raise top-corner voltage windows: ceiling 1068 -> 1120 mV, floor 844 -> 960 mV
# for pwrcl corner 8 and perfcl corner 7 (last entry of each list).
start = next(i for i, l in enumerate(lines) if "apc0_pwrcl_vreg:" in l)
for i in range(start, len(lines)):
    if "qcom,cpr-voltage-ceiling" in lines[i]:
        for j in range(i, i + 4):
            if "1068000 1068000 1068000" in lines[j]:
                lines[j] = lines[j].replace("1068000 1068000 1068000", "1068000 1068000 1120000")
                break
        break
for i in range(start, len(lines)):
    if "qcom,cpr-voltage-floor" in lines[i]:
        for j in range(i, i + 4):
            if "844000" in lines[j]:
                lines[j] = lines[j].replace("844000", "960000")
                break
        break
start = next(i for i, l in enumerate(lines) if "apc1_perfcl_vreg:" in l)
for prop, old_val, new_val in (("qcom,cpr-voltage-ceiling", "1068000", "1120000"),
                               ("qcom,cpr-voltage-floor", "844000", "960000")):
    for i in range(start, len(lines)):
        if prop in lines[i]:
            for j in range(i, i + 4):
                if old_val in lines[j]:
                    lines[j] = lines[j].replace(old_val, new_val, 1)
                    break
            break
Path(reg).write_text("".join(lines))
print("OC patch: regulator corner-frequencies updated (pwrcl x4, perfcl bin1 x1)")
print("OC patch: top-corner voltage windows raised (ceiling 1120 mV, floor 960 mV)")
PY
# Remove kernel CPU thermal throttling: no cpufreq cooling device, no LMH
# DCVS limits, no CPU-isolate cooling. Thermal sensors and emergency
# trips stay; userspace thermal services may still cap via sysfs.
# include/linux/cpu_cooling.h has a duplicate cpufreq_platform_cooling_register
# stub in the !CONFIG_CPU_THERMAL path (second copy under the THERMAL_OF else
# branch); remove it so the tree builds with CPU_THERMAL off.
python3 - <<'PYEOF'
from pathlib import Path
path = Path("include/linux/cpu_cooling.h")
src = path.read_text()
dup = """static inline struct thermal_cooling_device *
cpufreq_platform_cooling_register(struct cpufreq_policy *policy,
\t\t\t\t\tstruct cpu_cooling_ops *ops)
{
\treturn NULL;
}
#endif /* defined(CONFIG_THERMAL_OF) && defined(CONFIG_CPU_THERMAL) */"""
fixed = "#endif /* defined(CONFIG_THERMAL_OF) && defined(CONFIG_CPU_THERMAL) */"
if src.count(dup) != 1:
    raise SystemExit(f"cpu_cooling.h duplicate stub not found exactly once ({src.count(dup)})")
path.write_text(src.replace(dup, fixed))
print("Removed duplicate cpufreq_platform_cooling_register stub from cpu_cooling.h")
PYEOF
set_config "$FINAL_DEFCONFIG" "# CONFIG_CPU_THERMAL is not set" || exit $?
set_config "$FINAL_DEFCONFIG" "# CONFIG_QTI_THERMAL_LIMITS_DCVS is not set" || exit $?
set_config "$FINAL_DEFCONFIG" "# CONFIG_QTI_CPU_ISOLATE_COOLING_DEVICE is not set" || exit $?
echo "-- Kernel CPU thermal throttling disabled (CPU_THERMAL, LMH DCVS, CPU isolate cooling)."
echo "-- SDM660 CPU overclock applied: little 1996.8 MHz, big 2457.6 MHz."
