import Foundation

/// How the planner decides whether a file present on both sides is unchanged.
public enum CompareMode: String, Codable {
    /// size + mtime (within a window) + permissions. When only mtime differs, both sides are
    /// hashed before deciding, so a `touch`ed-but-identical file is not recopied.
    case quick
    /// Hash every file present on both sides, regardless of metadata. This is the audit mode
    /// that backs a "100% synced" claim; it reads every byte of both trees.
    case hash
}

public struct PlanOptions {
    public var compare: CompareMode = .quick
    /// Two mtimes closer than this (seconds) are considered equal. 0 = exact nanosecond match
    /// (APFS→APFS); 1s when HFS+ is involved; 2s for FAT/exFAT/network destinations.
    public var mtimeWindow: Double = 0
    /// Remove destination items that do not exist in the source (`--delete`), and folders with files
    /// in them that stand where the source now has a file or link.
    public var deleteExtraneous: Bool = false
    /// False when the destination filesystem cannot store POSIX permissions (FAT/exFAT/SMB),
    /// otherwise every run would try to "fix" them again.
    public var comparePermissions: Bool = true

    public init() {}
}

public enum ActionKind: String, Codable {
    /// Same item, spelled differently ("readme.md" → "README.md") where the volume sees one name.
    case rename
    case mkdir
    case copy
    /// Sizes match; hash both sides at execution time and copy only if the digests differ.
    case hashCompare
    /// Content is unchanged; only permissions/flags/xattrs need refreshing.
    case updateMeta
    case symlink
    case delete
    /// Directory permissions/flags/xattrs/mtime, applied after all children are final.
    case dirMeta
}

public struct Action {
    public let kind: ActionKind
    public let relPath: String
    public let src: Entry?
    public let dst: Entry?
    public let reason: String

    public init(kind: ActionKind, relPath: String, src: Entry?, dst: Entry?, reason: String) {
        self.kind = kind
        self.relPath = relPath
        self.src = src
        self.dst = dst
        self.reason = reason
    }

    /// Source bytes this action will read (drives the progress bar).
    public var workBytes: Int64 {
        switch kind {
        case .copy, .hashCompare: return src?.size ?? 0
        default: return 0
        }
    }
}

/// The complete, ordered set of operations that turns `destination` into a mirror of `source`.
public struct Plan {
    /// Every file and folder is checked, not only those that look changed (`--compare hash`).
    public var audit = false
    /// Shallowest first; run before everything else, so every later path is spelled as in the source.
    public var renames: [Action] = []
    /// Removals needed because a path changed type (file↔dir↔symlink). Deepest first; run first.
    public var preDeletes: [Action] = []
    /// Shallowest first.
    public var mkdirs: [Action] = []
    /// copy / hashCompare / updateMeta / symlink — independent of each other, safe to run in parallel.
    public var fileActions: [Action] = []
    /// Destination items absent from the source (only with `deleteExtraneous`). Deepest first.
    public var postDeletes: [Action] = []
    /// Deepest first. The destination root itself is never touched.
    public var dirMeta: [Action] = []

    public var unchangedFiles = 0
    public var unchangedBytes: Int64 = 0
    public var unchangedSymlinks = 0
    public var unchangedDirs = 0
    /// Items in the destination that are not in the source and were NOT scheduled for deletion.
    public var extraneous = 0
    public var extraneousBytes: Int64 = 0
    /// Paths whose type changed; each one costs a removal in the destination.
    public var typeConflicts = 0
    /// Source files and links that cannot be backed up: the destination has a folder with files in it
    /// under their name, and without `deleteExtraneous` it is not removed.
    public var blocked: [Entry] = []
    /// Source folders that disappeared during the scan. Nothing is done for them, and what the
    /// destination holds of them stays.
    public var vanished: [Entry] = []
    /// Sockets, FIFOs, devices in the source — cannot be backed up as files.
    public var skippedSpecial: [Entry] = []

