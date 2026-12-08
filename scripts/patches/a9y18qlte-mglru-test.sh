#!/bin/bash
# MGLRU backport sourced from Fleux's Linux 4.19.325 implementation.
# Source: daliboss/fleux commit 392b6788c2c9dd0a4055ce986a9fe4c6f0c7fe95
# Parent: 5afb5122951c4d38e5c340758b5fc53a8372568a
set -euo pipefail

# Preserve the existing EEVDF baseline and its build configuration.
source scripts/patches/a9y18qlte-eevdf-test.sh || {
    echo "Fatal: EEVDF baseline setup failed"
    exit 1
}
cd "$KERNEL_DIR" || exit 1

PATCH_URL="https://gitlab.com/daliboss/fleux/-/commit/392b6788c2c9dd0a4055ce986a9fe4c6f0c7fe95.patch"
RAW_PATCH="/tmp/fleux-mglru.patch"
PORTABLE_PATCH="/tmp/fleux-mglru-a9y18qlte.patch"

echo "-- Downloading Fleux MGLRU backport (Linux 4.19.325)..."
curl -fLsS --retry 3 "$PATCH_URL" -o "$RAW_PATCH"
test -s "$RAW_PATCH" || { echo "Fatal: downloaded Fleux MGLRU patch is empty"; exit 1; }

# The source commit includes only one device-specific defconfig. Drop it;
# the builder's a9y18qlte config is authoritative for this target.
python3 - "$RAW_PATCH" "$PORTABLE_PATCH" <<'PY'
from pathlib import Path
import re
import sys

src = Path(sys.argv[1]).read_text()
matches = list(re.finditer(r"(?m)^diff --git a/(\S+) b/(\S+)[ \t]*$", src))
if not matches:
    raise SystemExit("Fleux MGLRU patch: no git diff sections found")

chunks = []
kept = []
skipped = []
for i, match in enumerate(matches):
    end = matches[i + 1].start() if i + 1 < len(matches) else len(src)
    chunk = src[match.start():end]
    path_a, path_b = match.group(1), match.group(2)
    if path_a != path_b:
        raise SystemExit(f"Unexpected rename in Fleux patch: {path_a} -> {path_b}")
    if path_a == "arch/arm64/configs/fleur_defconfig":
        skipped.append(path_a)
        continue
    kept.append(path_a)
    chunks.append(chunk)

if not kept:
    raise SystemExit("Fleux MGLRU patch: no portable source changes remain")
if "mm/vmscan.c" not in kept or "include/linux/mmzone.h" not in kept:
    raise SystemExit("Fleux MGLRU patch is incomplete: core VM files are missing")

Path(sys.argv[2]).write_text("".join(chunks))
print(f"Prepared {len(kept)} Fleux MGLRU source-file diffs; excluded: {', '.join(skipped)}")
PY

echo "-- Checking Fleux MGLRU patch against the SDM660 4.19.325 tree..."
patch --dry-run -p1 --fuzz=5 < "$PORTABLE_PATCH" || {
    echo "Fatal: Fleux MGLRU patch does not apply cleanly to the current a9y18qlte tree"
    exit 1
}
patch -p1 --fuzz=5 < "$PORTABLE_PATCH"

# The builder resolves the final defconfig after this hook, so stage the
# symbols in that defconfig rather than relying on a transient .config edit.
set_config "$FINAL_DEFCONFIG" CONFIG_LRU_GEN=y CONFIG_LRU_GEN_ENABLED=y || exit $?
set_config "$FINAL_DEFCONFIG" "# CONFIG_LRU_GEN_STATS is not set" || exit $?

echo "Fleux MGLRU source backport applied; Kconfig options staged."
