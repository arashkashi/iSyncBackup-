import Foundation

/// What kind of filesystem object an entry is.
public enum EntryKind: String, Codable {
    case file, directory, symlink
    /// Sockets, FIFOs, device nodes. Never copied; reported as skipped.
    case other
}

extension timespec: @retroactive Equatable {
    public static func == (a: timespec, b: timespec) -> Bool {
        a.tv_sec == b.tv_sec && a.tv_nsec == b.tv_nsec
    }
}

extension timespec {
    /// Seconds as a Double (loses precision beyond ~1µs; only used for windowed compares).
    var seconds: Double { Double(tv_sec) + Double(tv_nsec) / 1e9 }
}

/// Where a symlink points: any bytes, not necessarily valid text. As a String, invalid ones would be
/// replaced, and the copy would point elsewhere while looking the same.
public struct LinkTarget: Equatable, ExpressibleByStringLiteral {
    public let bytes: [UInt8]
    public init(bytes: [UInt8]) { self.bytes = bytes }
    public init(stringLiteral text: String) { bytes = Array(text.utf8) }
}

/// One scanned filesystem object, relative to a tree root.
public struct Entry: Equatable {
    /// Path relative to the tree root, "/"-separated, original case, no leading slash.
    public let relPath: String
    public let kind: EntryKind
    /// Logical size (`st_size`), not allocated blocks — matters for sparse/cloned files on APFS.
    public let size: Int64
    /// Modification time with nanosecond precision (`st_mtimespec`).
    public let mtime: timespec
    /// Permission + setuid/setgid/sticky bits only (`st_mode & 0o7777`).
    public let mode: mode_t
    /// BSD file flags (`st_flags`): uchg, hidden, etc.
    public let flags: UInt32
    public let dev: dev_t
    public let ino: ino_t
    public let nlink: UInt16
    /// Target of a symlink, verbatim. Nil for everything else.
    public let linkTarget: LinkTarget?

    public init(relPath: String, kind: EntryKind, size: Int64, mtime: timespec, mode: mode_t,
                flags: UInt32, dev: dev_t, ino: ino_t, nlink: UInt16, linkTarget: LinkTarget?) {
        self.relPath = relPath
        self.kind = kind
        self.size = size
        self.mtime = mtime
        self.mode = mode
        self.flags = flags
        self.dev = dev
        self.ino = ino
        self.nlink = nlink
        self.linkTarget = linkTarget
    }

    /// Number of path components (root children have depth 1).
    public var depth: Int {
        relPath.isEmpty ? 0 : relPath.utf8.reduce(1) { $0 + ($1 == UInt8(ascii: "/") ? 1 : 0) }
    }

    public var name: String {
        guard let slash = relPath.utf8.lastIndex(of: UInt8(ascii: "/")) else { return relPath }
        return String(relPath[relPath.utf8.index(after: slash)...])
    }
}

/// A non-fatal problem encountered during scan or execution.
/// Errors never abort the run; they are collected and make the final verdict "NOT SYNCED".
public struct SyncError: Codable, CustomStringConvertible {
    public let path: String
    public let op: String
    public let message: String

    public init(path: String, op: String, message: String) {
        self.path = path
        self.op = op
        self.message = message
    }

    public var description: String { "\(op) \(path): \(message)" }
}

/// Read errno right after a failing syscall.
func errnoMessage() -> String {
    String(cString: strerror(errno))
}

/// The scanned contents of one directory tree.
public final class Tree {
    /// Absolute, canonical root path (no trailing slash except for "/").
    public let root: String
    /// Whether lookups fold case + Unicode normalization. Decided by the caller for both trees at once.
    public let foldKeys: Bool
    /// Fold the way APFS does; see `foldsFully`.
    public let fullFold: Bool
    public let fsType: String
    public let rootDev: dev_t
    /// The root existed when it was scanned (false for trees built by hand, e.g. in tests).
    var rootSeen = false
    /// Whether the volume stores extended attributes itself, and if not, the keys of the "._name"
    /// files that hold them. Set by Scanner; see `Companions`.
    var nativeAttributes = true
    var companions = Set<String>()
    /// Keyed by `key(relPath)`. Written by Scanner under its merge lock.
    public internal(set) var entries: [String: Entry] = [:]
    public var errors: [SyncError] = []
    /// Keys of folders that disappeared between being listed and being read: deleted, renamed, or on
    /// a drive that was ejected. Their contents are unknown, which is not the same as empty.
    public internal(set) var vanished = Set<String>()
    /// Entries skipped because of `--one-file-system` or exclude rules (count only).
    public var excludedCount = 0
    /// Temp files of runs that were killed or lost their drive. Never listed or copied; a real run
    /// removes those in its destination (`FileOps.removeLeftover`).
    public internal(set) var leftovers: [(path: String, size: Int64)] = []
    public var leftoverBytes: Int64 { leftovers.reduce(0) { $0 + $1.size } }

