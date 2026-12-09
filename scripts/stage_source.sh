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
  # (git apply, not patch(1): it refuses a hunk that needs fuzz, and does not chown, which Lustre refuses)
  (cd "$dest" && git apply --whitespace=error-all "$p")
done
