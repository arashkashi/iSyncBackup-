#!/bin/bash
# End-to-end test: builds fixtures with the awkward cases a macOS backup meets, syncs them,
# then proves the result with independent tools (diff -r, xattr, stat, shasum).
set -u
cd "$(dirname "$0")/.."

# Always build (a moment when nothing changed), or an edited source is "tested" with the old binary.
if [ -z "${ISYNC:-}" ]; then swift build -c release >/dev/null || exit 1; ISYNC="$(swift build -c release --show-bin-path)/isync"; fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/isync-test.XXXXXX")"
SRC="$WORK/src"; DST="$WORK/dst"
export ISYNC_HISTORY="$WORK/history.json"   # keep test runs out of the user's real history
PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); echo "  ✔ $1"; }
bad()  { FAIL=$((FAIL+1)); echo "  ✖ $1"; }
check(){ if eval "$2"; then ok "$1"; else bad "$1"; fi; }
# The fixtures below write to both sides moments apart; on a busy machine that is enough to make the
# destination look newer. Sections 1-10 are not about that, so they say the direction is intended.
DIRECTION=--allow-older-source
run()  { "$ISYNC" --no-color $DIRECTION "$@" 2>&1; }

echo "work dir: $WORK"
mkdir -p "$SRC/docs/nested/deep" "$SRC/Photos" "$SRC/empty-dir" "$DST"

# --- fixtures ---------------------------------------------------------------------------------
echo "hello" > "$SRC/docs/a.txt"
printf 'AAAA' > "$SRC/docs/same-size-1.bin"
head -c 3000000 /dev/urandom > "$SRC/Photos/big.bin"                # multi-chunk? no: small. see below
head -c 9000000 /dev/urandom > "$SRC/Photos/bigger.bin"             # > 2 chunks of 4 MiB
: > "$SRC/docs/zero.txt"                                            # empty file
echo "linked" > "$SRC/docs/nested/target.txt"
ln -s target.txt "$SRC/docs/nested/link"                            # relative symlink
ln -s /nonexistent/absolute "$SRC/docs/nested/deep/dangling"        # dangling symlink must be copied as-is
xattr -w com.example.tag "purple" "$SRC/docs/a.txt"                 # extended attribute
xattr -w com.apple.metadata:_kMDItemUserTags "tagged" "$SRC/Photos/big.bin"
chmod 640 "$SRC/docs/a.txt"; chmod 700 "$SRC/docs/nested"
touch -t 202001020304.05 "$SRC/docs/a.txt"
mkfifo "$SRC/docs/a-fifo"                                           # special file: must be skipped, not fatal
touch "$SRC/.DS_Store" "$SRC/docs/.DS_Store"                        # default-excluded
echo "Unicode 🙂 ünïcödé" > "$SRC/docs/ünïcödé 🙂.txt"

echo
echo "0) no arguments without a terminal stays a usage error (scripts must never hang in the wizard)"
"$ISYNC" </dev/null >/dev/null 2>&1; rc=$?
check "exit 1, no interactive mode"              '[ $rc -eq 1 ]'

echo
echo "1) initial sync into empty destination"
out="$(run --report "$WORK/r1.json" "$SRC" "$DST")"; rc=$?
echo "$out" | tail -3
check "exit 0"                                   '[ $rc -eq 0 ]'
check "diff -r shows no differences (ignoring fifo/.DS_Store)" \
      'diff -r --exclude=a-fifo --exclude=.DS_Store "$SRC" "$DST" >/dev/null 2>&1'
check "xattr preserved"                          '[ "$(xattr -p com.example.tag "$DST/docs/a.txt")" = "purple" ]'
check "tags xattr preserved"                     '[ "$(xattr -p com.apple.metadata:_kMDItemUserTags "$DST/Photos/big.bin")" = "tagged" ]'
check "mode preserved (640)"                     '[ "$(stat -f %Lp "$DST/docs/a.txt")" = "640" ]'
check "dir mode preserved (700)"                 '[ "$(stat -f %Lp "$DST/docs/nested")" = "700" ]'
check "mtime preserved exactly"                  '[ "$(stat -f %Fm "$SRC/docs/a.txt")" = "$(stat -f %Fm "$DST/docs/a.txt")" ]'
check "dir mtime preserved"                      '[ "$(stat -f %Fm "$SRC/docs/nested/deep")" = "$(stat -f %Fm "$DST/docs/nested/deep")" ]'
check "relative symlink kept as symlink"         '[ "$(readlink "$DST/docs/nested/link")" = "target.txt" ]'
check "dangling symlink kept"                    '[ "$(readlink "$DST/docs/nested/deep/dangling")" = "/nonexistent/absolute" ]'
check "empty dir created"                        '[ -d "$DST/empty-dir" ]'
check "empty file copied"                        '[ -f "$DST/docs/zero.txt" ] && [ ! -s "$DST/docs/zero.txt" ]'
check "fifo skipped, not copied"                 '[ ! -e "$DST/docs/a-fifo" ]'
check ".DS_Store excluded"                       '[ ! -e "$DST/.DS_Store" ] && [ ! -e "$DST/docs/.DS_Store" ]'
check "unicode name copied"                      '[ -f "$DST/docs/ünïcödé 🙂.txt" ]'
check "big file digest matches"                  '[ "$(shasum -a 256 < "$SRC/Photos/bigger.bin")" = "$(shasum -a 256 < "$DST/Photos/bigger.bin")" ]'
check "no temp files left behind"                '[ -z "$(find "$DST" -name ".isync-tmp-*")" ]'
check "report says verified == copied"           'python3 -c "import json,sys; r=json.load(open(sys.argv[1])); c=r[\"counts\"]; sys.exit(0 if c[\"verified\"]==c[\"filesCopied\"]>0 and r[\"exitCode\"]==0 else 1)" "$WORK/r1.json"'
check "run recorded in history"                 'python3 -c "import json,sys; h=json.load(open(sys.argv[1])); sys.exit(0 if len(h)==1 and h[0][\"exitCode\"]==0 and h[0][\"scannedSource\"]>0 else 1)" "$ISYNC_HISTORY"'

