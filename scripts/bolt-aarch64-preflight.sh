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

echo "=== BOLT tool ==="
"$BOLT_BIN" --version
echo "=== Input ELF ==="
"$READELF_BIN" -h "$VMLINUX" | grep -E 'Class:|Data:|Type:|Machine:'
if ! "$READELF_BIN" -h "$VMLINUX" | grep -Eq 'Machine:.*AArch64'; then
    echo "BOLT PREFLIGHT ERROR: vmlinux is not an AArch64 ELF." >&2
    exit 1
fi

if ! "$READELF_BIN" -Ws "$VMLINUX" | grep -q ' FUNC '; then
    echo "BOLT PREFLIGHT ERROR: no function symbols found; BOLT needs an unstripped symbol table." >&2
    exit 1
fi

if "$READELF_BIN" -S "$VMLINUX" | grep -q '\\.rela\\.text'; then
    echo "Relocations: .rela.text is present."
else
    echo "WARNING: .rela.text is absent; function reordering stays disabled in this preflight."
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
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
if ! "$READELF_BIN" -h "$OUTPUT" | grep -Eq 'Machine:.*AArch64'; then
    echo "BOLT PREFLIGHT ERROR: output is not an AArch64 ELF." >&2
    exit 1
fi

echo "BOLT_PREFLIGHT=PASS"
echo "NOTE: This is only an ELF/CFG processing test. The output was discarded."
echo "NOTE: No BOLT output was installed, boot-packed, or used to replace vmlinux."
