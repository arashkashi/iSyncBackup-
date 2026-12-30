#!/bin/bash
# Independent audit of a mirror using ONLY stock macOS/Unix tools — no isync code involved.
# Use it when you want a second, unrelated implementation to confirm that <destination>
# really mirrors <source>.
#
#   usage: scripts/verify-independent.sh <source> <destination> [--hash]
#
# Compares: the set of paths and their types, symlink targets, file sizes, permission bits,
# extended attributes, and (with --hash) the SHA-256 of every regular file.
# Ignores the same macOS housekeeping files isync excludes by default.
# Anything that cannot be read is reported and fails the audit: unread is not identical.
#
#   exit: 0 identical, 1 differences or unreadable items, 2 could not start
set -u
export LC_ALL=C   # byte-wise sort: filenames are not guaranteed to be valid UTF-8
usage() { echo "usage: $0 <source> <destination> [--hash]" >&2; exit 2; }
[ $# -eq 2 ] || [ $# -eq 3 ] || usage
SRC="$1"; DST="$2"; HASH="${3:-}"
[ -z "$HASH" ] || [ "$HASH" = "--hash" ] || usage
for d in "$SRC" "$DST"; do
  [ -d "$d" ] || { echo "✖ not a folder: $d (is the drive connected?)" >&2; exit 2; }
done
W="$(mktemp -d "${TMPDIR:-/tmp}/isync-verify.XXXXXX")" || exit 2
trap 'rm -rf "$W"' EXIT
fail=0
: > "$W/errors"; : > "$W/empty"

# The names isync skips by default (ISyncCore/Ignore.swift), with everything inside them.
SKIP=()
for n in .DS_Store .Spotlight-V100 .fseventsd .Trashes .TemporaryItems .DocumentRevisions-V100 \
         .PKInstallSandboxManager .PKInstallSandboxManager-SystemSoftware \
         .com.apple.timemachine.donotpresent .MobileBackups '.isync-tmp-*' .isync; do
  SKIP+=(-name "$n" -o)
done
SKIP+=(-false)

# File names are only ever passed as arguments, never through a shell: a name can hold anything.
each() { # $1 = root, $2 = output file, $3 = find types, rest = command that gets the paths
  local root="$1" out="$2" types="$3"; shift 3
  local want=() t
  for t in $types; do want+=(-type "$t" -o); done
  ( cd "$root" && find . -mindepth 1 \( "${SKIP[@]}" \) -prune -o \( "${want[@]}" -false \) -print0 | xargs -0 "$@" ) \
    2> "$W/err" | sort > "$out"
  sed "s|^|$(basename "$out"): |" "$W/err" >> "$W/errors"
}

listing() { # "type|size|mode|path" for every entry; the size of a folder or link means nothing
  each "$1" "$2" "f d l" stat -f '%HT|%z|%Lp|%N'
  sed -E 's/^(Directory|Symbolic Link)\|[0-9]+\|/\1|-|/' "$2" | sort > "$W/tmp" && mv "$W/tmp" "$2"
}
links()  { each "$1" "$2" "l" stat -f '%N%SY'; }                    # path -> target
xattrs() { each "$1" "$2" "f d" xattr -l "$W/empty"; }             # two paths or more: each line names its file
hashes() { each "$1" "$2" "f" shasum -a 256; }

compare() { # label, fileA, fileB
  if diff -u "$2" "$3" > "$W/$1.diff"; then
    printf '  ✔ %-22s %s entries\n' "$1" "$(wc -l < "$2" | tr -d ' ')"
  else
    fail=1
    printf '  ✖ %-22s differences (showing up to 20):\n' "$1"
    grep -E '^[-+][^-+]' "$W/$1.diff" | head -20 | sed 's/^/      /'
  fi
}

echo "Independent verification (find/stat/xattr/shasum/diff only)"
echo "  source       $SRC"
echo "  destination  $DST"
listing "$SRC" "$W/a.list"; listing "$DST" "$W/b.list"; compare "paths+size+mode" "$W/a.list" "$W/b.list"
links   "$SRC" "$W/a.links"; links   "$DST" "$W/b.links"; compare "symlink targets" "$W/a.links" "$W/b.links"
xattrs  "$SRC" "$W/a.x";     xattrs  "$DST" "$W/b.x";     compare "extended attributes" "$W/a.x" "$W/b.x"
if [ "$HASH" = "--hash" ]; then
  hashes "$SRC" "$W/a.sha"; hashes "$DST" "$W/b.sha"; compare "sha256 of every file" "$W/a.sha" "$W/b.sha"
else
  echo "  · content hashes skipped (add --hash to SHA-256 every file on both sides)"
fi
if [ -s "$W/errors" ]; then
  fail=1
  echo "  ✖ could not read everything, so it is not proven (showing up to 20; a = source, b = destination):"
  head -20 "$W/errors" | sed 's/^/      /'
fi
if [ $fail -eq 0 ]; then echo "✔ IDENTICAL by independent tools"; else echo "✖ NOT PROVEN IDENTICAL"; fi
exit $fail
