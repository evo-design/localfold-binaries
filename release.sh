#!/usr/bin/env bash
# Build, test and publish one release, from this machine. There is no CI: this script is the gate.
#
#   bash release.sh --envs=<dir> [--dry-run]
#
#   --envs=<dir>   holds each variant's toolchain as <dir>/localfold-build-<variant> (envs/build-<variant>-<platform>.yml)
#   --dry-run      everything but the tag and the GitHub release
#
# 1. The checkout is clean, on main, level with origin/main, and VERSION is not yet tagged.
# 2. Each toolchain is exactly its envs/build-<variant>.yml.
# 3. Every variant is built from this commit (a tarball already in dist/ from this commit is kept).
# 4. pytest: the repository checks, every tarball's checks, and the GPU checks for each variant this
#    machine's driver can run. A variant not run on a GPU here is named in the release notes.
# 5. SHA256SUMS-<platform>.txt, each tarball's cubin listing (scripts/cubins.sh), the tag v<VERSION>, and a GitHub
#    release carrying the tarballs, their listings and the sums.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
envs=""; dry_run=0
for a in "$@"; do
  case "$a" in
    --envs=?*) envs="${a#--envs=}" ;;
    --dry-run) dry_run=1 ;;
    *) echo "unknown argument $a (--envs=<dir>, --dry-run)" >&2; exit 1 ;;
  esac
done
[ -n "$envs" ] || { echo "usage: bash release.sh --envs=<dir> [--dry-run]" >&2; exit 1; }
cd "$here"
version="$(tr -d '[:space:]' < VERSION)"
tag="v$version"
case "$(uname -m)" in x86_64) platform=linux-x86_64 ;; aarch64) platform=linux-aarch64 ;; *) echo "no build for $(uname -m)" >&2; exit 1 ;; esac
# The variants with a build for this machine's platform. (A platform built on another machine joins a
# release from there; adding to an existing release is not supported yet.)
variants=($(python3 -c "import json; print(' '.join(n for n, s in json.load(open('variants.json'))['variants'].items() if '$platform' in s['platforms']))"))

# 1. What is released is exactly a commit on origin/main, and a published version never changes.
[ -z "$(git status --porcelain --untracked-files=no)" ] || { echo "uncommitted changes" >&2; exit 1; }
[ "$(git rev-parse --abbrev-ref HEAD)" = main ] || { echo "release from main" >&2; exit 1; }
git fetch -q origin --tags
[ "$(git rev-parse HEAD)" = "$(git rev-parse origin/main)" ] || { echo "HEAD is not origin/main: push or pull first" >&2; exit 1; }
if git rev-parse -q --verify "refs/tags/$tag" >/dev/null; then
  echo "$tag already exists: a released version is never rebuilt; bump VERSION and CHANGELOG.md" >&2; exit 1
fi
commit="$(git rev-parse HEAD)"

for v in "${variants[@]}"; do
  prefix="$envs/localfold-build-$v"
  # 2. The toolchain on disk is the one the env file pins.
  python3 - "envs/build-$v-$platform.yml" "$prefix" <<'EOF'
import json, re, subprocess, sys
spec, prefix = sys.argv[1:]
pins = dict(re.findall(r"^\s+- ([\w.-]+)=(\S+)", open(spec).read(), flags=re.M))
listed = {p["name"]: p["version"] for p in json.loads(
    subprocess.check_output(["conda", "list", "-p", prefix, "--json"], text=True))}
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
    conda run -p "$prefix" --no-capture-output bash build.sh "$v"
  fi
done

# 4. The gate.
driver="$(nvidia-smi --query-gpu=driver_version --format=csv,noheader 2>/dev/null | head -1 | cut -d. -f1)"
"$envs/localfold-build-${variants[0]}/bin/python" -m pytest tests/test_repo.py -q -p no:cacheprovider
untested=()
for v in "${variants[@]}"; do
  tarball="dist/localfold-$version-$v-$platform.tar.gz"
  min_driver="$(python3 -c "import json; print(json.load(open('variants.json'))['variants']['$v']['min_driver'])")"
  gpu=(); if [ -n "$driver" ] && [ "$driver" -ge "$min_driver" ]; then gpu=(--gpu); else untested+=("$v"); fi
  echo "$v: tarball checks${gpu[*]:+ and GPU checks}"
  PATH="$envs/localfold-build-$v/bin:$PATH" "$envs/localfold-build-$v/bin/python" -m pytest tests -q -p no:cacheprovider \
    --basetemp="build/release-$v" --tarball="$tarball" ${gpu[@]+"${gpu[@]}"}
done

# 5. Publish.
# (one sums file a platform: a release gains each platform from the machine that builds it)
(cd dist && sha256sum localfold-"$version"-*-"$platform".tar.gz > "SHA256SUMS-$platform.txt" && cat "SHA256SUMS-$platform.txt")
# Each tarball's GPU code, cubin by cubin: what a rebuild of this tag on another machine must match
# (bash scripts/cubins.sh <rebuilt tarball> <listing>), since the tarballs' own checksums never can.
for v in "${variants[@]}"; do
  t="dist/localfold-$version-$v-$platform.tar.gz"
  PATH="$envs/localfold-build-$v/bin:$PATH" bash scripts/cubins.sh "$t" > "$t.cubins.txt"
  echo "$t: $(wc -l < "$t.cubins.txt") cubins listed"
done
notes="$(mktemp)"
{
  awk -v v="$version" '$0 == "## " v {on=1; next} /^## / {on=0} on' CHANGELOG.md
  echo
  echo "Built and tested from \`${commit:0:12}\` on $(nvidia-smi --query-gpu=name --format=csv,noheader 2>/dev/null | head -1 || echo 'no GPU'), driver ${driver:-none}."
  [ ${#untested[@]} = 0 ] || echo "Not run on a GPU before release (this machine's driver is below their floor): ${untested[*]}."
  echo
  echo "Unpack a tarball as \`<site-packages>/localfold/\` beside the variant's \`nvidia-cublas-cu12\` (see each \`manifest.json\`). The ports are Sergey Ovchinnikov's ([colabfold-cuda](https://github.com/sokrypton/colabfold-cuda)), under the Beerware licence each tarball ships. No model weights are included: they download on first use and keep their authors' terms."
} > "$notes"
echo "---- release notes ----"; cat "$notes"; echo "-----------------------"
if [ "$dry_run" = 1 ]; then echo "dry run: not tagging or publishing $tag"; exit 0; fi
git tag -a "$tag" -m "localfold-binaries $version" "$commit"
git push origin "$tag"
gh release create "$tag" --title "$tag" --notes-file "$notes" --verify-tag \
  dist/localfold-"$version"-*-"$platform".tar.gz dist/localfold-"$version"-*-"$platform".tar.gz.cubins.txt "dist/SHA256SUMS-$platform.txt"
echo "released $tag"
