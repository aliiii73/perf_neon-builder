# SM-A920F / a9y18qlte — Project Changelog

Last consolidated: 2026-12-25  
Scope: the user's Galaxy A9 2018 (SM-A920F, a9y18qlte, Qualcomm SDM660) kernel and Perf Neon build work. This is repository documentation only; it is not a kernel source file, build input, installer payload, or release artifact.

> Status labels are deliberate: **boot-tested** means a device boot or runtime observation was recorded; **compiled** means CI completed without proving bootability; **experimental** means the change was explored but is not part of the validated baseline; **not integrated** means it must not be advertised as a shipped feature.

## Repositories reviewed

### User-owned project repositories
- `aliiii73/android_kernel_samsung_a9y18qlte` — kernel source branches: `perf-neon-verified`, `eevdf-backport-4.19`, `eevdf-v6.18-port`, `eevdf-v6.18-port-wip`, `mglru-experiment-4.19`, `osm-bin-diagnostic`, and related work branches.
- `aliiii73/perf_neon-builder` — builder, device configurations, patch scripts, CI experiments, and release validation branches.
- `aliiii73/Sm-a920f-test-4.19` — early isolated A9 build workflow repository. Its visible history contains the initial workflow and a toolchain-release lookup fix; it does not contain a separate kernel feature series.

### External source / lineage repositories (read as references, not modified here)
- `a9y18qlte-open/android_kernel_samsung_a9y18qlte` — Samsung/SDM660 device kernel base used by the 4.19 work.
- `a9y18qlte-open/android_kernel_samsung_a9y18qlte-4.19` and `a9y18qlte-open/android_kernel_samsung_a9y18qlte-ack` — related source lines; the ACK repository has the separate `android18-7.3-lts` branch and an A9 GKI config.
- `riarumoda/kernel_samsung_a9y18qlte` and `riarumoda/android_kernel_samsung_a9y18qlte-builder` — earlier source/build lineage.
- Other public repositories searched under the connected `aliiii73` account did not return indexed SM-A920F/a9y18qlte references.

This is a best-effort consolidation of the accessible public repositories and available project history, not a claim that private, deleted, unindexed, or inaccessible repositories have been searched.

## Chronological history

### 1. Perf Neon 4.19 baseline and packaging

