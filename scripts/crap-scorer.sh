#!/bin/bash
set -euo pipefail

help() {
  cat <<'EOF_HELP'
Usage: scripts/crap-scorer.sh LOG
Prints the path of a built CRAP scorer (tools/crap, debug), building it only when no copy of this
source exists. The build's output goes to LOG and everything else to stderr.
The copy lives in <main checkout>/.claude/work/crap-scorer (CRAP_SCORER_CACHE overrides it), named for
the bytes of tools/crap's Package.swift, Package.resolved and Sources/ and for the compiler, so every
worktree on the Mac shares it and an edit to any of them builds a new one. A miss takes the cache's
lock, so worktrees that miss together build once, then builds a copy of the package in a host-wide slot
(scripts/build-slot.sh), keeps the binary and deletes the rest. A hit checks the binary's signature
first, so one truncated or edited later is built again.
Under GITHUB_ACTIONS it builds in tools/crap/.build, which ci.yml caches. It does the same, naming why
in one line, when no git checkout holds it, xcrun finds no swiftc, or the cache cannot be written.
Exits 1, printing LOG, when the build fails, and 75 when no slot or disk came free.
EOF_HELP
}

case ${1:-} in
  -h | --help) help; exit 0 ;;
esac
[ $# = 1 ] || { help >&2; exit 2; }
log=$1
here=$(cd "$(dirname "$0")" && pwd)
package=$(dirname "$here")/tools/crap

# Builds the package $1 into the scratch directory $2.
build() {
  local rc=0
  rm -f "$log"
  "$here/build-slot.sh" --as crap.sh --log "$log" swift build --package-path "$1" --scratch-path "$2" >&2 9>&- || rc=$?
  [ "$rc" != 0 ] || return 0
  [ -e "$log" ] || exit 75
  cat "$log" >&2
  exit 1
}

in_place() {
  [ -z "${1:-}" ] || echo "crap-scorer.sh: $1, so this worktree builds its own scorer" >&2
  build "$package" "$package/.build"
  echo "$package/.build/debug/crap"
  exit 0
}

[ "${GITHUB_ACTIONS:-}" != true ] || in_place
if [ -n "${CRAP_SCORER_CACHE:-}" ]; then
  cache=$CRAP_SCORER_CACHE
else
  common=$(git -C "$here" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) \
    || in_place "no git checkout holds $here"
  cache=$(dirname "$common")/.claude/work/crap-scorer
fi
# The compiler's realpath and stat stand for its version, as in contact-sheet.sh.
swiftc=$(xcrun --find swiftc 2>/dev/null) && [ -x "$swiftc" ] || in_place "xcrun found no swiftc"
compiler=$(cd "$(dirname "$swiftc")" && pwd -P)/$(basename "$swiftc")
toolchain=$(stat -L -f '%z %m %i' "$compiler")

# Prints the cached binary's path for the package $1: file names count, as well as bytes. set -e does not
# reach into $(binary_for ...), so each hash returns its failure: a key without one would match any source.
binary_for() {
  local files key
  files=$(cd "$1" && find Package.swift Package.resolved Sources -type f -print0 | LC_ALL=C sort -z | xargs -0 md5 -r) \
    || return 1
  key=$(md5 -q -s "$files $compiler $toolchain") || return 1
  echo "$cache/crap-$key"
}
hit() { [ -x "$1" ] && codesign -v "$1" 2>/dev/null; }

binary=$(binary_for "$package")
if hit "$binary"; then echo "$binary"; exit 0; fi

mkdir -p "$cache" 2>/dev/null && [ -w "$cache" ] || in_place "cannot write the scorer cache at $cache"
exec 9>>"$cache/lock"
if ! lockf -s -t 0 9; then
  echo "crap-scorer.sh: waiting for another build of the scorer (lsof $cache/lock lists it)" >&2
  lockf -s 9
fi
if hit "$binary"; then echo "$binary"; exit 0; fi

# Only the lock's holder builds here, so any build directory already present was left by a killed run.
rm -rf "$cache"/.build.* 2>/dev/null || true
building=$(mktemp -d "$cache/.build.XXXXXX")
trap 'rm -rf "$building"' EXIT
# The build compiles a copy and is named for the copy's bytes, so an edit during the build cannot leave
# the new source's binary at the old source's key. The manifest names Tests/, so the copy needs it.
mkdir "$building/crap"
cp -R "$package/Package.swift" "$package/Package.resolved" "$package/Sources" "$package/Tests" "$building/crap/"
binary=$(binary_for "$building/crap")
build "$building/crap" "$building/scratch"
hit "$building/scratch/debug/crap" || { echo "crap-scorer.sh: the build left no signed scorer; see $log" >&2; exit 1; }
cp "$building/scratch/debug/crap" "$building/binary"
mv -f "$building/binary" "$binary"
echo "$binary"
