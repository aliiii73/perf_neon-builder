#!/usr/bin/env bash
set -euo pipefail

# Experimental AArch64 MLGO register-allocation toolchain.
# This intentionally builds a separate compiler and never modifies the kernel
# source or the normal Neutron Clang download path.

LLVM_COMMIT="f42c87ba2c70219b1f4ad1f031a5b6a1ea6603fb"
MODEL_URL="https://github.com/beakthoven/mlgo-linux-kernel/releases/download/regalloc-evict-v6.6.8-arm64-1/regalloc-evict-linux-v6.6.8-arm64-1.tar.zst"
ROOT="${RUNNER_TEMP:-/tmp}/perf-neon-mlgo"
SRC="${ROOT}/llvm-project"
MODEL_ARCHIVE="${ROOT}/regalloc-evict-arm64.tar.zst"
MODEL_ROOT="${ROOT}/model"
BUILD="${ROOT}/build"
INSTALL="${GITHUB_WORKSPACE:-$(pwd)}/mlgo-clang"

mkdir -p "$ROOT" "$MODEL_ROOT" "$INSTALL"

echo "== LLVM source =="
git init "$SRC"
git -C "$SRC" remote add origin https://github.com/llvm/llvm-project.git
git -C "$SRC" fetch --depth=1 origin "$LLVM_COMMIT"
git -C "$SRC" checkout --detach FETCH_HEAD
test "$(git -C "$SRC" rev-parse HEAD)" = "$LLVM_COMMIT"

echo "== AArch64 MLGO register-allocation model =="
curl -fL --retry 5 --retry-all-errors "$MODEL_URL" -o "$MODEL_ARCHIVE"
tar --zstd -xf "$MODEL_ARCHIVE" -C "$MODEL_ROOT"
MODEL_DIR="$(find "$MODEL_ROOT" -type f -name saved_model.pb -print -quit | xargs -r dirname)"
if [[ -z "$MODEL_DIR" || ! -f "$MODEL_DIR/saved_model.pb" ]]; then
    echo "ERROR: release archive does not contain a TensorFlow SavedModel."
    find "$MODEL_ROOT" -maxdepth 4 -type f -print | head -80
    exit 1
fi
echo "MLGO model directory: $MODEL_DIR"

echo "== TensorFlow AOT =="
TF_PATH="$(python -c 'import os, tensorflow as tf; print(os.path.dirname(tf.__file__))')"
command -v saved_model_cli
echo "TensorFlow path: $TF_PATH"

echo "== Configure LLVM 24 with the AArch64 RA eviction model =="
cmake -G Ninja \
    -S "$SRC/llvm" \
    -B "$BUILD" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX="$INSTALL" \
    -DLLVM_ENABLE_PROJECTS="clang;lld" \
    -DLLVM_TARGETS_TO_BUILD="AArch64;ARM;X86" \
    -DLLVM_DISTRIBUTION_COMPONENTS="clang;clang-resource-headers;lld;libclang-headers;llvm-ar;llvm-as;llvm-nm;llvm-objcopy;llvm-objdump;llvm-readelf;llvm-strip" \
    -DCLANG_DEFAULT_LINKER=lld \
    -DCLANG_DEFAULT_OBJCOPY=llvm-objcopy \
    -DLIBCLANG_BUILD_STATIC=OFF \
    -DLLVM_ENABLE_LTO=OFF \
    -DLLVM_ENABLE_PIC=ON \
    -DLLVM_ENABLE_LLD=ON \
    -DLLVM_ENABLE_ZLIB=ON \
    -DLLVM_ENABLE_ZSTD=ON \
    -DLLVM_USE_STATIC_ZSTD=OFF \
    -DLLVM_ENABLE_TERMINFO=OFF \
    -DLLVM_ENABLE_LIBEDIT=OFF \
    -DLLVM_ENABLE_LIBXML2=OFF \
    -DLLVM_INCLUDE_TESTS=OFF \
    -DLLVM_INCLUDE_EXAMPLES=OFF \
    -DLLVM_INCLUDE_BENCHMARKS=OFF \
    -DLLVM_INCLUDE_DOCS=OFF \
    -DLLVM_BUILD_TOOLS=ON \
    -DLLVM_INSTALL_UTILS=ON \
    -DTENSORFLOW_AOT_PATH="$TF_PATH" \
    -DLLVM_RAEVICT_MODEL_PATH="$MODEL_DIR" \
    -DLLVM_INLINER_MODEL_PATH=none