echo
echo "2) second run: nothing to do, nothing re-read"
out="$(run --report "$WORK/r2.json" "$SRC" "$DST")"; rc=$?
echo "$out" | tail -1
check "exit 0"                                   '[ $rc -eq 0 ]'
check "zero copies"                              'python3 -c "import json,sys; c=json.load(open(sys.argv[1]))[\"counts\"]; sys.exit(0 if c[\"filesCopied\"]==0 and c[\"hashedIdentical\"]==0 and c[\"directoriesCreated\"]==0 else 1)" "$WORK/r2.json"'
check "verdict says already mirrors"             'echo "$out" | grep -q "already mirrors"'

echo
echo "3) changes: same-size edit, touch-only, new file, deleted file, mode change, symlink retarget, extra in dest"
printf 'BBBB' > "$SRC/docs/same-size-1.bin"; touch -t 202101010000.00 "$SRC/docs/same-size-1.bin"   # same size, new content
touch "$SRC/Photos/big.bin"                                          # mtime changed, content identical
echo "new" > "$SRC/docs/new.txt"
rm "$SRC/docs/zero.txt"                                              # gone from source
chmod 600 "$SRC/docs/nested/target.txt"                              # metadata only
ln -sfn deep "$SRC/docs/nested/link"                                 # symlink retarget
echo "junk" > "$DST/extra.txt"; mkdir -p "$DST/extra-dir/sub"; echo "j" > "$DST/extra-dir/sub/f"
cp "$SRC/docs/a.txt" "$DST/docs/A.TXT" 2>/dev/null                   # case-insensitive FS: same file, just checks no phantom
out="$(run -n "$SRC" "$DST")"; rc=$?
check "dry run exit 0"                           '[ $rc -eq 0 ]'
check "dry run lists same-size-1 as changed"     'echo "$out" | grep -q "same-size-1.bin.*would copy\|same-size-1.bin.*content changed"'
check "dry run: big.bin identical by hash"       'echo "$out" | grep -q "big.bin.*identical by SHA-256"'
check "dry run changed nothing"                  '[ ! -e "$DST/docs/new.txt" ] && [ -e "$DST/docs/zero.txt" ]'

out="$(run --report "$WORK/r3.json" "$SRC" "$DST")"; rc=$?
echo "$out" | tail -1
check "exit 0 without --delete"                  '[ $rc -eq 0 ]'
check "same-size content updated"                '[ "$(cat "$DST/docs/same-size-1.bin")" = "BBBB" ]'
check "new file copied"                          '[ -f "$DST/docs/new.txt" ]'
check "mode-only change applied"                 '[ "$(stat -f %Lp "$DST/docs/nested/target.txt")" = "600" ]'
check "symlink retargeted"                       '[ "$(readlink "$DST/docs/nested/link")" = "deep" ]'
check "extraneous kept without --delete"         '[ -f "$DST/extra.txt" ] && [ -f "$DST/docs/zero.txt" ]'
check "reported extraneous > 0"                  'python3 -c "import json,sys; sys.exit(0 if json.load(open(sys.argv[1]))[\"counts\"][\"extraneousLeft\"]>0 else 1)" "$WORK/r3.json"'
check "touch-only file not recopied"             'python3 -c "import json,sys; c=json.load(open(sys.argv[1]))[\"counts\"]; sys.exit(0 if c[\"hashedIdentical\"]>=1 else 1)" "$WORK/r3.json"'

echo
echo "4) --delete with confirmation via --yes"
out="$(run --delete --yes "$SRC" "$DST")"; rc=$?
echo "$out" | tail -1
check "exit 0"                                   '[ $rc -eq 0 ]'
check "extraneous removed"                       '[ ! -e "$DST/extra.txt" ] && [ ! -e "$DST/extra-dir" ] && [ ! -e "$DST/docs/zero.txt" ]'
check "trees identical"                          'diff -r --exclude=a-fifo --exclude=.DS_Store "$SRC" "$DST" >/dev/null 2>&1'

echo
echo "4b) deletion prompt comes AFTER copying; 'n' keeps extras, 'l' lists, 'y' deletes"
echo "junk" > "$DST/keep-me.txt"; echo "newer" > "$SRC/docs/another.txt"
out="$(printf 'n\n' | "$ISYNC" --no-color -v --delete "$SRC" "$DST" 2>&1)"; rc=$?
check "exit 0"                                   '[ $rc -eq 0 ]'
check "extra kept"                               '[ -f "$DST/keep-me.txt" ]'
check "other work still done"                    '[ -f "$DST/docs/another.txt" ]'
check "list shown before copying starts"         '[ "$(echo "$out" | grep -n "keep-me.txt" | head -1 | cut -d: -f1)" -lt "$(echo "$out" | grep -n "copy .*another.txt" | head -1 | cut -d: -f1)" ]'
check "question asked after copying"             '[ "$(echo "$out" | grep -n "copy .*another.txt" | head -1 | cut -d: -f1)" -lt "$(echo "$out" | grep -n "Delete them from the destination?" | head -1 | cut -d: -f1)" ]'
check "verdict mentions extras kept"             'echo "$out" | grep -q "kept at your request"'
out="$(printf 'l\ny\n' | "$ISYNC" --no-color --delete "$SRC" "$DST" 2>&1)"; rc=$?
check "'l' lists the path, then 'y' deletes"     '[ $rc -eq 0 ] && echo "$out" | grep -q "^    keep-me.txt" && [ ! -e "$DST/keep-me.txt" ]'
out="$("$ISYNC" --no-color --delete "$SRC" "$DST" 2>&1 < /dev/null)"; rc=$?
check "no stdin: nothing asked, exit 0"          '[ $rc -eq 0 ]'

