#!/usr/bin/env bash
# Build one release tarball of the LocalFold CUDA binaries.
#
#   bash build.sh <variant>          e.g. cu126, cu128 (see variants.json)
#
# Run inside that variant's toolchain (envs/build-<variant>.yml). The pinned colabfold-cuda
# checkout is copied to build/<variant>/src, every patch in patches/cuda/ is applied to the copy
# (the submodule itself is never modified), and upstream's build.sh compiles it for every
# architecture the variant lists. The result is dist/localfold-<version>-<variant>-linux-x86_64.tar.gz
# with a manifest.json recording exactly what went into it.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
variant="${1:?usage: bash build.sh <variant>  (one of: $(python3 -c 'import json,sys; print(", ".join(json.load(open(sys.argv[1]))["variants"]))' "$here/variants.json"))}"

read_variant() { python3 - "$here/variants.json" "$variant" "$1" <<'EOF'
import json, sys
spec = json.load(open(sys.argv[1]))["variants"].get(sys.argv[2])
if spec is None:
    sys.exit(f"unknown variant {sys.argv[2]!r}")
value = spec[sys.argv[3]]
print(" ".join(map(str, value)) if isinstance(value, list) else value)
EOF
}
archs="$(read_variant archs)"
ports="$(read_variant ports)"
cuda_want="$(read_variant cuda)"
version="$(tr -d '[:space:]' < "$here/VERSION")"
platform=linux-x86_64

# The toolchain must be the variant's own: a cu126 tarball built by a 12.8 nvcc would need a newer driver.
command -v nvcc >/dev/null || { echo "nvcc not found: activate envs/build-$variant.yml first" >&2; exit 1; }
cuda_have="$(nvcc --version | sed -n 's/.*release \([0-9.]*\),.*/\1/p')"
[ "$cuda_have" = "$cuda_want" ] || { echo "variant $variant needs CUDA $cuda_want, but nvcc is $cuda_have" >&2; exit 1; }

# The manifest names this repository's commit, so that commit must be exactly what is built.
if [ -n "$(git -C "$here" status --porcelain --untracked-files=no)" ]; then
  echo "localfold-binaries has uncommitted changes: commit them first, the manifest records HEAD" >&2; exit 1
fi

src="$here/colabfold-cuda"
work="$here/build/$variant"
rm -rf "$work"; mkdir -p "$here/dist"
bash "$here/scripts/stage_source.sh" "$work/src"

# $ORIGIN/../../nvidia/cublas/lib: a tarball is unpacked as <site-packages>/localfold/, so its bin/
# finds pip's nvidia-cublas-cu12 at <site-packages>/nvidia/cublas/lib (proto-tools' colabfold_native env).
bash "$work/src/build.sh" --archs="$archs" --rpath='$ORIGIN/../../nvidia/cublas/lib' $ports

name="localfold-$version-$variant-$platform"
stage="$work/$name"
mkdir -p "$stage/bin" "$stage/cpp/featurise"
for port in $ports; do cp "$work/src/cf-$port" "$stage/bin/"; done
# The featurisers (one binary under several names) and the weight fetcher the ports call.
cp -P "$work/src/cpp/featurise/featurise" "$stage/cpp/featurise/"
for link in "$work"/src/cpp/featurise/*; do [ -L "$link" ] && cp -P "$link" "$stage/cpp/featurise/"; done
cp "$src/LICENSE" "$stage/LICENSE"

python3 - "$here" "$variant" "$version" "$platform" "$stage" <<'EOF'
import hashlib, json, pathlib, subprocess, sys
here, variant, version, platform, stage = sys.argv[1:]
here, stage = pathlib.Path(here), pathlib.Path(stage)
git = lambda *a: subprocess.check_output(["git", *a], cwd=here, text=True).strip()
nvcc = subprocess.check_output(["nvcc", "--version"], text=True).strip().splitlines()[-1]
gxx = subprocess.check_output(["g++", "--version"], text=True).splitlines()[0]
manifest = {
    "version": version,
    "variant": variant,
    "platform": platform,
    **{k: v for k, v in json.loads((here / "variants.json").read_text())["variants"][variant].items()},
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
