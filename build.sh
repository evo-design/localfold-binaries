#!/usr/bin/env bash
# Build one release tarball of the LocalFold CUDA binaries.
#
#   bash build.sh <variant>          e.g. cu126, cu128 (see variants.json)
#
# Builds for this machine's platform (linux-x86_64 or linux-aarch64), inside that variant's toolchain
# (envs/build-<variant>-<platform>.yml). The pinned colabfold-cuda checkout is copied to
# /tmp/localfold-binaries-build/<variant>-<platform>/src, every patch in patches/cuda/ is applied to the copy (the submodule
# itself is never modified), and upstream's build.sh compiles it for every architecture the variant
# lists for the platform. The result is dist/localfold-<version>-<variant>-<platform>.tar.gz, with a
# manifest.json recording exactly what went into it.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
variant="${1:?usage: bash build.sh <variant>  (one of: $(python3 -c 'import json,sys; print(", ".join(json.load(open(sys.argv[1]))["variants"]))' "$here/variants.json"))}"

case "$(uname -m)" in
  x86_64) platform=linux-x86_64 ;;
  aarch64) platform=linux-aarch64 ;;
  *) echo "no LocalFold build for $(uname -m)" >&2; exit 1 ;;
esac
read_variant() { python3 - "$here/variants.json" "$variant" "$platform" "$1" <<'EOF'
import json, sys
path, variant, platform, key = sys.argv[1:]
spec = json.load(open(path))["variants"].get(variant)
if spec is None:
    sys.exit(f"unknown variant {variant!r}")
if platform not in spec["platforms"]:
    sys.exit(f"variant {variant} has no {platform} build (it has {', '.join(spec['platforms'])})")
value = spec["platforms"][platform][key] if key == "archs" else spec[key]
print(" ".join(map(str, value)) if isinstance(value, list) else value)
EOF
}
archs="$(read_variant archs)"
ports="$(read_variant ports)"
cuda_want="$(read_variant cuda)"
version="$(tr -d '[:space:]' < "$here/VERSION")"

# The toolchain must be the variant's own: a cu126 tarball built by a 12.8 nvcc would need a newer driver.
command -v nvcc >/dev/null || { echo "nvcc not found: activate envs/build-$variant-$platform.yml first" >&2; exit 1; }
cuda_have="$(nvcc --version | sed -n 's/.*release \([0-9.]*\),.*/\1/p')"
[ "$cuda_have" = "$cuda_want" ] || { echo "variant $variant needs CUDA $cuda_want, but nvcc is $cuda_have" >&2; exit 1; }

# The manifest names this repository's commit, so that commit must be exactly what is built.
if [ -n "$(git -C "$here" status --porcelain --untracked-files=no)" ]; then
  echo "localfold-binaries has uncommitted changes: commit them first, the manifest records HEAD" >&2; exit 1
fi

src="$here/colabfold-cuda"
# A fixed directory, the same on every machine, not one under this checkout: nvcc names a unit's
# internal-linkage device symbols by a hash of the source file's real path (relax_lib's, in cf-af2), so the
# same commit built from two checkouts would differ in those names. One build at a time per machine.
fixed=/tmp/localfold-binaries-build
work="$fixed/$variant-$platform"
mkdir -p "$fixed" 2>/dev/null || true
[ -w "$fixed" ] && { [ ! -e "$fixed/.lock" ] || [ -w "$fixed/.lock" ]; } \
  || { echo "cannot write $fixed (another user's?): remove it, or build as its owner" >&2; exit 1; }
exec 9>"$fixed/.lock"
flock -n 9 || { echo "another localfold-binaries build is running on this machine ($fixed)" >&2; exit 1; }
# The toolchain through a fixed path too: for sm_100 and newer, nvlink records its command line in the
# fatbin, -L paths that nvcc derives from the path it was run as (it does not resolve symlinks). Run from the
# env's own prefix, every tarball would carry the build machine's path, user name and all.
toolchain="$fixed/toolchain-$variant-$platform"
ln -sfn "$(cd "$(dirname "$(command -v nvcc)")/.." && pwd -P)" "$toolchain"
export PATH="$toolchain/bin:$PATH"
[ "$(command -v nvcc)" = "$toolchain/bin/nvcc" ] || { echo "nvcc is not $toolchain/bin/nvcc" >&2; exit 1; }
rm -rf "$work"; mkdir -p "$here/dist"
bash "$here/scripts/stage_source.sh" "$work/src"