echo
echo "4c) a renamed file that cannot be copied: its old copy is not deleted"
M="$WORK/moved"; mkdir -p "$M/src"; echo precious > "$M/src/photo"; echo k > "$M/src/keep"
run "$M/src" "$M/dst" >/dev/null
mv "$M/src/photo" "$M/src/renamed"; chmod 000 "$M/src/renamed"
out="$(run --delete --yes "$M/src" "$M/dst")"; rc=$?
check "exit 2, the old copy stays"               '[ $rc -eq 2 ] && [ -f "$M/dst/photo" ]'
check "and the run says why"                     'echo "$out" | grep -q "Extra items were kept (1)" && echo "$out" | grep -q "extra items were not deleted; fix" && ! echo "$out" | grep -qE "at your request|no --delete"'
chmod 644 "$M/src/renamed"
out="$(run --delete --yes "$M/src" "$M/dst")"; rc=$?
check "readable again: copied, then deleted"     '[ $rc -eq 0 ] && [ -f "$M/dst/renamed" ] && [ ! -e "$M/dst/photo" ]'

echo
echo "5) type changes: file→dir, dir→file, symlink→file"
rm "$SRC/docs/new.txt"; mkdir "$SRC/docs/new.txt"; echo "inside" > "$SRC/docs/new.txt/inner"
rm -rf "$SRC/empty-dir"; echo "now a file" > "$SRC/empty-dir"
rm "$SRC/docs/nested/link"; echo "was a link" > "$SRC/docs/nested/link"
out="$(run --delete --yes "$SRC" "$DST")"; rc=$?
echo "$out" | tail -1
check "exit 0"                                   '[ $rc -eq 0 ]'
check "file→dir"                                 '[ -d "$DST/docs/new.txt" ] && [ -f "$DST/docs/new.txt/inner" ]'
check "dir→file"                                 '[ -f "$DST/empty-dir" ]'
check "symlink→file"                             '[ ! -L "$DST/docs/nested/link" ] && [ -f "$DST/docs/nested/link" ]'
check "trees identical"                          'diff -r --exclude=a-fifo --exclude=.DS_Store "$SRC" "$DST" >/dev/null 2>&1'

echo
echo "6) audit mode detects silent corruption in destination (same size, same mtime)"
m="$(stat -f %m "$DST/Photos/big.bin")"
printf 'X' | dd of="$DST/Photos/big.bin" bs=1 seek=1000 conv=notrunc 2>/dev/null
touch -t "$(date -r "$m" +%Y%m%d%H%M.%S)" "$DST/Photos/big.bin"
touch -r "$SRC/Photos/big.bin" "$DST/Photos/big.bin"                # restore exact mtime
out="$(run "$SRC" "$DST")"; rc=$?
check "quick mode does NOT notice (by design)"   '[ $rc -eq 0 ] && ! cmp -s "$SRC/Photos/big.bin" "$DST/Photos/big.bin"'
out="$(run --compare hash --report "$WORK/r6.json" "$SRC" "$DST")"; rc=$?
echo "$out" | tail -1
check "hash mode repairs it"                     '[ $rc -eq 0 ] && cmp -s "$SRC/Photos/big.bin" "$DST/Photos/big.bin"'
check "report shows exactly 1 copy"              'python3 -c "import json,sys; sys.exit(0 if json.load(open(sys.argv[1]))[\"counts\"][\"filesCopied\"]==1 else 1)" "$WORK/r6.json"'

echo
echo "7) safety: refuse to delete most of the destination; refuse nested source"
mkdir -p "$WORK/small-src" "$WORK/big-dst"; for i in $(seq 1 120); do echo $i > "$WORK/big-dst/f$i"; done
out="$(run --delete --yes "$WORK/small-src" "$WORK/big-dst")"; rc=$?
check "refuses (exit 1)"                         '[ $rc -eq 1 ] && echo "$out" | grep -q Refusing'
out="$(run -n -q --delete "$WORK/small-src" "$WORK/big-dst")"; rc=$?
check "a dry run says that it would refuse"      '[ $rc -eq 0 ] && echo "$out" | grep -q "REFUSE.*120 of 120"'
check "nothing deleted"                          '[ "$(ls "$WORK/big-dst" | wc -l)" -eq 120 ]'
out="$(run --delete --yes --force "$WORK/small-src" "$WORK/big-dst")"; rc=$?
check "--force allows it"                        '[ $rc -eq 0 ] && [ -z "$(ls "$WORK/big-dst")" ]'
out="$(run "$SRC/docs" "$SRC")"; rc=$?
check "source inside destination refused"        '[ $rc -eq 1 ]'
# The same folders by the other path macOS has for them: everything on the data volume is also below
# /System/Volumes/Data. The comparison must be by folder, not by spelling.
A="$WORK/alias"; mkdir -p "$A/top/src"; echo "keep" > "$A/top/src/keep"; echo "o" > "$A/top/other"
REAL="$(cd "$A" && pwd -P)"; OTHER="/System/Volumes/Data$REAL"
if [ "$(stat -f %d:%i "$OTHER" 2>/dev/null)" = "$(stat -f %d:%i "$A")" ]; then
  out=$("$ISYNC" "$A/top/src" "$OTHER/top" --delete --yes --force -q 2>&1); rc=$?
  check "source inside destination by another path: refused" '[ $rc -eq 1 ] && echo "$out" | grep -q "inside destination" && [ -f "$A/top/src/keep" ] && [ -f "$A/top/other" ]'
  out=$("$ISYNC" "$A/top" "$OTHER/top" -q 2>&1); rc=$?
  check "same folder by another path: refused" '[ $rc -eq 1 ] && echo "$out" | grep -q "same directory"'
  "$ISYNC" "$A/top" "$OTHER/top/bak" -q >/dev/null 2>&1; "$ISYNC" "$A/top" "$OTHER/top/bak" -q >/dev/null 2>&1; rc=$?
  check "backup inside source by another path: not copied into itself" '[ $rc -eq 0 ] && [ -f "$A/top/bak/src/keep" ] && [ ! -e "$A/top/bak/bak" ]'
