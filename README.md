# localfold-binaries

Prebuilt, pinned builds of [LocalFold](https://github.com/sokrypton/localfold)'s native ports, for Linux with CUDA
([`sokrypton/colabfold-cuda`](https://github.com/sokrypton/colabfold-cuda)) and for Apple silicon Macs with Metal
([`sokrypton/colabfold-metal`](https://github.com/sokrypton/colabfold-metal)), packaged as the optional
`backend="localfold"` of [proto-tools](https://github.com/evo-design/proto-tools)' structure prediction and
design tools. proto-tools downloads a release tarball and checks it against its SHA-256, so its users need
neither `nvcc`, Xcode nor a source build.

This repository adds no models and no kernels of its own. It holds:

- `colabfold-cuda/`, `colabfold-metal/`: upstream, as submodules at the pinned commits
- `patches/cuda/`, `patches/metal/`: the small changes proto-tools needs on top (`0001` in both: `cf-af3 --save-pde`)
- `envs/`, `variants.json`: the pinned toolchain and the targets for each variant
- `build.sh`, `tests/`: the build and the tests that gate a release

| Variant | NVIDIA driver | linux-x86_64 | linux-aarch64 (Grace, DGX Spark) |
|---|---|---|---|
| `cu126` | 525 or newer | 7.5, 8.0, 8.6, 8.9, 9.0 | |
| `cu128` | 570 or newer | the above plus 10.0, 12.0 (Blackwell) | 8.0, 9.0, 10.0, 12.0 (runs on GB10's 12.1) |

Compute capabilities as native code; 9.0 and 10.0 also carry their arch-specific `sm_90a` / `sm_100a` kernels.
A build is for the machine it runs on.

| Variant | darwin-arm64 |
|---|---|
| `metal` | Apple silicon (M1 and newer), macOS 13 or newer |

The Metal ports compile their kernels on the Mac they run on, as Metal 3.0 (Metal 4 on macOS 26 and newer), and
link only the system's libraries, so a `metal` tarball holds no `lib/`. Its binaries carry the linker's ad-hoc
signature, not a Developer ID. A tarball fetched with `curl` (or by proto-tools) and unpacked with `tar` runs as it
is, since `curl` sets no quarantine. One downloaded through a browser is quarantined, `tar` passes that to every file
it unpacks, and macOS then stops each binary at its first run for Gatekeeper's prompt. Clear it before the first run,
`xattr -dr com.apple.quarantine <unpacked dir>`; a binary already stopped once stays stopped, so unpack it again.

Builds are reproducible in their GPU code: two machines building one commit write byte-identical cubins
(`0002` compiles unsplit, and `build.sh` builds in the fixed `/tmp/localfold-binaries-build/`). The host code
still differs, since nvcc names its temporary files by process ID, so each release publishes every tarball's
cubin listing: `bash scripts/cubins.sh <your rebuild>.tar.gz <listing>` checks a rebuild of the tag against it.

```bash
conda env create -f envs/build-cu126-linux-x86_64.yml -p <prefix> && conda activate <prefix>
bash build.sh cu126                                    # dist/localfold-<version>-cu126-linux-x86_64.tar.gz
                                                       # (on a Mac: envs/build-metal-darwin-arm64.yml, bash build.sh metal)
python -m pytest tests                                 # pins and patches (the env's pinned pytest)
python -m pytest tests --tarball=dist/<tarball>.tar.gz --gpu   # the tarball, then its binaries on this GPU
bash release.sh --envs=<dir> [--dry-run]               # build, test and publish v<VERSION>, from this machine
```

A tarball downloaded from a release can be checked from a clone without its submodules:
`python -m pytest tests/test_tarball.py tests/test_gpu.py --tarball=<tarball> [--gpu]` (beside the release's
`SHA256SUMS-<platform>.txt`). The checks that read an upstream checkout skip, and say so.

Releases are built and published locally; there is no CI. `release.sh` is the gate: a clean `main`, the
pinned toolchains, every test tier, and a new version (a released tag is never rebuilt). Each platform is
built on a machine of its own: the first publishes the release, and each other joins it from a checkout of
the tag with `release.sh --add-platform`, which adds only a platform the release does not have yet.

## Credit

The ports, CUDA and Metal, are [Sergey Ovchinnikov](https://github.com/sokrypton)'s, grown inside LocalFold and shaped by
discussions with [Milot Mirdita](https://github.com/milot-mirdita) and
[Christian Dallago](https://github.com/sacdallago). Please credit them, and cite the publication of each model
you run, as
[colabfold-cuda's README](https://github.com/sokrypton/colabfold-cuda#credits-and-licence) asks. Their code is
Beerware ([colabfold-cuda](colabfold-cuda/LICENSE), [colabfold-metal](colabfold-metal/LICENSE)), and every tarball
ships that notice. Model weights are not included or
redistributed here. They download on first use and keep their own authors' terms (AlphaFold 3's are
non-commercial only), listed in
[colabfold-cuda's "Weights and their terms"](https://github.com/sokrypton/colabfold-cuda#weights-and-their-terms).