bash "$work/src/build.sh" --archs="$archs" $ports

name="localfold-$version-$variant-$platform"
stage="$work/$name"
mkdir -p "$stage/bin" "$stage/lib" "$stage/cpp/featurise"
for port in $ports; do cp "$work/src/cf-$port" "$stage/bin/"; done
# The featurisers (one binary under several names, fetch-weights among them), to prefetch weights and the CCD.
cp -P "$work/src/cpp/featurise/featurise" "$stage/cpp/featurise/"
for link in "$work"/src/cpp/featurise/*; do [ -L "$link" ] && cp -P "$link" "$stage/cpp/featurise/"; done
cp "$src/LICENSE" "$stage/LICENSE"

# The C++ runtime the binaries were built against (newer than most hosts'), bundled beside them, and an
# exact search path: lib/ first, then pip's nvidia-cublas-cu12, since a tarball is unpacked as
# <site-packages>/localfold/ beside <site-packages>/nvidia/cublas/lib. DT_RPATH (--force-rpath), not
# DT_RUNPATH, so an older cuBLAS on the caller's LD_LIBRARY_PATH cannot shadow the pinned one. Setting it
# here also drops the build environment's own lib/, which the conda linker adds.
toolchain_lib="$(cd "$(dirname "$(command -v nvcc)")/../lib" && pwd)"
cp -L "$toolchain_lib/libstdc++.so.6" "$toolchain_lib/libgcc_s.so.1" "$stage/lib/"
# ...and libzstd, which the ports dlopen to decompress af3-any-model's *.bin.zst weights on first use: a
# dlopen from cf-* searches its DT_RPATH, lib/ first, so no host libzstd is needed.
cp -L "$toolchain_lib/libzstd.so.1" "$stage/lib/"
for elf in "$stage"/bin/cf-*; do
  patchelf --force-rpath --set-rpath '$ORIGIN/../lib:$ORIGIN/../../nvidia/cublas/lib' "$elf"
done
patchelf --force-rpath --set-rpath '$ORIGIN/../../lib' "$stage/cpp/featurise/featurise"
patchelf --force-rpath --set-rpath '$ORIGIN' "$stage/lib/libstdc++.so.6"

python3 - "$here" "$variant" "$version" "$platform" "$stage" <<'EOF'
import hashlib, json, pathlib, subprocess, sys
here, variant, version, platform, stage = sys.argv[1:]
here, stage = pathlib.Path(here), pathlib.Path(stage)
spec = json.loads((here / "variants.json").read_text())["variants"][variant]
git = lambda *a: subprocess.check_output(["git", *a], cwd=here, text=True).strip()
nvcc = next(l for l in subprocess.check_output(["nvcc", "--version"], text=True).splitlines() if "release" in l)
gxx = subprocess.check_output(["g++", "--version"], text=True).splitlines()[0]
manifest = {
    "version": version,
    "variant": variant,
    "platform": platform,
    **{k: v for k, v in spec.items() if k != "platforms"},
    "archs": spec["platforms"][platform]["archs"],
    "colabfold_cuda_commit": git("-C", "colabfold-cuda", "rev-parse", "HEAD"),
    "colabfold_cpp_commit": git("-C", "colabfold-cuda/cpp", "rev-parse", "HEAD"),
    "localfold_binaries_commit": git("rev-parse", "HEAD"),
    "patches": {p.name: hashlib.sha256(p.read_bytes()).hexdigest() for p in sorted((here / "patches/cuda").glob("*.patch"))},
    "toolchain": {"nvcc": nvcc, "g++": gxx},
}
(stage / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")
EOF

tar -C "$work" -czf "$here/dist/$name.tar.gz" "$name"
(cd "$here/dist" && sha256sum "$name.tar.gz" > "$name.tar.gz.sha256")
echo "built dist/$name.tar.gz"
cat "$here/dist/$name.tar.gz.sha256"