else
  echo "  – skipped: no second path to $A"
fi
# destination inside source: the backup folder must be excluded from the scan and --delete must
# only ever touch things inside the backup folder, never the source's own files.
N="$WORK/nest-src"; mkdir -p "$N/sub/deeper"; echo a > "$N/sub/f"; echo b > "$N/top.txt"; echo c > "$N/sub/deeper/g"
out="$(run --delete --yes "$N" "$N/backup")"; rc=$?
check "dest-inside-source: exit 0"               '[ $rc -eq 0 ]'
check "dest-inside-source: source intact"        '[ -f "$N/sub/f" ] && [ -f "$N/top.txt" ] && [ -f "$N/sub/deeper/g" ]'
check "dest-inside-source: mirrored"             '[ -f "$N/backup/sub/f" ] && [ -f "$N/backup/top.txt" ] && [ -f "$N/backup/sub/deeper/g" ]'
check "dest-inside-source: not recursive"        '[ ! -e "$N/backup/backup" ]'
echo stale > "$N/backup/stale.txt"; rm "$N/top.txt"
out="$(run --delete --yes "$N" "$N/backup")"; rc=$?
check "dest-inside-source: 2nd run exit 0"       '[ $rc -eq 0 ]'
check "dest-inside-source: extraneous removed inside backup only" '[ ! -e "$N/backup/stale.txt" ] && [ ! -e "$N/backup/top.txt" ] && [ -f "$N/sub/f" ] && [ -f "$N/sub/deeper/g" ]'
check "dest-inside-source: still not recursive"  '[ ! -e "$N/backup/backup" ]'
out="$(run "$SRC" "$SRC")"; rc=$?
check "same dir refused"                         '[ $rc -eq 1 ]'

echo
echo "8) unreadable source file → error, run continues, exit 2, no bogus 'SYNCED'"
echo "secret" > "$SRC/docs/locked.txt"; chmod 000 "$SRC/docs/locked.txt"
echo "fine" > "$SRC/docs/fine.txt"
out="$(run "$SRC" "$DST")"; rc=$?
echo "$out" | tail -1
check "exit 2"                                   '[ $rc -eq 2 ]'
check "other file still copied"                  '[ -f "$DST/docs/fine.txt" ]'
check "verdict NOT SYNCED"                       'echo "$out" | grep -q "NOT SYNCED"'
chmod 644 "$SRC/docs/locked.txt"

echo
echo "9) uchg (immutable) file in destination gets replaced"
echo "v1" > "$SRC/docs/imm.txt"; run "$SRC" "$DST" >/dev/null
chflags uchg "$DST/docs/imm.txt"; echo "v2" > "$SRC/docs/imm.txt"
out="$(run "$SRC" "$DST")"; rc=$?
check "exit 0"                                   '[ $rc -eq 0 ]'
check "content replaced"                         '[ "$(cat "$DST/docs/imm.txt")" = "v2" ]'
chflags nouchg "$DST/docs/imm.txt" 2>/dev/null

echo
echo "10) .isyncignore and --exclude"
mkdir -p "$SRC/node_modules/x"; echo "m" > "$SRC/node_modules/x/m.js"; echo "t" > "$SRC/docs/scratch.tmp"
printf 'node_modules/\n*.tmp\n' > "$SRC/.isyncignore"
out="$(run "$SRC" "$DST")"; rc=$?
check "node_modules excluded"                    '[ ! -e "$DST/node_modules" ]'
check "*.tmp excluded"                           '[ ! -e "$DST/docs/scratch.tmp" ]'
check ".isyncignore itself copied"               '[ -f "$DST/.isyncignore" ]'
G="$WORK/rules"; mkdir -p "$G/src" "$G/dst"; echo x > "$G/src/f"; echo old > "$G/dst/keep-2019"
ln -s "$G/not-connected/rules" "$G/src/.isyncignore"                  # rules on a drive that is away
out="$(run --delete --yes "$G/src" "$G/dst")"; rc=$?
check "unreadable rules: refused, nothing deleted" '[ $rc -eq 1 ] && [ -f "$G/dst/keep-2019" ] && [ ! -e "$G/dst/f" ]'
run "$G/src" "$G/new" >/dev/null
check "unreadable rules: no folder left behind"  '[ ! -e "$G/new" ]'

