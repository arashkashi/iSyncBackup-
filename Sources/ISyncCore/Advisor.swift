import Foundation

/// A quick, shallow look at a folder: enough to tell "empty", "looks like a backup of that
/// source" and "something else lives here" apart. Reads one directory listing, never the tree.
public struct FolderProbe: Equatable {
    public var path: String
    public var exists: Bool
    /// Top-level names, macOS housekeeping (.DS_Store, .Spotlight-V100, …) left out.
    public var names: Set<String>
    public var fsType: String
    /// The folder is the root of a mounted volume (e.g. /Volumes/Archive).
    public var isVolumeRoot: Bool
    public var freeBytes: Int64
    public var totalBytes: Int64
    /// Whole disk (or APFS container) the folder is stored on, e.g. "disk3" for /dev/disk3s5.
    /// Two volumes with the same disk fail together, so one is no backup of the other.
    public var disk: String = ""

    public init(path: String, exists: Bool, names: Set<String> = [], fsType: String = "apfs",
                isVolumeRoot: Bool = false, freeBytes: Int64 = 0, totalBytes: Int64 = 0) {
        self.path = path; self.exists = exists; self.names = names; self.fsType = fsType
        self.isVolumeRoot = isVolumeRoot; self.freeBytes = freeBytes; self.totalBytes = totalBytes
    }

    public var isEmpty: Bool { names.isEmpty }

    public static func probe(_ path: String) -> FolderProbe {
        var st = stat()
        guard stat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else {
            // Report the volume the folder would be created on.
            let parent = (path as NSString).deletingLastPathComponent
            var p = FolderProbe(path: path, exists: false, fsType: "unknown")
            if !parent.isEmpty, parent != path { fillVolume(&p, at: parent) }
            return p
        }
        var p = FolderProbe(path: path, exists: true, fsType: "unknown")
        let skip = Set(IgnoreRules.defaultPatterns + [".isync-tmp", ".isyncignore"])
        if let items = try? FileManager.default.contentsOfDirectory(atPath: path) {
            p.names = Set(items.filter { !skip.contains($0) && !$0.hasPrefix(".isync-tmp-") })
        }
        fillVolume(&p, at: path)
        var parent = stat()
        let up = path == "/" ? "/" : (path as NSString).deletingLastPathComponent
        p.isVolumeRoot = path == "/" || (stat(up.isEmpty ? "/" : up, &parent) == 0 && parent.st_dev != st.st_dev)
        return p
    }

    private static func fillVolume(_ p: inout FolderProbe, at path: String) {
        var fs = statfs()
        guard statfs(path, &fs) == 0 else { return }
        p.fsType = Scanner.fsTypeName(path)
        p.freeBytes = Int64(fs.f_bavail) * Int64(fs.f_bsize)
        p.totalBytes = Int64(fs.f_blocks) * Int64(fs.f_bsize)
        let from = withUnsafePointer(to: &fs.f_mntfromname) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MNAMELEN)) { String(cString: $0) }
        }
        p.disk = wholeDisk(from)
    }

    /// "/dev/disk3s5" → "disk3"; network and other non-disk sources are returned as they are.
    public static func wholeDisk(_ mountedFrom: String) -> String {
        var name = mountedFrom.hasPrefix("/dev/") ? String(mountedFrom.dropFirst(5)) : mountedFrom
        guard name.hasPrefix("disk") else { return name }
        if let s = name.dropFirst(4).firstIndex(of: "s") { name = String(name[..<s]) }
        return name
    }
}

/// Settings proposed for a source→destination pair, each with the reason it was proposed.
public struct Suggestion: Equatable {
    public enum Level: String { case info, tip, warning }
    public struct Note: Equatable {
        public var level: Level
        public var text: String
    }

    public var delete = false
    public var compare: CompareMode = .quick
    public var verify = true
    public var fsync = true
    public var oneFileSystem = false
    public var excludes: [String] = []
    public var useDefaultExcludes = true
    /// Show what would change before changing anything.
    public var dryRunFirst = false
    /// The fast-copy-then-full-audit recipe for a first copy onto a slow external drive is worth offering.
    public var offerTwoPass = false
    /// The destination holds other things: backing up into a subfolder named after the source is safer.
    public var saferDestination: String? = nil
    /// The newest real run of this exact pair, if any.
    public var previous: RunRecord? = nil
    public var notes: [Note] = []

    public init() {}
}

