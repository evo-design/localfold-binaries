# Changelog

## 0.1.1

- colabfold-cuda `d136a12e8f5b`, colabfold-cpp `cd05bd71cca1` (unchanged)
- `build.sh` runs the toolchain through the fixed `/tmp/localfold-binaries-build/toolchain-<variant>-<platform>`: for `sm_100` and newer, nvlink records its `-L` paths in the fatbin, so 0.1.0's `cu128` binaries carried the build machine's toolchain path. A tarball test now rejects any path from the build machine.

## 0.1.0

- colabfold-cuda `d136a12e8f5b`, colabfold-cpp `cd05bd71cca1`
- `0001-af3-save-pde.patch`: `cf-af3 --save-pde` adds the PDE matrix to `<stem>_confidences.json`
- `0002-build-split-compile-1.patch` and a fixed build directory: one commit builds the same cubins on any machine
- `lib/` bundles libstdc++ 16.2.0, libgcc_s and libzstd 1.5.7 (the ports dlopen it for af3-any-model's `*.bin.zst` weights), so a host needs only glibc 2.28 and the NVIDIA driver
- Variants `cu126` (CUDA 12.6.85) and `cu128` (CUDA 12.8.93, with `sm_100a` beside `sm_100` for the B200's tcgen05 kernels); ports af3, af2, ef2, rfd4p; glibc 2.28 baseline
- `cu128` for `linux-aarch64` too (GH200, GB200, DGX Spark), from the same pinned toolchain
