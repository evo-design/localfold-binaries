# Changelog

## 0.1.0

- colabfold-cuda `d136a12e8f5b`, colabfold-cpp `cd05bd71cca1`
- `0001-af3-save-pde.patch`: `cf-af3 --save-pde` adds the PDE matrix to `<stem>_confidences.json`
- `0002-build-split-compile-1.patch` and a fixed build directory: one commit builds the same cubins on any machine
- Variants `cu126` (CUDA 12.6.85) and `cu128` (CUDA 12.8.93, with `sm_100a` beside `sm_100` for the B200's tcgen05 kernels); ports af3, af2, ef2, rfd4p; glibc 2.28 baseline
- `cu128` for `linux-aarch64` too (GH200, GB200, DGX Spark), from the same pinned toolchain
