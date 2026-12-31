import Foundation
import CryptoKit

// copyfile(3) flag bits. Spelled out because the compound macros do not import into Swift.
let COPYFILE_ACL_: UInt32 = 1 << 0
let COPYFILE_STAT_: UInt32 = 1 << 1
let COPYFILE_XATTR_: UInt32 = 1 << 2
/// mode, flags, times, ACLs, extended attributes (resource forks, Finder info, tags, quarantine…).
let COPYFILE_METADATA_: UInt32 = COPYFILE_ACL_ | COPYFILE_STAT_ | COPYFILE_XATTR_
let COPYFILE_NOFOLLOW_SRC_: UInt32 = 1 << 18
let COPYFILE_NOFOLLOW_DST_: UInt32 = 1 << 19

public struct FileOpError: Error, CustomStringConvertible {
    public let op: String
    public let message: String
    /// errno of the failed call (0 when the failure is not a system call's).
    public let code: Int32
    public var description: String { "\(op): \(message)" }
    init(_ op: String, _ message: String? = nil) {
        code = message == nil ? errno : 0
        self.op = op
        self.message = message ?? errnoMessage()
    }
}

public struct CancelledError: Error {}

/// Low-level, crash-safe file operations. All paths are absolute.
public enum FileOps {
    public static let chunkSize = 4 * 1024 * 1024

    static func digestHex(_ d: SHA256Digest) -> String {
        d.map { String(format: "%02x", $0) }.joined()
    }

