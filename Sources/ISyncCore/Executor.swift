import Foundation
import CryptoKit

public struct ExecOptions {
    public var dryRun = false
    /// Parallel workers for the file phases. I/O bound: more than ~8 rarely helps on one disk.
    public var jobs = 4
    /// Re-read every copied file from the destination and compare digests.
    public var verify = true
    /// fsync each copied file before it is verified and stamped.
    public var fsync = true
    /// F_FULLFSYNC the destination once at the end.
    public var flushAtEnd = true
    /// False on filesystems that cannot store permissions (avoids pointless metadata refreshes).
    public var comparePermissions = true
    /// Called for every completed action (for `--verbose` logging). May be called from any thread.
    public var onAction: ((Action, String) -> Void)? = nil
    /// Called the moment an action fails, so errors can be shown while the run is still going.
    public var onError: ((SyncError) -> Void)? = nil
    /// Asked once, right before extraneous items would be deleted — i.e. after all copying and
    /// verification is done, so a slow answer never holds up the real work. Return false to keep
    /// the items. Not called when there is nothing to delete.
    public var confirmDeletions: (() -> Bool)? = nil

    public init() {}
}

/// Executes a `Plan` against the filesystem, phase by phase, reporting into `Stats`.
///
/// Copies happen in two passes. Pass 1 streams data into place (temp file + atomic rename).
/// Pass 2 walks the copied files *in the order they were written* — sequential on spinning
/// disks — and for each one fsyncs, reads it back, compares the SHA-256, and only then applies
/// the real permissions and the scanned mtime. Until pass 2 has run, a copied file carries a
/// fresh mtime, so an interrupted run can never leave something that merely looks synced.
public final class Executor {
    private struct Pending {
        let actionIndex: Int
        let digest: SHA256Digest
        let bytes: Int64
    }

    private let plan: Plan
    private let source: Tree
    private let destination: Tree
    private let options: ExecOptions
    private let stats: Stats
    private let cancel: Cancellation
    private let pendingLock = NSLock()
    private var pending: [Pending] = []
    private var deletesApproved = true
    private let unsavedLock = NSLock()
    /// Something in the source could not be backed up, see `mustHoldDeletions`.
    private var copyFailed = false
    /// Source files that were gone when their turn came.
    private var vanishedFiles: [Entry] = []
    /// `--compare hash`: attributes are compared too, not only when something else changed.
    private var hashAudit: Bool { plan.audit }
    /// Folders that could not be deleted because of excluded items inside (relative paths).
    private var keptDirs = Set<String>()
    private let stopLock = NSLock()
    private var stopFlag = false
    /// The user interrupted the run, or a drive disappeared.
    private var stopping: Bool {
        if cancel.isCancelled { return true }
        stopLock.lock(); defer { stopLock.unlock() }
        return stopFlag
    }

    public init(plan: Plan, source: Tree, destination: Tree, options: ExecOptions, stats: Stats, cancellation: Cancellation) {
        self.plan = plan
        self.source = source
        self.destination = destination
        self.options = options
        self.stats = stats
        self.cancel = cancellation
    }

    /// Returns false if the run did not finish: interrupted, or a drive disappeared.
    public func run() -> Bool {
        stats.update {
            $0.actionsTotal = plan.totalActions
            $0.workBytesTotal = plan.workBytesTotal
        }

        stats.setPhase(.removingConflicts)
        // First, so that the space is free before anything is copied.
        for l in destination.leftovers {
            if stopping { return false }
            guard FileOps.removeLeftover(l.path, dryRun: options.dryRun) else { continue }
            stats.update { $0.leftoversRemoved += 1; $0.leftoverBytesRemoved += l.size }
        }
        for a in plan.renames { if stopping { return false }; perform(a, index: -1, worker: 0) }
        for a in plan.preDeletes { if stopping { return false }; perform(a, index: -1, worker: 0) }

        stats.setPhase(.creatingDirectories)
        for a in plan.mkdirs { if stopping { return false }; perform(a, index: -1, worker: 0) }

        stats.setPhase(.syncingFiles)
        runParallel(count: plan.fileActions.count) { i, worker, buffer in
            self.perform(self.plan.fileActions[i], index: i, worker: worker, buffer: buffer)
        }
        if stopping { noteUnfinalized(); return false }

        stats.setPhase(.verifying)
        finalizeCopies()
        if stopping { noteUnfinalized(); return false }

        if !plan.postDeletes.isEmpty, !options.dryRun, mustHoldDeletions() {
            stats.update { $0.deletesHeld = plan.postDeletes.count; $0.deletesPending = 0; $0.actionsDone += plan.postDeletes.count }
            deletesApproved = false
        } else if !plan.postDeletes.isEmpty, !options.dryRun, let confirm = options.confirmDeletions {
            stats.setPhase(.confirming)
            if !confirm() {
                stats.update { $0.deletesSkipped = plan.postDeletes.count; $0.actionsDone += plan.postDeletes.count }
                deletesApproved = false
            }
            if stopping { return false }
        }
        stats.setPhase(.deleting)
        if deletesApproved {
            for a in plan.postDeletes { if stopping { return false }; perform(a, index: -1, worker: 0) }
        }

        stats.setPhase(.directoryMetadata)
        for a in plan.dirMeta { if stopping { return false }; perform(a, index: -1, worker: 0) }

        if options.flushAtEnd && !options.dryRun {
            stats.setPhase(.flushing)
            do { try FileOps.fullFsync(directory: destination.root) } catch {
                stats.error(SyncError(path: destination.root, op: "flush", message: "\(error)"))
            }
        }
        // Deleting what is already gone counts as done, so without a last look a destination that
        // disappeared while deleting would pass for synced.
        stopIfDriveIsGone()
        return !stopping
    }

