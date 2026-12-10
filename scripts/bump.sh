#!/usr/bin/env bash
# Start a new version: the first step of every update, then edit, commit, push and release.sh.
#
#   bash scripts/bump.sh <version> [--colabfold-cuda=<ref>] [--python=<python with pytest>]
#
#   bash scripts/bump.sh 0.2.0 --colabfold-cuda=origin/main   newer upstream ports
#   bash scripts/bump.sh 0.1.2                                  a change of ours only (a patch, a pin, the build)
#
# 1. Refuses unless the tree is clean and <version> is new (no tag, newer than VERSION).
# 2. --colabfold-cuda: moves the submodule (and its nested cpp/) to <ref>, after a fetch.
# 3. Stages the source with every patch applied: a patch that no longer applies stops here, and is fixed by
#    regenerating it against the new upstream (see CLAUDE.md), never by editing the submodule.
# 4. Writes VERSION, and a CHANGELOG entry naming the pins with a TODO line the repo tests refuse to release.
# 5. Runs the repo tests.
# It commits nothing: review the diff, replace the TODO, commit, push to main, then `bash release.sh --envs=...`.
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
cd "$here"
version="${1:?usage: bump.sh <version> [--colabfold-cuda=<ref>] [--python=<python>]}"; shift
ref=""; python="python3"
for a in "$@"; do
  case "$a" in
    --colabfold-cuda=?*) ref="${a#--colabfold-cuda=}" ;;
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

if [ -n "$ref" ]; then
  git -C colabfold-cuda fetch -q --no-recurse-submodules origin
  git -C colabfold-cuda checkout -q --detach "$ref"
  # (from inside colabfold-cuda: run from here, `git submodule update` would put it back to the pinned commit)
  git -C colabfold-cuda submodule update -q --init --recursive
  echo "colabfold-cuda -> $(git -C colabfold-cuda log --oneline -1)"
fi
cuda="$(git -C colabfold-cuda rev-parse HEAD)"
if [ -n "$ref" ] && [ "$cuda" != "$(git -C colabfold-cuda rev-parse "$ref^{commit}")" ]; then
  echo "colabfold-cuda is at ${cuda:0:12}, not $ref" >&2; exit 1
fi
cpp="$(git -C colabfold-cuda/cpp rev-parse HEAD)"

stage="$(mktemp -d)"; trap 'rm -rf "$stage"' EXIT
bash scripts/stage_source.sh "$stage/src" || {
  echo "a patch no longer applies to colabfold-cuda ${cuda:0:12}: regenerate it (CLAUDE.md, 'Patches')" >&2; exit 1; }

echo "$version" > VERSION
pinned="$(git ls-tree HEAD colabfold-cuda | awk '{print $3}')"
changed="unchanged"; [ "$cuda" = "$pinned" ] || changed="was ${pinned:0:12}"
"$python" - "$version" "${cuda:0:12}" "${cpp:0:12}" "$changed" <<'EOF'
import pathlib, sys
version, cuda, cpp, changed = sys.argv[1:]
path = pathlib.Path("CHANGELOG.md")
text = path.read_text()
head = "# Changelog\n\n"
assert text.startswith(head), "CHANGELOG.md must start with '# Changelog'"
entry = f"## {version}\n\n- colabfold-cuda `{cuda}`, colabfold-cpp `{cpp}` ({changed})\n- TODO: what changed, and why\n\n"
path.write_text(head + entry + text[len(head):])
EOF
"$python" -m pytest tests/test_repo.py -q -p no:cacheprovider --deselect tests/test_repo.py::test_changelog_top_entry_is_written
cat <<EOF

v$version is staged (nothing committed). Next:
  1. Replace the TODO in CHANGELOG.md's top entry with what changed.
  2. git add -A && git commit && git push origin HEAD:main
  3. bash release.sh --envs=<dir holding localfold-build-<variant>>   (on each platform's build machine)
EOF
