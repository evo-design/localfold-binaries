# Changelog

## 0.2.0

- colabfold-cuda `b3b5187eb624` (unchanged), colabfold-metal `ddc4bf2b3058` (new), colabfold-cpp `f7a6a02f043b` in both
- A `metal` variant for `darwin-arm64` (Apple silicon, macOS 13 or newer): colabfold-metal's af3, af2, ef2 and rfd4p
  with the featurisers, built with the Xcode command line tools and tested on an Apple GPU. It needs no `lib/`: the
  ports link only the system's frameworks and libraries, and upstream links zstd's decoder in statically.
- `patches/metal/`: `0001` gives Metal's `cf-af3` the same `--save-pde` as CUDA's (the `pde` key in
  `<stem>_confidences.json`, served jobs included); `0002` names the embedded kernel sources relative to the source
  root, so no checkout's path ships; `0003` builds for macOS 13.0, the first with Metal 3.0, which the kernels
  compile as at run time (the Metal 4 paths stay behind `@available(macOS 26.0, *)`).
- `scripts/stage_source.sh` takes the upstream to stage (`cuda` or `metal`), and `scripts/bump.sh` moves
  colabfold-metal too (`--colabfold-metal=<ref>`).
- `release.sh` builds, tests and publishes from a Mac as from Linux, `--add-platform` included; the tarball tier
  also checks a downloaded tarball from a clone without its submodules, skipping only what reads an upstream checkout.
- Tarballs record no owner: every member is uid/gid 0 with empty user and group names (0.1.1's and 0.1.2's CUDA
  tarballs carried their builder's), and the tarball tier checks it on every platform. The CUDA GPU code is
  unchanged from 0.1.2: a rebuild lists the same cubins.

## 0.1.2

- colabfold-cuda `b3b5187eb624`, colabfold-cpp `f7a6a02f043b` (was `d136a12e8f5b` / `cd05bd71cca1`)
- Upstream's 148 commits since 0.1.1, mostly fixes. Among them: Chai-1 computes ipTM as chai-lab does and
  frees its pair-track scratch between MSA blocks; cf-af3 frees the confidence heads' chunks between
  samples, counts a deep alignment against the card's memory, recycles without the graph when short of it,
  and saves the best seed's embeddings and distogram (not the last's); a missing barrier in two softmax
  kernels; cf-af2 gives X its own residue type; rfd4p puts C_CRD in the design's frame before refolding,
  gives simultaneous runs their own work directories and stops when an output can't be written; Boltz-2
  keeps a modified residue's atoms past the 24th; RF3 resolves symmetric side chains in its confidence
  stage; cf-ef2 --exact stays float32 when short of room; Helico joins cf-af3's models.
- `0001-af3-save-pde.patch` rebased onto upstream's error handling around `writeStructure`.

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