    /// A file renamed or moved in the source is a new file to copy and an old one to delete. If the
    /// copy failed, the old one may be the only good copy there is (think of a source disk that is
    /// dying), so then nothing is deleted. A later run that backs up everything does it.
    ///
    /// Files that vanished during the run count only if a deletion could be their old copy (same size
    /// and date): in a folder that is in use, temporary files come and go all the time. Of a folder that
    /// vanished before it was read nobody knows what it held, so that always counts.
    private func mustHoldDeletions() -> Bool {
        unsavedLock.lock(); defer { unsavedLock.unlock() }
        if copyFailed || !plan.vanished.isEmpty { return true }
        guard !vanishedFiles.isEmpty else { return false }
        let old = Dictionary(grouping: plan.postDeletes.compactMap { $0.dst }.filter { $0.kind == .file }, by: { $0.size })
        // (2 s: the coarsest dates a volume stores.)
        return vanishedFiles.contains { f in (old[f.size] ?? []).contains { Planner.mtimeClose($0.mtime, f.mtime, window: 2) } }
    }

    /// Notes that a source item did not get into the backup.
    private func noteUnsaved(_ a: Action, vanished: Bool, error: Error) {
        guard let src = a.src, [.copy, .hashCompare, .symlink].contains(a.kind) else { return }
        unsavedLock.lock(); defer { unsavedLock.unlock() }
        if vanished {
            if src.kind == .file { vanishedFiles.append(src) }
        } else if let e = error as? FileOpError, e.code == ENOSPC || e.code == EDQUOT {
            // The backup is full, nothing is wrong with the source. Deleting is what makes room:
            // without it, no later run could finish either.
        } else {
            copyFailed = true
        }
    }

    /// After a failure: if a whole side is gone, every remaining action would fail too — or, with
    /// the source gone, look like files deleted by the user. Stop instead.
    private func stopIfDriveIsGone() {
        guard !options.dryRun, !stopping else { return }
        guard let gone = [source, destination].first(where: { !$0.rootIsPresent }) else { return }
        stopLock.lock(); let first = !stopFlag; stopFlag = true; stopLock.unlock()
        guard first else { return }
        let which = gone === source ? "source" : "destination"
        let e = SyncError(path: gone.root, op: "run", message: "the \(which) disappeared (drive disconnected?)")
        stats.update { $0.stoppedBecause = e.message }
        stats.error(e)
        options.onError?(e)
    }

    private func noteUnfinalized() {
        pendingLock.lock(); let n = pending.count; pendingLock.unlock()
        let done = stats.snapshot.finalizeDone
        stats.update { $0.unfinalized = max(0, n - done) }
    }

    private func runParallel(count: Int, _ body: @escaping (Int, Int, UnsafeMutableRawPointer) -> Void) {
        guard count > 0 else { return }
        let workers = max(1, min(options.jobs, count))
        let next = Counter()
        DispatchQueue.concurrentPerform(iterations: workers) { worker in
            let buffer = UnsafeMutableRawPointer.allocate(byteCount: FileOps.chunkSize, alignment: 4096)
            defer { buffer.deallocate() }
            while !stopping {
                let i = next.next()
                guard i < count else { break }
                body(i, worker, buffer)
            }
            stats.setCurrent(worker: worker, nil)
        }
    }