- The project targets Samsung Galaxy A9 2018 / SM-A920F / `a9y18qlte`, Qualcomm SDM660, on the Samsung/LineageOS 4.19 kernel line.
- The validated Perf Neon configuration combines `vendor/sdm660-perf_defconfig` with `vendor/a9y18qlte.config`, builds `Image.gz-dtb`, and packages an AnyKernel3 flashable ZIP for Android 15–17.
- Root/security integration in the recorded baseline: KernelSU/BakaSU (not Magisk), SUSFS, Baseband Guard, NoMount, and Droidspaces integration.
- The recorded boot-tested feature ledger confirms Clang LTO and ThinLTO, `-Os`, WALT, PSI, sched-tune, schedutil, ZRAM/ZRAM dedup, cleancache, reclaim balancing, and the device-specific Samsung display/touch/camera/audio/charging support.
- The known boot-tested MGLRU reference artifact is documented as workflow run [48277542756](https://github.com/aliiii73/perf_neon-builder/actions/runs/48277542756), artifact ID `16270664579`. Its packaged `Image.gz-dtb` SHA-256 was `e57ce8d2158f518ef5b398934ead519fd020af647027bcd996512e1209ac1eeb`. The project ledger records that this artifact booted on the device.
- The dedicated public-release configuration was treated separately from the earlier test artifact; a successful test artifact does not automatically validate a later release configuration.

### 2. EEVDF backport for Linux 4.19

Kernel work on `eevdf-backport-4.19` introduced EEVDF into the existing fair scheduling class rather than replacing the entire scheduler architecture.

- Added EEVDF entity state, weighted average virtual-time accounting, eligibility and lag tracking, virtual deadlines, and augmented RB-tree selection.
- Added `pick_eevdf()` / `__pick_eevdf()` to select eligible entities by earliest virtual deadline.
- Integrated enqueue/dequeue, fork initialization, runtime deadline renewal, reweighting, and wakeup preemption.
- Retained the existing 4.19 CFS hierarchy and Android integration: WALT, PELT, schedtune, EAS, group scheduling, and load balancing.
- Retained WALT wakeup-placement bias while moving fair-entity selection to EEVDF.
- Replaced the old CFS tunable exposure with an EEVDF base-slice tunable; aligned hrtick/RR intervals with EEVDF slices.
- Added temporary picker instrumentation and then removed the temporary debug counter/output after validation.
- The source audit explicitly described this as a custom 4.19 backport, not a byte-for-byte import of current upstream EEVDF.

Key kernel commits:
- [8ea9b2a7](https://github.com/aliiii73/android_kernel_samsung_a9y18qlte/commit/8ea9b2a7ef) — EEVDF entity state.
- [f67cb3f3](https://github.com/aliiii73/android_kernel_samsung_a9y18qlte/commit/f67cb3f381) — virtual-time accounting.
- [81d4973e](https://github.com/aliiii73/android_kernel_samsung_a9y18qlte/commit/81d4973e4a) — virtual-deadline selection core.
- [d98b9b4d](https://github.com/aliiii73/android_kernel_samsung_a9y18qlte/commit/d98b9b4d01) — enqueue/dequeue deadline and lag integration.
- [1011ac3b](https://github.com/aliiii73/android_kernel_samsung_a9y18qlte/commit/1011ac3bc8) — EEVDF as the sole fair-entity picker.
- [8f685160](https://github.com/aliiii73/android_kernel_samsung_a9y18qlte/commit/8f68516021) — fixed EEVDF request slice.
- [4d367435](https://github.com/aliiii73/android_kernel_samsung_a9y18qlte/commit/4d367435ae) — hrtick/RR interval alignment.
- [3b41d2c0](https://github.com/aliiii73/android_kernel_samsung_a9y18qlte/commit/3b41d2c019) — audit/validation status clarification.

Validation note: EEVDF CI runs compiled, but the audit records a later user-reported boot failure for an EEVDF-only artifact and a Samsung-logo hang for an earlier EEVDF+MGLRU combination. Those reports do not establish a single root cause. Do not equate successful compilation with a bootable or race-free scheduler.

### 3. MGLRU backport and integration

- Added an experimental A9 MGLRU patch series based on the Fleux 4.19.325 backport.
- Adapted the code for the Samsung SDM660 4.19 APIs, including the legacy LRU helper interfaces, `mmap_sem` / `mmap_lock` differences, and XArray/radix-tree exceptional-entry handling.
- Added compatibility checks, patch reject diagnostics, final-Kconfig validation, and fail-fast behavior in the builder.
- Enabled and verified the final MGLRU Kconfig symbols in the recorded test configuration.
- Device-side runtime evidence recorded `/sys/kernel/mm/lru_gen/enabled = 0x0001`.
- The boot-tested reference artifact and hash are listed in section 1. Later EEVDF+MGLRU builds had separate boot regressions; those must not be conflated with the earlier boot-tested MGLRU artifact.

Key builder commits:
- [ff6cea73](https://github.com/aliiii73/perf_neon-builder/commit/ff6cea7366) — A9 MGLRU test configuration.
- [e0087b22](https://github.com/aliiii73/perf_neon-builder/commit/e0087b22b9) — experimental MGLRU patch series.
- [e4aff27f](https://github.com/aliiii73/perf_neon-builder/commit/e4aff27fef) — Fleux MGLRU backport selection.
- [5e32e201](https://github.com/aliiii73/perf_neon-builder/commit/5e32e2019b) — SDM660 4.19 adaptation series.
- [f9809fba](https://github.com/aliiii73/perf_neon-builder/commit/f9809fba24) — final defconfig MGLRU enablement.
- [3c04c738](https://github.com/aliiii73/perf_neon-builder/commit/3c04c73816) — radix-tree compatibility validation.

### 4. EEVDF completion and Linux v6.18 semantic backport

The later EEVDF work expanded the 4.19 backport while preserving the 4.19/Android integration substrate.

- Added delayed dequeue and delayed-entity retirement/wakeup lifecycle handling, with WALT sleep cleanup and safeguards against duplicate PSI, sched_info, and uclamp accounting.
- Added slice protection and custom request-slice support through `sched_attr.sched_runtime`.
- Backported selected Linux v6.18 EEVDF semantics: `PLACE_LAG`, relative virtual-deadline preservation across weight changes, v6.18-style eligibility traversal, and subtree `min_vruntime` augmentation.
- Retained WALT/PELT and existing CFS hierarchy integration.
- The v6.18 candidate build profile disables `DELAY_DEQUEUE` because of prior boot failures; `DELAY_ZERO` remains enabled.
- The audit deliberately excludes post-v6.18 `zero_vruntime` rebasing and later yield behavior. It also does not transplant newer scheduler-wide runqueue/cgroup architecture wholesale.

Relevant source commits include [8fd0c54c](https://github.com/aliiii73/android_kernel_samsung_a9y18qlte/commit/8fd0c54c09), [5b7b4445](https://github.com/aliiii73/android_kernel_samsung_a9y18qlte/commit/5b7b444509), [82c04699](https://github.com/aliiii73/android_kernel_samsung_a9y18qlte/commit/82c04699c1), [7c55f985](https://github.com/aliiii73/android_kernel_samsung_a9y18qlte/commit/7c55f98519), [bd4ad043](https://github.com/aliiii73/android_kernel_samsung_a9y18qlte/commit/bd4ad043f2), [929bb0dc](https://github.com/aliiii73/android_kernel_samsung_a9y18qlte/commit/929bb0dc29), and [f50d4167](https://github.com/aliiii73/android_kernel_samsung_a9y18qlte/commit/f50d416750).

The detailed source audit is [EEVDF-V6.18-BACKPORT-AUDIT.md](https://github.com/aliiii73/android_kernel_samsung_a9y18qlte/blob/eevdf-v6.18-port/Documentation/scheduler/EEVDF-V6.18-BACKPORT-AUDIT.md). The broader 4.19 EEVDF audit is [EEVDF-PORTING-AUDIT.md](https://github.com/aliiii73/android_kernel_samsung_a9y18qlte/blob/eevdf-v6.18-port/Documentation/scheduler/EEVDF-PORTING-AUDIT.md).

### 5. Compiler and code-generation investigations

These are build-pipeline checks and experiments, not measured runtime improvements.

- **Clang LTO / ThinLTO:** enabled in the boot-tested 4.19 baseline configuration.
- **IPSCCP:** CI checks confirmed the pass in LLVM/Clang pipelines; later work passed debug pass-manager options through `-Xclang`.
- **AArch64 Machine Outliner:** investigated and audited. Pass availability in a pipeline is not proof that the whole kernel was transformed.
- **Loop optimization / vectorization:** a dedicated audit compiled selected real kernel translation units with LLVM optimization remarks and uploaded reports. This was an audit, not a new loop-vectorization patch.
- **BOLT:** an isolated AArch64 feasibility/preflight and relocation audit was implemented. It was not adopted as an installed post-link optimization stage; the experiment was paused/dropped.
- **MLGO:** an isolated AArch64 compiler experiment and CI setup were attempted. The experiment had build/setup failures and was not integrated into the production kernel pipeline.
- No FPS, battery, thermal, or latency improvement is claimed from these compiler diagnostics.

Key builder commits:
- [4ed68e30](https://github.com/aliiii73/perf_neon-builder/commit/4ed68e30c8) and [1dbc55e1](https://github.com/aliiii73/perf_neon-builder/commit/1dbc55e14e) — IPSCCP pipeline checks.
- [a06e3f6f](https://github.com/aliiii73/perf_neon-builder/commit/a06e3f6f60) — Machine Outliner CI audit.
- [e9638c92](https://github.com/aliiii73/perf_neon-builder/commit/e9638c928b) — loop optimization audit.
- [84c4175f](https://github.com/aliiii73/perf_neon-builder/commit/84c4175f79) and [91ad1cfd](https://github.com/aliiii73/perf_neon-builder/commit/91ad1cfd78) — BOLT feasibility hook and isolated workflow.
- [f63f53e9](https://github.com/aliiii73/perf_neon-builder/commit/f63f53e9e0) and [e29a99c6](https://github.com/aliiii73/perf_neon-builder/commit/e29a99c699) — MLGO experiment.

### 6. OSM fuse/LUT diagnostics

- A read-only SDM660 OSM fuse/LUT diagnostic change was added on the kernel branch `osm-bin-diagnostic`: [f8ffe5b2](https://github.com/aliiii73/android_kernel_samsung_a9y18qlte/commit/f8ffe5b207).
- This exposed diagnostic information; it was not an overclock, voltage modification, or OPP-table change.
- The current builder configuration was then pointed back to the clean `eevdf-v6.18-port` source branch to exclude the diagnostic commit. Builder commit [25cb8854](https://github.com/aliiii73/perf_neon-builder/commit/25cb8854fd) records that restoration.
- The corresponding build run is [51810852276](https://github.com/aliiii73/perf_neon-builder/actions/runs/51810852276). At the time this changelog was written, the run had been observed as queued; no success is claimed here.

### 7. Other A9-specific build and validation work

- Added isolated EEVDF test profiles, MGLRU test profiles, a verified recovery-baseline profile, and a dedicated Perf Neon release profile.
- Added CI checks for final Kconfig symbols, patch application/reject reporting, source/dependency pinning, build provenance, and AnyKernel3 packaging.
- A DEBUG_FS enablement candidate was tested for scheduler runtime inspection and then reverted after a reported boot-loop candidate; do not describe that candidate as part of the current known-good baseline.
- The old isolated `Sm-a920f-test-4.19` repository contains two visible workflow commits: initial A9 build workflow and authenticated toolchain release lookup fix.

## Experimental, excluded, or not proven

- `sugov_ext`: not ported into the SDM660 tree; the active governor remains the device's existing schedutil implementation.
- BOLT and MLGO: experimental only; not included in the production A9 kernel pipeline.
- OSM diagnostics: excluded from the current EEVDF v6.18 build source branch.
- `CONFIG_KPROBES`: not enabled in the noted diagnostic/runtime configuration.
- Optional Droidspaces backports: the archived ledger records four applied, five already present/skipped, and one optional faccessat2 patch not applied; `xt_qtaguid` was absent. Do not claim every optional patch was included.
- `CONFIG_KSU_MANUAL_HOOK`: requested by a setup script but not confirmed enabled in the archived final config.
- `CONFIG_MODULE_REL_CRCS`: ineffective request; the symbol was absent from final config and the request was removed.
- No guaranteed performance uplift, FPS target, battery improvement, or thermal improvement is established by the available records.

## Separate Linux 7.3 / GKI investigation

The external `a9y18qlte-open/android_kernel_samsung_a9y18qlte-ack` repository has an `android18-7.3-lts` branch and an A9-specific GKI config. This was investigated as a possible next kernel base, but it is a separate source line from the user's 4.19 EEVDF/Perf Neon work. It has not been merged into the 4.19 kernel, and no successful SM-A920F boot or matching KernelSU/SUSFS/AnyKernel3 integration is claimed here.

## Current recorded build configuration snapshot

At the time of consolidation, the active builder branch was `osm-bin-diagnostic-build`, with the A9 v6.18 profile pointing to kernel branch `eevdf-v6.18-port`. The profile selects:
- `vendor/sdm660-perf_defconfig` + `vendor/a9y18qlte.config`
- KernelSU, Baseband Guard, NoMount, and Droidspaces options
- `Image.gz-dtb`, AnyKernel3 packaging, Android 15–17
- EEVDF v6.18 semantic backport + MGLRU integration banner

This configuration is a build candidate, not a statement that the queued run completed or that the image booted.

## Changelog maintenance rules

1. Keep source changes, build-system changes, compiler experiments, and runtime validation as separate categories.
2. Never promote a compile-only result to boot-tested.
3. Keep failed, reverted, and excluded experiments visible so they are not accidentally reintroduced as validated features.
4. Update this file only as repository documentation. Do not copy it into `artifacts/`, AnyKernel3 staging, ZIP payloads, ramdisks, or kernel image inputs.
5. The detailed feature ledger remains separate; this changelog is the cross-repository project history.
