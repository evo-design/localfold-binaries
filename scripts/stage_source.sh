#!/usr/bin/env bash
# Copy the pinned colabfold-cuda checkout (tracked files, nested cpp/ included) to <dest> and
# apply every patch in patches/cuda/ to the copy, in name order. The submodule is never modified.
#
#   bash scripts/stage_source.sh <dest>
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
dest="${1:?usage: stage_source.sh <dest>}"
src="$here/colabfold-cuda"
[ -f "$src/cpp/featurise/featurise.cpp" ] || { echo "colabfold-cuda/cpp is empty: git submodule update --init --recursive" >&2; exit 1; }
if [ -n "$(git -C "$src" status --porcelain --ignore-submodules=none)" ]; then
  echo "colabfold-cuda has local changes; patches belong in patches/cuda/, not in the submodule" >&2; exit 1
fi
mkdir -p "$dest"
(cd "$src" && git ls-files --recurse-submodules -z | xargs -0 tar -cf - --no-recursion) | tar -xf - -C "$dest"
for p in "$here"/patches/cuda/*.patch; do
  [ -e "$p" ] || continue
  echo "applying $(basename "$p")"
  # git apply, not patch(1): it refuses a hunk that needs fuzz, and does not chown, which Lustre refuses.
  # GIT_CEILING_DIRECTORIES stops it finding this repository above <dest> (build/ is inside it): inside a
  # repository, git apply resolves the patch's paths from that repository's root, matches nothing, and
  # skips every file with exit status 0.
  (cd "$dest" && GIT_CEILING_DIRECTORIES="$(dirname "$dest")" git apply --whitespace=error-all "$p")
  # ...and proves it: a patch that is in the tree applies in reverse.
  (cd "$dest" && GIT_CEILING_DIRECTORIES="$(dirname "$dest")" git apply --check --reverse "$p") \
    || { echo "$(basename "$p") did not apply to $dest" >&2; exit 1; }
done
