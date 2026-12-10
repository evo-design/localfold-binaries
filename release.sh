#!/usr/bin/env bash
# Build, test and publish one release, from this machine. There is no CI: this script is the gate.
#
#   bash release.sh --envs=<dir> [--dry-run]                  a new version, from main
#   bash release.sh --envs=<dir> --add-platform [--dry-run]   this machine's platform, to the release of HEAD's tag
#
#   A tag older than --add-platform has no such option: run this script from main against a checkout of the tag,
#     git checkout v<X.Y.Z> && git show origin/main:release.sh > /tmp/release.sh && bash /tmp/release.sh --add-platform ...
#   (with --add-platform the checkout is the one in the current directory, so the tag's own build and tests run).
#
#   --envs=<dir>     holds each variant's toolchain as <dir>/localfold-build-<variant> (envs/build-<variant>-<platform>.yml)
#   --add-platform   a release is built on one platform; each other platform joins it from a machine of its own,
#                    checked out at the release's tag. Only a platform the release does not have yet: nothing is
#                    ever replaced.
#   --dry-run        everything but the tag and the GitHub release
#
# 1. The checkout is clean, on main, level with origin/main, and VERSION is not yet tagged (--add-platform:
#    HEAD is exactly the tag v<VERSION>, its release exists and has no asset for this platform).
# 2. Each toolchain is exactly its envs/build-<variant>-<platform>.yml (read from its conda-meta/: no conda needed).
# 3. Every variant is built from this commit (a tarball already in dist/ from this commit is kept).
# 4. pytest: the repository checks, every tarball's checks, and the GPU checks for each variant this
#    machine can run (a CUDA variant needs its driver floor, a Metal one an Apple GPU). A variant not run on a GPU
#    here is named in the release notes.
# 5. SHA256SUMS-<platform>.txt, each CUDA tarball's cubin listing (scripts/cubins.sh), the tag v<VERSION>, and a
#    GitHub release carrying the tarballs, their listings and the sums.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
envs=""; dry_run=0; add=0
for a in "$@"; do
  case "$a" in
    --envs=?*) envs="${a#--envs=}" ;;
    --dry-run) dry_run=1 ;;
    --add-platform) add=1 ;;
    *) echo "unknown argument $a (--envs=<dir>, --add-platform, --dry-run)" >&2; exit 1 ;;
  esac
done
[ -n "$envs" ] || { echo "usage: bash release.sh --envs=<dir> [--add-platform] [--dry-run]" >&2; exit 1; }
if [ "$add" = 1 ]; then here="$(git rev-parse --show-toplevel)"; fi
cd "$here"
version="$(tr -d '[:space:]' < VERSION)"
tag="v$version"
case "$(uname -s)-$(uname -m)" in
  Linux-x86_64) platform=linux-x86_64 ;;
  Linux-aarch64) platform=linux-aarch64 ;;
  Darwin-arm64) platform=darwin-arm64 ;;
  *) echo "no build for $(uname -s) $(uname -m)" >&2; exit 1 ;;
esac
# (Linux builds colabfold-cuda's ports, Apple silicon colabfold-metal's)
case "$platform" in darwin-*) kind=metal ;; *) kind=cuda ;; esac
sha256() { if command -v sha256sum >/dev/null; then sha256sum "$@"; else shasum -a 256 "$@"; fi; }
# The variants with a build for this machine's platform (another platform's join the release from a machine
# of that platform, with --add-platform).
variants=($(python3 -c "import json; print(' '.join(n for n, s in json.load(open('variants.json'))['variants'].items() if '$platform' in s['platforms']))"))

# 1. What is released is exactly a commit on origin/main, and a published version never changes.
[ -z "$(git status --porcelain --untracked-files=no)" ] || { echo "uncommitted changes" >&2; exit 1; }
git fetch -q --no-recurse-submodules origin --tags
if [ "$add" = 1 ]; then
  git rev-parse -q --verify "refs/tags/$tag" >/dev/null || { echo "$tag is not tagged: release it first (without --add-platform)" >&2; exit 1; }
  [ "$(git rev-parse HEAD)" = "$(git rev-parse "$tag^{commit}")" ] || { echo "check out $tag first: git checkout $tag" >&2; exit 1; }
  have="$(gh release view "$tag" --json assets --jq '.assets[].name')" || { echo "$tag has no GitHub release" >&2; exit 1; }
  ! grep -q -- "-$platform" <<< "$have" || { echo "$tag already has $platform assets: a released file is never replaced" >&2; exit 1; }