    public var deleteCount: Int { preDeletes.count + postDeletes.count }
    public var deleteBytes: Int64 {
        (preDeletes + postDeletes).reduce(0) { $0 + ($1.dst?.size ?? 0) }
    }
    /// The deletions that make room for a file or link and take files with them.
    public var replacedFolders: [Action] {
        guard preDeletes.contains(where: { $0.reason == "inside replaced directory" && $0.dst?.kind != .directory }) else { return [] }
        return preDeletes.filter { $0.dst?.kind == .directory || $0.reason == "inside replaced directory" }
    }
    public var workBytesTotal: Int64 { fileActions.reduce(0) { $0 + $1.workBytes } }
    public var bytesToCopy: Int64 {
        fileActions.reduce(0) { $0 + ($1.kind == .copy ? ($1.src?.size ?? 0) : 0) }
    }
    /// How much bigger the copied files make the destination (deletions not counted).
    public var bytesAdded: Int64 {
        fileActions.reduce(0) { $0 + ($1.kind == .copy ? ($1.src?.size ?? 0) - ($1.dst?.size ?? 0) : 0) }
    }
    public var totalActions: Int {
        renames.count + preDeletes.count + mkdirs.count + fileActions.count + postDeletes.count + dirMeta.count
    }
    public var isEmpty: Bool { totalActions == 0 }
}

public enum Planner {
    /// Flags we can meaningfully compare and reproduce. Excludes UF_COMPRESSED / UF_TRACKED
    /// (kernel-managed; a plain copy never has them) and all SF_* superuser flags.
    public static let comparableFlags: UInt32 = 0x0000_ffff & ~(UInt32(UF_COMPRESSED) | UInt32(UF_TRACKED))

    static func mtimeClose(_ a: timespec, _ b: timespec, window: Double) -> Bool {
        if a == b { return true }
        return abs(a.seconds - b.seconds) <= window
    }

    static func metaEqual(_ s: Entry, _ d: Entry, comparePermissions: Bool) -> Bool {
        (!comparePermissions || s.mode == d.mode)
            && (s.flags & comparableFlags) == (d.flags & comparableFlags)
    }