echo "== Build distribution =="
cmake --build "$BUILD" --target distribution --parallel 2
cmake --build "$BUILD" --target install-distribution --parallel 2

echo "== Verify MLGO model was compiled into LLVM =="
MODEL_HEADER="$(find "$BUILD" -type f -name RegAllocEvictModel.h -print -quit)"
MODEL_OBJECT="$(find "$BUILD" -type f -name RegAllocEvictModel.o -print -quit)"
if [[ -z "$MODEL_HEADER" || -z "$MODEL_OBJECT" ]]; then
    echo "ERROR: MLGO AOT model header/object was not generated."
    find "$BUILD" -iname '*RegAlloc*Model*' -print | head -100
    exit 1
fi
echo "Model header: $MODEL_HEADER"
echo "Model object: $MODEL_OBJECT"

echo "== Verify compiler and linker =="
"$INSTALL/bin/clang" --version
"$INSTALL/bin/ld.lld" --version
"$INSTALL/bin/llvm-objdump" --version

echo "== AArch64 register-allocation MLGO smoke test =="
cat > "$ROOT/ra-probe.c" <<'C_EOF'
typedef unsigned long long u64;

__attribute__((noinline))
u64 mlgo_register_pressure(u64 a, u64 b, u64 c, u64 d,
                           u64 e, u64 f, u64 g, u64 h,
                           u64 i, u64 j, u64 k, u64 l,
                           u64 m, u64 n, u64 o, u64 p) {
    u64 v0 = a + 1,  v1 = b + 3,  v2 = c + 5,  v3 = d + 7;
    u64 v4 = e + 11, v5 = f + 13, v6 = g + 17, v7 = h + 19;
    u64 v8 = i + 23, v9 = j + 29, v10 = k + 31, v11 = l + 37;
    u64 v12 = m + 41, v13 = n + 43, v14 = o + 47, v15 = p + 53;
    __asm__ volatile("" : "+r"(v0), "+r"(v1), "+r"(v2), "+r"(v3),
                           "+r"(v4), "+r"(v5), "+r"(v6), "+r"(v7),
                           "+r"(v8), "+r"(v9), "+r"(v10), "+r"(v11),
                           "+r"(v12), "+r"(v13), "+r"(v14), "+r"(v15));
    return v0 ^ v1 ^ v2 ^ v3 ^ v4 ^ v5 ^ v6 ^ v7 ^
           v8 ^ v9 ^ v10 ^ v11 ^ v12 ^ v13 ^ v14 ^ v15;
}
C_EOF

"$INSTALL/bin/clang" \
    --target=aarch64-linux-gnu \
    -O2 -fno-unroll-loops \
    -mllvm -regalloc=greedy \
    -mllvm -regalloc-enable-advisor=release \
    -c "$ROOT/ra-probe.c" -o "$ROOT/ra-probe.o"

"$INSTALL/bin/llvm-objdump" -d "$ROOT/ra-probe.o" > "$ROOT/ra-probe.disasm"
grep -q 'mlgo_register_pressure' "$ROOT/ra-probe.disasm"

echo "MLGO AArch64 register-allocation smoke test: PASS"
echo "LLVM commit: $LLVM_COMMIT"
echo "Model: regalloc-evict-v6.6.8-arm64-1"
echo "Compiler: $("$INSTALL/bin/clang" --version | head -n 1)"
echo "Output: $INSTALL"
