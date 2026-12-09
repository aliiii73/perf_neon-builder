# Perf Neon — Galaxy A9 2018 feature and validation ledger

Target: Samsung Galaxy A9 2018 (SM-A920F / a9y18qlte), Qualcomm SDM660.  
Kernel tree: Linux 4.19.325, pinned at `0513c1527449d2affb110b9de3fcefe6f7854c1c`.  
This ledger distinguishes features present in the boot-tested artifact from compiler diagnostics and known gaps.

## Kernel features present in the boot-tested artifact

| Component | Evidence / status |
|---|---|
| EEVDF scheduler backport | Present in the pinned kernel source branch. Device-side scheduler debug evidence previously showed `.eevdf_pick_count` increasing. |
| Multi-Gen LRU (MGLRU) | Backported from Fleux commit `392b6788c2c9dd0a4055ce986a9fe4c6f0c7fe95`; adapted for SDM660 Linux 4.19, including `mmap_sem` to `mmap_lock` and XArray-backed exceptional-entry handling. Final config has `CONFIG_LRU_GEN=y` and `CONFIG_LRU_GEN_ENABLED=y`; device-side `/sys/kernel/mm/lru_gen/enabled` reported `0x0001`. |
| KernelSU / BakaSU | Built into the boot-tested image. BakaSU reported version `v4.2.0-rc3-ed3c9830`, code `35306`. Final config has `CONFIG_KSU=y`. |
| SUSFS | SUSFS v2.4.0, inline-hook integration. Final config has `CONFIG_KSU_SUSFS=y` and the selected SUS_PATH, SUS_MOUNT, SUS_KSTAT, SPOOF_UNAME, ENABLE_LOG, HIDE_KSU_SUSFS_SYMBOLS, SPOOF_CMDLINE_OR_BOOTCONFIG, OPEN_REDIRECT, SUS_MAP and PRIORITY_UID_FILTER options enabled. The maintainer confirmed SUSFS worked on-device. |
| Baseband Guard | Built into the test image. Final config has `CONFIG_BBG=y`; build metadata reports source version/commit prefix `48d9fdea`. |
| NoMount | Built into the test image. Final config has `CONFIG_NOMOUNT=y`; build metadata reports version `23`. |
| Droidspaces non-GKI integration | Its non-GKI config selection and several backports were applied. See the known limitation below: this is not a claim that every optional Droidspaces patch applied. |
| Clang LTO / ThinLTO | Final config confirms `CONFIG_LTO_CLANG=y` and `CONFIG_THINLTO=y`. |
| Kernel optimization mode | `CONFIG_CC_OPTIMIZE_FOR_SIZE=y`, so the kernel build is size-optimized with `-Os`. |
| Retained scheduler / memory baseline | The boot-tested final config includes WALT, PSI, sched-tune, schedutil, cleancache, anonymous/file reclaim balancing, ZRAM and ZRAM dedup. The release build now has explicit Kconfig gates for these, so a future config regression fails the build. |
| Storage / security options | The boot-tested final config includes the selected dm-crypt, default-key, snapshot, uevent, verity/FEC and BOW options, plus SELinux development configuration. |
| AnyKernel3 | The test artifact contains the A9 `Image.gz-dtb` AnyKernel3 installer package. The release branch pins the installer source commit. |

## Compiler features and diagnostics — not runtime performance claims

- **IPSCCP** is an LLVM interprocedural constant-propagation pass. The original CI probe observed it in Clang's default `-O2` pipeline. The user release pipeline now audits the actual kernel optimization mode (`-Os`) and records the result.
- **AArch64 Machine Outliner** was observed in the default `-O2` AArch64 code-generation pipeline. The user release pipeline now checks it under `-Os`. The pass is not forcibly enabled with `--enable-machine-outliner=always`.
- **Loop-vectorizer audit** recompiles a selected set of real kernel translation units with LLVM loop-vectorizer remarks enabled and records vectorized/missed remarks. It is an audit, not a new loop-vectorization patch and not proof of an FPS or throughput gain.
- These compiler checks establish pass availability/scheduling or report compiler decisions. They do not prove that every kernel function was transformed or that performance, latency, battery life or FPS improved.

## Baseline features retained from the A9 defconfig

The pinned device defconfig is merged with `vendor/sdm660-perf_defconfig` and keeps the device-specific A9 configuration, including WALT, PSI, sched-tune, schedutil, ZRAM, ZRAM dedup, cleancache, reclaim balancing, Qualcomm CPUFreq, Samsung display/touch/camera/audio/charging support and the SDM660 platform settings. The release build checks the performance/memory and selected root/security/storage symbols listed above after Kconfig resolution.

## Known gaps and items deliberately excluded

1. **Droidspaces faccessat2:** the previous successful test build logged this optional 4.19 patch as not applying. The same run reported four backports applied, five skipped because the feature was already present, and one not applied. The `xt_qtaguid` patch was skipped because that target was not present. The release must keep reporting these results; do not describe the faccessat2 backport as included unless a later build proves it applied.
2. **MODULE_REL_CRCS:** the old EEVDF patch script appended `CONFIG_MODULE_REL_CRCS=y`, but the symbol did not exist in the resolved final config. The ineffective line has been removed. This feature is not included.
3. **Manual KernelSU hook Kconfig:** the setup script requests `CONFIG_KSU_MANUAL_HOOK=y`, but that symbol did not appear enabled in the archived final config. Do not claim that Kconfig option is active solely from the setup script. The build log did show KernelSU hooks being found and compiled.
4. **BOLT:** deliberately excluded after the experimental BOLT work was dropped. Do not add BOLT claims or its toolchain stage to this release.
5. **sugov_ext:** not ported to the Qualcomm SDM660 tree. The governor remains the device's existing schedutil implementation; no custom target-load governor is claimed.
6. **Performance uplift:** no fixed FPS, benchmark, battery or thermal improvement is guaranteed. The observed brief schedutil-vs-performance CPU throttling-test result is not a repeatable, controlled benchmark.

## Boot-tested reference artifact

The maintainer confirmed that the successful MGLRU test artifact booted on the Galaxy A9 2018. Its packaged `Image.gz-dtb` was 16,209,983 bytes with SHA-256:

`e57ce8d2158f518ef5b398934ead519fd020af647027bcd996512e1209ac1eeb`

Artifact source: workflow run `48277542756`, artifact `16270664579`.  
The dedicated `perf-neon` release configuration is a separate build target and still requires its own successful CI build and on-device boot validation before a public release.

## Dependency and source pins

Exact source revisions, toolchain archive checksum, action commit pins and the known boot-tested baseline are tracked in `deps.lock`. Each release artifact also records `build-manifest.txt`, `release-deps.lock`, installed package versions, final Kconfig and build logs. GitHub-hosted runner images and Ubuntu apt repositories are not fully hermetic; package versions are recorded, not claimed to be frozen by the hosted runner label.
