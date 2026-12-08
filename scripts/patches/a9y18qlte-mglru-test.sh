#!/bin/bash
# MGLRU backport sourced from Fleux's Linux 4.19.325 implementation.
# Source: daliboss/fleux commit 392b6788c2c9dd0a4055ce986a9fe4c6f0c7fe95
# Parent: 5afb5122951c4d38e5c340758b5fc53a8372568a
set -euo pipefail

# Keep the already-tested EEVDF kernel branch and its device build settings.
source scripts/patches/a9y18qlte-eevdf-test.sh || {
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
git apply --3way --index "$MERGE_PATCH" || {
    echo "Fatal: three-way merge reported conflicts in the SDM660 VM code"
    git status --short
    git diff --cc -- mm/swap.c mm/vmscan.c || true
    exit 1
}
if [ -n "$(git ls-files -u)" ]; then
    echo "Fatal: unresolved three-way merge entries remain"
    git status --short
    git diff --cc -- mm/swap.c mm/vmscan.c || true
    exit 1
fi
# Keep the builder's normal working-tree patch flow; no staged changes needed.
git reset -q -- mm/swap.c mm/vmscan.c
git diff --check -- mm/swap.c mm/vmscan.c || {
    echo "Fatal: whitespace or patch integrity check failed after merge"
    exit 1
}

set_config "$FINAL_DEFCONFIG" CONFIG_LRU_GEN=y CONFIG_LRU_GEN_ENABLED=y || exit $?
set_config "$FINAL_DEFCONFIG" "# CONFIG_LRU_GEN_STATS is not set" || exit $?

echo "Fleux MGLRU source backport merged into SDM660 tree; EEVDF baseline preserved."