    // MARK: - Pass 1: individual actions

    private func perform(_ a: Action, index: Int, worker: Int, buffer: UnsafeMutableRawPointer? = nil) {
        let srcPath = source.absolutePath(a.relPath)
        let dstPath = destination.absolutePath(a.relPath)
        var outcome = ""
        do {
            switch a.kind {
            case .rename:
                outcome = "renamed (\(a.reason))"
                if !options.dryRun {
                    // Its folder already has the source's spelling; only the last part is still the old one.
                    let folder = a.relPath.utf8.lastIndex(of: UInt8(ascii: "/")).map { String(a.relPath[...$0]) } ?? ""
                    let old = destination.absolutePath(folder + a.dst!.name)
                    try inWritableParent(a.relPath) { try FileOps.respell(old, as: dstPath) }
                }
                stats.update { $0.renamed += 1 }

            case .mkdir:
                outcome = "mkdir"
                if !options.dryRun { try inWritableParent(a.relPath) { try FileOps.makeDirectory(dstPath) } }
                stats.update { $0.dirsCreated += 1 }

            case .copy:
                outcome = try copy(a, index: index, from: srcPath, to: dstPath, worker: worker, buffer: buffer!)

            case .hashCompare:
                outcome = try hashCompare(a, index: index, srcPath: srcPath, dstPath: dstPath, worker: worker, buffer: buffer!)

            case .updateMeta:
                outcome = "metadata"
                if !options.dryRun { try FileOps.copyMetadata(from: srcPath, to: dstPath, mtime: a.src!.mtime) }
                stats.update { $0.metaUpdated += 1 }

            case .symlink:
                outcome = "symlink"
                if !options.dryRun {
                    try inWritableParent(a.relPath) {
                        try FileOps.makeSymlink(target: a.src!.linkTarget ?? "", at: dstPath, existing: a.dst, mtime: a.src!.mtime)
                    }
                }
                stats.update { $0.symlinks += 1 }

            case .delete:
                outcome = "delete"
                if !options.dryRun, try !delete(a, at: dstPath) {
                    outcome = "kept (holds excluded items)"
                    stats.update { $0.keptForExcluded += 1 }
                    break
                }
                stats.update { $0.deleted += 1 }

            case .dirMeta:
                // A directory marked "contents changed" only needs work if something actually
                // changed inside it (a hash-check that found both sides identical touches nothing).
                let audited = a.reason == "audit" || (hashAudit && a.reason == "contents changed")
                if audited, options.dryRun || a.reason == "audit", FileOps.sameAttributes(srcPath, dstPath) {
                    outcome = "dir metadata already current"
                    break
                }
                if a.reason == "contents changed", !audited || FileOps.sameAttributes(srcPath, dstPath), let src = a.src, !options.dryRun {
                    var st = stat()
                    if lstat(dstPath, &st) == 0, st.st_mtimespec == src.mtime, (st.st_mode & 0o7777) == src.mode,
                       (st.st_flags & Planner.comparableFlags) == (src.flags & Planner.comparableFlags) {
                        outcome = "dir metadata already current"
                        break
                    }
                }
                outcome = "dir metadata"
                if !options.dryRun { try FileOps.copyMetadata(from: srcPath, to: dstPath) }
                stats.update { $0.dirMetaSet += 1 }
            }
        } catch is CancelledError {
            return
        } catch {
            stopIfDriveIsGone()
            if stopping { return }
            let vanished = a.src != nil && sourceVanished(srcPath)
            noteUnsaved(a, vanished: vanished, error: error)
            if vanished {
                // The source changed under us. Not a backup failure: the next scan will see the
                // current state. Reported as a warning (exit 3), like "modified during the run".
                outcome = "source vanished during the run"
                let w = SyncError(path: a.relPath, op: a.kind.rawValue, message: "source no longer exists (removed during the run); run again")
                stats.update { $0.sourceChangedDuringCopy += 1 }
                stats.warning(w)
            } else {
                outcome = "ERROR \(error)"
                let e = SyncError(path: a.relPath, op: a.kind.rawValue, message: "\(error)")
                stats.error(e)
                options.onError?(e)
            }
        }
        stats.update { $0.actionsDone += 1 }
        options.onAction?(a, outcome)
    }

    /// Operations that write to the parent folder; they fail when it is locked or read-only.
    private static let parentOps: Set<String> = ["create temp file", "mkdir", "symlink", "remove old symlink", "unlink", "rmdir", "rename"]