else
  [ "$(git rev-parse --abbrev-ref HEAD)" = main ] || { echo "release from main" >&2; exit 1; }
  [ "$(git rev-parse HEAD)" = "$(git rev-parse origin/main)" ] || { echo "HEAD is not origin/main: push or pull first" >&2; exit 1; }
  if git rev-parse -q --verify "refs/tags/$tag" >/dev/null; then
    echo "$tag already exists: a released version is never rebuilt; bump VERSION and CHANGELOG.md (or --add-platform)" >&2; exit 1
  fi
fi
# Every submodule at its pin, before anything is built (the repo tier checks both upstreams on every platform).
bad="$(git submodule status --recursive | grep -v '^ ' || true)"
[ -z "$bad" ] || { printf '%s\n' "$bad" >&2; echo "a submodule is not at its pin ('-' not initialised, '+' moved): git submodule update --init --recursive" >&2; exit 1; }
commit="$(git rev-parse HEAD)"

for v in "${variants[@]}"; do
  prefix="$envs/localfold-build-$v"
  # 2. The toolchain on disk is the one the env file pins.
  python3 - "envs/build-$v-$platform.yml" "$prefix" <<'EOF'
import json, pathlib, re, sys
spec, prefix = sys.argv[1:]
pins = dict(re.findall(r"^\s+- ([\w.-]+)=(\S+)", open(spec).read(), flags=re.M))
# (conda-meta/ is the env's own record of what it holds, so no conda is needed on this machine)
listed = {}
for record in pathlib.Path(prefix, "conda-meta").glob("*.json"):
    meta = json.loads(record.read_text())
    if "name" in meta and "version" in meta:
        listed[meta["name"]] = meta["version"]
if not listed:
    sys.exit(f"{prefix} is not a conda env (no conda-meta/)")
wrong = {name: (want, listed.get(name)) for name, want in pins.items() if listed.get(name) != want}
if wrong:
    sys.exit(f"{prefix} is not {spec}: " + ", ".join(f"{n} {h} (want {w})" for n, (w, h) in wrong.items()))
EOF
  # 3. Built from this commit.
  tarball="dist/localfold-$version-$v-$platform.tar.gz"
  built=""
  [ -f "$tarball" ] && built="$(tar -xzOf "$tarball" "$(basename "$tarball" .tar.gz)/manifest.json" \
    | python3 -c 'import json,sys; print(json.load(sys.stdin)["localfold_binaries_commit"])')"
  if [ "$built" = "$commit" ]; then
    echo "$v: $tarball is from this commit, kept"
  else
    echo "$v: building"
    PATH="$prefix/bin:$PATH" bash build.sh "$v"
  fi
done

# 4. The gate.
if [ "$kind" = cuda ]; then
  driver="$(nvidia-smi --query-gpu=driver_version --format=csv,noheader 2>/dev/null | head -1 | cut -d. -f1)"
  gpu_name="$(nvidia-smi --query-gpu=name --format=csv,noheader 2>/dev/null | head -1 || true)"
else
  # (an Apple GPU is the GPU tier's gate: every Apple silicon Mac has one, but a VM may have no Metal device)
  gpu_name="$(system_profiler SPDisplaysDataType 2>/dev/null | awk -F': ' '/Chipset Model/ {print $2; exit}')"
  system_profiler SPDisplaysDataType 2>/dev/null | grep -q 'Metal Support' || gpu_name=""
