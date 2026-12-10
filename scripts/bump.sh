#!/usr/bin/env bash
# Start a new version: the first step of every update, then edit, commit, push and release.sh.
#
#   bash scripts/bump.sh <version> [--colabfold-cuda=<ref>] [--colabfold-metal=<ref>] [--python=<python with pytest>]
#
#   bash scripts/bump.sh 0.3.0 --colabfold-cuda=origin/main --colabfold-metal=origin/main   newer upstream ports
#   bash scripts/bump.sh 0.2.1                                  a change of ours only (a patch, a pin, the build)
#
# 1. Refuses unless the tree is clean and <version> is new (no tag, newer than VERSION).
# 2. --colabfold-cuda, --colabfold-metal: moves that submodule (and its nested cpp/) to <ref>, after a fetch.
# 3. Stages both sources with every patch applied: a patch that no longer applies stops here, and is fixed by
#    regenerating it against the new upstream (see CLAUDE.md), never by editing the submodule.
# 4. Writes VERSION, and a CHANGELOG entry naming the pins with a TODO line the repo tests refuse to release.
# 5. Runs the repo tests.
# It commits nothing: review the diff, replace the TODO, commit, push to main, then `bash release.sh --envs=...`.
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
cd "$here"
version="${1:?usage: bump.sh <version> [--colabfold-cuda=<ref>] [--colabfold-metal=<ref>] [--python=<python>]}"; shift
cuda_ref=""; metal_ref=""; python="python3"
for a in "$@"; do
  case "$a" in
    --colabfold-cuda=?*) cuda_ref="${a#--colabfold-cuda=}" ;;
    --colabfold-metal=?*) metal_ref="${a#--colabfold-metal=}" ;;
    --python=?*) python="${a#--python=}" ;;
    *) echo "unknown argument $a" >&2; exit 2 ;;
  esac
done
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "version must be X.Y.Z, not $version" >&2; exit 1; }
[ -z "$(git status --porcelain --untracked-files=no)" ] || { echo "commit or discard local changes first" >&2; exit 1; }
current="$(tr -d '[:space:]' < VERSION)"
newest="$(printf '%s\n%s\n' "$current" "$version" | sort -V | tail -1)"
[ "$version" != "$current" ] && [ "$newest" = "$version" ] || { echo "$version is not newer than $current" >&2; exit 1; }
git fetch -q --no-recurse-submodules --tags origin
! git rev-parse -q --verify "refs/tags/v$version" >/dev/null || { echo "v$version is already tagged" >&2; exit 1; }

# move <kind> <ref>: colabfold-<kind> (and its nested cpp/) to <ref>
move() {
  local sub="colabfold-$1" ref="$2"
  git -C "$sub" fetch -q --no-recurse-submodules origin
  git -C "$sub" checkout -q --detach "$ref"
  # (from inside the submodule: run from here, `git submodule update` would put it back to the pinned commit)
  git -C "$sub" submodule update -q --init --recursive
  echo "$sub -> $(git -C "$sub" log --oneline -1)"
  [ "$(git -C "$sub" rev-parse HEAD)" = "$(git -C "$sub" rev-parse "$ref^{commit}")" ] \
    || { echo "$sub is at $(git -C "$sub" rev-parse --short=12 HEAD), not $ref" >&2; exit 1; }
}
[ -z "$cuda_ref" ] || move cuda "$cuda_ref"
[ -z "$metal_ref" ] || move metal "$metal_ref"

stage="$(mktemp -d)"; trap 'rm -rf "$stage"' EXIT
pins=()
for kind in cuda metal; do
  sub="colabfold-$kind"
  bash scripts/stage_source.sh "$kind" "$stage/$kind" || {
    echo "a patch no longer applies to $sub $(git -C "$sub" rev-parse --short=12 HEAD): regenerate it (CLAUDE.md, 'Patches')" >&2; exit 1; }
  head="$(git -C "$sub" rev-parse HEAD)"; cpp="$(git -C "$sub/cpp" rev-parse HEAD)"
  pinned="$(git ls-tree HEAD "$sub" | awk '{print $3}')"
  changed="unchanged"; [ "$head" = "$pinned" ] || changed="was ${pinned:0:12}"
  pins+=("$sub \`${head:0:12}\` ($changed), colabfold-cpp \`${cpp:0:12}\`")
done

echo "$version" > VERSION
"$python" - "$version" "${pins[@]}" <<'EOF'
import pathlib, sys
version, *pins = sys.argv[1:]
path = pathlib.Path("CHANGELOG.md")
text = path.read_text()
head = "# Changelog\n\n"
assert text.startswith(head), "CHANGELOG.md must start with '# Changelog'"
entry = f"## {version}\n\n" + "".join(f"- {pin}\n" for pin in pins) + "- TODO: what changed, and why\n\n"
path.write_text(head + entry + text[len(head):])
EOF
"$python" -m pytest tests/test_repo.py -q -p no:cacheprovider --deselect tests/test_repo.py::test_changelog_top_entry_is_written
cat <<EOF

v$version is staged (nothing committed). Next:
  1. Replace the TODO in CHANGELOG.md's top entry with what changed.
  2. git add -A && git commit && git push origin HEAD:main
  3. bash release.sh --envs=<dir holding localfold-build-<variant>>   (on each platform's build machine)
EOF