echo
echo "11) direction check: an old backup must not overwrite newer live data"
DIRECTION=
L="$WORK/live"; B="$WORK/bak"; mkdir -p "$L" "$B"
for i in 1 2 3; do echo "old $i" > "$L/f$i"; touch -t 202401010000 "$L/f$i"; done
ISYNC_HISTORY=off run "$L" "$B" >/dev/null
echo "new work, longer" > "$L/f1"; echo "added" > "$L/f4"
export SAVED="$ISYNC_HISTORY"; export ISYNC_HISTORY=off               # judge by the files alone
out="$(run "$B" "$L" </dev/null)"; rc=$?
check "swapped: refused without a terminal"      '[ $rc -eq 1 ] && echo "$out" | grep -q "SWAPPED" && echo "$out" | grep -q "Refusing"'
check "swapped: live data untouched"             '[ "$(cat "$L/f1")" = "new work, longer" ] && [ -f "$L/f4" ]'
out="$(run -q --delete --yes --force "$B" "$L" </dev/null)"; rc=$?
check "--yes --force -q do not bypass it"        '[ $rc -eq 1 ] && echo "$out" | grep -q "SWAPPED" && [ -f "$L/f4" ]'
out="$(run --compare hash "$B" "$L" </dev/null)"; rc=$?
check "audit mode is checked too"                '[ $rc -eq 1 ] && [ "$(cat "$L/f1")" = "new work, longer" ]'
out="$(run -n "$B" "$L" </dev/null)"; rc=$?
check "dry run warns and continues"              '[ $rc -eq 0 ] && echo "$out" | grep -q "SWAPPED"'
for i in $(seq 1 20); do echo x > "$B/gone$i"; touch -t 202301010000 "$B/gone$i"; done
out="$(run --report "$WORK/r11.json" "$L" "$B" </dev/null)"; rc=$?
check "right way round: runs, though the backup has more files" '[ $rc -eq 0 ] && echo "$out" | grep -q "Direction ✔ the source is the newer side" && [ -f "$B/f4" ]'
check "result is in the report"                  'python3 -c "import json,sys; d=json.load(open(sys.argv[1]))[\"direction\"]; sys.exit(0 if d[\"verdict\"]==\"sourceNewer\" else 1)" "$WORK/r11.json"'
echo "newer still, and longer" > "$L/f2"
out="$(run --allow-older-source "$B" "$L" </dev/null)"; rc=$?
check "--allow-older-source restores"            '[ $rc -eq 0 ] && [ "$(cat "$L/f2")" = "old 2" ]'
export ISYNC_HISTORY="$SAVED"

echo
echo "12) locked and read-only items, housekeeping in deleted folders, names differing only in case"
export ISYNC_HISTORY=off; DIRECTION=--allow-older-source
K="$WORK/lk"; KB="$WORK/lk-bak"; mkdir -p "$K/ld" "$K/ro"; echo a > "$K/locked"; echo b > "$K/ld/f"; echo c > "$K/ro/f"
chflags uchg "$K/locked" "$K/ld"; chmod 555 "$K/ro"
out="$(run "$K" "$KB")"; rc=$?
check "locked and read-only items copy cleanly"  '[ $rc -eq 0 ] && [ "$(stat -f %Sf "$KB/locked")" = "uchg" ] && [ "$(stat -f %Sf "$KB/ld")" = "uchg" ]'
chflags nouchg "$K/locked" "$K/ld"; chmod 755 "$K/ro"; echo n > "$K/ro/new"; chmod 555 "$K/ro"
out="$(run "$K" "$KB")"; rc=$?
check "unlocking and additions follow"           '[ $rc -eq 0 ] && [ "$(stat -f %Sf "$KB/locked")" = "-" ] && [ -f "$KB/ro/new" ] && [ "$(stat -f %Lp "$KB/ro")" = "555" ]'
mkdir "$KB/gone"; touch "$KB/gone/.DS_Store" "$KB/gone/x"
out="$(run --delete --yes "$K" "$KB")"; rc=$?
check ".DS_Store does not block a deletion"      '[ $rc -eq 0 ] && [ ! -e "$KB/gone" ]'
chflags -R nouchg "$K" "$KB"; chmod -R u+w "$K" "$KB"
if hdiutil create -size 20m -fs "Case-sensitive APFS" -volname isyncCS -type SPARSE "$WORK/cs" -quiet && mkdir "$WORK/cs-mnt" \
   && hdiutil attach "$WORK/cs.sparseimage" -mountpoint "$WORK/cs-mnt" -nobrowse -quiet; then
  echo one > "$WORK/cs-mnt/Foo"; echo two > "$WORK/cs-mnt/foo"
  out="$(run "$WORK/cs-mnt" "$WORK/cs-bak")"; rc=$?
  check "Foo and foo: never a false SYNCED"      '[ $rc -eq 2 ] && echo "$out" | grep -q "only upper/lower case"'
  out="$(run -n "$WORK/cs-mnt" "$WORK/cs-not-there")"
  check "a dry run already finds Foo and foo"     'echo "$out" | grep -q "only upper/lower case"'
  hdiutil detach "$WORK/cs-mnt" -quiet || hdiutil detach "$WORK/cs-mnt" -force -quiet
fi

# APFS takes "ß" for "ss": the copy under the new name must not be deleted under the old one.
mkdir -p "$WORK/ren/Gruss"; for i in $(seq 20); do echo $i > "$WORK/ren/$i"; done; echo s > "$WORK/ren/Strasse.txt"; echo g > "$WORK/ren/Gruss/a"
run "$WORK/ren" "$WORK/ren-bak" >/dev/null
for n in Strasse.txt:Straße.txt Gruss:Gruß; do mv "$WORK/ren/${n%%:*}" "$WORK/ren/t"; mv "$WORK/ren/t" "$WORK/ren/${n##*:}"; done
out="$(run --delete --yes "$WORK/ren" "$WORK/ren-bak")"; rc=$?
check "ss renamed to ß: nothing is lost with --delete" '[ $rc -eq 0 ] && [ -f "$WORK/ren-bak/Straße.txt" ] && [ -f "$WORK/ren-bak/Gruß/a" ]'