fi
"$envs/localfold-build-${variants[0]}/bin/python" -m pytest tests/test_repo.py -q -p no:cacheprovider
untested=()
for v in "${variants[@]}"; do
  tarball="dist/localfold-$version-$v-$platform.tar.gz"
  gpu=()
  if [ "$kind" = cuda ]; then
    min_driver="$(python3 -c "import json; print(json.load(open('variants.json'))['variants']['$v']['min_driver'])")"
    if [ -n "$driver" ] && [ "$driver" -ge "$min_driver" ]; then gpu=(--gpu); fi
  elif [ -n "$gpu_name" ]; then gpu=(--gpu); fi
  [ ${#gpu[@]} -gt 0 ] || untested+=("$v")
  echo "$v: tarball checks${gpu[*]:+ and GPU checks}"
  PATH="$envs/localfold-build-$v/bin:$PATH" "$envs/localfold-build-$v/bin/python" -m pytest tests -q -p no:cacheprovider \
    --basetemp="build/release-$v" --tarball="$tarball" ${gpu[@]+"${gpu[@]}"}
done

# 5. Publish.
# (one sums file a platform: a release gains each platform from the machine that builds it)
(cd dist && sha256 localfold-"$version"-*-"$platform".tar.gz > "SHA256SUMS-$platform.txt" && cat "SHA256SUMS-$platform.txt")
assets=(dist/localfold-"$version"-*-"$platform".tar.gz "dist/SHA256SUMS-$platform.txt")
if [ "$kind" = cuda ]; then
  # Each tarball's GPU code, cubin by cubin: what a rebuild of this tag on another machine must match
  # (bash scripts/cubins.sh <rebuilt tarball> <listing>), since the tarballs' own checksums never can.
  for v in "${variants[@]}"; do
    t="dist/localfold-$version-$v-$platform.tar.gz"
    PATH="$envs/localfold-build-$v/bin:$PATH" bash scripts/cubins.sh "$t" > "$t.cubins.txt"
    echo "$t: $(wc -l < "$t.cubins.txt") cubins listed"
    assets+=("$t.cubins.txt")
  done
  provenance="on ${gpu_name:-no GPU}, driver ${driver:-none}"
  floor="this machine's driver is below their floor"
else
  # Xcode is not pinned by an env file: the release names the clang and SDK the manifest records.
  toolchain="$(tar -xzOf "dist/localfold-$version-${variants[0]}-$platform.tar.gz" "localfold-$version-${variants[0]}-$platform/manifest.json" \
    | python3 -c 'import json,sys; t=json.load(sys.stdin)["toolchain"]; print("{clang}, macOS SDK {sdk}, deployment target {deployment_target}".format(**t))')"
  provenance="on ${gpu_name:-no Apple GPU} (macOS $(sw_vers -productVersion)), with $toolchain"
  floor="this machine has no Metal device"
fi
notes="$(mktemp)"
{
  awk -v v="$version" '$0 == "## " v {on=1; next} /^## / {on=0} on' CHANGELOG.md
  echo
  echo "$platform: built and tested from \`${commit:0:12}\` $provenance."
  [ ${#untested[@]} = 0 ] || echo "$platform: not run on a GPU before release ($floor): ${untested[*]}."
  echo
  echo "Unpack a tarball as \`<site-packages>/localfold/\`: a CUDA variant's beside its \`nvidia-cublas-cu12\` (see each \`manifest.json\`), a Metal one's with nothing beside it. The ports are Sergey Ovchinnikov's ([colabfold-cuda](https://github.com/sokrypton/colabfold-cuda), [colabfold-metal](https://github.com/sokrypton/colabfold-metal)), under the Beerware licence each tarball ships. No model weights are included: they download on first use and keep their authors' terms."
} > "$notes"
if [ "$add" = 1 ]; then
  # The release's notes gain this platform's provenance lines; its own text is kept.
  sed -n -E '/^(linux|darwin)-[a-z0-9_]*: /p' "$notes" > "$notes.platform"
  echo "---- added to $tag's notes ----"; cat "$notes.platform"; echo "-------------------------------"
  if [ "$dry_run" = 1 ]; then echo "dry run: not adding $platform to $tag"; exit 0; fi
  gh release upload "$tag" "${assets[@]}"
  { gh release view "$tag" --json body --jq .body; echo; cat "$notes.platform"; } > "$notes.all"
  gh release edit "$tag" --notes-file "$notes.all"
  echo "added $platform to $tag"; exit 0
fi
echo "---- release notes ----"; cat "$notes"; echo "-----------------------"
if [ "$dry_run" = 1 ]; then echo "dry run: not tagging or publishing $tag"; exit 0; fi
git tag -a "$tag" -m "localfold-binaries $version" "$commit"
git push origin "$tag"
gh release create "$tag" --title "$tag" --notes-file "$notes" --verify-tag "${assets[@]}"
echo "released $tag"