    /// Makes the folder an item is in writable, see `inWritableParent`. The root itself is never touched.
    private func openParent(of relPath: String) -> Bool {
        guard let slash = relPath.utf8.lastIndex(of: UInt8(ascii: "/")) else { return false }
        return FileOps.makeWritable(directory: destination.absolutePath(String(relPath[..<slash])))
    }

    /// Runs `body`; if it fails because the folder it writes to is locked (uchg), read-only or closed
    /// by an access list, opens that folder and tries once more. The planner has already scheduled the folder's own
    /// metadata for the end of the run, which puts the lock and permissions back.
    private func inWritableParent<T>(_ relPath: String, _ body: () throws -> T) throws -> T {
        do { return try body() } catch let e as FileOpError {
            guard e.code == EPERM || e.code == EACCES, Executor.parentOps.contains(e.op),
                  openParent(of: relPath) else { throw e }
            return try body()
        }
    }

    /// Deletes one item. Returns false when a folder stays because of items the exclusions left
    /// out of the scan: those were never offered for deletion, so they are not ours to delete.
    private func delete(_ a: Action, at path: String) throws -> Bool {
        // What was scanned is what may go. If another file has that name by now, someone saved it
        // since, or this run just copied it there under a name the volume takes for the same one.
        // (Only where file numbers are stable; elsewhere this would refuse good deletions.)
        if a.dst!.kind != .directory, ["apfs", "hfs"].contains(destination.fsType) {
            var st = stat()
            if lstat(path, &st) == 0, st.st_ino != a.dst!.ino {
                throw FileOpError("delete", "replaced since the scan, so it was kept; run again")
            }
        }
        do {
            try inWritableParent(a.relPath) { try FileOps.remove(a.dst!, at: path) }
            return true
        } catch let e as FileOpError {
            guard e.op == "rmdir", e.code == ENOTEMPTY else { throw e }
            let left = FileOps.clearHousekeeping(in: path)
            if left.isEmpty { try FileOps.remove(a.dst!, at: path); return true }
            let unlisted = left.allSatisfy { name in
                let rel = a.relPath + "/" + name
                return keptDirs.contains(rel) || destination[rel] == nil
            }
            guard unlisted else { throw e }
            keptDirs.insert(a.relPath)
            return false
        }
    }

    private func sourceVanished(_ path: String) -> Bool {
        var st = stat()
        return lstat(path, &st) != 0 && errno == ENOENT
    }

    private func copy(_ a: Action, index: Int, from srcPath: String, to dstPath: String, worker: Int, buffer: UnsafeMutableRawPointer) throws -> String {
        let src = a.src!
        stats.setCurrent(worker: worker, "→ \(a.relPath)")
        defer { stats.setCurrent(worker: worker, nil) }

        if options.dryRun {
            stats.addWork(bytes: src.size, io: 0)
            stats.update { $0.filesCopied += 1; $0.bytesCopied += src.size; if a.dst != nil { $0.filesUpdated += 1 } }
            return "would copy (\(a.reason))"
        }

        var accounted: Int64 = 0
        let digest: SHA256Digest
        let bytes: Int64
        do {
            (digest, bytes) = try inWritableParent(a.relPath) {
                try FileOps.copyData(from: srcPath, to: dstPath, existing: a.dst, buffer: buffer,
                                     openFolder: { self.openParent(of: a.relPath) },
                                     cancelled: { self.stopping }) { srcBytes, io in
                    accounted += Int64(srcBytes)
                    self.stats.addWork(bytes: Int64(srcBytes), io: Int64(io))
                }
            }
        } catch {
            // Keep the progress bar honest: this action's byte budget is spent even though it failed.
            if !(error is CancelledError) { stats.addWork(bytes: max(0, src.size - accounted), io: 0) }
            throw error
        }
        pendingLock.lock()
        pending.append(Pending(actionIndex: index, digest: digest, bytes: bytes))
        pendingLock.unlock()
        stats.update {
            $0.filesCopied += 1
            $0.bytesCopied += bytes
            if a.dst != nil { $0.filesUpdated += 1 }
        }
        return "copied (\(a.reason))"
    }

