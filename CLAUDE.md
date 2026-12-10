# Working on localfold-binaries

Pinned, tested release tarballs of `sokrypton/colabfold-cuda` (Linux) and `sokrypton/colabfold-metal` (Apple
silicon) for proto-tools' `backend="localfold"`. There is
no CI: releases are built, tested and published from local machines with `release.sh`, and a released tag is
never rebuilt (a fix is a new version).

## Updating: the whole procedure

```bash
bash scripts/bump.sh <X.Y.Z> [--colabfold-cuda=<ref>] [--colabfold-metal=<ref>] --python=<env>/bin/python   # pins, patches, VERSION, CHANGELOG
# replace the TODO in CHANGELOG.md's top entry, then:
git add -A && git commit -m "<X.Y.Z>: <what changed>" && git push origin HEAD:main
bash release.sh --envs=<dir holding localfold-build-<variant>>   # build, test, tag, publish
```

- `bump.sh` refuses a dirty tree or an old version, moves the submodule if asked, proves every patch still
  applies, and runs the repo tests. It commits nothing.
- `release.sh` refuses unless `main` is clean and pushed, each toolchain matches its `envs/*.yml` exactly, and
  `v<VERSION>` is new. It runs every test tier (the GPU tier where the driver allows) before it tags anything.
- Another platform joins a published release from a machine of that platform, at the tag, with main's script:
  `git checkout v<X.Y.Z> && git show origin/main:release.sh > /tmp/release.sh && bash /tmp/release.sh --envs=<dir> --add-platform`
  (`--dry-run` first). It uploads that platform's tarballs, listings and sums and appends its provenance line
  to the notes; it refuses a platform the release already has.
- Toolchains: `conda env create -f envs/build-<variant>-<platform>.yml -p <dir>/localfold-build-<variant>`.

## Patches

Changes to upstream live in `patches/<cuda|metal>/NNNN-*.patch`, applied to a staged copy
(`scripts/stage_source.sh <cuda|metal> <dest>`); the submodules are never edited (a test enforces it). When
`bump.sh` reports a patch no longer applies: stage the new upstream without it, re-make the change there, and
regenerate the patch with `git diff` from that tree. Every patch's added lines must appear in the staged tree
(tested), and none may touch `cpp/`, which is colabfold-cpp, shared by both upstreams. A change both ports need
(`--save-pde`) is one patch a side, with the same name and the same output.

## What must stay true (each is a test)

- **Nothing personal ships.** No tarball file and no tracked file may carry a user's or cluster's path
  (`PERSONAL_PATH` in `tests/test_tarball.py`), nor the build machine's home, toolchain or checkout. nvlink
  records its `-L` paths for `sm_100`+, which is why `build.sh` runs the toolchain through
  `/tmp/localfold-binaries-build/toolchain-<variant>-<platform>`.
- **Reproducible GPU code.** Two machines building one commit write byte-identical cubins: `0002` compiles
  unsplit, and `build.sh` builds in the fixed `/tmp/localfold-binaries-build/`. The host code differs, so
  compare with `bash scripts/cubins.sh <tarball> <tarball or .cubins.txt>`, never by the tarball's checksum.
- **Self-contained.** A host needs glibc 2.28 and the NVIDIA driver only: `lib/` bundles libstdc++, libgcc_s
  and libzstd, and DT_RPATH is exactly `$ORIGIN/../lib:$ORIGIN/../../nvidia/cublas/lib`.
- **The Metal counterparts.** A `metal` tarball's Mach-O files are arm64 only, load only `/System` and `/usr/lib`
  (no `lib/`: zstd's decoder is linked in statically), record `minos` equal to the variant's `min_macos` (`0003`),
  pass `codesign --verify` (re-sign with `codesign --force -s -` after any edit to a binary, or macOS refuses it),
  carry no extended attributes, and name their embedded kernel sources relative to the source root (`0002`).

## Machines

A release is built per platform on a machine of that platform; cu128's GPU tier needs driver 570 or newer, the
`metal` variant's an Apple GPU, and `release.sh` names any variant it could not run on a GPU in the release notes.
darwin-arm64 builds with the Xcode command line tools, which no env file can pin: the manifest and the release
notes record clang, the SDK and the deployment target. Any machine of the platform is
valid, since the GPU code is reproducible: prefer one with fast local storage, since a build compiles thousands
of temporary files (a slow parallel filesystem can double its time).
