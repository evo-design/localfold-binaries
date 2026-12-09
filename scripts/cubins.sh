#!/usr/bin/env bash
# List the GPU code in a release tarball: one "<sha256>  <binary>/<cubin>" line per cubin, sorted.
#
#   bash scripts/cubins.sh <tarball>                  the listing, on stdout
#   bash scripts/cubins.sh <tarball> <listing|tarball>  compare: exit 0 only if every cubin is identical
#
# Two builds of one commit, on any machines, write byte-identical cubins (patches/cuda/0002 and build.sh's
# fixed build directory); their host code differs (nvcc names temporary files by process ID), so the
# tarballs' own checksums never match. A release publishes each tarball's listing, so a rebuild can be
# checked against it. Needs cuobjdump (in every build env).
set -euo pipefail
listing() {
  local tarball="$1" tmp
  tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' RETURN
  tar -xzf "$tarball" -C "$tmp"
  local bin; bin="$(find "$tmp" -mindepth 2 -maxdepth 2 -name bin -type d)"
  [ -n "$bin" ] || { echo "no bin/ in $tarball" >&2; return 1; }
  for elf in "$bin"/cf-*; do
    local port; port="$(basename "$elf")"
    mkdir "$tmp/x-$port"
    (cd "$tmp/x-$port" && cuobjdump -xelf all "$elf" > /dev/null)
    (cd "$tmp/x-$port" && for c in *.cubin; do printf '%s  %s/%s\n' "$(sha256sum < "$c" | cut -d' ' -f1)" "$port" "$c"; done)
  done | LC_ALL=C sort -k2
}
command -v cuobjdump > /dev/null || { echo "cuobjdump not found: activate a build env" >&2; exit 1; }
[ $# -ge 1 ] && [ $# -le 2 ] || { echo "usage: cubins.sh <tarball> [<listing|tarball>]" >&2; exit 2; }
if [ $# = 1 ]; then listing "$1"; exit; fi
mine="$(listing "$1")"
case "$2" in *.tar.gz) theirs="$(listing "$2")" ;; *) theirs="$(cat "$2")" ;; esac
if diff <(echo "$mine") <(echo "$theirs"); then
  echo "identical: $(echo "$mine" | wc -l) cubins" >&2
else
  echo "the GPU code differs (< $1, > $2)" >&2; exit 1
fi
