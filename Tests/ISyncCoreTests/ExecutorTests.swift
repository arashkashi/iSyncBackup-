import XCTest
@testable import ISyncCore

/// Runs the real executor on small temporary trees.
final class ExecutorTests: XCTestCase {
    var root: String!
    var src: String { root + "/src" }
    var dst: String { root + "/dst" }

    override func setUpWithError() throws {
        root = NSTemporaryDirectory() + "isync-exec-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: src, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: dst, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(atPath: root)
        if exists(root) { chmodTool("-RN", root); try? FileManager.default.removeItem(atPath: root) }
    }

    func chmodTool(_ arguments: String...) {
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/chmod"); p.arguments = arguments
        do { try p.run(); p.waitUntilExit() } catch { XCTFail("\(error)") }
        XCTAssertEqual(p.terminationStatus, 0, "chmod \(arguments)")
    }

    func write(_ path: String, _ text: String) {
        let dir = (path as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: path, contents: Data(text.utf8))
    }

    func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: path) }

    func makePlan(delete: Bool = true) -> (Plan, Tree, Tree) {
        let scanner = Scanner(options: ScanOptions())
        let s = scanner.scan(root: src, foldKeys: true)
        let d = scanner.scan(root: dst, foldKeys: true)
        var o = PlanOptions()
        o.deleteExtraneous = delete
        return (Planner.plan(source: s, destination: d, options: o), s, d)
    }

    @discardableResult
    func run(_ plan: Plan, _ s: Tree, _ d: Tree, configure: (inout ExecOptions) -> Void = { _ in }) -> (Stats.Snapshot, Bool) {
        var o = ExecOptions()
        o.jobs = 2
        o.flushAtEnd = false
        configure(&o)
        let stats = Stats()
        let ex = Executor(plan: plan, source: s, destination: d, options: o, stats: stats, cancellation: Cancellation())
        let ok = ex.run()
        return (stats.snapshot, ok)
    }

    func testDeletionQuestionIsAskedOnlyAfterCopyingAndDeclineKeepsItems() throws {
        write(src + "/new.txt", "new content")
        write(dst + "/extra.txt", "extra")
        write(dst + "/old-dir/inner.txt", "inner")
        let (plan, s, d) = makePlan()
        XCTAssertEqual(plan.postDeletes.count, 3)

        var askedWhenNewFileExisted: Bool? = nil
        let (snap, ok) = run(plan, s, d) { o in
            o.confirmDeletions = {
                askedWhenNewFileExisted = self.exists(self.dst + "/new.txt")
                return false
            }
        }
        XCTAssertTrue(ok)
        XCTAssertEqual(askedWhenNewFileExisted, true, "the copy must be complete before the question is asked")
        XCTAssertTrue(exists(dst + "/extra.txt"))
        XCTAssertTrue(exists(dst + "/old-dir/inner.txt"))
        XCTAssertEqual(snap.deleted, 0)
        XCTAssertEqual(snap.deletesSkipped, 3)
        XCTAssertEqual(snap.actionsDone, snap.actionsTotal, "skipped deletions still count as handled")
        XCTAssertTrue(snap.errors.isEmpty)
    }

    func testApprovalDeletesExtraneousItemsChildrenFirst() throws {
        write(src + "/keep.txt", "k")
        write(dst + "/keep.txt", "k")
        write(dst + "/extra.txt", "extra")
        write(dst + "/old-dir/deep/inner.txt", "inner")
        let (plan, s, d) = makePlan()
        var asked = 0
        let (snap, ok) = run(plan, s, d) { o in o.confirmDeletions = { asked += 1; return true } }
        XCTAssertTrue(ok)
        XCTAssertEqual(asked, 1)
        XCTAssertFalse(exists(dst + "/extra.txt"))
        XCTAssertFalse(exists(dst + "/old-dir"))
        XCTAssertEqual(snap.deleted, 4)
        XCTAssertEqual(snap.deletesSkipped, 0)
        XCTAssertTrue(snap.errors.isEmpty)
    }

    func testNoQuestionWhenNothingToDeleteOrInDryRun() throws {
        write(src + "/a.txt", "a")
        let (plan1, s1, d1) = makePlan()
        var asked = 0
        run(plan1, s1, d1) { o in o.confirmDeletions = { asked += 1; return true } }
        XCTAssertEqual(asked, 0, "nothing extraneous, nothing to ask")

        write(dst + "/extra.txt", "x")
        let (plan2, s2, d2) = makePlan()
        let (snap, _) = run(plan2, s2, d2) { o in o.dryRun = true; o.confirmDeletions = { asked += 1; return true } }
        XCTAssertEqual(asked, 0, "dry run changes nothing, so there is nothing to confirm")
        XCTAssertTrue(exists(dst + "/extra.txt"))
        XCTAssertEqual(snap.deleted, 1, "dry run still reports what it would have deleted")
    }

    func testWithoutConfirmationHookDeletionsJustHappen() throws {
        write(dst + "/extra.txt", "x")
        let (plan, s, d) = makePlan()
        let (snap, _) = run(plan, s, d)
        XCTAssertFalse(exists(dst + "/extra.txt"))
        XCTAssertEqual(snap.deleted, 1)
    }

    /// Renamed in the source and unreadable there: what the backup has under the old name is the only good copy.
    func testNothingIsDeletedWhenACopyFailed() throws {
        write(src + "/photo-renamed", "precious")
        write(dst + "/photo", "precious")
        write(dst + "/old-dir/inner.txt", "inner")
        chmod(src + "/photo-renamed", 0)
        let (plan, s, d) = makePlan()
        var asked = 0
        let (snap, ok) = run(plan, s, d) { o in o.confirmDeletions = { asked += 1; return true } }
        XCTAssertTrue(ok)
        XCTAssertEqual(asked, 0, "nothing will be deleted, so there is nothing to ask")
        XCTAssertTrue(exists(dst + "/photo"))
        XCTAssertTrue(exists(dst + "/old-dir/inner.txt"))
        XCTAssertEqual(snap.deleted, 0)
        XCTAssertEqual(snap.deletesHeld, 3)
        XCTAssertEqual(snap.deletesSkipped, 0, "that is for a \"no\" from the user")
        XCTAssertEqual(snap.actionsDone, snap.actionsTotal)
        XCTAssertEqual(snap.errors.count, 1)

        chmod(src + "/photo-renamed", 0o644)
        let (plan2, s2, d2) = makePlan()
        let (snap2, _) = run(plan2, s2, d2)   // no question: as with --yes
        XCTAssertFalse(exists(dst + "/photo"), "once everything is backed up, the deletion happens")
        XCTAssertEqual(snap2.deletesHeld, 0)
        XCTAssertTrue(snap2.errors.isEmpty)
    }

    /// The drive with the renamed file was ejected during the run: only a warning, but the old copy must stay.
    func testOldCopyOfAFileThatVanishedDuringTheRunIsKept() throws {
        write(src + "/keep", "k")
        write(src + "/new-name", "precious")
        write(dst + "/old-name", "precious")
        var st = stat()
        XCTAssertEqual(lstat(src + "/new-name", &st), 0)
        var times = [st.st_mtimespec, st.st_mtimespec]
        XCTAssertEqual(utimensat(AT_FDCWD, dst + "/old-name", &times, 0), 0)
        let (plan, s, d) = makePlan()
        unlink(src + "/new-name")
        let (snap, ok) = run(plan, s, d)
        XCTAssertTrue(ok)
        XCTAssertTrue(exists(dst + "/old-name"))
        XCTAssertEqual(snap.deletesHeld, 1)
        XCTAssertTrue(snap.errors.isEmpty)
        XCTAssertEqual(snap.warnings.count, 1)
    }

    /// A renamed folder whose drive was ejected before it was read: what was in it is unknown, so
    /// anything due for deletion may be its old copy.
    func testNothingIsDeletedWhenAFolderVanishedDuringTheScan() throws {
        write(src + "/keep", "k")
        try FileManager.default.createDirectory(atPath: src + "/new-dir", withIntermediateDirectories: true)
        write(dst + "/old-dir/photo", "precious")
        let scanner = Scanner(options: ScanOptions())
        let s = scanner.scan(root: src, foldKeys: true), d = scanner.scan(root: dst, foldKeys: true)
        s.vanished.insert("new-dir")
        var o = PlanOptions()
        o.deleteExtraneous = true
        let (snap, ok) = run(Planner.plan(source: s, destination: d, options: o), s, d)
        XCTAssertTrue(ok)
        XCTAssertTrue(exists(dst + "/old-dir/photo"))
        XCTAssertEqual(snap.deletesHeld, 2)
        XCTAssertEqual(snap.deleted, 0)
    }

    /// Temporary files come and go in a folder that is in use; they must not stop every deletion.
    func testAnUnrelatedFileThatVanishedDoesNotHoldDeletions() throws {
        write(src + "/keep", "k")
        write(src + "/cache.tmp", "temporary data")
        write(dst + "/extra", "x")
        let (plan, s, d) = makePlan()
        unlink(src + "/cache.tmp")
        let (snap, _) = run(plan, s, d)
        XCTAssertFalse(exists(dst + "/extra"))
        XCTAssertEqual(snap.deleted, 1)
        XCTAssertEqual(snap.deletesHeld, 0)
    }

    func testSourceRemovedDuringRunIsAWarningNotAnError() throws {
        write(src + "/gone-dir/inner.txt", "x")
        write(src + "/gone-file.txt", "y")
        write(src + "/stays.txt", "z")
        let (plan, s, d) = makePlan()
        // Between scan and execution the source changes — like a build system cleaning its cache.
        try FileManager.default.removeItem(atPath: src + "/gone-dir")
        try FileManager.default.removeItem(atPath: src + "/gone-file.txt")
        let (snap, ok) = run(plan, s, d)
        XCTAssertTrue(ok)
        XCTAssertTrue(snap.errors.isEmpty, "vanished sources are not backup failures: \(snap.errors)")
        XCTAssertGreaterThanOrEqual(snap.warnings.count, 2)
        XCTAssertTrue(snap.warnings.allSatisfy { $0.message.contains("no longer exists") })
        XCTAssertTrue(exists(dst + "/stays.txt"), "the rest of the run still happens")
        XCTAssertEqual(snap.verified, 1)
    }

    func testUnreadableSourceIsStillAnError() throws {
        write(src + "/locked.txt", "secret")
        chmod(src + "/locked.txt", 0)
        defer { chmod(src + "/locked.txt", 0o644) }
        let (plan, s, d) = makePlan()
        let (snap, _) = run(plan, s, d)
        XCTAssertEqual(snap.errors.count, 1)
        XCTAssertTrue(snap.warnings.isEmpty)
    }

    func testCopiedFilesAreVerifiedAndStamped() throws {
        write(src + "/f.txt", "hello")
        chmod(src + "/f.txt", 0o640)
        let (plan, s, d) = makePlan()
        let (snap, ok) = run(plan, s, d)
        XCTAssertTrue(ok)
        XCTAssertEqual(snap.filesCopied, 1)
        XCTAssertEqual(snap.verified, 1)
        var a = stat(), b = stat()
        lstat(src + "/f.txt", &a); lstat(dst + "/f.txt", &b)
        XCTAssertEqual(a.st_mtimespec, b.st_mtimespec)
        XCTAssertEqual(b.st_mode & 0o7777, 0o640)
    }

    // MARK: locked and read-only items

    func flags(_ p: String) -> UInt32 { var st = stat(); lstat(p, &st); return st.st_flags }
    func mode(_ p: String) -> mode_t { var st = stat(); lstat(p, &st); return st.st_mode & 0o7777 }
    /// Runs the whole cycle and then expects a second plan to find nothing left to do.
    func syncAndExpectNothingLeft(file: StaticString = #filePath, line: UInt = #line) {
        let (p, s, d) = makePlan()
        let (snap, ok) = run(p, s, d)
        XCTAssertTrue(ok, file: file, line: line)
        XCTAssertEqual(snap.errors.map(\.description), [], file: file, line: line)
        let left = makePlan().0
        XCTAssertTrue(left.isEmpty, "left: \((left.fileActions + left.dirMeta).map { "\($0.relPath) \($0.reason)" })", file: file, line: line)
    }

    func testLockedItemsAreCopiedUpdatedAndUnlocked() {
        defer { for r in [src, dst] { for p in ["/locked", "/ld"] { lchflags(r + p, 0) } } }
        write(src + "/locked", "v1"); write(src + "/ld/f", "x")
        lchflags(src + "/locked", UInt32(UF_IMMUTABLE)); lchflags(src + "/ld", UInt32(UF_IMMUTABLE))
        syncAndExpectNothingLeft()
        XCTAssertEqual(flags(dst + "/locked") & UInt32(UF_IMMUTABLE), UInt32(UF_IMMUTABLE), "the lock is part of the backup")

        // A new file appears in the locked folder.
        lchflags(src + "/ld", 0); write(src + "/ld/new", "n"); lchflags(src + "/ld", UInt32(UF_IMMUTABLE))
        syncAndExpectNothingLeft()
        XCTAssertTrue(exists(dst + "/ld/new"))
        XCTAssertEqual(flags(dst + "/ld") & UInt32(UF_IMMUTABLE), UInt32(UF_IMMUTABLE), "locked again afterwards")

        lchflags(src + "/locked", 0); lchflags(src + "/ld", 0)
        syncAndExpectNothingLeft()
        XCTAssertEqual(flags(dst + "/locked"), 0)
    }

    func testReadOnlyFoldersGainAndLoseItems() {
        defer { for r in [src, dst] { chmod(r + "/ro", 0o755) } }
        write(src + "/ro/a", "a"); write(src + "/ro/b", "b"); chmod(src + "/ro", 0o555)
        syncAndExpectNothingLeft()
        chmod(src + "/ro", 0o755)
        write(src + "/ro/c", "c"); write(src + "/ro/sub/d", "d"); unlink(src + "/ro/a")
        symlink("b", src + "/ro/link")
        chmod(src + "/ro", 0o555)
        syncAndExpectNothingLeft()
        XCTAssertTrue(exists(dst + "/ro/c") && exists(dst + "/ro/sub/d") && !exists(dst + "/ro/a"))
        XCTAssertEqual(mode(dst + "/ro"), 0o555, "read-only again afterwards")
    }

    // MARK: deleting folders that hold things the scan left out

    func testHousekeepingFilesDoNotKeepADeletedFolderAlive() {
        write(dst + "/gone/x", "x"); write(dst + "/gone/.DS_Store", "ds"); write(dst + "/gone/.isync-tmp-abc", "t")
        let scanner = Scanner(options: ScanOptions(excludes: IgnoreRules(patterns: IgnoreRules.internalPatterns + IgnoreRules.defaultPatterns)))
        let s = scanner.scan(root: src, foldKeys: true), d = scanner.scan(root: dst, foldKeys: true)
        var o = PlanOptions(); o.deleteExtraneous = true
        let (snap, _) = run(Planner.plan(source: s, destination: d, options: o), s, d)
        XCTAssertTrue(snap.errors.isEmpty)
        XCTAssertFalse(exists(dst + "/gone"))
    }

    func testExcludedItemsInADeletedFolderAreKeptAndAreNotAnError() {
        write(dst + "/gone/deep/x", "x"); write(dst + "/gone/deep/keep.me", "precious")
        let scanner = Scanner(options: ScanOptions(excludes: IgnoreRules(patterns: ["*.me"])))
        let s = scanner.scan(root: src, foldKeys: true), d = scanner.scan(root: dst, foldKeys: true)
        var o = PlanOptions(); o.deleteExtraneous = true
        let (snap, _) = run(Planner.plan(source: s, destination: d, options: o), s, d)
        XCTAssertTrue(snap.errors.isEmpty)
        XCTAssertEqual(snap.deleted, 1)
        XCTAssertEqual(snap.keptForExcluded, 2, "deep and gone")
        XCTAssertTrue(exists(dst + "/gone/deep/keep.me"))
    }

    // MARK: a drive disappears

    func testASideDisappearingStopsTheRunAndIsNotMistakenForDeletedFiles() {
        for side in ["src", "dst"] {
            for i in 0..<20 { write(src + "/\(side)\(i)", "data \(i)") }
            let (p, s, d) = makePlan()
            let path = root + "/" + side, moved = path + "-unplugged"
            let (snap, ok) = run(p, s, d) { o in
                o.jobs = 1
                var n = 0
                o.onAction = { _, _ in n += 1; if n == 5 { rename(path, moved) } }
            }
            XCTAssertFalse(ok)
            XCTAssertEqual(snap.errors.count, 1, "one clear error, not one per remaining file")
            XCTAssertNotNil(snap.stoppedBecause)
            XCTAssertTrue(snap.warnings.isEmpty, "\(side): not 'removed during the run'")
            rename(moved, path)
        }
    }

    func testManyWorkersOpeningTheSameReadOnlyFolderDoNotTripOverEachOther() {
        for round in 0..<6 {
            let name = "/shared\(round)", locked = round % 2 == 1
            defer { for r in [src, dst] { lchflags(r + name, 0); chmod(r + name, 0o755) } }
            for r in [src, dst] { try? FileManager.default.createDirectory(atPath: r + name, withIntermediateDirectories: true) }
            for i in 0..<300 { FileManager.default.createFile(atPath: "\(src)\(name)/f\(i)", contents: Data("x".utf8)) }
            for r in [src, dst] { if locked { lchflags(r + name, UInt32(UF_IMMUTABLE)) } else { chmod(r + name, 0o555) } }
            let (p, s, d) = makePlan()
            let (snap, _) = run(p, s, d) { $0.jobs = 8; $0.fsync = false }
            XCTAssertEqual(snap.errors.count, 0, "round \(round): \(snap.errors.first?.description ?? "")")
            XCTAssertEqual(snap.verified, 300)
        }
    }

    func testDestinationDisappearingWhileDeletingIsNotASuccess() {
        for i in 0..<10 { write(dst + "/extra\(i)", "x") }
        let (p, s, d) = makePlan()
        let moved = dst + "-unplugged"
        defer { rename(moved, dst) }
        let (snap, ok) = run(p, s, d) { o in
            var n = 0
            o.onAction = { _, _ in n += 1; if n == 3 { rename(self.dst, moved) } }
        }
        XCTAssertFalse(ok, "unlink of a missing file counts as done, so only a final look notices")
        XCTAssertNotNil(snap.stoppedBecause)
    }

    /// Tags, extended attributes and ACLs can change without touching size or mtime, so the full
    /// audit has to look at them itself.
    func testAuditBringsOverAttributesThatChangedWithoutTheDate() throws {
        write(src + "/f", "same"); write(src + "/dir/sub/g", "same"); write(src + "/removed", "same")
        try FileManager.default.createDirectory(atPath: src + "/empty", withIntermediateDirectories: true)
        func set(_ path: String, _ name: String, _ value: String) { setxattr(path, name, value, value.utf8.count, 0, 0) }
        func get(_ path: String, _ name: String) -> String? {
            var buf = [UInt8](repeating: 0, count: 100)
            let n = getxattr(path, name, &buf, 100, 0, 0)
            return n < 0 ? nil : String(decoding: buf[..<n], as: UTF8.self)
        }
        set(src + "/removed", "user.old", "x")
        func sync(_ compare: CompareMode, dryRun: Bool = false) -> Stats.Snapshot {
            let (_, s, d) = makePlan()
            var o = PlanOptions(); o.compare = compare
            let (snap, ok) = run(Planner.plan(source: s, destination: d, options: o), s, d) { $0.dryRun = dryRun }
            XCTAssertTrue(ok); XCTAssertTrue(snap.errors.isEmpty, "\(snap.errors)")
            return snap
        }
        _ = sync(.quick)
        XCTAssertEqual(get(dst + "/removed", "user.old"), "x")

        for p in ["/f", "/dir", "/empty"] { set(src + p, "user.tag", "red") }
        removexattr(src + "/removed", "user.old", 0)
        let acl = Process(); acl.executableURL = URL(fileURLWithPath: "/bin/chmod")
        acl.arguments = ["+a", "everyone deny delete", src + "/dir/sub/g"]; try acl.run(); acl.waitUntilExit()
        defer {   // or the test folder cannot be removed
            let clear = Process(); clear.executableURL = acl.executableURL
            clear.arguments = ["-N", src + "/dir/sub/g", dst + "/dir/sub/g"]; try? clear.run(); clear.waitUntilExit()
        }

        let dry = sync(.hash, dryRun: true)
        XCTAssertEqual(dry.metaUpdated, 3); XCTAssertEqual(dry.dirMetaSet, 2)
        XCTAssertNil(get(dst + "/f", "user.tag"), "a dry run changes nothing")

        let real = sync(.hash)
        XCTAssertEqual(real.metaUpdated, 3); XCTAssertEqual(real.dirMetaSet, 2)
        for p in ["/f", "/dir", "/empty"] { XCTAssertEqual(get(dst + p, "user.tag"), "red", p) }
        XCTAssertNil(get(dst + "/removed", "user.old"))
        XCTAssertTrue(FileOps.sameAttributes(src + "/dir/sub/g", dst + "/dir/sub/g"))

        let again = sync(.hash)
        XCTAssertEqual(again.metaUpdated, 0); XCTAssertEqual(again.dirMetaSet, 0)
    }

    func testAFileReplacedSinceTheScanIsNotDeleted() {
        write(src + "/keep", "k"); write(dst + "/gone", "old")
        let (p, s, d) = makePlan()
        write(dst + "/new", "saved meanwhile"); rename(dst + "/new", dst + "/gone")
        let (stats, _) = run(p, s, d)
        XCTAssertTrue(exists(dst + "/gone"))
        XCTAssertEqual(stats.deleted, 0)
        XCTAssertEqual(stats.errors.count, 1)
    }

    func testLinkTargetsThatAreNotValidTextAreCopiedExactly() {
        let raw: [UInt8] = Array("caf".utf8) + [0xe9]
        _ = (raw + [0]).withUnsafeBytes { symlink($0.baseAddress!.assumingMemoryBound(to: CChar.self), src + "/l") }
        let (p, s, d) = makePlan(); run(p, s, d)
        XCTAssertEqual(Scanner(options: ScanOptions()).scan(root: dst, foldKeys: true)["l"]?.linkTarget?.bytes, raw)
        XCTAssertTrue({ makePlan().0.isEmpty }())
    }

    func testARespellNeverReplacesAnotherItem() throws {
        write(dst + "/one", "1"); write(dst + "/two", "2")
        XCTAssertThrowsError(try FileOps.respell(dst + "/one", as: dst + "/two"))
        XCTAssertEqual(try String(contentsOfFile: dst + "/two", encoding: .utf8), "2")
        XCTAssertTrue(exists(dst + "/one"))
    }

    func testRespellInsideLockedAndReadOnlyFolders() {
        defer { for r in [src, dst] { for p in ["/Locked", "/ro", "/ro/In"] { lchflags(r + p, 0); chmod(r + p, 0o755) } } }
        write(src + "/locked/a", "a"); write(src + "/ro/in/b", "b")
        syncAndExpectNothingLeft()
        rename(src + "/locked/a", src + "/locked/A"); rename(src + "/locked", src + "/Locked")
        rename(src + "/ro/in/b", src + "/ro/in/B"); rename(src + "/ro/in", src + "/ro/In")
        lchflags(src + "/Locked", UInt32(UF_IMMUTABLE)); lchflags(dst + "/locked", UInt32(UF_IMMUTABLE))
        chmod(src + "/ro/In", 0o555); chmod(src + "/ro", 0o555); chmod(dst + "/ro/in", 0o555); chmod(dst + "/ro", 0o555)
        syncAndExpectNothingLeft()
        XCTAssertEqual(Set((try? FileManager.default.subpathsOfDirectory(atPath: dst)) ?? []), ["Locked", "Locked/A", "ro", "ro/In", "ro/In/B"])
        XCTAssertEqual(flags(dst + "/Locked") & UInt32(UF_IMMUTABLE), UInt32(UF_IMMUTABLE))
    }

    // MARK: access lists that forbid changes

    /// Syncs, expects no errors, nothing left to do, and the source's access list on every item.
    private func syncAndCompareAccessLists(_ step: String) {
        let (p, s, d) = makePlan()
        let (snap, ok) = run(p, s, d)
        XCTAssertTrue(ok); XCTAssertEqual(snap.errors.map(\.description), [], step)
        let again = makePlan().0
        XCTAssertTrue(again.isEmpty, "\(step): left to do: \((again.renames + again.preDeletes + again.fileActions + again.postDeletes + again.dirMeta).map { "\($0.kind) \($0.relPath) \($0.reason)" })")
        let all = (try? FileManager.default.subpathsOfDirectory(atPath: src)) ?? []
        XCTAssertEqual(Set(all), Set((try? FileManager.default.subpathsOfDirectory(atPath: dst)) ?? []), step)
        for i in all { XCTAssertTrue(FileOps.sameAttributes(src + "/" + i, dst + "/" + i), "\(step): attributes of \(i)") }
    }

    func testAccessListsThatForbidChangesDoNotBlockTheBackup() {
        let noDelete = "everyone deny delete"
        let closed = "everyone deny add_file,add_subdirectory,delete_child,writeattr,writeextattr"
        let sealed = "everyone deny delete,writeattr,writeextattr,writesecurity"
        write(src + "/f", "1"); write(src + "/docs/x", "1"); write(src + "/gone/y", "1"); write(src + "/ro/z", "1"); write(src + "/ro/old", "1")
        write(src + "/both", "1"); symlink("f", src + "/link")
        for p in ["/f", "/docs", "/docs/x", "/gone", "/gone/y"] { chmodTool("+a", noDelete, src + p) }
        chmodTool("+a", sealed, src + "/ro/z"); chmodTool("+a", closed, src + "/ro")
        chmodTool("+a", sealed, src + "/both"); lchflags(src + "/both", UInt32(UF_IMMUTABLE))
        defer { for r in [src, dst] { lchflags(r + "/both", 0) } }
        syncAndCompareAccessLists("first copy")

        // New contents, new and removed items, another spelling, other permissions.
        for p in ["/f", "/docs/x", "/ro/z"] {
            let h = FileHandle(forWritingAtPath: src + p)!; h.write(Data("longer".utf8)); h.closeFile()
        }
        chmodTool("-N", src + "/ro"); chmodTool("-RN", src + "/gone")
        write(src + "/ro/new", "n"); unlink(src + "/ro/old"); chmodTool("+a", closed, src + "/ro")
        try? FileManager.default.removeItem(atPath: src + "/gone")
        chmodTool("-N", src + "/docs"); rename(src + "/docs", src + "/Docs"); chmodTool("+a", noDelete, src + "/Docs")
        lchflags(src + "/both", 0); chmod(src + "/both", 0o600); lchflags(src + "/both", UInt32(UF_IMMUTABLE))
        syncAndCompareAccessLists("changes")
        XCTAssertEqual(flags(dst + "/both") & UInt32(UF_IMMUTABLE), UInt32(UF_IMMUTABLE))
    }

    func testInheritedAccessListsLeaveNoTempFiles() {
        write(src + "/in/a", "1"); write(src + "/in/sub/b", "1")
        for p in ["/in", "/in/sub"] { chmodTool("+a", "everyone deny delete,delete_child,file_inherit,directory_inherit", src + p) }
        syncAndCompareAccessLists("first copy")
        // (Made with plain calls: FileManager's own temp files could not be renamed in there.)
        mkdir(src + "/in/sub/deep", 0o755)
        for p in ["/in/new", "/in/sub/deep/c"] { close(open(src + p, O_CREAT | O_WRONLY, 0o644)) }
        XCTAssertTrue(lister(src + "/in/new").contains("inherited"))
        for p in ["/in/a", "/in/sub/b"] { let h = FileHandle(forWritingAtPath: src + p)!; h.write(Data("longer".utf8)); h.closeFile() }
        syncAndCompareAccessLists("changes")
    }

    func testAccessListStaysWhenLiftingItDidNotHelp() {
        write(dst + "/d/f", "x"); chmodTool("+a", "everyone deny delete", dst + "/d")
        let before = lister(dst + "/d")
        let (_, _, d) = makePlan()
        XCTAssertThrowsError(try FileOps.remove(d["d"]!, at: dst + "/d"), "not empty")
        XCTAssertEqual(lister(dst + "/d"), before); XCTAssertTrue(before.contains("deny delete"))
    }

    /// If the run is cut off after a folder was opened, a quick run must still see that it needs work.
    func testFolderOpenedForWritingIsRepairedByTheNextRun() {
        write(src + "/d/f", "x"); chmodTool("+a", "everyone deny add_file", src + "/d")
        syncAndCompareAccessLists("first copy")
        XCTAssertTrue(FileOps.makeWritable(directory: dst + "/d"))
        XCTAssertFalse(FileOps.sameAttributes(src + "/d", dst + "/d"))
        syncAndCompareAccessLists("next run")
    }

    private func lister(_ path: String) -> String {
        let p = Process(), out = Pipe(); p.executableURL = URL(fileURLWithPath: "/bin/ls"); p.arguments = ["-lde", path]
        p.standardOutput = out; try? p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: a file that became a pipe after the scan

    func testSourceFileReplacedByAPipeDoesNotHangTheRun() {
        write(src + "/new", "new"); write(src + "/changed", "1"); write(dst + "/changed", "2")
        let (p, s, d) = makePlan()
        for n in ["/new", "/changed"] { unlink(src + n); XCTAssertEqual(mkfifo(src + n, 0o600), 0) }
        let finished = expectation(description: "the run ends")
        DispatchQueue.global().async {
            let (snap, _) = self.run(p, s, d)
            XCTAssertEqual(snap.errors.count, 2)
            finished.fulfill()
        }
        wait(for: [finished], timeout: 10)
        XCTAssertTrue(exists(dst + "/changed")); XCTAssertFalse(exists(dst + "/new"))
    }
}
