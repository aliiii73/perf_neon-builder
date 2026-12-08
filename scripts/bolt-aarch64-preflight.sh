#!/usr/bin/env bash
set -Eeuo pipefail

VMLINUX="${1:-}"
if [[ -z "$VMLINUX" || ! -s "$VMLINUX" ]]; then
    echo "BOLT PREFLIGHT ERROR: expected a non-empty vmlinux path." >&2
    exit 2
fi

BOLT_BIN="${LLVM_BOLT:-}"
if [[ -z "$BOLT_BIN" ]]; then
    BOLT_BIN="$(command -v llvm-bolt-23 || command -v llvm-bolt || true)"
fi
if [[ -z "$BOLT_BIN" || ! -x "$BOLT_BIN" ]]; then
    echo "BOLT PREFLIGHT ERROR: llvm-bolt executable not found." >&2
    exit 2
fi

READELF_BIN="${LLVM_READELF:-$(command -v llvm-readelf || command -v readelf || true)}"
if [[ -z "$READELF_BIN" ]]; then
    echo "BOLT PREFLIGHT ERROR: llvm-readelf/readelf not found." >&2
    exit 2
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

echo "=== BOLT tool ==="
"$BOLT_BIN" --version
echo "=== Input ELF ==="
"$READELF_BIN" -h "$VMLINUX" > "$TMP_DIR/elf-header.txt"
grep -E 'Class:|Data:|Type:|Machine:' "$TMP_DIR/elf-header.txt" || true
if ! grep -Eq 'Machine:.*AArch64' "$TMP_DIR/elf-header.txt"; then
    echo "BOLT PREFLIGHT ERROR: vmlinux is not an AArch64 ELF." >&2
    exit 1
fi

# Capture readelf output before searching it. Piping LLVM's readelf into
# grep -q closes the pipe early and can make LLVM report a Broken pipe.
"$READELF_BIN" -Ws "$VMLINUX" > "$TMP_DIR/symbols.txt"
FUNC_COUNT="$(awk '$4 == "FUNC" { n++ } END { print n+0 }' "$TMP_DIR/symbols.txt")"
echo "Function symbols found: $FUNC_COUNT"
if [[ "$FUNC_COUNT" -eq 0 ]]; then
    echo "BOLT PREFLIGHT ERROR: no STT_FUNC entries in the ELF symbol table." >&2
    echo "Symbol table sections:" >&2
    "$READELF_BIN" -S "$VMLINUX" > "$TMP_DIR/sections.txt"
    grep -E 'symtab|dynsym|rela.text' "$TMP_DIR/sections.txt" || true
    exit 1
fi

"$READELF_BIN" -S "$VMLINUX" > "$TMP_DIR/sections.txt"
if grep -Fq ".rela.text" "$TMP_DIR/sections.txt"; then
    echo "Relocations: .rela.text is present."
else
    echo "WARNING: .rela.text is absent; function reordering stays disabled in this preflight."
fi

OUTPUT="$TMP_DIR/vmlinux.bolt-preflight"
echo "=== BOLT parser + CFG / rewrite smoke test ==="
"$BOLT_BIN" "$VMLINUX" -o "$OUTPUT" \
    --reorder-blocks=none \
    --reorder-functions=none \
    --dyno-stats

if [[ ! -s "$OUTPUT" ]]; then
    echo "BOLT PREFLIGHT ERROR: BOLT did not produce an output ELF." >&2
    exit 1
fi
"$READELF_BIN" -h "$OUTPUT" > "$TMP_DIR/output-header.txt"
if ! grep -Eq 'Machine:.*AArch64' "$TMP_DIR/output-header.txt"; then
    echo "BOLT PREFLIGHT ERROR: output is not an AArch64 ELF." >&2
    exit 1
fi

echo "BOLT_PREFLIGHT=PASS"
echo "NOTE: This is only an ELF/CFG processing test. The output was discarded."
echo "NOTE: No BOLT output was installed, boot-packed, or used to replace vmlinux."