    /// Hash a whole file. `progress` receives bytes read per chunk.
    public static func hashFile(_ path: String, buffer: UnsafeMutableRawPointer, noCache: Bool = true,
                                cancelled: () -> Bool, progress: (Int) -> Void) throws -> (SHA256Digest, Int64) {
        try expectFile(path)
        let fd = open(path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { throw FileOpError("open") }
        defer { close(fd) }
        if noCache { _ = fcntl(fd, F_NOCACHE, 1) }
        var hasher = SHA256()
        var total: Int64 = 0
        while true {
            if cancelled() { throw CancelledError() }
            let n = read(fd, buffer, chunkSize)
            if n < 0 {
                if errno == EINTR { continue }
                throw FileOpError("read")
            }
            if n == 0 { break }
            hasher.update(bufferPointer: UnsafeRawBufferPointer(start: buffer, count: n))
            total += Int64(n)
            progress(n)
        }
        return (hasher.finalize(), total)
    }

    /// Opening a pipe waits for someone to write to it, possibly forever: what was a file when it was
    /// scanned may be one by now.
    private static func expectFile(_ path: String) throws {
        var st = stat()
        if lstat(path, &st) == 0, (st.st_mode & S_IFMT) != S_IFREG {
            throw FileOpError("open", "no longer a regular file; run again")
        }
    }

    private static func writeAll(_ fd: Int32, _ buf: UnsafeRawPointer, _ count: Int) throws {
        var off = 0
        while off < count {
            let n = write(fd, buf + off, count - off)
            if n < 0 {
                if errno == EINTR { continue }
                throw FileOpError("write")
            }
            off += n
        }
    }

    static let tempPrefix = ".isync-tmp-"

    /// Exactly the names `tempPath` makes, so nothing else is ever taken for one.
    static func isTempName(_ name: String) -> Bool {
        guard name.hasPrefix(tempPrefix) else { return false }
        let token = name.utf8.dropFirst(tempPrefix.utf8.count)
        return token.count == 16 && token.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    /// Removes a temp file that no running copy is writing: untouched for a minute and not locked
    /// by its writer (`copyData` holds a lock). Where a volume has no locks, a day must have passed.
    /// Returns whether it is gone, or with `dryRun` whether it would go.
    static func removeLeftover(_ path: String, dryRun: Bool, now: Date = Date()) -> Bool {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return false }
        let age = now.timeIntervalSince1970 - st.st_mtimespec.seconds
        guard age > 60 else { return false }
        if flock(fd, LOCK_EX | LOCK_NB) != 0, errno == EWOULDBLOCK || age < 86400 { return false }
        if dryRun { return true }
        // The folder keeps its timestamp: its real contents do not change.
        let folder = (path as NSString).deletingLastPathComponent
        var before = stat()
        let known = lstat(folder, &before) == 0
        guard unlink(path) == 0 else { return false }
        if known {
            var times = [before.st_atimespec, before.st_mtimespec]
            _ = utimensat(AT_FDCWD, folder, &times, AT_SYMLINK_NOFOLLOW)
        }
        return true
    }

    static func tempPath(near dst: String) -> String {
        let dir = (dst as NSString).deletingLastPathComponent
        let token = String(format: "%08x%08x", arc4random(), arc4random())
        return (dir.isEmpty ? "." : dir) + "/" + tempPrefix + token
    }

    /// Runs `body` (which returns whether its system call succeeded). If it is refused and the item has
    /// an access list, tries once more without the list: one like "everyone deny delete", copied from
    /// the source, would otherwise keep the backup of that item from ever changing again. A quick run
    /// cannot see a missing list, so it is put back when that did not help, or on success at `keepAt`
    /// (nil: the item is gone, or gets the source's list next). errno is that of the last attempt.
    static func liftingACL(_ path: String, keepAt: String? = nil, _ body: () -> Bool) -> Bool {
        if body() { return true }
        let refused = errno
        guard refused == EPERM || refused == EACCES, let acl = removeACL(path) else { errno = refused; return false }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        let ok = body()
        let code = errno
        if let back = ok ? keepAt : path { _ = acl_set_link_np(back, ACL_TYPE_EXTENDED, acl) }
        errno = code
        return ok
    }

    /// Takes the access list off an item. Returns it (to be freed), or nil if there was none to remove.
    private static func removeACL(_ path: String) -> acl_t? {
        guard let acl = acl_get_link_np(path, ACL_TYPE_EXTENDED) else { return nil }
        var entry: acl_entry_t?
        if acl_get_entry(acl, ACL_FIRST_ENTRY.rawValue, &entry) == 0, let empty = acl_init(1) {
            defer { acl_free(UnsafeMutableRawPointer(empty)) }
            if acl_set_link_np(path, ACL_TYPE_EXTENDED, empty) == 0 { return acl }
        }
        acl_free(UnsafeMutableRawPointer(acl))
        return nil
    }

    /// Renames the finished temp file over `dst`. Either of the two may be protected by an access list
    /// (the temp file by one it inherited from the folder).
    private static func moveIntoPlace(_ tmp: String, _ dst: String) -> Bool {
        liftingACL(dst) { liftingACL(tmp) { rename(tmp, dst) == 0 } }
    }

    /// Sets both times of an item, also when a lock or an access list on it forbids that.
    private static func setTimes(_ path: String, _ time: timespec) throws {
        var times = [time, time]
        if utimensat(AT_FDCWD, path, &times, AT_SYMLINK_NOFOLLOW) == 0 { return }
        guard errno == EPERM || errno == EACCES else { throw FileOpError("set mtime") }
        // The lock comes off first and goes on last: a locked item's access list cannot be changed.
        let flags = unlock(path)
        let ok = liftingACL(path, keepAt: path) { utimensat(AT_FDCWD, path, &times, AT_SYMLINK_NOFOLLOW) == 0 }
        let failure = FileOpError("set mtime")
        if let flags, lchflags(path, flags) != 0 { throw FileOpError("lock again") }
        if !ok { throw failure }
    }

    /// uchg/uappnd on the destination would make rename/unlink fail; strip them first.
    static func clearImmutable(_ path: String, flags: UInt32) {
        let bad = UInt32(UF_IMMUTABLE) | UInt32(UF_APPEND)
        if flags & bad != 0 {
            _ = lchflags(path, flags & ~bad)
        }
    }

    /// Phase 1 of a copy: stream `src` → temp file in the destination directory (hashing on the
    /// way) → atomic `rename()` over `dst`. On return `dst` holds the complete new content but has a
    /// fresh mtime and 0600 permissions; `finalizeCopy` applies the real metadata after
    /// verification. A crash at any point leaves the old file, the complete new one with a fresh
    /// mtime (re-checked by the next run), or a stray `.isync-tmp-*` — never a partial file under
    /// the real name, and never a partial file that looks up to date.
    public static func copyData(from src: String, to dst: String, existing: Entry?,
                                buffer: UnsafeMutableRawPointer, openFolder: () -> Bool = { false }, cancelled: () -> Bool,
                                progress: (_ sourceBytes: Int, _ ioBytes: Int) -> Void) throws -> (SHA256Digest, Int64) {
        try expectFile(src)
        let sfd = open(src, O_RDONLY | O_NOFOLLOW)
        guard sfd >= 0 else { throw FileOpError("open source") }
        defer { close(sfd) }
        _ = fcntl(sfd, F_NOCACHE, 1)

        let tmp = tempPath(near: dst)
        let dfd = open(tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard dfd >= 0 else { throw FileOpError("create temp file") }
        _ = flock(dfd, LOCK_EX | LOCK_NB)   // "in use", for `removeLeftover` in another run
        _ = fcntl(dfd, F_NOCACHE, 1)
        var tmpOpen = true
        var tmpExists = true
        defer {
            if tmpOpen { close(dfd) }
            if tmpExists { _ = liftingACL(tmp) { unlink(tmp) == 0 } }
        }

        var hasher = SHA256()
        var total: Int64 = 0
        while true {
            if cancelled() { throw CancelledError() }
            let n = read(sfd, buffer, chunkSize)
            if n < 0 {
                if errno == EINTR { continue }
                throw FileOpError("read source")
            }
            if n == 0 { break }
            hasher.update(bufferPointer: UnsafeRawBufferPointer(start: buffer, count: n))
            try writeAll(dfd, buffer, n)
            total += Int64(n)
            progress(n, 2 * n)
        }
        if close(dfd) != 0 { tmpOpen = false; throw FileOpError("close temp file") }
        tmpOpen = false

        if let e = existing { clearImmutable(dst, flags: e.flags) }
        if !moveIntoPlace(tmp, dst) {
            // Not the item but its folder may forbid it ("deny delete_child"): open that, not copy again.
            let failure = FileOpError("rename into place")
            guard failure.code == EPERM || failure.code == EACCES, openFolder() else { throw failure }
            guard moveIntoPlace(tmp, dst) else { throw FileOpError("rename into place") }
        }
        tmpExists = false
        return (hasher.finalize(), total)
    }

    public struct FinalizeResult {
        public let verified: Bool
        /// The source no longer matches what was scanned (size or mtime differ).
        public let sourceChanged: Bool
    }

    /// Phase 2 of a copy, run in a later pass so that on spinning disks the reads are sequential:
    ///   1. `fsync` (optional) — the data is on the drive before we look at it
    ///   2. read `dst` back bypassing the page cache and compare the SHA-256 (optional)
    ///   3. apply permissions/flags/ACLs/xattrs from the source, then stamp the mtime that was
    ///      *scanned*, not the source's current one — so if the source changed mid-run the
    ///      backup never claims to be up to date with it (and a day older still when it did)
    /// On a digest mismatch `dst` is deleted so the next run cannot mistake it for a good copy.
    public static func finalizeCopy(src: String, dst: String, entry: Entry, expected: SHA256Digest, expectedBytes: Int64,
                                    verify: Bool, fsync doFsync: Bool, buffer: UnsafeMutableRawPointer,
                                    cancelled: () -> Bool, progress: (Int) -> Void) throws -> FinalizeResult {
        let fd = open(dst, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { throw FileOpError("open for verification") }
        var fdOpen = true
        defer { if fdOpen { close(fd) } }
        if doFsync && fsync(fd) != 0 { throw FileOpError("fsync") }

        if verify {
            _ = fcntl(fd, F_NOCACHE, 1)
            var hasher = SHA256()
            var total: Int64 = 0
            while true {
                if cancelled() { throw CancelledError() }
                let n = read(fd, buffer, chunkSize)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw FileOpError("read back")
                }
                if n == 0 { break }
                hasher.update(bufferPointer: UnsafeRawBufferPointer(start: buffer, count: n))
                total += Int64(n)
                progress(n)
            }
            if hasher.finalize() != expected || total != expectedBytes {
                close(fd); fdOpen = false
                unlink(dst)
                throw FileOpError("verify", "read-back digest does not match what was written (destination file removed)")
            }
        }
        close(fd); fdOpen = false

        try copyMetadata(from: src, to: dst, mtime: entry.mtime)

        var now = stat()
        let changed = lstat(src, &now) == 0 && (Int64(now.st_size) != entry.size || now.st_mtimespec != entry.mtime)
        if changed {
            // The next run must look at this file again. Where timestamps are compared with a
            // tolerance (HFS+, FAT, network), a source saved again within a second or two of the scan
            // would pass for unchanged. A date a day too old never does, and it also stays the
            // older side for the direction check.
            var older = entry.mtime
            older.tv_sec -= 86400
            try setTimes(dst, older)
        }
        return FinalizeResult(verified: verify, sourceChanged: changed)
    }

    /// Permissions, flags, ACLs, xattrs and times from `src`. When `mtime` is given, the
    /// destination is stamped with that (scanned) value rather than the source's current one.
    public static func copyMetadata(from src: String, to dst: String, mtime: timespec? = nil) throws {
        let what = COPYFILE_METADATA_ | COPYFILE_NOFOLLOW_SRC_ | COPYFILE_NOFOLLOW_DST_
        // A locked destination (uchg) refuses all of this: unlock it and try once more. The lock
        // state of the source is what copyfile leaves behind.
        if copyfile(src, dst, nil, what) != 0 {
            // (Not judged by errno: for a locked folder copyfile reports "Bad file descriptor".)
            let failure = FileOpError("copy metadata (xattrs/permissions/times)")
            // An access list can refuse it as well; the source's replaces it.
            let flags = unlock(dst), acl = removeACL(dst)
            defer { if let acl { acl_free(UnsafeMutableRawPointer(acl)) } }
            guard flags != nil || acl != nil else { throw failure }
            if copyfile(src, dst, nil, what) != 0 {
                let failure = FileOpError("copy metadata (xattrs/permissions/times)")
                if let acl { _ = acl_set_link_np(dst, ACL_TYPE_EXTENDED, acl) }
                if let flags { _ = lchflags(dst, flags) }
                throw failure
            }
        }
        try matchACL(src, dst)
        if let m = mtime { try setTimes(dst, m); return }
        // copyfile does not report it when the list it just applied keeps it from setting the date.
        var from = stat(), to = stat()
        if lstat(src, &from) == 0, lstat(dst, &to) == 0, from.st_mtimespec != to.st_mtimespec {
            try setTimes(dst, from.st_mtimespec)
        }
    }

    /// copyfile leaves out the entries an item inherited from its folder and keeps those the copy
    /// inherited where it was created. A backup has the list the source has, whatever its origin.
    private static func matchACL(_ src: String, _ dst: String) throws {
        guard aclText(src) != aclText(dst) else { return }
        let flags = unlock(dst)   // a locked item's list cannot be changed
        defer { if let flags { _ = lchflags(dst, flags) } }
        _ = removeACL(dst).map { acl_free(UnsafeMutableRawPointer($0)) }
        guard let acl = acl_get_link_np(src, ACL_TYPE_EXTENDED) else { return }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        // (Volumes without access lists cannot hold it, just as with permissions.)
        if acl_set_link_np(dst, ACL_TYPE_EXTENDED, acl) != 0, errno != ENOTSUP, errno != EOPNOTSUPP {
            throw FileOpError("copy access list")
        }
    }

    /// Whether both items carry the same extended attributes (Finder tags, resource forks…) and ACL.
    /// Neither changes an item's mtime, so a scan cannot see the difference. Anything that cannot
    /// be read counts as different: copying it again is harmless, missing it is not.
    static func sameAttributes(_ a: String, _ b: String) -> Bool {
        guard let names = attributeNames(a), let others = attributeNames(b), names == others else { return false }
        for name in names {
            guard let x = attribute(name, of: a), let y = attribute(name, of: b), x == y else { return false }
        }
        return aclText(a) == aclText(b)
    }

    /// Whether an item has extended attributes of its own (unreadable ones count).
    static func hasAttributes(_ path: String) -> Bool { attributeNames(path) != [] }

    private static func attributeNames(_ path: String) -> Set<String>? {
        let size = listxattr(path, nil, 0, XATTR_NOFOLLOW)
        if size == 0 { return [] }
        guard size > 0 else { return errno == ENOTSUP ? [] : nil }
        var buf = [UInt8](repeating: 0, count: size)
        let n = listxattr(path, &buf, size, XATTR_NOFOLLOW)
        guard n >= 0 else { return nil }
        // com.apple.provenance belongs to the system, which sets its own value on every file.
        return Set(buf[..<n].split(separator: 0).map { String(decoding: $0, as: UTF8.self) }).subtracting(["com.apple.provenance"])
    }

    private static func attribute(_ name: String, of path: String) -> [UInt8]? {
        let size = getxattr(path, name, nil, 0, 0, XATTR_NOFOLLOW)
        guard size > 0 else { return size == 0 ? [] : nil }
        var buf = [UInt8](repeating: 0, count: size)
        let n = getxattr(path, name, &buf, size, 0, XATTR_NOFOLLOW)
        return n < 0 ? nil : Array(buf[..<n])
    }

    private static func aclText(_ path: String) -> String? {
        guard let acl = acl_get_link_np(path, ACL_TYPE_EXTENDED) else { return nil }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        guard let text = acl_to_text(acl, nil) else { return nil }
        defer { acl_free(text) }
        return String(cString: text)
    }

    /// Clears a user lock (uchg/uappnd). Returns the flags it had, or nil if it was not locked.
    @discardableResult
    static func unlock(_ path: String) -> UInt32? {
        var st = stat()
        guard lstat(path, &st) == 0, st.st_flags & (UInt32(UF_IMMUTABLE) | UInt32(UF_APPEND)) != 0 else { return nil }
        clearImmutable(path, flags: st.st_flags)
        return st.st_flags
    }

    private static let openingFolder = NSLock()

    /// Makes a folder that is locked, read-only or closed by an access list writable for its owner. Returns whether it is writable now,
    /// also when another worker that failed at the same moment got here first. The caller must see
    /// to it that the folder's real permissions are applied again afterwards.
    static func makeWritable(directory path: String) -> Bool {
        openingFolder.lock(); defer { openingFolder.unlock() }
        var st = stat()
        guard lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { return false }
        unlock(path)
        if let acl = removeACL(path) {
            acl_free(UnsafeMutableRawPointer(acl))
            // A quick run sees dates but no access lists: if this run is cut off, a date a day off
            // makes the next one apply the source's list again.
            var times = [st.st_mtimespec, st.st_mtimespec]
            times[0].tv_sec -= 86400; times[1].tv_sec -= 86400
            _ = utimensat(AT_FDCWD, path, &times, AT_SYMLINK_NOFOLLOW)
        }
        let mode = st.st_mode & 0o7777
        if mode & 0o700 == 0o700 { return true }
        return chmod(path, mode | 0o700) == 0
    }

    /// Names we never back up and so never list: macOS housekeeping and our own temp files.
    private static let disposable = IgnoreRules(patterns: IgnoreRules.internalPatterns + IgnoreRules.defaultPatterns)

    /// Deletes housekeeping *files* (.DS_Store, .isync-tmp-*) that keep a folder from being removed.
    /// Returns the names that are left.
    static func clearHousekeeping(in directory: String) -> [String] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory) else { return [] }
        return names.filter { name in
            var st = stat()
            let p = directory + "/" + name
            guard disposable.matches(relPath: name, name: name, isDirectory: false),
                  lstat(p, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return true }
            return unlink(p) != 0
        }
    }

