#!/usr/bin/env bash
# Build one release tarball of the LocalFold binaries.
#
#   bash build.sh <variant>          e.g. cu126, cu128, metal (see variants.json)
#
# Builds for this machine's platform: linux-x86_64 or linux-aarch64 from colabfold-cuda, inside that variant's
# toolchain (envs/build-<variant>-<platform>.yml), or darwin-arm64 from colabfold-metal, with the Xcode command
# line tools. The pinned upstream checkout is copied to /tmp/localfold-binaries-build/<variant>-<platform>/src,
# every patch in patches/<cuda|metal>/ is applied to the copy (the submodule itself is never modified), and
# upstream's build.sh compiles it (for every architecture the variant lists, on CUDA). The result is
# dist/localfold-<version>-<variant>-<platform>.tar.gz, with a manifest.json recording exactly what went into it.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
variant="${1:?usage: bash build.sh <variant>  (one of: $(python3 -c 'import json,sys; print(", ".join(json.load(open(sys.argv[1]))["variants"]))' "$here/variants.json"))}"

case "$(uname -s)-$(uname -m)" in
  Linux-x86_64) platform=linux-x86_64 ;;
  Linux-aarch64) platform=linux-aarch64 ;;
  Darwin-arm64) platform=darwin-arm64 ;;
  *) echo "no LocalFold build for $(uname -s) $(uname -m)" >&2; exit 1 ;;
esac
# (a platform's source: Linux builds colabfold-cuda's ports, Apple silicon colabfold-metal's)
case "$platform" in darwin-*) kind=metal ;; *) kind=cuda ;; esac
read_variant() { python3 - "$here/variants.json" "$variant" "$platform" "$1" <<'EOF'
import json, sys
path, variant, platform, key = sys.argv[1:]
spec = json.load(open(path))["variants"].get(variant)
if spec is None:
    sys.exit(f"unknown variant {variant!r}")
if platform not in spec["platforms"]:
    sys.exit(f"variant {variant} has no {platform} build (it has {', '.join(spec['platforms'])})")
build = spec["platforms"][platform]
value = build[key] if key in build else spec[key]
print(" ".join(map(str, value)) if isinstance(value, list) else value)
EOF
}
ports="$(read_variant ports)"
version="$(tr -d '[:space:]' < "$here/VERSION")"
sha256() { if command -v sha256sum >/dev/null; then sha256sum "$@"; else shasum -a 256 "$@"; fi; }

if [ "$kind" = cuda ]; then
  archs="$(read_variant archs)"
  cuda_want="$(read_variant cuda)"
  # The toolchain must be the variant's own: a cu126 tarball built by a 12.8 nvcc would need a newer driver.
  command -v nvcc >/dev/null || { echo "nvcc not found: activate envs/build-$variant-$platform.yml first" >&2; exit 1; }
  cuda_have="$(nvcc --version | sed -n 's/.*release \([0-9.]*\),.*/\1/p')"
  [ "$cuda_have" = "$cuda_want" ] || { echo "variant $variant needs CUDA $cuda_want, but nvcc is $cuda_have" >&2; exit 1; }
else
  # Xcode cannot be pinned in an env file: its clang and SDK are recorded in the manifest instead.
  xcrun --find clang++ >/dev/null 2>&1 || { echo "no clang: install the Xcode command line tools (xcode-select --install)" >&2; exit 1; }
fi

# The manifest names this repository's commit, so that commit must be exactly what is built.
if [ -n "$(git -C "$here" status --porcelain --untracked-files=no)" ]; then
  echo "localfold-binaries has uncommitted changes: commit them first, the manifest records HEAD" >&2; exit 1
fi

src="$here/colabfold-$kind"
# A fixed directory, the same on every machine, not one under this checkout: nvcc names a unit's
# internal-linkage device symbols by a hash of the source file's real path (relax_lib's, in cf-af2), so the
# same commit built from two checkouts would differ in those names. One build at a time per machine.
fixed=/tmp/localfold-binaries-build
work="$fixed/$variant-$platform"
mkdir -p "$fixed" 2>/dev/null || true
[ -w "$fixed" ] && { [ ! -e "$fixed/.lock" ] || [ -w "$fixed/.lock" ]; } \
  || { echo "cannot write $fixed (another user's?): remove it, or build as its owner" >&2; exit 1; }