public enum Advisor {
    /// Days after which a pair without a full SHA-256 audit gets a reminder.
    public static let auditReminderDays = 30.0
    /// Fraction of the source's top-level names the destination must already have to count as an
    /// earlier backup of it.
    public static let backupLikeOverlap = 0.5
    /// Filesystems that cannot hold POSIX permissions, BSD flags or fine-grained mtimes.
    public static let limitedFilesystems: Set<String> = ["msdos", "exfat", "ntfs", "smbfs", "cifs", "nfs", "webdav", "fusefs", "lifs"]

    public static func suggest(source: FolderProbe, destination: FolderProbe, history: [RunRecord], now: Date = Date()) -> Suggestion {
        var s = Suggestion()
        func note(_ level: Suggestion.Level, _ text: String) { s.notes.append(.init(level: level, text: text)) }

        if source.isEmpty {
            note(.warning, "The source folder is empty. Is the right drive connected?")
        }

        let previous = history.latest(source: source.path, destination: destination.path, realOnly: true)
        s.previous = previous
        if let last = previous {
            // Same pair as before: keep the choices that describe *what* to mirror. Speed shortcuts
            // (--no-verify, --no-fsync) are never carried over; they were meant for one bulk copy.
            s.delete = last.delete
            s.oneFileSystem = last.oneFileSystem
            s.excludes = last.excludes
            s.useDefaultExcludes = last.useDefaultExcludes
            let age = relativeAge(last.date, now: now)
            if !destination.exists || destination.isEmpty {
                // Backed up here before, but nothing is there now: an unplugged drive leaves an
                // empty /Volumes/Name behind, and copying "everything again" would land on the
                // startup disk. Say so, and do not carry Mirror over.
                note(.warning, "This pair was backed up \(age), but the destination folder is \(destination.exists ? "empty" : "missing") now. Is the drive connected? Running now copies everything again.")
                s.delete = false
                s.dryRunFirst = true
            } else if last.synced {
                note(.info, "Backed up before: \(age), SYNCED. The same settings are preselected; only differences will be copied.")
            } else if last.unfinished {
                note(.warning, "The last run (\(age)) did not finish: \(outcome(last.exitCode)). Run it again to finish — what is already there is not copied twice.")
            } else {
                note(.info, "This pair was tried before (\(age)) but the run did not start (exit \(last.exitCode)).")
            }
            if hasUncheckedCopies(source: source.path, destination: destination.path, history: history) {
                s.compare = .hash
                note(.tip, "Files copied without verification (--no-verify) have not been checked by a complete audit since. A full SHA-256 audit is preselected to check every byte.")
            } else {
                let audits = history.filter { $0.source == source.path && $0.destination == destination.path && $0.synced && $0.compare == .hash }
                if let audit = audits.last {
                    let days = now.timeIntervalSince(audit.date) / 86400
                    if days >= auditReminderDays {
                        note(.tip, "Last full SHA-256 audit: \(relativeAge(audit.date, now: now)). Choose \"Full audit\" now and then to catch silent corruption (bit rot).")
                    }
                } else {
                    note(.tip, "This backup has never had a full SHA-256 audit. Choose \"Full audit\" now and then to catch silent corruption (bit rot); it re-reads every byte on both sides.")
                }
            }
        } else if !destination.exists || destination.isEmpty {
            note(.info, destination.exists ? "The destination folder is empty: this is a first, full copy."
                                           : "The destination folder does not exist yet; it will be created. This is a first, full copy.")
            if destination.path.hasPrefix("/Volumes/") {
                s.offerTwoPass = true
                note(.tip, "If the destination is a spinning hard drive, \"Fast first copy, then full audit\" is usually quicker: it copies without per-file checks, then re-reads everything and verifies it.")
            }
        } else {
            let shared = source.names.intersection(destination.names).count
            let ratio = source.names.isEmpty ? 0 : Double(shared) / Double(source.names.count)
            s.dryRunFirst = true
            if ratio >= backupLikeOverlap {
                note(.info, "The destination already holds \(shared) of the source's \(source.names.count) top-level items — so one is probably a copy of the other and only differences will be copied. Check From and To: a dry run first is preselected so you can see what changes.")
            } else {
                let foreign = destination.names.subtracting(source.names).count
                note(.warning, "The destination already contains \(foreign) item(s) that are not in the source. They are kept unless you choose Mirror, which would delete them.")
                let name = folderName(source.path)
                let sub = destination.path == "/" ? "/" + name : destination.path + "/" + name
                if sub != source.path { s.saferDestination = sub }
            }
        }

        let lastRun = history.last { !$0.dryRun && ($0.source == source.path && $0.destination == destination.path
                                                    || $0.source == destination.path && $0.destination == source.path) }
        if let last = lastRun, last.source == destination.path, !destination.isEmpty {
            note(.warning, "The last run of these two folders (\(relativeAge(last.date, now: now))) went the OTHER way. Are source and destination swapped? Continue only if you want to restore.")
            s.delete = false
            s.dryRunFirst = true
        }
        if !destination.isEmpty {
            note(.info, "After scanning, isync compares which side has the newer files and asks before copying an older folder over a newer one.")
        }

        if source.isEmpty {
            // Mirroring an empty source empties the backup: never preselect it.
            s.delete = false
            s.dryRunFirst = true
        }
        if !source.disk.isEmpty && source.disk == destination.disk {
            note(.warning, "The destination is on the same disk as the source\(destination.exists ? "" : " (it would be created there)"). That guards against deleted files, not against the disk failing.")
        }
        if source.isVolumeRoot && !s.oneFileSystem {
            s.oneFileSystem = true
            note(.info, "The source is a whole volume, so \"stay on this volume\" (-x) is on: other drives mounted inside it are not copied.")
        }
        if limitedFilesystems.contains(destination.fsType) || limitedFilesystems.contains(source.fsType) {
            note(.warning, "\(source.fsType) → \(destination.fsType): this filesystem cannot store all macOS metadata. Permissions are not compared and times are compared within 2 s.")
        }
        if s.delete {
            note(.info, "Mirror mode (--delete): items that exist only in the destination are listed, and you are asked before they are deleted. A folder that became a file or link in the source is replaced without asking.")
        }
        return s
    }