# Another drive mounted inside the source: -x must stop there, and a run without it must not.
mkdir -p "$WORK/host/sub/mnt"; echo h > "$WORK/host/sub/f"
if hdiutil create -size 20m -fs APFS -volname isyncIn "$WORK/in" -quiet && hdiutil attach "$WORK/in.dmg" -mountpoint "$WORK/host/sub/mnt" -nobrowse -quiet; then
  mkdir "$WORK/host/sub/mnt/d"; echo i > "$WORK/host/sub/mnt/i"; echo z > "$WORK/host/sub/mnt/d/z"
  out="$(run -x "$WORK/host" "$WORK/host-x")"; rc=$?
  check "-x copies nothing from a drive mounted inside" '[ $rc -eq 0 ] && [ -f "$WORK/host-x/sub/f" ] && [ -d "$WORK/host-x/sub/mnt" ] && [ -z "$(ls "$WORK/host-x/sub/mnt")" ]'
  out="$(run "$WORK/host" "$WORK/host-all")"; rc=$?
  check "without -x the mounted drive is copied too" '[ $rc -eq 0 ] && [ -f "$WORK/host-all/sub/mnt/i" ] && [ -f "$WORK/host-all/sub/mnt/d/z" ]'
  hdiutil detach "$WORK/host/sub/mnt" -quiet || hdiutil detach "$WORK/host/sub/mnt" -force -quiet
fi

# A link may point to bytes that are not valid text.
mkdir "$WORK/lnk"
python3 -c 'import os,sys; os.symlink(b"caf\xe9/x", os.fsencode(sys.argv[1]))' "$WORK/lnk/link"
run "$WORK/lnk" "$WORK/lnk-bak" >/dev/null
check "a link target that is not valid text is kept" 'python3 -c "import os,sys; sys.exit(os.readlink(os.fsencode(sys.argv[1])) != b\"caf\\xe9/x\")" "$WORK/lnk-bak/link"'

# exFAT keeps attributes in "._name" files: they belong to "name" and are not items of their own.
if hdiutil create -size 20m -fs ExFAT -volname isyncEX "$WORK/ex" -quiet && mkdir "$WORK/ex-mnt" \
   && hdiutil attach "$WORK/ex.dmg" -mountpoint "$WORK/ex-mnt" -nobrowse -quiet; then
  X="$WORK/exs"; XB="$WORK/ex-mnt/bak"; mkdir -p "$X/dir" "$X/gone"; echo t > "$X/dir/f"; echo p > "$X/plain"; echo g > "$X/gone/f"; echo k > "$X/skip"
  for i in dir dir/f gone gone/f skip; do xattr -w user.tag "$i" "$X/$i"; done
  echo o > "$X/._orphan"; find "$X" -exec touch -t 202601010000 {} +
  run "$X" "$XB" >/dev/null
  out="$(DIRECTION= ISYNC_HISTORY=off run "$X" "$XB")"; rc=$?   # judged by the files alone
  check "exFAT: attribute files are no sign of a swap" '[ $rc -eq 0 ] && echo "$out" | grep -q "already mirrors source"'
  out="$(run --delete --yes --exclude skip "$X" "$XB")"; rc=$?
  check "exFAT: --delete keeps the attributes"    '[ $rc -eq 0 ] && [ "$(xattr -p user.tag "$XB/dir/f")$(xattr -p user.tag "$XB/dir")$(xattr -p user.tag "$XB/skip")" = "dir/fdirskip" ]'
  check "exFAT: attribute files are not extra items" '! echo "$out" | grep -qE "items deleted|only in the destination"'
  rm -r "$X/gone" "$X/._orphan" "$X/dir"; echo now-a-file > "$X/dir"
  out="$(run --delete --yes --force "$X" "$XB")"; rc=$?
  check "exFAT: deleted and replaced items really go" '[ $rc -eq 0 ] && [ -f "$XB/dir" ] && [ "$(ls -A "$XB" | tr "\n" " ")" = "._skip dir plain skip " ]'
  out="$(run "$XB" "$WORK/ex-back")"; rc=$?
  check "exFAT as source: attributes, no attribute files" '[ $rc -eq 0 ] && [ "$(xattr -p user.tag "$WORK/ex-back/skip")" = skip ] && [ ! -e "$WORK/ex-back/._skip" ]'
  out="$(run "$XB" "$WORK/ex-mnt/bak2")"; rc=$?
  check "exFAT to exFAT"                          '[ $rc -eq 0 ] && [ "$(xattr -p user.tag "$WORK/ex-mnt/bak2/skip")" = skip ]'
  mkdir "$WORK/exc"; echo f > "$WORK/exc/f"; xattr -w user.tag f "$WORK/exc/f"; echo mine > "$WORK/exc/._f"
  run "$WORK/exc" "$WORK/ex-mnt/exc" >/dev/null; out="$(run "$WORK/exc" "$WORK/ex-mnt/exc")"; rc=$?
  check "exFAT: a real ._f is never a false SYNCED" '[ $rc -eq 2 ] && [ "$(xattr -p user.tag "$WORK/ex-mnt/exc/f")" = f ] && echo "$out" | grep -q "destination volume needs this name"'
  hdiutil detach "$WORK/ex-mnt" -quiet || hdiutil detach "$WORK/ex-mnt" -force -quiet