    private func hashCompare(_ a: Action, index: Int, srcPath: String, dstPath: String, worker: Int, buffer: UnsafeMutableRawPointer) throws -> String {
        stats.setCurrent(worker: worker, "# hashing \(a.relPath)")
        defer { stats.setCurrent(worker: worker, nil) }
        let sd: SHA256Digest, dd: SHA256Digest
        let sbytes: Int64, dbytes: Int64
        do {
            (sd, sbytes) = try FileOps.hashFile(srcPath, buffer: buffer, cancelled: { self.stopping }) { n in
                self.stats.addWork(bytes: 0, io: Int64(n))
            }
            (dd, dbytes) = try FileOps.hashFile(dstPath, buffer: buffer, cancelled: { self.stopping }) { n in
                self.stats.addWork(bytes: 0, io: Int64(n))
            }
        } catch {
            if !(error is CancelledError) { stats.addWork(bytes: a.src?.size ?? 0, io: 0) }
            throw error
        }
        if sd == dd && sbytes == dbytes {
            // Same bytes. Only bring the metadata (mtime etc.) in line so the next run is a quick skip.
            // Tags, extended attributes and ACLs change without touching the mtime: look at them here.
            if let d = a.dst, let s = a.src {
                let attributesDiffer = !FileOps.sameAttributes(srcPath, dstPath)
                if !options.dryRun, attributesDiffer || d.mtime != s.mtime
                    || !Planner.metaEqual(s, d, comparePermissions: options.comparePermissions) {
                    try FileOps.copyMetadata(from: srcPath, to: dstPath, mtime: s.mtime)
                }
                if attributesDiffer { stats.update { $0.metaUpdated += 1 } }
            }
            stats.addWork(bytes: sbytes, io: 0)
            stats.update { $0.hashedIdentical += 1 }
            return "identical by SHA-256 (\(a.reason))"
        }
        // Different: fall through to a real copy.
        let copyAction = Action(kind: .copy, relPath: a.relPath, src: a.src, dst: a.dst, reason: "content changed")
        return try copy(copyAction, index: index, from: srcPath, to: dstPath, worker: worker, buffer: buffer)
    }

    // MARK: - Pass 2: fsync, read back, stamp metadata

    private func finalizeCopies() {
        pendingLock.lock()
        let list = pending
        pendingLock.unlock()
        guard !list.isEmpty else { return }
        stats.update {
            $0.finalizeTotal = list.count
            $0.finalizeBytesTotal = list.reduce(0) { $0 + $1.bytes }
        }
        runParallel(count: list.count) { i, worker, buffer in
            let p = list[i]
            let a = self.plan.fileActions[p.actionIndex]
            let srcPath = self.source.absolutePath(a.relPath)
            let dstPath = self.destination.absolutePath(a.relPath)
            self.stats.setCurrent(worker: worker, (self.options.verify ? "✓ " : "· ") + a.relPath)
            defer { self.stats.setCurrent(worker: worker, nil) }
            var accounted: Int64 = 0
            do {
                let r = try FileOps.finalizeCopy(src: srcPath, dst: dstPath, entry: a.src!, expected: p.digest, expectedBytes: p.bytes,
                                                 verify: self.options.verify, fsync: self.options.fsync, buffer: buffer,
                                                 cancelled: { self.stopping }) { n in
                    accounted += Int64(n)
                    self.stats.update { $0.finalizeBytesDone += Int64(n); $0.ioBytes += Int64(n) }
                }
                self.stats.update {
                    if r.verified { $0.verified += 1 }
                    if r.sourceChanged { $0.sourceChangedDuringCopy += 1 }
                }
                if r.sourceChanged {
                    self.stats.warning(SyncError(path: a.relPath, op: "copy", message: "source was modified during the run; run again to capture the latest version"))
                }
                self.options.onAction?(a, self.options.verify ? "verified" : "finalized")
            } catch is CancelledError {
                return
            } catch {
                self.stopIfDriveIsGone()
                if self.stopping { return }
                let vanished = self.sourceVanished(srcPath)
                self.noteUnsaved(a, vanished: vanished, error: error)
                if vanished {
                    self.stats.update { $0.sourceChangedDuringCopy += 1 }
                    self.stats.warning(SyncError(path: a.relPath, op: "verify", message: "source no longer exists (removed during the run); run again"))
                } else {
                    self.stats.update { if self.options.verify { $0.verifyFailed += 1 } }
                    let e = SyncError(path: a.relPath, op: "verify", message: "\(error)")
                    self.stats.error(e)
                    self.options.onError?(e)
                }
            }
            self.stats.update {
                $0.finalizeDone += 1
                $0.finalizeBytesDone += max(0, p.bytes - accounted)
            }
        }
    }
}

/// Lock-protected monotonically increasing index for the worker pool.
final class Counter {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int { lock.lock(); defer { lock.unlock() }; let v = value; value += 1; return v }
}