    /// Whether a run of this pair copied with --no-verify and no full audit has finished since. Quick
    /// runs in between do not help: they trust the size and time of what is already there. An audit
    /// that only warned (exit 3) counts; what changed during it is copied again anyway.
    static func hasUncheckedCopies(source: String, destination: String, history: [RunRecord]) -> Bool {
        for r in history.reversed() where r.source == source && r.destination == destination && !r.dryRun && r.exitCode != 1 {
            if !r.verify { return true }
            if r.compare == .hash && (r.exitCode == 0 || r.exitCode == 3) { return false }
        }
        return false
    }

    /// Places worth offering as a destination for `source`, best first: destinations this source
    /// was backed up to before, then a folder named after the source on each other volume.
    public struct Candidate: Equatable {
        public var path: String
        public var reason: String
    }

    public static func destinationCandidates(source: String, history: [RunRecord], volumes: [String],
                                             exists: (String) -> Bool, now: Date = Date()) -> [Candidate] {
        var out: [Candidate] = []
        var seen = Set<String>()
        for r in history.recentPairs(limit: 50) where r.source == source && !seen.contains(r.destination) {
            seen.insert(r.destination)
            out.append(.init(path: r.destination,
                             reason: "used before · " + (r.synced ? "SYNCED " : r.dryRun ? "dry run " : "not finished ") + relativeAge(r.date, now: now)))
        }
        let name = folderName(source)
        for v in volumes {
            // Not the volume the source is on (that is not a backup), not inside the source.
            if source == v || source.hasPrefix(v + "/") || v.hasPrefix(source + "/") { continue }
            let path = v + "/" + name
            if seen.contains(path) { continue }
            seen.insert(path)
            out.append(.init(path: path, reason: exists(path) ? "folder exists on this drive" : "new folder on this drive"))
        }
        return out
    }

    /// "Documents" for /Users/me/Documents, the volume name for /Volumes/Archive, "root" for /.
    public static func folderName(_ path: String) -> String {
        let n = (path as NSString).lastPathComponent
        return n.isEmpty || n == "/" ? "root" : n
    }

    public static func relativeAge(_ date: Date, now: Date = Date()) -> String {
        let s = now.timeIntervalSince(date)
        if s < 90 { return "just now" }
        if s < 3600 { return "\(Int(s / 60)) min ago" }
        if s < 86400 { let h = Int(s / 3600); return "\(h) hour\(h == 1 ? "" : "s") ago" }
        let d = Int(s / 86400)
        if d == 1 { return "yesterday" }
        if d < 60 { return "\(d) days ago" }
        return "\(d / 30) months ago"
    }

    static func outcome(_ exit: Int32) -> String {
        switch exit {
        case 2: return "finished with errors"
        case 3: return "the source changed during the copy"
        case 130: return "interrupted"
        default: return "exit \(exit)"
        }
    }
}