    /// Gives an item another spelling of its name. Never replaces a different item that already has it
    /// (possible on a case-sensitive destination).
    static func respell(_ old: String, as new: String) throws {
        var st = stat(), other = stat()
        guard lstat(old, &st) == 0 else { throw FileOpError("rename") }
        let taken = lstat(new, &other) == 0
        if taken && (st.st_dev != other.st_dev || st.st_ino != other.st_ino) {
            throw FileOpError("rename", "another item already has this name")
        }
        let flags = unlock(old)
        // macOS renames a folder only if the folder itself is writable, too.
        let mode = st.st_mode & 0o7777
        let opened = (st.st_mode & S_IFMT) == S_IFDIR && mode & 0o200 == 0 && chmod(old, mode | 0o200) == 0
        // The same item under both names: a plain rename. Otherwise the name must still be free.
        let failed = !liftingACL(old, keepAt: new) {
            if taken { return rename(old, new) == 0 }
            if renamex_np(old, new, UInt32(RENAME_EXCL)) == 0 { return true }
            return errno == ENOTSUP && rename(old, new) == 0
        }
        let failure = FileOpError("rename")
        if opened { _ = chmod(failed ? old : new, mode) }
        if let flags { _ = lchflags(failed ? old : new, flags) }
        if failed { throw failure }
    }