fi

# Runs that end in the middle of a copy.
mkdir "$WORK/int"; dd if=/dev/zero of="$WORK/int/large" bs=1 count=0 seek=6000000000 2>/dev/null; echo x > "$WORK/int/f"
temps() { find "$WORK/int-bak" -name ".isync-tmp-*" 2>/dev/null; }
cut_off() { "$ISYNC" -q "$WORK/int" "$WORK/int-bak" 2>/dev/null & p=$!
            for i in $(seq 200); do [ -n "$(temps)" ] && break; sleep 0.05; done; kill -"$1" $p; wait $p 2>/dev/null; }
cut_off HUP; rc=$?
check "a closed terminal window ends a run cleanly" '[ $rc -eq 130 ] && [ -z "$(temps)" ]'
rm -rf "$WORK/int-bak"; cut_off KILL; rm "$WORK/int/large"
left="$(temps)"; run "$WORK/int" "$WORK/int-bak" >/dev/null
check "a fresh temp file is left alone"         '[ -n "$left" ] && [ "$(temps)" = "$left" ]'
touch -t 202601010000 "$left"
run -n "$WORK/int" "$WORK/int-bak" >/dev/null
check "a dry run leaves an abandoned temp file" '[ "$(temps)" = "$left" ]'
out="$(run "$WORK/int" "$WORK/int-bak")"; rc=$?
check "the next run removes it and says so"     '[ $rc -eq 0 ] && [ -z "$(temps)" ] && echo "$out" | grep -q "removed 1 unfinished temporary files"'

mkdir "$WORK/huge"; dd if=/dev/zero of="$WORK/huge/sparse" bs=1 count=0 seek=900000000000000 2>/dev/null
out="$(run -n "$WORK/huge" "$WORK/huge-bak")"; rc=$?
check "too little free space is announced"       '[ $rc -eq 0 ] && echo "$out" | grep -q "Space .*needs about 900 TB"'

mkdir -p "$WORK/anch/build" "$WORK/anch/proj/build"; touch "$WORK/anch/build/top" "$WORK/anch/proj/build/deep"
out="$(run --exclude /build "$WORK/anch" "$WORK/anch-bak")"
check "/build excludes only the top-level one"  '[ ! -e "$WORK/anch-bak/build" ] && [ -f "$WORK/anch-bak/proj/build/deep" ]'
echo x > "$WORK/anch/new"
out="$(run --compare hash --no-verify --exclude /build "$WORK/anch" "$WORK/anch-bak")"
check "an audit does not claim unverified copies" 'echo "$out" | grep -q "copies were NOT verified"'

# The log must never stop, or get into, the backup.
mkdir "$WORK/log"; for i in $(seq 1 400); do echo "$i" > "$WORK/log/$i"; done
"$ISYNC" -v "$WORK/log" "$WORK/log-bak" 2>&-; rc=$?
check "a closed stderr does not stop the backup" '[ $rc -eq 0 ] && diff -r "$WORK/log" "$WORK/log-bak" >/dev/null'
rm -rf "$WORK/log-bak"
if hdiutil create -size 2m -fs HFS+ -volname isyncLog "$WORK/log-disk" -quiet && mkdir "$WORK/log-mnt" \
   && hdiutil attach "$WORK/log-disk.dmg" -mountpoint "$WORK/log-mnt" -nobrowse -quiet; then
  : > "$WORK/log-mnt/log"; dd if=/dev/zero of="$WORK/log-mnt/fill" bs=4096 2>/dev/null   # small blocks: full to the last one
  "$ISYNC" -v "$WORK/log" "$WORK/log-bak" 2>> "$WORK/log-mnt/log"; rc=$?
  check "a log on a full disk does not stop the backup" '[ $rc -eq 0 ] && diff -r "$WORK/log" "$WORK/log-bak" >/dev/null'
  hdiutil detach "$WORK/log-mnt" -quiet || hdiutil detach "$WORK/log-mnt" -force -quiet
fi
# Another spelling of the same name, on every kind of volume a backup may live on.
SP="$WORK/sp"; mkdir -p "$SP/dir/sub"; echo r > "$SP/readme.md"; echo i > "$SP/dir/sub/in"; echo old > "$SP/dir/old"; ln -s t "$SP/link"
echo l > "$SP/locked"; xattr -w user.tag red "$SP/readme.md"; chflags uchg "$SP/locked"
names() { (cd "$1" && find . ! -name "._*" ! -name ".fseventsd*" ! -path "./.fseventsd/*" ! -name ".Trashes" | LC_ALL=C sort); }
for fs in "APFS" "Case-sensitive APFS" "HFS+" "ExFAT" "MS-DOS"; do
  hdiutil create -size 40m -fs "$fs" -volname isyncSP "$WORK/spd" -quiet && mkdir -p "$WORK/spm" \
    && hdiutil attach "$WORK/spd.dmg" -mountpoint "$WORK/spm" -nobrowse -quiet || continue
  rm -rf "$WORK/spw"; cp -Rp "$SP" "$WORK/spw"; B="$WORK/spm/bak"
  run "$WORK/spw" "$B" >/dev/null
  chflags nouchg "$WORK/spw/locked"
  (cd "$WORK/spw" && mv readme.md README.md && mv dir DIR && mv DIR/sub DIR/Sub && mv link Link && mv locked Locked && rm DIR/old)
  chflags uchg "$WORK/spw/Locked"
  out="$(run --delete --yes "$WORK/spw" "$B")"; rc=$?
  check "$fs: new spellings are taken over, not copied" '[ $rc -eq 0 ] && [ "$(names "$B")" = "$(names "$WORK/spw")" ] && echo "$out" | grep -q "copied 0 files" && [ "$(xattr -p user.tag "$B/README.md")" = red ]'
  out="$(run "$WORK/spw" "$B")"; rc=$?
  check "$fs: nothing is left to do after that"  '[ $rc -eq 0 ] && echo "$out" | grep -q "already mirrors source"'
  chflags nouchg "$WORK/spw/Locked" "$B/Locked" 2>/dev/null
  hdiutil detach "$WORK/spm" -quiet || hdiutil detach "$WORK/spm" -force -quiet
  rm -f "$WORK/spd.dmg"
