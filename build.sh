#!/bin/bash

# Validate input arguments
echo "- Validating input arguments..."
if [ $# -lt 2 ]; then
    echo ""
    echo "Usage: $0 [device] [os]"
    echo "examples: $0 sweet lineage"
    echo ""
    exit 1
fi

# Load device and OS from input arguments
DEVICE="$1"
OS="$2"

# Keep a stable reference to the builder root: sourced device patch scripts
# may cd into the kernel tree to apply patches.
BUILDER_DIR="$(pwd)"

# Load CI environment
GITHUB_TOKEN="${GITHUB_TOKEN:-}"
BUILD_DATE="${BUILD_DATE:-$(date +%Y%m%d)}"
BUILD_TYPE="${BUILD_TYPE:-Testing}"
export GITHUB_TOKEN BUILD_DATE BUILD_TYPE

# Load CI github secrets silently
if [ -n "$GITHUB_TOKEN" ]; then
    git config --global url."https://x-access-token:$GITHUB_TOKEN@github.com/".insteadOf "https://github.com/"
fi

# Banner
echo " "
echo "==============================================="
echo "  ____            __   _   _                   "
echo " |  _ \ ___ _ __ / _| | \ | | ___  ___  _ __   "
echo " | |_) / _ \ '__| |_  |  \| |/ _ \/ _ \| '_ \  "
echo " |  __/  __/ |  |  _| | |\  |  __/ (_) | | | | "
echo " |_|   \___|_|  |_|   |_| \_|\___|\___/|_| |_| "
echo "==============================================="
echo " Build Script 3.1 - by Riaru Moda"
echo " https://t.me/trrflex"
echo " "

# Load device metadata
echo "-- Loading device settings..."
source "devices/$DEVICE/$OS.conf" || { echo "-- ERROR: could not load device settings"; exit 1; }

# Export build metadata for make and helper scripts
DEVICE_NAME="$DEVICE"
export DEVICE_NAME KBUILD_BUILD_USER KBUILD_BUILD_HOST

# Clone device source code
echo "-- Cloning kernel repository..."
if [ -n "${KERNEL_COMMIT:-}" ]; then
    mkdir -p "$KERNEL_DIR"
    git -C "$KERNEL_DIR" init -q
    git -C "$KERNEL_DIR" remote add origin "$KERNEL_REPO"
    git -C "$KERNEL_DIR" fetch --no-tags --depth=1 origin "$KERNEL_COMMIT" || {
        echo "-- ERROR: could not fetch pinned kernel commit $KERNEL_COMMIT"
        exit 1
    }
    git -C "$KERNEL_DIR" checkout --detach FETCH_HEAD || {
        echo "-- ERROR: could not check out pinned kernel commit $KERNEL_COMMIT"
        exit 1
    }
    ACTUAL_KERNEL_COMMIT="$(git -C "$KERNEL_DIR" rev-parse HEAD)"
    [ "$ACTUAL_KERNEL_COMMIT" = "$KERNEL_COMMIT" ] || {
        echo "-- ERROR: kernel commit mismatch: expected $KERNEL_COMMIT, got $ACTUAL_KERNEL_COMMIT"
        exit 1
    }
elif [ "$IS_DEPTH_CLONE" = "true" ]; then
    git clone --depth=1 --branch "$KERNEL_BRANCH" "$KERNEL_REPO" "$KERNEL_DIR" &> /dev/null || { echo "-- ERROR: failed to clone $KERNEL_REPO"; exit 1; }
else
    git clone --branch "$KERNEL_BRANCH" "$KERNEL_REPO" "$KERNEL_DIR" &> /dev/null || { echo "-- ERROR: failed to clone $KERNEL_REPO"; exit 1; }
fi

# Clone extra repositories: <repo>|<branch>|<target directory>
if [ "${#KERNEL_EXTRA_REPOS[@]}" -gt 0 ]; then
    echo "-- Cloning extra repositories..."
    for entry in "${KERNEL_EXTRA_REPOS[@]}"; do
        IFS='|' read -r repo branch target_dir <<< "$entry"
        if [ -z "$repo" ] || [ -z "$branch" ] || [ -z "$target_dir" ]; then
            echo "-- ERROR: invalid KERNEL_EXTRA_REPOS entry: $entry"
            exit 1
        fi
        echo "   -> $target_dir"
        mkdir -p "$(dirname "$KERNEL_DIR/$target_dir")"
        if [ "$IS_DEPTH_CLONE" = "true" ]; then
            git clone --depth=1 --branch "$branch" "$repo" "$KERNEL_DIR/$target_dir" &> /dev/null || { echo "-- ERROR: failed to clone $repo"; exit 1; }
        else
            git clone --branch "$branch" "$repo" "$KERNEL_DIR/$target_dir" &> /dev/null || { echo "-- ERROR: failed to clone $repo"; exit 1; }
        fi
    done
fi

# Some trees source Kconfig from submodules (e.g. drivers/kernelsu); a
# --depth=1 clone leaves them empty and the first config fails.
if [ -f "$KERNEL_DIR/.gitmodules" ]; then
    echo "-- Updating git submodules..."
    git -C "$KERNEL_DIR" submodule update --init --recursive --depth=1 &> /dev/null ||
        git -C "$KERNEL_DIR" submodule update --init --recursive &> /dev/null ||
        echo "-- WARNING: could not check out submodules (config may fail if Kconfig sources one)"
fi

# Determine kernel version from Makefile
cd $KERNEL_DIR
KERNEL_VERSION=$(awk -F'[[:space:]]*=[[:space:]]*' '/^VERSION/{v=$2} /^PATCHLEVEL/{print v"."$2; exit}' Makefile)
export KERNEL_VERSION
cd ..

# Set up clang compiler
cd $KERNEL_DIR
echo "-- Setting up compiler..."
if [ -n "$GITHUB_TOKEN" ]; then
    AUTH_HEADER=(-H "Authorization: Bearer $GITHUB_TOKEN")
else
    AUTH_HEADER=()
fi
if [[ "$OS" == "perf-neon" || "$OS" == "mglru-test" ]]; then
    TC_URLS="https://github.com/Neutron-Toolchains/clang-build-catalogue/releases/download/06092026/neutron-clang-06092026.tar.zst"
    TC_SHA256="531083928c8e37f6b31e324dbfd0b5a8323f989b1c57ff2c1368b889b5b1bd30"
else
    TC_URLS="$(curl -fsSL --retry 5 --retry-all-errors "${AUTH_HEADER[@]}" https://api.github.com/repos/Neutron-Toolchains/clang-build-catalogue/releases/latest | grep -o '"browser_download_url": *"[^"]*"' | head -n 1 | cut -d '"' -f 4)"
    [ -n "$TC_URLS" ] || { echo "-- ERROR: could not resolve toolchain URL"; exit 1; }
fi
CLANG_ROOT="$PWD/clang"
mkdir -p "$CLANG_ROOT"
PATH="$PWD/clang/bin/:$PATH"
MAKE_ARGS=(
	ARCH=arm64 LLVM=1 LLVM_IAS=1 LD=ld.lld
	CROSS_COMPILE=aarch64-linux-gnu- CROSS_COMPILE_COMPAT=arm-linux-gnueabi- CROSS_COMPILE_ARM32=arm-linux-gnueabi-
)

# Kconfig's as-version.sh probe breaks on the "ccache ... gcc-wrapper.py clang"
# prefix; config targets compile nothing, so probe with the bare compiler.
KCONFIG_CC="$CLANG_ROOT/bin/clang"

# Apply a kconfig target and abort with the relevant output if it fails
config_step() {
	local target="$1"
	{ yes "" 2>/dev/null || true; } | make O=out "${MAKE_ARGS[@]}" CC="$KCONFIG_CC" "$target" >> config.log 2>&1 || {
		echo "-- ERROR: '$target' failed"
		tail -n 40 config.log
		cp config.log ../config.log 2>/dev/null || true
		exit 1
	}
}
curl -fL --retry 5 --retry-all-errors --retry-delay 5 "${AUTH_HEADER[@]}" -o "neutron-clang.tar.zst" "$TC_URLS" || { echo "-- ERROR: failed to download toolchain: $TC_URLS"; exit 1; }
if [ -n "${TC_SHA256:-}" ]; then
    echo "$TC_SHA256  neutron-clang.tar.zst" | sha256sum --check --status || { echo "-- ERROR: pinned Clang archive SHA-256 mismatch"; exit 1; }
    echo "-- Verified pinned Clang archive SHA-256: $TC_SHA256"
fi
tar --zstd -C "$CLANG_ROOT" -xf "neutron-clang.tar.zst" || { echo "-- ERROR: failed to extract toolchain"; exit 1; }
rm -f "neutron-clang.tar.zst"

# Never let a broken toolchain silently fall back to the host gcc
if ! "$CLANG_ROOT/bin/clang" --version &> /dev/null; then
    echo "-- ERROR: clang is not usable at $CLANG_ROOT/bin/clang"
    exit 1
fi
if ! "$CLANG_ROOT/bin/ld.lld" --version &> /dev/null; then
    echo "-- ERROR: ld.lld is not usable at $CLANG_ROOT/bin/ld.lld"
    exit 1
fi
export PATH
echo "-- Compiler: $("$CLANG_ROOT/bin/clang" --version | head -n 1)"


if [[ "$OS" == "mglru-test" || "$OS" == "perf-neon" ]]; then
    PIPELINE_REPORT="../compiler-pipeline-audit.txt"
    : > "$PIPELINE_REPORT"
    {
        echo "Perf Neon compiler pipeline audit"
        echo "Compiler: $("$CLANG_ROOT/bin/clang" --version | head -n 1)"
        echo "Kernel optimization mode: -Os (CONFIG_CC_OPTIMIZE_FOR_SIZE=y; checked after Kconfig resolution)"
        echo "These probes audit pass scheduling; they do not prove every kernel function is transformed."
        echo
    } >> "$PIPELINE_REPORT"

    echo "-- Auditing IPSCCP in the Clang -Os optimization pipeline..."
    IPSCCP_SRC="$(mktemp /tmp/perf-neon-ipsccp-XXXXXX.c)"
    IPSCCP_LOG="$IPSCCP_SRC.log"
    cat > "$IPSCCP_SRC" <<'IPSCCP_C_EOF'
static int ipsccp_constant(void)
{
    return 41;
}

int ipsccp_probe(void)
{
    return ipsccp_constant();
}
IPSCCP_C_EOF
    if ! "$CLANG_ROOT/bin/clang" --target=aarch64-linux-gnu -Os -Xclang -fdebug-pass-manager -S -emit-llvm "$IPSCCP_SRC" -o /dev/null 2>"$IPSCCP_LOG"; then
        echo "-- ERROR: Clang -Os IPSCCP probe compilation failed."
        tail -n 40 "$IPSCCP_LOG" || true
        rm -f "$IPSCCP_SRC" "$IPSCCP_LOG"
        exit 1
    fi
    if grep -q "IPSCCPPass" "$IPSCCP_LOG"; then
        echo "-- Verified: IPSCCPPass is scheduled in the default -Os pipeline."
        echo "IPSCCP: observed in Clang -Os IR pipeline" >> "$PIPELINE_REPORT"
    else
        echo "-- WARNING: IPSCCPPass was not observed in the default -Os probe."
        echo "IPSCCP: NOT OBSERVED in Clang -Os IR pipeline" >> "$PIPELINE_REPORT"
        grep -i "pass" "$IPSCCP_LOG" | tail -n 30 >> "$PIPELINE_REPORT" || true
    fi
    rm -f "$IPSCCP_SRC" "$IPSCCP_LOG"

    echo "-- Auditing the AArch64 Machine Outliner in the default -Os codegen pipeline..."
    OUTLINER_SRC="$(mktemp /tmp/perf-neon-outliner-XXXXXX.c)"
    OUTLINER_LOG="$OUTLINER_SRC.log"
    cat > "$OUTLINER_SRC" <<'OUTLINER_C_EOF'
__attribute__((noinline)) int outliner_probe_a(int x)
{
    x = (x * 3) + 7;
    x = (x ^ 0x55) + 19;
    return (x * 5) - 11;
}

__attribute__((noinline)) int outliner_probe_b(int x)
{
    x = (x * 3) + 7;
    x = (x ^ 0x55) + 19;
    return (x * 5) - 11;
}
OUTLINER_C_EOF
    if ! "$CLANG_ROOT/bin/clang" --target=aarch64-linux-gnu -Os -mllvm --debug-pass=Structure -c "$OUTLINER_SRC" -o /dev/null 2>"$OUTLINER_LOG"; then
        echo "-- ERROR: AArch64 Machine Outliner -Os audit compilation failed."
        tail -n 80 "$OUTLINER_LOG" || true
        rm -f "$OUTLINER_SRC" "$OUTLINER_LOG"
        exit 1
    fi
    if grep -qiE "Machine.?Outliner" "$OUTLINER_LOG"; then
        echo "-- Verified: Machine Outliner is scheduled in the default AArch64 -Os codegen pipeline."
        echo "Machine Outliner: observed in AArch64 Clang -Os codegen pipeline" >> "$PIPELINE_REPORT"
    else
        echo "-- WARNING: Machine Outliner was not observed in the default AArch64 -Os codegen pipeline."
        echo "Machine Outliner: NOT OBSERVED in AArch64 Clang -Os codegen pipeline" >> "$PIPELINE_REPORT"
        grep -iE "Machine|Outliner" "$OUTLINER_LOG" | tail -n 40 >> "$PIPELINE_REPORT" || true
    fi
    echo "-- No forced --enable-machine-outliner=always flag is used."
    echo "Machine Outliner is not forced with --enable-machine-outliner=always." >> "$PIPELINE_REPORT"
    rm -f "$OUTLINER_SRC" "$OUTLINER_LOG"
fi

# Wrap the compiler with ccache when available (CI restores ~/.ccache).
# The compiler identity includes the resolved clang version and the wrapper
# hash, so a toolchain or wrapper change can never hit stale objects.
if command -v ccache &> /dev/null; then
    CLANG_ID="$("$CLANG_ROOT/bin/clang" --version | head -n 1)"
    # Older CAF trees (e.g. sm6150 4.14) don't ship scripts/gcc-wrapper.py.
    # Pointing ccache at a missing wrapper makes every compile fail.
    if [ -f scripts/gcc-wrapper.py ]; then
        KERNEL_CC="ccache $PWD/scripts/gcc-wrapper.py clang"
        WRAPPER_ID="$(sha256sum scripts/gcc-wrapper.py | cut -d' ' -f1)"
    else
        KERNEL_CC="ccache clang"
        WRAPPER_ID="none"
    fi
    export CCACHE_DIR="${CCACHE_DIR:-$HOME/.ccache}"
    export CCACHE_COMPILERCHECK="string:${CLANG_ID}:${WRAPPER_ID}"
    mkdir -p "$CCACHE_DIR"
    echo "-- Enabling ccache ($(ccache --version | head -n 1))..."
    echo "-- Kernel CC: $KERNEL_CC"
    ccache -z &> /dev/null || true
    MAKE_ARGS+=(
        CC="$KERNEL_CC"
        HOSTCC="ccache clang"
        HOSTCXX="ccache clang++"
    )
fi
cd ..

# Generate single main defconfig
echo "-- Generating generic kernel config..."
cd $KERNEL_DIR
mkdir -p out &> /dev/null
: > config.log
config_step "$MAIN_DEFCONFIG"
echo "-- Appending fragments to .config..."
for fragment in $COMMON_DEFCONFIG $DEVICE_DEFCONFIG $FEATURE_DEFCONFIG; do
    if [ -f "arch/arm64/configs/$fragment" ]; then
        echo "   -> Merging $fragment..."
        cat "arch/arm64/configs/$fragment" >> out/.config
    else
        echo "   -> Warning: Fragment arch/arm64/configs/$fragment not found!"
    fi
done
if [[ "$IS_SYNCCONFIG" == "true" ]]; then
    echo "-- Executing olddefconfig and syncconfig..."
    config_step olddefconfig
    config_step syncconfig
else
    echo "-- Executing olddefconfig and silentoldconfig..."
    config_step olddefconfig
    config_step silentoldconfig
fi
echo "-- Copying merged config to defconfig directory..."
cp out/.config arch/arm64/configs/"$DEVICE"_stock_defconfig || exit 1
cp out/.config arch/arm64/configs/"$DEVICE"_defconfig || exit 1
if [[ "$IS_SPOOF_DEFCONFIG" == "true" ]]; then
    echo "-- Hard code config.gz into kernel..."
    sed -i 's|\$(KCONFIG_CONFIG)|arch/arm64/configs/'"$DEVICE"'_stock_defconfig|g' kernel/Makefile
fi
echo "-- Cleaning up..."
rm -rf out &> /dev/null
echo "-- Exporting finalized kernel config..."
export FINAL_DEFCONFIG="arch/arm64/configs/"$DEVICE"_defconfig"
export COMPILE_DEFCONFIG="${DEVICE}_defconfig"
cd ..

# Load device specific patches
echo "-- Loading device specific patches..."
source "$BUILDER_DIR/scripts/patches.sh" || { echo "-- ERROR: device patch stage failed; aborting build."; exit 1; }

# Device patch scripts may cd into KERNEL_DIR while being sourced.
# Restore the builder root before loading builder-relative goodies.
cd "$BUILDER_DIR" || { echo "-- ERROR: could not return to builder root after patch stage."; exit 1; }

# Load goodies
echo "-- Loading goodies..."
source "$BUILDER_DIR/scripts/goodies.sh" || { echo "-- ERROR: goodies stage failed; aborting build."; exit 1; }

# Compile kernel
echo "-- Prepping build environment..."
cd "$KERNEL_DIR"
mkdir -p out &> /dev/null
echo "-- Parsing final defconfig..."
config_step "$COMPILE_DEFCONFIG"
if [[ "$IS_SYNCCONFIG" == "true" ]]; then
    echo "-- Executing olddefconfig and syncconfig..."
    config_step olddefconfig
    config_step syncconfig
else
    echo "-- Executing olddefconfig and silentoldconfig..."
    config_step olddefconfig
    config_step silentoldconfig
fi
if [[ "$OS" == "mglru-test" || "$OS" == "perf-neon" ]]; then
    echo "-- Verifying Perf Neon feature configuration..."
    REQUIRED_CONFIGS=(
        CONFIG_LRU_GEN
        CONFIG_LRU_GEN_ENABLED
        CONFIG_CC_OPTIMIZE_FOR_SIZE
        CONFIG_LTO_CLANG
        CONFIG_THINLTO
        CONFIG_SCHED_WALT
        CONFIG_PSI
        CONFIG_SCHED_TUNE
        CONFIG_CPU_FREQ_GOV_SCHEDUTIL
        CONFIG_CLEANCACHE
        CONFIG_BALANCE_ANON_FILE_RECLAIM
        CONFIG_ZRAM
        CONFIG_ZRAM_DEDUP
        CONFIG_KSU
        CONFIG_KSU_SUSFS
        CONFIG_KSU_SUSFS_SUS_PATH
        CONFIG_KSU_SUSFS_SUS_MOUNT
        CONFIG_KSU_SUSFS_SUS_KSTAT
        CONFIG_KSU_SUSFS_SPOOF_UNAME
        CONFIG_KSU_SUSFS_ENABLE_LOG
        CONFIG_KSU_SUSFS_HIDE_KSU_SUSFS_SYMBOLS
        CONFIG_KSU_SUSFS_SPOOF_CMDLINE_OR_BOOTCONFIG
        CONFIG_KSU_SUSFS_OPEN_REDIRECT
        CONFIG_KSU_SUSFS_SUS_MAP
        CONFIG_KSU_SUSFS_PRIORITY_UID_FILTER
        CONFIG_BBG
        CONFIG_NOMOUNT
        CONFIG_SECURITY_SELINUX_DEVELOP
        CONFIG_DM_CRYPT
        CONFIG_DM_DEFAULT_KEY
        CONFIG_DM_SNAPSHOT
        CONFIG_DM_UEVENT
        CONFIG_DM_VERITY
        CONFIG_DM_VERITY_FEC
        CONFIG_DM_BOW
        CONFIG_SYSVIPC
        CONFIG_NAMESPACES
        CONFIG_SECCOMP
        CONFIG_CGROUPS
        CONFIG_USER_NS
        CONFIG_OVERLAY_FS
        CONFIG_TMPFS_XATTR
        CONFIG_TMPFS_POSIX_ACL
        CONFIG_FW_LOADER_USER_HELPER
        CONFIG_NETFILTER
        CONFIG_IP_NF_NAT
        CONFIG_IP6_NF_NAT
        CONFIG_MACVLAN
        CONFIG_BLK_DEV_LOOP
        CONFIG_EXT4_FS
        CONFIG_FUSE_FS
        CONFIG_TUN
        CONFIG_VETH
    )
    for symbol in "${REQUIRED_CONFIGS[@]}"; do
        grep -qx "$symbol=y" out/.config || {
            echo "-- ERROR: required Perf Neon config $symbol is not enabled after Kconfig resolution."
            exit 1
        }
    done
    echo "-- Verified: MGLRU, -Os, LTO/ThinLTO, KernelSU/SUSFS, BBG, NoMount, security/storage and Droidspaces config selections are retained."
fi
echo "-- Compiling the kernel..."
set -o pipefail
make -j$(nproc --all) O=out "${MAKE_ARGS[@]}" 2>&1 | tee build.log
BUILD_STATUS=$?
set +o pipefail
if [ "$BUILD_STATUS" -ne 0 ]; then
    echo "-- ERROR: kernel compilation failed"
    cp build.log ../build.log 2>/dev/null || true
    cp config.log ../config.log 2>/dev/null || true
    cp out/.config ../final.config 2>/dev/null || true
    cd ..
    exit 1
fi
if [[ "$OS" == "mglru-test" || "$OS" == "perf-neon" ]]; then
    echo "-- Collecting loop-vectorizer remarks from selected kernel translation units..."
    LOOP_REPORT="../loop-optimization-report.txt"
    LOOP_LOG="../loop-vectorization.log"
    : > "$LOOP_REPORT"
    {
        echo "Perf Neon loop-vectorizer diagnostic report"
        echo "Kernel commit: $(git rev-parse HEAD)"
        echo "Compiler: $("$CLANG_ROOT/bin/clang" --version | head -n 1)"
        echo "Optimization mode: -Os (CONFIG_CC_OPTIMIZE_FOR_SIZE=y)"
        echo "The report records compiler remarks for selected real kernel translation units."
        echo "It is not a runtime benchmark and does not prove a speedup."
        echo
        echo "Final configuration:"
        grep -E '^(CONFIG_CC_OPTIMIZE_FOR_SIZE|CONFIG_LTO_CLANG|CONFIG_THINLTO)=' out/.config || true
        echo
        echo "Selected translation units:"
        printf '%s\n' kernel/sched/core.c kernel/sched/fair.c kernel/sched/walt.c mm/vmscan.c mm/memory.c mm/page_alloc.c mm/swap.c
    } >> "$LOOP_REPORT"

    LOOP_TARGETS=(
        kernel/sched/core.o
        kernel/sched/fair.o
        kernel/sched/walt.o
        mm/vmscan.o
        mm/memory.o
        mm/page_alloc.o
        mm/swap.o
    )
    for obj in "${LOOP_TARGETS[@]}"; do
        rm -f "out/$obj" "out/$(dirname "$obj")/.$(basename "$obj").cmd"
    done
    LOOP_DIAG_FLAGS="-Rpass=loop-vectorize -Rpass-missed=loop-vectorize -Rpass-analysis=loop-vectorize"
    if make -j"$(nproc --all)" O=out "${MAKE_ARGS[@]}" KCFLAGS="$LOOP_DIAG_FLAGS" V=1 "${LOOP_TARGETS[@]}" > "$LOOP_LOG" 2>&1; then
        VECTORIZED_COUNT="$(grep -ciE 'remark:.*vectorized loop' "$LOOP_LOG" || true)"
        MISSED_COUNT="$(grep -ciE 'remark:.*loop not vectorized|remark:.*not beneficial|remark:.*cannot identify' "$LOOP_LOG" || true)"
        {
            echo
            echo "Loop-vectorizer remarks from diagnostic recompilation:"
            echo "Vectorized-loop remarks: $VECTORIZED_COUNT"
            echo "Missed/analysis remarks: $MISSED_COUNT"
            echo
            echo "Remarks (first 160 lines):"
            grep -iE 'remark:.*(loop|vectoriz)' "$LOOP_LOG" | head -n 160 || true
            echo
            echo "Note: these are compile-time diagnostic remarks, not a speedup measurement."
            echo "The release Image.gz-dtb was already produced by the normal build before this diagnostic recompilation."
        } >> "$LOOP_REPORT"
    else
        echo "WARNING: targeted loop-vectorizer diagnostic recompilation failed; see loop-vectorization.log." | tee -a "$LOOP_REPORT"
        tail -n 100 "$LOOP_LOG" || true
    fi

    IMAGE_PATH="out/arch/arm64/boot/$IMAGE"
    if [ -f "$IMAGE_PATH" ]; then
        IMAGE_BYTES="$(wc -c < "$IMAGE_PATH" | tr -d ' ')"
        IMAGE_SHA256="$(sha256sum "$IMAGE_PATH" | awk '{print $1}')"
        echo "Candidate $IMAGE bytes: $IMAGE_BYTES" >> "$LOOP_REPORT"
        echo "Candidate $IMAGE SHA256: $IMAGE_SHA256" >> "$LOOP_REPORT"
        BASELINE_IMAGE_BYTES=16209983
        BASELINE_IMAGE_SHA256="e57ce8d2158f518ef5b398934ead519fd020af647027bcd996512e1209ac1eeb"
        echo "Boot-tested baseline Image.gz-dtb bytes: $BASELINE_IMAGE_BYTES" >> "$LOOP_REPORT"
        echo "Boot-tested baseline Image.gz-dtb SHA256: $BASELINE_IMAGE_SHA256" >> "$LOOP_REPORT"
        if [ "$IMAGE_SHA256" = "$BASELINE_IMAGE_SHA256" ]; then
            echo "Binary-identical to boot-tested baseline: yes" >> "$LOOP_REPORT"
        else
            echo "Binary-identical to boot-tested baseline: no (inspect build inputs and timestamps)" >> "$LOOP_REPORT"
        fi
    else
        echo "WARNING: built image not found at $IMAGE_PATH" >> "$LOOP_REPORT"
    fi
    echo "-- Loop optimization report saved to $LOOP_REPORT"
fi

echo "-- Exporting build versions..."
export KSU_NAME=$(grep -m 1 -e "-- BakaSU version name:" build.log | awk -F': ' '{print $2}' | tr -d '[:space:]')
export KSU_CODE=$(grep -m 1 -e "-- BakaSU version code:" build.log | awk -F': ' '{print $2}' | tr -d '[:space:]')
export SUSFS_VER=$(grep -m 1 -e "-- SUSFS_VERSION:" build.log | awk -F': ' '{print $2}' | tr -d '[:space:]')
export BBG_VER=$(grep -m 1 -e "-- BBG version:" build.log | awk -F': ' '{print $2}' | tr -d '[:space:]')
export NOMOUNT_VER=$(grep -m 1 "NOMOUNT_BASE_VERSION" fs/nomount/nomount.h 2>/dev/null | awk -F'"' '{print $2}' | tr -d '[:space:]')
cp build.log ../build.log
cp config.log ../config.log 2>/dev/null || true
cp out/.config ../final.config
cd ..
echo "-- Writing release info.txt..."
echo "KSU_NAME=${KSU_NAME:-N/A}" >> release_info.txt
echo "KSU_CODE=${KSU_CODE:-N/A}" >> release_info.txt
echo "SUSFS_VER=${SUSFS_VER:-N/A}" >> release_info.txt
echo "BBG_VER=${BBG_VER:-N/A}" >> release_info.txt
echo "NOMOUNT_VER=${NOMOUNT_VER:-N/A}" >> release_info.txt
{
    echo "builder_commit=${GITHUB_SHA:-unknown}"
    echo "kernel_commit=$(git -C "$KERNEL_DIR" rev-parse HEAD)"
    echo "kernel_submodules:"
    git -C "$KERNEL_DIR" submodule status --recursive || true
    echo "clang_archive_sha256=${TC_SHA256:-not-pinned-for-this-device}"
    echo "kernelsu_commit=${KSU_COMMIT:-not-set}"
    echo "susfs_commit=${SUSFS_COMMIT:-not-set}"
    echo "baseband_guard_commit=${BBG_COMMIT:-not-set}"
    echo "nomount_commit=${NOMOUNT_COMMIT:-not-set}"
    echo "droidspaces_backports_commit=${DROIDSPACES_BACKPORTS_REF:-not-set}"
    echo "droidspaces_oss_commit=${DROIDSPACES_OSS_REF:-not-set}"
    echo "anykernel3_commit=${ANYKERNEL3_COMMIT:-not-set}"
    echo "droidspaces_patches_applied=${DS_PATCH_APPLIED:-not-run}"
    echo "droidspaces_patches_skipped=${DS_PATCH_SKIPPED:-not-run}"
    echo "droidspaces_patches_failed=${DS_PATCH_FAILED:-not-run}"
    echo "boot_tested_baseline_image_sha256=e57ce8d2158f518ef5b398934ead519fd020af647027bcd996512e1209ac1eeb"
    echo "module_rel_crcs=not-enabled (not present in the resolved Linux 4.19 final.config)"
} > build-manifest.txt
cp "$BUILDER_DIR/deps.lock" release-deps.lock
cp "$BUILDER_DIR/docs/A9Y18QLTE_FEATURE_LEDGER.md" feature-ledger.txt

# AnyKernel3 / UNICA Flasher prep-up
if [[ "$IS_ANYKERNEL3" == "true" ]]; then
    echo "-- Cloning AnyKernel3 repository..."
    rm -rf AnyKernel3
    if [ -n "${ANYKERNEL3_COMMIT:-}" ]; then
        mkdir -p AnyKernel3
        git -C AnyKernel3 init -q
        git -C AnyKernel3 remote add origin https://github.com/riarumoda/AnyKernel3
        git -C AnyKernel3 fetch --no-tags --depth=1 origin "$ANYKERNEL3_COMMIT" || {
            echo "-- ERROR: could not fetch pinned AnyKernel3 commit $ANYKERNEL3_COMMIT"
            exit 1
        }
        git -C AnyKernel3 checkout --detach FETCH_HEAD || {
            echo "-- ERROR: could not check out pinned AnyKernel3 commit $ANYKERNEL3_COMMIT"
            exit 1
        }
        ACTUAL_AK3_COMMIT="$(git -C AnyKernel3 rev-parse HEAD)"
        [ "$ACTUAL_AK3_COMMIT" = "$ANYKERNEL3_COMMIT" ] || {
            echo "-- ERROR: AnyKernel3 commit mismatch: expected $ANYKERNEL3_COMMIT, got $ACTUAL_AK3_COMMIT"
            exit 1
        }
    else
        git clone https://github.com/riarumoda/AnyKernel3 AnyKernel3 --depth=1
    fi
    echo "-- Copying kernel image and dtb/dtbo to AnyKernel3..."
    cp "$KERNEL_DIR/out/arch/arm64/boot/$IMAGE" AnyKernel3/
    if [ -n "$DTB" ] && [ -f "$KERNEL_DIR/out/arch/arm64/boot/$DTB" ]; then cp "$KERNEL_DIR/out/arch/arm64/boot/$DTB" AnyKernel3/; fi
    if [ -n "$DTBO" ] && [ -f "$KERNEL_DIR/out/arch/arm64/boot/$DTBO" ]; then cp "$KERNEL_DIR/out/arch/arm64/boot/$DTBO" AnyKernel3/; fi
    echo "-- Updating AnyKernel3 settings..."
    sed -i "s/supported.versions=11-16/supported.versions=$VERSIONS/" AnyKernel3/anykernel.sh
    sed -i "s/sweet (sm6150)/$BANNER/g" AnyKernel3/banner
    echo "-- Updating AnyKernel3 device name..."
    if [[ "$IS_EXTENSIVE_DEVICE" == "true" ]]; then
        # Complex devices: replace both names and inject the remaining variants.
        sed -i "s/device.name1=sweet/device.name1=$DEVICE_1/" AnyKernel3/anykernel.sh
        sed -i "s/device.name2=sweetin/device.name2=$DEVICE_2/" AnyKernel3/anykernel.sh
        if [ -n "$DEVICE_EXTRA" ]; then
            DEVICE_INDEX=3
            DEVICE_LINES=""
            for device_name in $DEVICE_EXTRA; do
                DEVICE_LINES="${DEVICE_LINES:+$DEVICE_LINES\\n}device.name${DEVICE_INDEX}=${device_name}"
                DEVICE_INDEX=$((DEVICE_INDEX + 1))
            done
            sed -i "/device.name2=$DEVICE_2/a ${DEVICE_LINES}" AnyKernel3/anykernel.sh
        fi
    else
        # Simple devices: just replace the two default names.
        sed -i "s/device.name1=sweet/device.name1=$DEVICE_1/" AnyKernel3/anykernel.sh
        sed -i "s/device.name2=sweetin/device.name2=$DEVICE_2/" AnyKernel3/anykernel.sh
    fi
    echo "-- Updating kernel build type..."
    sed -i "s/KERNEL_BUILD_TYPE=\"Weekly\"/KERNEL_BUILD_TYPE=\"$BUILD_TYPE\"/" AnyKernel3/anykernel.sh
    echo "-- Zipping AnyKernel3 package..."
    [ -n "$ZIP_PREFIX" ] || { echo "-- ERROR: ZIP_PREFIX is not set in devices/$DEVICE/$OS.conf"; exit 1; }
    ZIPNAME="$ZIP_PREFIX-$BUILD_DATE.zip"
    cd AnyKernel3
    zip -rq9 "../$ZIPNAME" ./*
    cd ..
else
    echo "-- Prepping UNICA flasher..."
    source scripts/external/unica-sm7325.sh
fi