    public init(root: String, foldKeys: Bool, fullFold: Bool = false, fsType: String, rootDev: dev_t) {
        self.root = root
        self.foldKeys = foldKeys
        self.fullFold = fullFold
        self.fsType = fsType
        self.rootDev = rootDev
    }

    /// Case-insensitive filesystems (the macOS default) treat "Foo" and "foo" as one file.
    /// APFS compares names case-folded and normalization-insensitive; this approximates that.
    ///
    /// Called for every scanned item, so plain ASCII (nearly every path) skips the Unicode work:
    /// it has no decomposition, and lowercasing it is a byte operation.
    public static func fold(_ relPath: String, full: Bool = false) -> String {
        var path = relPath
        let ascii: (plain: Bool, upper: Bool) = path.withUTF8 { bytes in
            var all: UInt8 = 0
            var upper = false
            for b in bytes { all |= b; if b &- 65 < 26 { upper = true } }
            return (all < 0x80, upper)
        }
        if ascii.plain {
            if !ascii.upper { return relPath }
            return path.withUTF8 { bytes in
                String(unsafeUninitializedCapacity: bytes.count) { out in
                    for (i, b) in bytes.enumerated() { out[i] = b &- 65 < 26 ? b | 0x20 : b }
                    return bytes.count
                }
            }
        }
        return full ? foldFully(relPath) : foldUnicode(relPath)
    }

    /// One letter for one letter, as HFS+ and FAT compare names. ("ς" is there for exFAT.)
    static func foldUnicode(_ relPath: String) -> String {
        let lower = relPath.decomposedStringWithCanonicalMapping.lowercased()
        guard lower.unicodeScalars.contains("ς") else { return lower }
        return String(String.UnicodeScalarView(lower.unicodeScalars.map { $0 == "ς" ? "σ" : $0 }))
    }

    /// APFS also takes "ß" for "ss", "ﬁ" for "fi" and so on. Going through upper case gives exactly
    /// its pairs (checked for every letter against a volume); only "ı" is not an "i" to it.
    static func foldFully(_ relPath: String) -> String {
        let lower = relPath.decomposedStringWithCanonicalMapping.lowercased()
        let folded = lower.unicodeScalars.split(separator: "ı", omittingEmptySubsequences: false)
            .map { String($0).uppercased().lowercased() }.joined(separator: "ı")
        return folded.decomposedStringWithCanonicalMapping
    }

    /// Whether a volume compares names with `foldFully`. Too few matches lose files (a copy under
    /// the new name is deleted under the old one), too many only cost a false error. So network
    /// shares, whose server may be a Mac, count as APFS.
    public static func foldsFully(fsType: String) -> Bool {
        !["hfs", "exfat", "msdos"].contains(fsType)
    }

    public func key(_ relPath: String) -> String {
        foldKeys ? Tree.fold(relPath, full: fullFold) : relPath
    }

    public subscript(relPath: String) -> Entry? {
        entries[key(relPath)]
    }

    public func insert(_ entry: Entry) {
        entries[key(entry.relPath)] = entry
    }

    /// Adds a scanned entry. Two names that count as one here ("Foo" and "foo" from a
    /// case-sensitive volume) cannot both be kept: that is an error, never a silent overwrite.
    func merge(_ entry: Entry, key: String) {
        // Compared as bytes: to Swift, "é" and "e" + accent are equal, but they can be two files.
        if let other = entries[key], !other.relPath.utf8.elementsEqual(entry.relPath.utf8) {
            let kept = min(other.relPath, entry.relPath), lost = max(other.relPath, entry.relPath)
            errors.append(SyncError(path: absolutePath(lost), op: "scan",
                                    message: "to a case-insensitive volume its name is the same as '\(kept)' (only upper/lower case or spelling like ß/ss differs); it can hold only one of them, so this one is not backed up"))
            if other.relPath == kept { return }
        }
        entries[key] = entry
    }

    /// Whether the scanned root is still the same folder. False when its drive was disconnected.
    public var rootIsPresent: Bool {
        guard rootSeen else { return true }
        // The device tells a drive from the empty mount point it leaves behind. The inode is not
        // compared: not every filesystem (FAT, network shares) keeps it stable.
        var st = stat()
        return lstat(root, &st) == 0 && st.st_dev == rootDev
    }

    public var count: Int { entries.count }

    /// Absolute path of an entry (or of any relative path) inside this tree.
    public func absolutePath(_ relPath: String) -> String {
        if relPath.isEmpty { return root }
        return root == "/" ? "/" + relPath : root + "/" + relPath
    }
}
