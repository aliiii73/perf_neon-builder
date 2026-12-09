# AArch64 MLGO experiment

This branch builds a **separate, experimental Clang 24 toolchain** with the
AArch64 MLGO register-allocation eviction model embedded through TensorFlow AOT.

## Pinned inputs

- LLVM source: `f42c87ba2c70219b1f4ad1f031a5b6a1ea6603fb` (the LLVM commit recorded
  by the Neutron Clang 6 September 2026 release).
- MLGO model: `regalloc-evict-v6.6.8-arm64-1`, trained on Linux 6.6.8.
- TensorFlow AOT: `tensorflow==2.15.1`.

## Important limitations

- This is **register-allocation MLGO only**. It does not enable ML inlining.
- The pretrained model was trained on Linux 6.6.8, not this device's Linux 4.19
  kernel. It is a compatibility/performance experiment, not evidence of an
  expected speedup.
- The workflow builds a separate compiler and runs an AArch64 code-generation
  smoke test. It does not alter the kernel source, the normal Neutron Clang
  download path, the default branch, or a release.
- The first compiler build is a focused LLVM build. It is not a reproduction
  of Neutron's full PGO/CSPGO/Propeller/BOLT toolchain pipeline.
- Do not promote the compiler into the normal kernel builder until the
  toolchain build, kernel build, device boot, and matched performance tests
  have all passed.

## Run

The workflow is `.github/workflows/mlgo-a9y18qlte.yml`. It uploads the
standalone MLGO-enabled compiler and build/smoke-test output as an Actions
artifact when successful.

## CI configuration notes

- The workflow does not enable `setup-python`'s pip cache because this repository has no `requirements.txt` or `pyproject.toml` dependency manifest for cache-key discovery.
- CMake receives only `LLVM_RAEVICT_MODEL_PATH`. No inliner model is supplied, so `LLVM_INLINER_MODEL_PATH` is intentionally omitted.