exec 9>"$fixed/.lock"
# (flock(2) on fd 9, which this shell holds until it exits; macOS has no flock(1), so Python takes it there)
if command -v flock >/dev/null; then lock() { flock -n 9; }
else lock() { python3 -c 'import fcntl; fcntl.flock(9, fcntl.LOCK_EX | fcntl.LOCK_NB)' 2>/dev/null; }; fi
lock || { echo "another localfold-binaries build is running on this machine ($fixed)" >&2; exit 1; }
if [ "$kind" = cuda ]; then
  # The toolchain through a fixed path too: for sm_100 and newer, nvlink records its command line in the
  # fatbin, -L paths that nvcc derives from the path it was run as (it does not resolve symlinks). Run from the
  # env's own prefix, every tarball would carry the build machine's path, user name and all.
  toolchain="$fixed/toolchain-$variant-$platform"
  ln -sfn "$(cd "$(dirname "$(command -v nvcc)")/.." && pwd -P)" "$toolchain"
  export PATH="$toolchain/bin:$PATH"
  [ "$(command -v nvcc)" = "$toolchain/bin/nvcc" ] || { echo "nvcc is not $toolchain/bin/nvcc" >&2; exit 1; }
fi
rm -rf "$work"; mkdir -p "$here/dist"
bash "$here/scripts/stage_source.sh" "$kind" "$work/src"

if [ "$kind" = cuda ]; then
  bash "$work/src/build.sh" --archs="$archs" $ports
else
  bash "$work/src/build.sh" featurise $ports
fi

name="localfold-$version-$variant-$platform"
stage="$work/$name"
mkdir -p "$stage/bin" "$stage/cpp/featurise"
for port in $ports; do cp "$work/src/cf-$port" "$stage/bin/"; done
# The featurisers (one binary under several names, fetch-weights among them), to prefetch weights and the CCD.
cp -P "$work/src/cpp/featurise/featurise" "$stage/cpp/featurise/"
for link in "$work"/src/cpp/featurise/*; do [ -L "$link" ] && cp -P "$link" "$stage/cpp/featurise/"; done
cp "$src/LICENSE" "$stage/LICENSE"

if [ "$kind" = cuda ]; then
  mkdir -p "$stage/lib"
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
fi
# (darwin needs no lib/: the ports link only the system's frameworks and libraries, and upstream links zstd's
# decoder in statically. Nothing is edited after the link, so the linker's ad-hoc signatures stay valid; an
# edit, such as install_name_tool's, would need `codesign --force -s -` after it.)

python3 - "$here" "$kind" "$variant" "$version" "$platform" "$stage" <<'EOF'
import hashlib, json, pathlib, re, subprocess, sys
here, kind, variant, version, platform, stage = sys.argv[1:]
here, stage = pathlib.Path(here), pathlib.Path(stage)
spec = json.loads((here / "variants.json").read_text())["variants"][variant]
git = lambda *a: subprocess.check_output(["git", *a], cwd=here, text=True).strip()
out = lambda *a: subprocess.check_output(list(a), text=True)
if kind == "cuda":
    nvcc = next(l for l in out("nvcc", "--version").splitlines() if "release" in l)
    toolchain = {"nvcc": nvcc, "g++": out("g++", "--version").splitlines()[0]}
else:
    # the deployment target as the binary records it (LC_BUILD_VERSION), not as the build asked for it
    minos = re.search(r"minos (\S+)", out("otool", "-l", str(stage / "bin/cf-af3"))).group(1)
    toolchain = {
        "clang": out("xcrun", "clang", "--version").splitlines()[0],
        "sdk": out("xcrun", "--show-sdk-version").strip(),
        "deployment_target": minos,
    }
manifest = {
    "version": version,
    "variant": variant,
    "platform": platform,
    **{k: v for k, v in spec.items() if k != "platforms"},
    **spec["platforms"][platform],
    f"colabfold_{kind}_commit": git("-C", f"colabfold-{kind}", "rev-parse", "HEAD"),
    "colabfold_cpp_commit": git("-C", f"colabfold-{kind}/cpp", "rev-parse", "HEAD"),
    "localfold_binaries_commit": git("rev-parse", "HEAD"),
    "patches": {p.name: hashlib.sha256(p.read_bytes()).hexdigest() for p in sorted((here / "patches" / kind).glob("*.patch"))},
    "toolchain": toolchain,
}
(stage / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")
EOF

if [ "$kind" = cuda ]; then
  # No owner: the builder's user and group are no one else's business (0.1.x tarballs carried them).
  tar -C "$work" --owner=0 --group=0 --numeric-owner -czf "$here/dist/$name.tar.gz" "$name"
else
  # No extended attributes or AppleDouble files: macOS tags new files (com.apple.provenance), and a tarball that
  # carried a com.apple.quarantine would quarantine every binary unpacked from it. No owner either: the builder's
  # user name is no one else's business.
  COPYFILE_DISABLE=1 tar -C "$work" --no-xattrs --no-mac-metadata --uid 0 --gid 0 --uname '' --gname '' \
    -czf "$here/dist/$name.tar.gz" "$name"
fi
(cd "$here/dist" && sha256 "$name.tar.gz" > "$name.tar.gz.sha256")
echo "built dist/$name.tar.gz"
cat "$here/dist/$name.tar.gz.sha256"