    public static func makeDirectory(_ path: String) throws {
        if mkdir(path, 0o755) != 0 {
            var st = stat()
            if errno == EEXIST && lstat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR { return }
            throw FileOpError("mkdir")
        }
    }

    public static func makeSymlink(target: LinkTarget, at dst: String, existing: Entry?, mtime: timespec) throws {
        if let e = existing {
            clearImmutable(dst, flags: e.flags)
            if !liftingACL(dst, { unlink(dst) == 0 }) && errno != ENOENT { throw FileOpError("remove old symlink") }
        }
        let made = (target.bytes + [0]).withUnsafeBytes { symlink($0.baseAddress!.assumingMemoryBound(to: CChar.self), dst) }
        guard made == 0 else { throw FileOpError("symlink") }
        var times = [mtime, mtime]
        _ = utimensat(AT_FDCWD, dst, &times, AT_SYMLINK_NOFOLLOW) // best effort
    }

    public static func remove(_ entry: Entry, at path: String) throws {
        clearImmutable(path, flags: entry.flags)
        if entry.kind == .directory {
            if !liftingACL(path, { rmdir(path) == 0 }) && errno != ENOENT { throw FileOpError("rmdir") }
        } else {
            if !liftingACL(path, { unlink(path) == 0 }) && errno != ENOENT { throw FileOpError("unlink") }
        }
    }

    /// Ask the drive to flush its write cache. One call at the end of a run makes everything
    /// written so far durable against power loss; per-file it would be far too slow.
    public static func fullFsync(directory path: String) throws {
        let fd = open(path, O_RDONLY)
        guard fd >= 0 else { throw FileOpError("open for F_FULLFSYNC") }
        defer { close(fd) }
        if fcntl(fd, F_FULLFSYNC) != 0 {
            // Not supported on every filesystem (e.g. some network mounts); fall back to fsync.
            if fsync(fd) != 0 { throw FileOpError("F_FULLFSYNC") }
        }
    }
}