    public static func plan(source: Tree, destination dst: Tree, options: PlanOptions) -> Plan {
        precondition(source.foldKeys == dst.foldKeys && source.fullFold == dst.fullFold, "both trees must fold names the same way")
        var plan = Plan()
        plan.audit = options.compare == .hash
        // Destination keys we have accounted for; whatever is left over is extraneous.
        var handled = Set<String>()
        // Directories whose contents will change, so their mtime must be re-applied afterwards.
        var dirtyDirs = Set<String>()

        // Both trees fold their keys the same way, so the scanned key serves for every lookup;
        // folding each path again was most of the planning time.
        func markDirty(_ key: String) {
            guard let slash = key.utf8.lastIndex(of: UInt8(ascii: "/")) else { return }
            dirtyDirs.insert(String(key[..<slash]))
        }
        // Destination folders that must make way for a file or symlink. What is inside them is
        // collected in one pass over the destination later, not in one pass per folder.
        var replacedDirs = Set<String>()
        func isInReplacedDir(_ key: String) -> Bool {
            var rest = key[...]
            while let slash = rest.utf8.lastIndex(of: UInt8(ascii: "/")) {
                rest = rest[..<slash]
                if replacedDirs.contains(String(rest)) { return true }
            }
            return false
        }
        var folderRenamed = false
        /// Where a destination item is once the renames are done: its folder may have a new spelling.
        func currentPath(_ d: Entry) -> String {
            guard folderRenamed else { return d.relPath }
            var rest = d.relPath[...]
            while let slash = rest.utf8.lastIndex(of: UInt8(ascii: "/")) {
                rest = rest[..<slash]
                let key = dst.key(String(rest))
                if let s = source.entries[key], s.kind == .directory, dst.entries[key]?.kind == .directory {
                    return s.relPath + d.relPath[slash...]
                }
            }
            return d.relPath
        }
        /// Remove a destination item that is in the way, including everything under it.
        func removeConflicting(_ d: Entry) {
            plan.typeConflicts += 1
            if d.kind == .directory { replacedDirs.insert(dst.key(d.relPath)) }
            plan.preDeletes.append(Action(kind: .delete, relPath: currentPath(d), src: nil, dst: d,
                                          reason: "type changed to \(source[d.relPath]?.kind.rawValue ?? "?")"))
            markDirty(dst.key(d.relPath))
        }

        let sourceEntries = source.entries.map { (key: $0.key, entry: $0.value) }.sorted { $0.entry.relPath < $1.entry.relPath }

        // Destination folders where the source has a file or link; decided after the loop when they may
        // have to stay (without --delete, one that holds files does).
        var inTheWay: [(key: String, src: Entry, dst: Entry)] = []

        handled.reserveCapacity(dst.entries.count)
        for (key, s) in sourceEntries {
            let d = dst.entries[key]
            if d != nil { handled.insert(key) }
            if source.vanished.contains(key) { plan.vanished.append(s); continue }
            if let d, d.kind == s.kind {
                if s.kind != .other, s.relPath != d.relPath, s.name != d.name {
                    // (Swift's "==" takes composed and decomposed accents for equal: HFS+ stores its own form.)
                    plan.renames.append(Action(kind: .rename, relPath: s.relPath, src: s, dst: d, reason: "was \(d.name)"))
                    if s.kind == .directory { folderRenamed = true }
                    markDirty(key)
                }
            } else if let d, d.kind == .directory, s.kind != .other, !options.deleteExtraneous {
                inTheWay.append((key, s, d))
                continue
            }

            switch s.kind {
            case .other:
                plan.skippedSpecial.append(s)

            case .directory:
                if let d = d, d.kind == .directory {
                    // Metadata decided after the loop, once we know which dirs got dirty.
                    continue
                }
                if let d = d { removeConflicting(d) }
                plan.mkdirs.append(Action(kind: .mkdir, relPath: s.relPath, src: s, dst: d, reason: d == nil ? "new" : "replaced"))
                markDirty(key)

            case .file:
                guard let d = d else {
                    plan.fileActions.append(Action(kind: .copy, relPath: s.relPath, src: s, dst: nil, reason: "new"))
                    markDirty(key)
                    continue
                }
                if d.kind != .file {
                    removeConflicting(d)
                    plan.fileActions.append(Action(kind: .copy, relPath: s.relPath, src: s, dst: nil, reason: "replaced \(d.kind.rawValue)"))
                    markDirty(key)
                    continue
                }
                if s.size != d.size {
                    plan.fileActions.append(Action(kind: .copy, relPath: s.relPath, src: s, dst: d, reason: "size changed"))
                    markDirty(key)
                    continue
                }
                if options.compare == .hash {
                    plan.fileActions.append(Action(kind: .hashCompare, relPath: s.relPath, src: s, dst: d, reason: "audit"))
                    markDirty(key)
                    continue
                }
                if !mtimeClose(s.mtime, d.mtime, window: options.mtimeWindow) {
                    plan.fileActions.append(Action(kind: .hashCompare, relPath: s.relPath, src: s, dst: d, reason: "mtime changed"))
                    markDirty(key)
                    continue
                }
                if !metaEqual(s, d, comparePermissions: options.comparePermissions) {
                    plan.fileActions.append(Action(kind: .updateMeta, relPath: s.relPath, src: s, dst: d, reason: "permissions/flags changed"))
                    continue
                }
                plan.unchangedFiles += 1
                plan.unchangedBytes += s.size

            case .symlink:
                if let d = d {
                    if d.kind == .symlink {
                        if d.linkTarget == s.linkTarget {
                            plan.unchangedSymlinks += 1
                            continue
                        }
                        plan.fileActions.append(Action(kind: .symlink, relPath: s.relPath, src: s, dst: d, reason: "target changed"))
                        markDirty(key)
                        continue
                    }
                    removeConflicting(d)
                    plan.fileActions.append(Action(kind: .symlink, relPath: s.relPath, src: s, dst: nil, reason: "replaced \(d.kind.rawValue)"))
                    markDirty(key)
                    continue
                }
                plan.fileActions.append(Action(kind: .symlink, relPath: s.relPath, src: s, dst: nil, reason: "new"))
                markDirty(key)
            }
        }

        if !inTheWay.isEmpty {
            let folders = Set(inTheWay.map { $0.key })
            var holdsFiles = Set<String>()
            for (key, d) in dst.entries where d.kind != .directory {
                var rest = key[...]
                while let slash = rest.utf8.lastIndex(of: UInt8(ascii: "/")) {
                    rest = rest[..<slash]
                    if folders.contains(String(rest)) { holdsFiles.insert(String(rest)) }
                }
            }
            for (key, s, d) in inTheWay {
                if holdsFiles.contains(key) {
                    plan.blocked.append(s)
                    plan.extraneous += 1   // the folder; what is in it is counted below
                    continue
                }
                removeConflicting(d)
                plan.fileActions.append(Action(kind: s.kind == .file ? .copy : .symlink, relPath: s.relPath, src: s, dst: nil, reason: "replaced directory"))
                markDirty(key)
            }
        }

        func isInVanishedDir(_ key: String) -> Bool {
            var rest = key[...]
            while let slash = rest.utf8.lastIndex(of: UInt8(ascii: "/")) {
                rest = rest[..<slash]
                if source.vanished.contains(String(rest)) { return true }
            }
            return false
        }

        // Extraneous destination items.
        for (key, d) in dst.entries where !handled.contains(key) {
            if !source.vanished.isEmpty, isInVanishedDir(key) { continue }
            if !replacedDirs.isEmpty, isInReplacedDir(key) {
                plan.preDeletes.append(Action(kind: .delete, relPath: currentPath(d), src: nil, dst: d,
                                              reason: "inside replaced directory"))
            } else if options.deleteExtraneous {
                plan.postDeletes.append(Action(kind: .delete, relPath: currentPath(d), src: nil, dst: d, reason: "not in source"))
                markDirty(key)
            } else {
                plan.extraneous += 1
                plan.extraneousBytes += d.size
            }
        }

        // Directory metadata: new dirs, dirs whose contents we touch, dirs whose own metadata differs.
        for (key, s) in sourceEntries where s.kind == .directory && !source.vanished.contains(key) {
            let d = dst.entries[key]
            let isNew = d == nil || d!.kind != .directory
            let dirty = dirtyDirs.contains(key)
            var differs = false
            if let d = d, d.kind == .directory {
                differs = !mtimeClose(s.mtime, d.mtime, window: options.mtimeWindow)
                    || !metaEqual(s, d, comparePermissions: options.comparePermissions)
            }
            if isNew || dirty || differs || options.compare == .hash {
                plan.dirMeta.append(Action(kind: .dirMeta, relPath: s.relPath, src: s, dst: d,
                                           reason: isNew ? "new" : dirty ? "contents changed" : differs ? "metadata changed" : "audit"))
            } else {
                plan.unchangedDirs += 1
            }
        }

        // Ordering guarantees: parents before children for creation, children before parents for removal.
        plan.renames.sort { $0.relPath < $1.relPath }
        plan.mkdirs.sort { $0.relPath < $1.relPath }
        plan.preDeletes.sort { ($0.dst?.depth ?? 0, $0.relPath) > ($1.dst?.depth ?? 0, $1.relPath) }
        plan.postDeletes.sort { ($0.dst?.depth ?? 0, $0.relPath) > ($1.dst?.depth ?? 0, $1.relPath) }
        plan.dirMeta.sort { ($0.src?.depth ?? 0, $0.relPath) > ($1.src?.depth ?? 0, $1.relPath) }
        // Big files first: keeps all workers busy until the end instead of one worker finishing
        // a huge file alone while the others idle.
        plan.fileActions.sort { $0.workBytes > $1.workBytes }

        return plan
    }
}