done
chflags nouchg "$SP/locked"

mkdir -p "$WORK/tc/f"; echo precious > "$WORK/tc/f/data"; run "$WORK/tc" "$WORK/tc-bak" >/dev/null
rm -r "$WORK/tc/f"; echo now-a-file > "$WORK/tc/f"; echo n > "$WORK/tc/new"
out="$(run -n "$WORK/tc" "$WORK/tc-bak")"; rc=$?
check "dry run: says what would not be backed up" '[ $rc -eq 0 ] && echo "$out" | grep -q "1 item(s) would NOT be backed up"'
out="$(run "$WORK/tc" "$WORK/tc-bak")"; rc=$?
check "a replaced folder stays without --delete" '[ $rc -eq 2 ] && [ -f "$WORK/tc-bak/f/data" ] && [ -f "$WORK/tc-bak/new" ] && echo "$out" | grep -q "NOT SYNCED"'
out="$(run --delete --yes "$WORK/tc" "$WORK/tc-bak")"; rc=$?
check "with --delete it is replaced, and listed" '[ $rc -eq 0 ] && [ -f "$WORK/tc-bak/f" ] && echo "$out" | grep -q "f/  *1 items inside"'

touch "$WORK/log/$(printf 'x\033[2J\nSYNCED')"
out="$(run -n "$WORK/log" "$WORK/log-bak")"
check "control characters in names are made visible" 'echo "$out" | grep -q "x␛\[2J␊SYNCED"'

echo
echo "13) a refused run replaces the old report; the independent verifier proves what it says"
mkdir "$WORK/rs"; echo x > "$WORK/rs/f"
run --report "$WORK/r13.json" "$WORK/rs" "$WORK/rs-bak" >/dev/null; mv "$WORK/rs" "$WORK/rs-away"
run -q --report "$WORK/r13.json" "$WORK/rs" "$WORK/rs-bak" >/dev/null; rc=$?
check "no old SYNCED report after a refusal"     '[ $rc -eq 1 ] && grep -q "\"verdict\" : \"NOT SYNCED.*not an existing directory" "$WORK/r13.json" && grep -q "\"exitCode\" : 1" "$WORK/r13.json"'
verify() { scripts/verify-independent.sh "$@" 2>&1; }
# The verifier must fail, and for this reason and no other.
finds() { local out; out="$(verify "$V" "$V-bak" --hash)"; [ $? -eq 1 ] && echo "$out" | grep -q "✖ $1" && [ "$(echo "$out" | grep -c "^  ✖")" -eq "${2:-1}" ]; }
V="$WORK/ver"; mkdir -p "$V/dir" "$V/.PKInstallSandboxManager"; echo one > "$V/a|b|c"
mkdir "$WORK/inj"; ln -s t "$WORK/inj/x\$(touch INJECTED)"
D="$V/$(printf 'd%.0s' $(seq 1 200))/$(printf 'e%.0s' $(seq 1 200))"; mkdir -p "$D"; ln -s here "$D/link"
xattr -w com.example.tag purple "$V/a|b|c"
run "$V" "$V-bak" >/dev/null
check "verifier: a mirror is identical"          'out="$(verify "$V" "$V-bak" --hash)" && echo "$out" | grep -q "✔ IDENTICAL"'
check "verifier: names are never run as commands" 'verify "$WORK/inj" "$WORK/inj" | grep -q "✔ IDENTICAL" && [ ! -e "$WORK/inj/INJECTED" ]'
check "verifier: missing folders are no match"   'verify "$WORK/no1" "$WORK/no2" --hash | grep -q "not a folder"'
check "verifier: a mistyped option is refused"   'verify "$V" "$V-bak" --hsah | grep -q "^usage"'
xattr -w com.example.tag green "$V-bak/a|b|c"
check "verifier: a changed tag is found"         'finds "extended attributes"'
xattr -w com.example.tag purple "$V-bak/a|b|c"; ln -sfn there "$V-bak/${D#"$V/"}/link"
check "verifier: a changed link with a long path is found" 'finds "symlink targets"'
ln -sfn here "$V-bak/${D#"$V/"}/link"; echo longer > "$V-bak/a|b|c"
check "verifier: a size change is found"         'finds "paths+size+mode" 2'
echo one > "$V-bak/a|b|c"; echo 1 > "$V/dir/f"; echo 2 > "$V-bak/dir/f"; chmod 000 "$V/dir" "$V-bak/dir"
check "verifier: an unreadable folder is not identical" 'finds "could not read"'
chmod 755 "$V/dir" "$V-bak/dir"

echo
echo "=== $PASS passed, $FAIL failed ==="
if [ $FAIL -eq 0 ]; then rm -rf "$WORK"; else echo "fixtures kept at $WORK"; fi
[ $FAIL -eq 0 ]
