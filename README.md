# isync — verified folder and drive mirroring for macOS

**A fast, free command-line backup tool for Mac that mirrors a folder or an entire volume onto
another drive, copies only what changed, and proves the result: every copied file is read back
from the destination and SHA-256-checked before the tool says SYNCED.** A modern alternative to
`rsync -a` on macOS — preserves Finder tags, extended attributes, resource forks, permissions and
nanosecond timestamps on APFS — built in Swift with zero dependencies.

![platform](https://img.shields.io/badge/platform-macOS%2013%2B-blue) ![language](https://img.shields.io/badge/Swift-5.9%2B-orange) ![dependencies](https://img.shields.io/badge/dependencies-none-brightgreen) ![tests](https://img.shields.io/badge/tests-173%20unit%20%2B%20139%20e2e-success) ![license](https://img.shields.io/badge/license-MIT-lightgrey)

- [Install](#install)
- [Quick start](#quick-start)
- [Interactive mode](#interactive-mode)
- [Examples](#examples)
- [Common use cases](#common-use-cases)
- [Reading the result](#reading-the-result)
- [All options](#all-options)
- [Who this is for](#who-this-is-for)
- [Details](#details): [trust model](#what-synced-means--the-trust-model) · [how it works](#how-it-works) · [safety rails](#safety-rails) · [exclusions](#exclusions) · [isync vs rsync](#isync-vs-rsync-on-macos) · [FAQ](#faq) · [testing](#testing) · [roadmap](#roadmap) · [license](#license)

## Install

Requires Xcode or the Command Line Tools (`xcode-select --install`). Nothing else — no Homebrew,
no packages.

```bash
git clone https://github.com/arashkashi/iSyncBackup-.git
cd iSyncBackup-
PREFIX=$HOME/.local make install      # → ~/.local/bin/isync, no sudo
isync --version
```

`~/.local/bin` must be on your `PATH` (add `export PATH="$HOME/.local/bin:$PATH"` to `~/.zshrc` if
it is not). Prefer a system-wide install? `sudo make install` → `/usr/local/bin/isync`.

To upgrade later: `git pull && PREFIX=$HOME/.local make install`.

## Quick start

Mirror a folder onto an external drive, then keep it up to date:

```bash
# 1. first copy — creates the destination folder if its parent exists
isync ~/Pictures /Volumes/BackupDrive/Pictures

# 2. later: dry run — print what a rerun would do, change nothing
isync -n --delete ~/Pictures /Volumes/BackupDrive/Pictures

# 3. rerun for real. Unchanged files are not even read; only differences are copied.
isync --delete ~/Pictures /Volumes/BackupDrive/Pictures
```

The last line of every run is the verdict. If it does not say **✔ SYNCED**, the backup is not
complete, and the lines above it say why.

Not sure which options you need? Run **`isync`** with no arguments: it walks you through choosing
the folders and suggests the settings (see [Interactive mode](#interactive-mode)).

## Interactive mode

Run `isync` with no arguments in a terminal:

1. **What** to back up: a recent backup to repeat, this folder, your home folder, any mounted
   drive (with its free space), or a typed path. **Enter** takes the highlighted folder, **→**
   looks inside it (type to filter, ← to go up), and `/` types a path: matching folders are
   listed as you type, ↑↓ picks one, Tab or → completes it, and a folder dragged from Finder
   works too.
2. **Where** to put it: the destinations this source went to before, and a folder named after the
   source on each other drive. Drives on the same disk as the source are not suggested, because
   they fail together.
3. **How**: suggested settings, each with the reason for it, and the exact command that will run:
   * **Backed up before:** the same pair keeps its choices, such as Mirror mode, `-x` and
     excludes. Speed shortcuts like `--no-verify` are never carried over.
   * **Last run did not finish:** you are told so, and running again finishes it.
   * **No recent audit:** if there was never a full SHA-256 audit, or the last one was more than
     30 days ago, a reminder appears.
   * **Empty or new destination:** this is a first, full copy. On an external drive, the
     two-pass recipe (fast copy, then SHA-256 audit) is offered.
   * **Destination that looks like an earlier backup:** a dry run first is preselected.
   * **Destination holding other things:** you get a warning and a safer subfolder.
   * **Deleting:** it is never preselected for a destination isync has not seen before.

   From and To stay on screen in every step and during the whole run.

   Change anything with ←/→ or Space; `r` resets to the suggestions and `s` starts from any row.
   Start runs it, or starts with a dry run: that shows the changes folder by folder (`l` lists
   every one) and then asks before changing anything.

The run itself is exactly the command-line run. It does the same checks, shows the same progress
and gives the same verdict, and the command is printed so you can repeat it by hand or from cron.
Without a terminal (scripts, cron), `isync` with no arguments is still a usage error (exit 1).

Suggestions come from a small run history at `~/Library/Application Support/isync/history.json`.
It holds the settings and outcome of the last 200 runs, and nothing about the files.
It is **never** used to skip scanning: every run still compares both sides in full.
It is also used to estimate how far a scan has got, and by the
[direction check](#source-and-destination-swapped) to recognise a pair that last ran the other way
and to avoid false alarms about files from before the last sync.
Set `ISYNC_HISTORY=off` to turn it off, or point it at another file.

## Examples

The same list `isync --help` prints:

```bash
# Back up a folder. New and changed files are copied and verified;
# nothing is ever deleted from the backup.
isync ~/Documents /Volumes/BackupDrive/Documents

# Dry run: print every action it would take, and change nothing.
# Safe to run at any time — it only reads.
isync -n --delete ~/Documents /Volumes/BackupDrive/Documents

# Keep an exact mirror. Lists whatever exists only in the destination
# and asks before removing it; answering no still finishes the copying.
isync --delete ~/Documents /Volumes/BackupDrive/Documents

# Back up a whole volume, staying on it (-x skips other mounts).
isync -x --delete /Volumes/Archive /Volumes/ArchiveBackup/Archive

# Skip caches and build junk. The same patterns can go in a
# .isyncignore file in the source root, one per line.
isync --exclude node_modules --exclude '*.tmp' ~/Code /Volumes/Backup/Code

# Audit a backup you already have: re-reads every byte on both sides,
# compares SHA-256 and repairs what differs. This is what catches a
# drive silently corrupting a file (bit rot).
isync --compare hash ~/Documents /Volumes/BackupDrive/Documents

# Unattended (cron or launchd): never prompts, writes a JSON record.
# Exit code 0 means synced; anything else means read the report.
isync -q --yes --delete --report ~/isync-report.json SRC DST

# First bulk copy onto a spinning hard drive — run BOTH lines.
# The first skips per-file checks for speed, the second reads
# everything back and verifies it. Do not skip the second line.
isync -x --delete --no-fsync --no-verify SRC DST
isync -x --compare hash SRC DST
```

## Common use cases

### Back up a folder (never deletes anything)

```bash
isync ~/Documents /Volumes/BackupDrive/Documents
```

New and changed files are copied and verified. Files you deleted from `~/Documents` stay in the
backup; the summary tells you how many ("N extra items remain in the destination").

### Keep an exact mirror (deletes what you deleted)

```bash
isync --delete ~/Documents /Volumes/BackupDrive/Documents
```

`--delete` shows what would be removed, then does all the copying first, and only then asks:

```
  1,022 item(s) (21.9 MB) exist only in the destination:
    MyProjects/old-app/node_modules/   612 items inside, 12.1 MB
    tmp/export-2024/                   300 items inside, 8.0 MB
    Misc/notes-draft.txt               14 KB
  You will be asked whether to delete them once copying and verification are done.
  …
  Delete them from the destination?  [y] yes   [n] no — keep them   [l] list every path  (default n):
```

You can walk away during the copy. `n` (or just Enter) keeps the items and the run still completes.
`--yes` answers yes without asking (for scripts). It refuses to delete more than 25 % of the
destination unless you add `--force`.

### Source and destination swapped?

Every run compares the two folders after scanning and before changing anything, and prints the
result:

```
Direction ✔ the source is the newer side (12 files newer there, none in the destination)
```

If the *destination* looks like the live side, isync shows examples with both dates and asks before
copying (default: no). Without a terminal it refuses with exit 1. `--yes` and `--force` do not skip
this. To restore a backup on purpose, answer `y` or pass `--allow-older-source`.

If both sides have newer files but the source has more of them, isync warns, lists examples and
continues.

It judges by modification times, which copies preserve: files that are newer in the destination, and
files that exist only there and are newer than anything in the source. The number of files is shown
but not judged, because a backup made without `--delete` normally holds *more* files than its source.
It cannot tell the direction when neither side has newer files, for example when files were only
deleted since the backup, unless the run history shows the pair last ran the other way.

### Dry run: see what would change, change nothing

```bash
isync -n --delete SRC DST        # -n = dry run: prints every action, changes nothing
```

### Back up an entire volume

```bash
isync -x --delete /Volumes/Archive /Volumes/ArchiveBackup/Archive
```

`-x` stays on the source volume (does not descend into other mounted volumes). macOS housekeeping
(`.Spotlight-V100`, `.fseventsd`, `.Trashes`, `.DS_Store`, …) is skipped automatically. If you see
"Operation not permitted" on folders like `~/Library`, give your terminal **Full Disk Access** in
System Settings → Privacy & Security.

### Skip caches and junk

Put a `.isyncignore` file in the source root (one glob per line, `#` comments):

```
.build/
node_modules/
.venv/
__pycache__/
DerivedData/
*.tmp
```

Name patterns match anywhere in the tree; patterns containing `/` are relative to the root
(`/build` is only the top-level `build`);
a trailing `/` means directories only. `--exclude PATTERN` does the same from the command line.
On a developer's disk these few lines typically remove more than half of all files.

### Check that the backup is really intact (audit)

```bash
isync --compare hash ~/Documents /Volumes/BackupDrive/Documents
```

Reads every byte of every file on both sides, compares SHA-256, and repairs whatever differs. This
is the only mode that catches a backup drive silently corrupting a file (bit rot). Run it now and
then — it is fast on SSDs (about 300 MB/s on small files, disk-bound on large ones).

### First big copy onto a spinning hard drive

Hard drives hate per-file seeks. For the initial copy of hundreds of thousands of files onto one,
copy in bulk first and let the audit read everything back sequentially afterwards:

```bash
isync -x --delete --no-fsync --no-verify SRC DST
isync -x --compare hash SRC DST
```

Also keep `-j 2` on a hard drive (parallel readers only add seeks), exclude caches (above), and
add the backup volume to System Settings → Spotlight → Search Privacy so indexing does not compete
for the disk.

### Schedule it

Exit code 0 means synced; anything else means look. A cron or `launchd` line:

```bash
isync -q --delete --yes --report ~/backup-report.json /Volumes/Archive /Volumes/Backup/Archive \
  || osascript -e 'display notification "Backup needs attention" with title "isync"'
```

`--report` writes a JSON file with every count, every error and the verdict — the auditable record.
A run that was refused or interrupted before copying replaces it too: the verdict then says NOT SYNCED
and why. (Only a mistyped command line leaves the file as it was, so check the exit code first.)

### Get a second opinion, without trusting isync

```bash
scripts/verify-independent.sh SRC DST --hash
```

Audits a mirror using only `find`, `stat`, `xattr`, `shasum` and `diff` — no isync code at all.
It says IDENTICAL only if it could read everything on both sides; whatever it could not read is listed.
Items you excluded yourself show up as differences, because it only knows the default exclusions.

## Reading the result

| Last line | Meaning | Exit |
|---|---|---|
| `✔ SYNCED — … (all copies verified by SHA-256; …)` | Done. The parenthesis states exactly what was checked. | 0 |
| `● DRY RUN — N action(s) would be performed` | Nothing was touched. | 0 |
| `▲ SYNCED WITH WARNINGS — N item(s) changed or disappeared in the source during the run` | Something was writing to the source mid-run. Run again. | 3 |
| `✖ NOT SYNCED — N error(s)` | Everything else was synced; the listed files were not. | 2 |
| `✖ Refusing: …` | A safety rail stopped it before doing anything (e.g. source drive not mounted, or the folders look swapped). | 1 |
| `✖ STOPPED — NOT SYNCED` | The source or destination drive disappeared mid-run. Reconnect it and run again. | 2 |
| `✖ INTERRUPTED` | Ctrl-C. Completed files are complete; the next run picks up the rest. | 130 |

While it runs you see the phase, a progress bar, throughput, ETA, the files each worker is on, and
errors the moment they happen.

## All options

```
isync [options] <source> <destination>
isync                 (no arguments, in a terminal: interactive mode)

  -n, --dry-run             Show what would happen; change nothing (hashes are still computed).
      --delete              Remove items from destination that no longer exist in source.
      --force               Skip the safety guard that refuses to delete >25% of the destination.
  -y, --yes                 Delete without asking (the prompt shows the list; "no" keeps the
                            items and syncs the rest; no terminal counts as "no").
      --allow-older-source  Run although the destination looks newer than the source, e.g. to
                            restore a backup (otherwise you are asked; no terminal: refused).
      --compare quick|hash  quick (default): size + mtime + permissions, hashing only when
                            in doubt.  hash: SHA-256 every file on both sides (full audit).
      --no-verify           Skip re-reading each copied file to confirm the bytes on disk.
      --no-fsync            Skip per-file fsync (faster on many small files; less crash-safe).
      --exclude PATTERN     Glob to skip (repeatable). Name match if no "/", else relative path.
      --no-default-excludes Also copy .DS_Store, .Spotlight-V100, .fseventsd, .Trashes, … .
  -x, --one-file-system     Do not descend into other mounted volumes.
      --scan-jobs N         Directories read at once while scanning (default 8). The tree is
                            identical at any setting; only the speed changes.
  -j, --jobs N              Parallel file workers (default: one per core, max 8).
      --mtime-window SEC    Treat mtimes this close as equal (default: 0 APFS→APFS,
                            1 with HFS+, 2 FAT/exFAT/network).
      --report FILE         Write a JSON report of the run.
  -v, --verbose             Print one line per action.
  -q, --quiet               Only print the final verdict and errors.
      --no-color            Disable colors (also honours NO_COLOR).
  -h, --help                Show this help.
      --version             Show version.
```

## Who this is for

- **You keep photos, video, music or project archives on an external drive** and want a second
  drive that is an exact copy — with evidence, not hope.
- **You back up one Mac volume to another** (a Thunderbolt/USB SSD, a second internal volume) from
  the terminal or a scheduled job, and you want clear exit codes instead of a GUI.
- **Your `rsync -a` script quietly changed behaviour.** macOS now ships Apple's `openrsync`, which
  drops extended attributes and Finder tags unless you add `-E`, and truncates timestamps to whole
  seconds. See [isync vs rsync](#isync-vs-rsync-on-macos) for measurements.
- **You worry about bit rot / silent corruption on backup drives** and want an audit mode that
  reads every byte on both sides and repairs what differs.
- You want a free, scriptable alternative to Carbon Copy Cloner or ChronoSync for plain
  folder mirroring, and you are comfortable with a command line.

**Not for:** two-way sync, cloud storage, remote machines over SSH (use `rsync` there), or
versioned history with "go back to last Tuesday" (that is Time Machine's job). Direction is always
**source → destination**.

---

# Details

## What "synced" means — the trust model

The final line of every run is a verdict. Its wording states exactly what was checked.

| Mode | How a file on both sides is judged unchanged | What is proven when the run says SYNCED |
|---|---|---|
| `--compare quick` (default) | same size **and** identical mtime (nanosecond-exact on APFS→APFS) **and** same permissions/flags. If only the mtime differs, both sides are SHA-256 hashed before deciding. | Every file that was copied was **re-read from the destination disk** (page cache bypassed) and its SHA-256 matched what was read from the source. Files judged unchanged were **not** read — that judgement rests on size+mtime. |
| `--compare hash` | SHA-256 of both sides, always. | Every file on both sides was read and compared, and so were extended attributes (Finder tags, resource forks) and ACLs of files and folders. This is the audit mode. |
| `--no-verify` | as quick | Copies were not re-read. Fastest; use when the destination is a trustworthy local disk and speed matters more. |

Honest limits:

* **Quick mode is a heuristic.** A file whose content changed while its size and mtime stayed
  identical (a deliberately back-dated write, or bit rot on the *destination*) is invisible to it —
  the same is true of `rsync`, Time Machine and every other incremental tool. Run `--compare hash`
  periodically to catch it.
* **Quick mode does not see a change that touches only tags, extended attributes or ACLs**, because
  those leave size and mtime alone. They are copied with the file when it is copied; to bring over
  a tag added later, run `--compare hash`.
* **Verification proves the copy reached the drive**, not that the drive will still return it in
  five years. For that, keep more than one backup.
* **Read-back bypasses the OS page cache** (`F_NOCACHE`), so it reads what the filesystem stored,
  but a drive's own write cache can still be between you and the platters/cells. A final
  `F_FULLFSYNC` on the destination asks the drive to flush that cache before the verdict is printed.

## How it works

1. **Scan** source and destination at the same time, each with a pool of workers reading
   different directories concurrently (`--scan-jobs`, default 8). Directory contents come from
   `getattrlistbulk(2)` — one syscall returns the names *and* metadata of many entries instead of
   a `stat` per entry — falling back to `readdir` + `fstatat` on any filesystem that will not
   supply everything. Symlinks are never followed. Measured on a 491,827-item volume: **16.2s
   before this work, 5.6s after (2.9x)**, producing a byte-identical tree.
   Version 0.8.0 also stopped converting every path name several times over: a whole no-op run on a
   127,000-item tree went from 2.7 s to 1.7 s (old and new measured in turn on the same machine).
2. **Plan** — a pure diff producing ordered actions: removals for type changes (file↔dir↔symlink),
   `mkdir`s, file work, deletions (children before parents), directory metadata (deepest first).
   Big files are scheduled first so all workers stay busy to the end.
3. **Execute** file work on a pool of workers (`--jobs`, default = cores, max 8), in two passes:
   * **Pass 1 — copy.** Stream source → temp file in the destination directory, hashing the bytes
     on the way → atomic `rename()` over the target. The file now has the right content but a
     *fresh* mtime and `0600` permissions — deliberately not yet "stamped".
   * **Pass 2 — verify and stamp.** Walk the copied files in the order they were written (sequential
     on spinning disks): `fsync` → re-read bypassing the page cache → compare SHA-256 → apply
     permissions, flags, ACLs, xattrs (`copyfile(3)`: Finder tags, resource forks, quarantine) →
     stamp the mtime that was *scanned*, not the source's current one.

   **A crash or Ctrl-C at any point leaves either the old file, the complete new file with a fresh
   mtime (so the next run re-checks it), or a stray `.isync-tmp-*` — never a partial file under the
   real name, and never a file that merely looks up to date.** If verification fails, the bad
   destination file is deleted so the next run cannot mistake it for a good copy. Temp files that a killed
   run or a pulled drive left in the destination are removed by the next real run, once they are over
   a minute old and no other run is writing them. If the source was modified during the run, the copy
   is dated one day too early on purpose, the run ends with a warning (exit 3), and the next run
   compares the file again and picks up the new version.
4. **Deletions** (only with `--delete`, only after you have answered the question,
   and not at all if part of the source could not be backed up).
5. **Verdict** + optional JSON report (`--report run.json`) listing every error and every count.

Names are matched the way the volume matches them: on case-insensitive APFS/HFS+ (the default),
`Readme.md` and `README.MD` are the same file, so no phantom copy/delete pairs.
If a case-sensitive source really holds both, such a volume can keep only one: the other is reported
as an error and the verdict is NOT SYNCED, never a silent loss. APFS goes further than upper/lower case:
to it, `Straße` and `STRASSE` are one name too (to HFS+ and exFAT they are two), and so it is here.
An item renamed to another spelling of the same name (`readme.md` → `README.md`) is renamed in the backup
too, without copying it again.

## Safety rails

* Looks for swapped folders on every run: if the destination looks like the newer, live side,
  nothing is copied without a yes or `--allow-older-source` ([details](#source-and-destination-swapped)).
* Nothing is ever deleted from the destination without `--delete`.
* `--delete` shows you exactly what would be removed (whole directories collapsed to one line
  with their item count; `l` lists every path) and asks **after** all copying and verification is
  done, so a slow answer never holds up the real work. "No" keeps the items and finishes the run.
  The exception: a folder whose place a file or link has taken in the source is listed too, but deleted
  before copying and without a question.
  `--yes` skips the question; no terminal on stdin counts as "no".
* `--delete` **refuses** to remove more than 25 % of the destination unless you pass `--force` —
  the classic "source disk wasn't mounted, backup got wiped" accident cannot happen by default.
  A dry run says so when the real run would refuse.
  That is about the source itself: a smaller drive mounted *inside* it that is missing looks like
  an emptied folder, so read the list before you confirm. If a folder or a mounted drive inside
  the source disappears *during* the scan, its backup is kept and the run ends with a warning.
* A `.isyncignore` that exists but cannot be read (for example a link to a drive that is not
  connected) stops the run: without its rules, `--delete` would remove items they protect.
* `--delete` is also refused when the source scan had errors, since "missing from the source"
  cannot be trusted then.
* Extra items are not deleted when something in the source could not be backed up. A file you renamed is one
  file to copy and one to delete; if the copy fails (say, the source disk is failing), the old copy may
  be the only good one. The next run that copies everything deletes the rest; leave out a file that can
  never be read with `--exclude`. For a file that disappeared during the run this applies only if one of
  the deletions has its size and date; for a folder that disappeared before it was read, always. A full backup drive is no reason to hold back: there, deleting
  makes the room the next run needs.
* A drive that is disconnected during the scan or the copy stops the run with one clear error. Its
  files are never taken for deleted ones.
* If the copy needs more space than the destination has free, you are told before it starts (and
  asked, in a terminal). It is an estimate, so it does not refuse.
* A folder that is deleted from the backup takes its leftover `.DS_Store` with it. If it holds items
  *you* excluded, it stays, and the summary says so.
* Questions ignore keys typed before they appeared, ring the bell, and Ctrl-C works at each of them.
* The Mac does not go to sleep by itself while a run is in progress.
* Source inside destination → refused. Destination inside source → excluded from the scan. Folders are
  compared by identity, so another path to the same folder (`/System/Volumes/Data/Users/…`) is caught.
* Errors (unreadable files, permission denied…) never abort the run; everything else is synced,
  every error is listed, the verdict is **NOT SYNCED** and the exit code is 2.
* Ctrl-C shows "Stopping…", finishes the current chunk, removes temp files, and reports what was completed.
* Sockets, FIFOs and device nodes are reported as skipped, never copied.

## Exclusions

Default: `.DS_Store .Spotlight-V100 .fseventsd .Trashes .TemporaryItems .DocumentRevisions-V100`
and a few more volume-housekeeping items (`--no-default-excludes` to keep them). The same rules
apply to both sides, so an excluded item in the destination is never deleted either.
Add your own with `--exclude PATTERN` or a `.isyncignore` file in the source root (see
[Skip caches and junk](#skip-caches-and-junk)). `-x` / `--one-file-system` stops at mount points.

## isync vs rsync on macOS

macOS 26 ships Apple's `openrsync`, not the upstream rsync 3.x. Measured on the same 62,490-entry /
1.9 GB tree, APFS→APFS, Apple silicon:

| | `openrsync -aE` | `isync` (fsync + read-back verify) |
|---|---|---|
| first copy | 37.4 s | 22.7 s |
| no-op rerun | 7.3 s | 1.5 s |
| full-content audit of both sides | 82 s (`-aEc`, MD4 checksums, single-threaded) | 6.0 s (`--compare hash`, SHA-256, 8 workers) |
| xattrs / tags / resource forks | only with `-E`; silently dropped with plain `-a` | always |
| mtime | truncated to whole seconds | nanosecond-exact |
| copy verified by re-reading the destination | no | yes |
| atomic temp+rename | yes | yes, plus per-file fsync |
| refuses to wipe the destination | only via `--max-delete` | yes, by default |
| machine-readable report | no | JSON |

The two tools' outputs were cross-checked with `diff -rq` and found identical. `rsync` remains the
right choice when the far end is a remote machine over SSH; `isync` is for local disks and mounted
volumes where you want certainty and speed.

## FAQ

### How do I mirror an external drive to another drive on macOS from the terminal?

```
isync -x --delete /Volumes/Archive /Volumes/ArchiveBackup/Archive
```

`-x` stays on the source volume, `--delete` makes the copy a true mirror and asks before removing
anything. Re-run the same command whenever you like; unchanged files are not even read, so a rerun
of a 60,000-file tree takes about a second and a half.

### Does it preserve Finder tags, extended attributes, resource forks, ACLs and permissions?

Yes, for everything it copies, via `copyfile(3)` — the same mechanism Finder uses. A tag added to an
already backed-up file is picked up by the next `--compare hash` run ([limits](#what-synced-means--the-trust-model)). Modification times are preserved
to the nanosecond on APFS. Symlinks are copied as symlinks, never followed.

Access lists are copied with their inherited entries. One that forbids changes ("everyone deny
delete", as macOS sets on the standard home folders) does not keep isync from updating the backup: it
is lifted in the backup only when macOS refuses the change, and the source's list is put back.

### Is `--delete` safe?

It is opt-in. It lists what would go, does all the copying first, and only then asks; "no" keeps
the items and the run still completes. If part of the source could not be backed up, the
items are kept. It refuses outright to delete more than 25 % of the
destination (the "source drive was not mounted" accident) unless you pass `--force`. A file
replaced by a folder is handled without `--delete`, since that is an update, not a removal. The other way
round, a folder in the backup that still holds files is only replaced with `--delete` (together with the
other changes, without a separate question). Without it the folder stays, the new file or link is reported
as not backed up, and the verdict is NOT SYNCED.

### Can it detect bit rot or silent corruption on my backup drive?

`isync --compare hash` reads every byte of every file on both sides and repairs any mismatch. Quick
mode — like rsync and Time Machine — trusts size + modification time for files it did not copy, so
run the hash audit periodically.

### Why not Time Machine, Carbon Copy Cloner or rsync?

Different jobs. Time Machine keeps versioned history of your boot volume; isync keeps one drive an
exact mirror of another. CCC and ChronoSync are excellent GUI tools; isync is free, scriptable and
prints a verdict you can check in a cron job. Apple's bundled `openrsync` is compared
[above](#isync-vs-rsync-on-macos); upstream rsync remains the right tool for remote machines.

### Does it work with exFAT drives or a NAS/SMB share?

It detects those filesystems and relaxes the comparison (2-second timestamp window, permissions not
compared) so every run does not "fix" things they cannot store. It has been tested extensively on
APFS→APFS; treat other targets as supported-but-less-tested and run `--compare hash` after the
first sync.

exFAT and FAT cannot store Finder tags and other extended attributes, so macOS keeps those of `photo.jpg`
in a file `._photo.jpg` beside it. isync treats that file as part of `photo.jpg`: it is not listed,
not compared and never deleted on its own. If the source has an ordinary file with such a name *and*
the item it is named after has attributes, the drive cannot hold both; the run then ends NOT SYNCED
and names the file. Versions up to 0.8.0 removed these attributes with `--delete`; one run with
`--compare hash` puts them back. `scripts/verify-independent.sh` does not know about these files and
reports a correct exFAT backup as not proven.

### It is slow on my external hard drive — what should I do?

See [First big copy onto a spinning hard drive](#first-big-copy-onto-a-spinning-hard-drive):
exclude caches, bulk-copy with `--no-fsync --no-verify` then audit with `--compare hash`, use
`-j 2`, and keep Spotlight off the backup volume.

## Testing

* `swift test` — 173 unit tests: the scanner (the bulk and portable read paths, and serial vs
  parallel at 2/4/8/16 workers, must produce byte-identical trees — this is what lets the scan be
  made faster without changing a single copy decision), the planner (case folding, mtime windows, type conflicts,
  delete ordering, flag masking, ignore rules), the two-pass copy (verification failure removes
  the copy, scanned mtime is stamped even if the source changed, cancellation leaves no temp files)
  and the executor on real temporary trees (deletion question asked only after copying, decline
  keeps items, approval deletes children first, locked and read-only items, a drive
  disappearing mid-run). Also tested: the run history (capped, damaged
  file tolerated), every suggestion rule of the interactive mode, and in the `isyncTests` target
  its key decoding, layout and generated command lines, which parse back to the same options,
  and whole wizard walks driven by scripted keys (choosing, looking inside, filtering, dragged
  paths, the folder list while typing a path, warnings kept in a small window).
* `swift test --filter ScanPerformanceTests` — prints the scan speedup over the original
  implementation and fails if it ever regresses below 1.5x.
* `scripts/smoke-test.sh` — 139 end-to-end checks on a fixture tree: xattrs, modes, exact mtimes,
  symlinks (relative, dangling, retargeted), unicode names, empty files/dirs, FIFOs, immutable
  files, same-size edits, touch-only changes, type changes in both directions, extraneous items with
  and without `--delete`, silent-corruption detection in audit mode, unreadable files, every
  safety refusal, destination-inside-source with `--delete`, `.isyncignore`, the run history
  entry, the report of a refused run, the independent verifier (what it must find, and what it must
  not claim), and that no arguments without a terminal stays a usage error.

`make test` and `make smoke` run them.

## Roadmap

* `--trash`: move deleted items into `.isync/trash/<timestamp>/` instead of unlinking.
* Hard-link preservation (`nlink > 1` is already recorded per entry).
* Persistent manifest in the destination for bit-rot detection without re-reading the source.
* A SwiftUI front end over `ISyncCore` (the engine is a separate library target for this reason;
  the interactive mode's suggestion rules live there too, ready to reuse).

## License

MIT — see [LICENSE](LICENSE).
