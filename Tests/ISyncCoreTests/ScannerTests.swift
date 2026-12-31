import XCTest
@testable import ISyncCore

/// The bulk (`getattrlistbulk`) and portable (`readdir` + `fstatat`) read paths must produce
/// byte-identical trees. If they ever diverge, a "faster" scan would silently change what gets
/// copied — so this is the test that guards the optimisation.
final class ScannerTests: XCTestCase {
    var root: String!

    override func setUpWithError() throws {
        root = NSTemporaryDirectory() + "isync-scan-" + UUID().uuidString
        let fm = FileManager.default
        // A tree with every awkward case the scanner must classify.
        try fm.createDirectory(atPath: root + "/a/b/c", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: root + "/empty", withIntermediateDirectories: true)
        try Data("hello".utf8).write(to: URL(fileURLWithPath: root + "/a/file.txt"))
        try Data().write(to: URL(fileURLWithPath: root + "/a/zero.bin"))
        try Data(repeating: 7, count: 300_000).write(to: URL(fileURLWithPath: root + "/a/b/big.bin"))
        try Data("ü🙂".utf8).write(to: URL(fileURLWithPath: root + "/a/ünïcödé 🙂.txt"))
        try fm.createSymbolicLink(atPath: root + "/a/link", withDestinationPath: "file.txt")
        try fm.createSymbolicLink(atPath: root + "/a/dangling", withDestinationPath: "/nope/nothing")
        chmod(root + "/a/file.txt", 0o640)
        chmod(root + "/a/b", 0o700)
        var t = [timespec(tv_sec: 1_600_000_000, tv_nsec: 123_456_789),
                 timespec(tv_sec: 1_600_000_000, tv_nsec: 123_456_789)]
        utimensat(AT_FDCWD, root + "/a/file.txt", &t, 0)
        _ = "x".withCString { setxattr(root + "/a/file.txt", "com.example.tag", $0, 1, 0, 0) }
        lchflags(root + "/a/zero.bin", UInt32(UF_HIDDEN))
        mkfifo(root + "/a/fifo", 0o644)
    }

    override func tearDownWithError() throws {
        lchflags(root + "/a/zero.bin", 0)
        try? FileManager.default.removeItem(atPath: root)
    }

    /// Canonical form of a whole tree, for comparison.
    func describe(_ tree: Tree) -> [String] {
        tree.entries.values.map { e in
            "\(e.relPath)|\(e.kind.rawValue)|\(e.size)|\(e.mtime.tv_sec).\(e.mtime.tv_nsec)|\(String(e.mode, radix: 8))|\(e.flags)|\(e.ino)|\(e.linkTarget?.bytes ?? [])"
        }.sorted()
    }

    func scan(bulk: Bool, jobs: Int = 1, options: ScanOptions = ScanOptions()) -> Tree {
        // The scanner reads ISYNC_NO_BULK at init time.
        if bulk { unsetenv("ISYNC_NO_BULK") } else { setenv("ISYNC_NO_BULK", "1", 1) }
        defer { unsetenv("ISYNC_NO_BULK") }
        var o = options
        o.jobs = jobs
        return Scanner(options: o).scan(root: root, foldKeys: true)
    }

    /// Builds a wide, deep tree so parallel workers genuinely interleave.
    func makeWideTree() throws {
        let fm = FileManager.default
        for i in 0..<12 {
            for j in 0..<6 {
                let d = root + "/wide/d\(i)/s\(j)"
                try fm.createDirectory(atPath: d, withIntermediateDirectories: true)
                for k in 0..<10 {
                    try Data(repeating: UInt8(k), count: k * 11).write(to: URL(fileURLWithPath: d + "/f\(k).bin"))
                }
                try fm.createSymbolicLink(atPath: d + "/l", withDestinationPath: "f1.bin")
            }
        }
    }

    func testBothReadPathsProduceIdenticalTrees() {
        let fast = scan(bulk: true)
        let slow = scan(bulk: false)
        XCTAssertEqual(fast.count, slow.count, "entry counts differ")
        XCTAssertEqual(describe(fast), describe(slow), "the bulk path and the portable path disagree")
        XCTAssertTrue(fast.errors.isEmpty && slow.errors.isEmpty)
    }

    /// Every Mac has other volumes mounted in these two folders. (Listed, not walked.)
    func testMountPointsAreDescribedByTheMountedVolume() throws {
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: BulkDirectory.bufferSize, alignment: 8)
        defer { buffer.deallocate() }
        var mountPoints = 0
        for folder in ["/", "/System/Volumes"] {
            let fd = open(folder, O_RDONLY); defer { close(fd) }
            var top = stat(); fstat(fd, &top)
            for e in try XCTUnwrap(BulkDirectory.list(fd: fd, buffer: buffer)) {
                var st = stat()
                guard fstatat(fd, e.name, &st, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
                XCTAssertEqual(e.dev, st.st_dev, folder + " " + e.name)
                guard st.st_dev != top.st_dev else { continue }
                XCTAssertEqual(e.ino, st.st_ino, folder + " " + e.name)
                mountPoints += 1
            }
        }
        XCTAssertGreaterThan(mountPoints, 0)
    }

    func testIdenticalWithExclusionsAndSkips() {
        var o = ScanOptions()
        var rules = IgnoreRules()
        rules.add("*.bin")
        rules.add("empty/")
        o.excludes = rules
        o.skipRelPaths = ["a/b/c"]
        let fast = scan(bulk: true, options: o)
        let slow = scan(bulk: false, options: o)
        XCTAssertEqual(describe(fast), describe(slow))
        XCTAssertEqual(fast.excludedCount, slow.excludedCount)
        XCTAssertNil(fast["a/zero.bin"])
        XCTAssertNil(fast["empty"])
        XCTAssertNil(fast["a/b/c"])
    }

    func testClassifiesEveryKindTheSameWay() {
        let t = scan(bulk: true)
        XCTAssertEqual(t["a"]?.kind, .directory)
        XCTAssertEqual(t["a/file.txt"]?.kind, .file)
        XCTAssertEqual(t["a/file.txt"]?.size, 5)
        XCTAssertEqual(t["a/file.txt"]?.mode, 0o640)
        XCTAssertEqual(t["a/file.txt"]?.mtime.tv_sec, 1_600_000_000)
        XCTAssertEqual(t["a/file.txt"]?.mtime.tv_nsec, 123_456_789, "nanosecond precision must survive")
        XCTAssertEqual(t["a/zero.bin"]?.size, 0)
        XCTAssertEqual(t["a/zero.bin"]?.flags, UInt32(UF_HIDDEN))
        XCTAssertEqual(t["a/b/big.bin"]?.size, 300_000)
        XCTAssertEqual(t["a/link"]?.kind, .symlink)
        XCTAssertEqual(t["a/link"]?.linkTarget, "file.txt")
        XCTAssertEqual(t["a/dangling"]?.linkTarget, "/nope/nothing")
        XCTAssertEqual(t["a/fifo"]?.kind, .other)
        XCTAssertEqual(t["a/ünïcödé 🙂.txt"]?.kind, .file)
        XCTAssertEqual(t["a/b"]?.mode, 0o700)
    }

    func testSerialAndParallelScansAreIdentical() throws {
        try makeWideTree()
        let serial = scan(bulk: true, jobs: 1)
        let reference = describe(serial)
        XCTAssertGreaterThan(serial.count, 800, "tree must be big enough for workers to interleave")
        for jobs in [2, 4, 8, 16] {
            let parallel = scan(bulk: true, jobs: jobs)
            XCTAssertEqual(parallel.count, serial.count, "entry count differs at jobs=\(jobs)")
            XCTAssertEqual(describe(parallel), reference, "parallel scan differs from serial at jobs=\(jobs)")
            XCTAssertEqual(parallel.excludedCount, serial.excludedCount, "excluded count differs at jobs=\(jobs)")
            XCTAssertTrue(parallel.errors.isEmpty)
        }
    }

    func testSerialAndParallelAgreeOnThePortablePathToo() throws {
        try makeWideTree()
        XCTAssertEqual(describe(scan(bulk: false, jobs: 8)), describe(scan(bulk: false, jobs: 1)))
        // And across both dimensions at once.
        XCTAssertEqual(describe(scan(bulk: false, jobs: 8)), describe(scan(bulk: true, jobs: 1)))
    }

    func testParallelScanRespectsExclusions() throws {
        try makeWideTree()
        var o = ScanOptions()
        var rules = IgnoreRules()
        rules.add("*.bin")
        o.excludes = rules
        o.skipRelPaths = ["wide/d3"]
        XCTAssertEqual(describe(scan(bulk: true, jobs: 8, options: o)),
                       describe(scan(bulk: true, jobs: 1, options: o)))
        XCTAssertNil(scan(bulk: true, jobs: 8, options: o)["wide/d3"])
    }

    func testParallelScanTerminatesOnAnEmptyAndOnADeepTree() throws {
        // A chain with one directory per level: only ever one unit of work available, so workers
        // must block and wake correctly rather than exiting early.
        var deep = root + "/chain"
        for _ in 0..<40 { deep += "/x"; }
        try FileManager.default.createDirectory(atPath: deep, withIntermediateDirectories: true)
        try Data("end".utf8).write(to: URL(fileURLWithPath: deep + "/leaf.txt"))
        XCTAssertEqual(describe(scan(bulk: true, jobs: 8)), describe(scan(bulk: true, jobs: 1)))
        XCTAssertNotNil(scan(bulk: true, jobs: 8)["chain" + String(repeating: "/x", count: 40) + "/leaf.txt"])
    }

    func testPlansAreIdenticalWhicheverPathScanned() {
        // The real guarantee: the same source and destination produce the same plan either way.
        let dst = NSTemporaryDirectory() + "isync-scan-dst-" + UUID().uuidString
        try? FileManager.default.createDirectory(atPath: dst, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dst) }

        func plan(bulk: Bool) -> (Int, Int, Int, Int64) {
            if bulk { unsetenv("ISYNC_NO_BULK") } else { setenv("ISYNC_NO_BULK", "1", 1) }
            defer { unsetenv("ISYNC_NO_BULK") }
            let sc = Scanner(options: ScanOptions())
            let s = sc.scan(root: root, foldKeys: true)
            let d = Scanner(options: ScanOptions()).scan(root: dst, foldKeys: true)
            var o = PlanOptions()
            o.deleteExtraneous = true
            let p = Planner.plan(source: s, destination: d, options: o)
            return (p.fileActions.count, p.mkdirs.count, p.totalActions, p.workBytesTotal)
        }
        XCTAssertEqual("\(plan(bulk: true))", "\(plan(bulk: false))")
    }

    // MARK: nothing may be missed silently

    func testFastPathGivingUpHalfWayLosesNoEntries() throws {
        let big = root + "/many"
        try FileManager.default.createDirectory(atPath: big, withIntermediateDirectories: true)
        for i in 0..<3000 { FileManager.default.createFile(atPath: "\(big)/file-with-a-rather-long-name-\(i)", contents: nil) }
        let scanner = Scanner(options: ScanOptions())
        scanner.bulkList = { fd, buffer in
            // Consume one batch, as a real failure in a later batch would have, then give up.
            var attrs = attrlist()
            attrs.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
            attrs.commonattr = BulkDirectory.wantCommon
            _ = getattrlistbulk(fd, &attrs, buffer, BulkDirectory.bufferSize, 0)
            return nil
        }
        let tree = scanner.scan(root: big, foldKeys: true)
        XCTAssertEqual(tree.count, 3000)
        XCTAssertTrue(tree.errors.isEmpty)
    }

    func testNamesThatDifferOnlyInCaseAreAnErrorNotASilentLoss() {
        func entry(_ p: String) -> Entry {
            Entry(relPath: p, kind: .file, size: 1, mtime: timespec(), mode: 0o644, flags: 0, dev: 1, ino: 1, nlink: 1, linkTarget: nil)
        }
        for order in [["Foo", "foo"], ["foo", "Foo"]] {
            let t = Tree(root: "/x", foldKeys: true, fsType: "apfs", rootDev: 1)
            for p in order { t.merge(entry(p), key: t.key(p)) }
            XCTAssertEqual(t.errors.count, 1)
            XCTAssertEqual(t["foo"]?.relPath, "Foo", "the same one is kept whatever the order")
        }
        let t = Tree(root: "/x", foldKeys: true, fsType: "apfs", rootDev: 1)
        for _ in 0..<2 { t.merge(entry("same"), key: "same") }
        XCTAssertTrue(t.errors.isEmpty, "a directory changing while read may return one name twice")
    }

    func testAccentsSpelledTwoWaysAreNotASilentLoss() {
        let t = Tree(root: "/x", foldKeys: false, fsType: "nfs", rootDev: 1)
        for p in ["\u{e9}", "e\u{301}"] {
            t.merge(Entry(relPath: p, kind: .file, size: 1, mtime: timespec(), mode: 0o644, flags: 0, dev: 1, ino: 1, nlink: 1, linkTarget: nil), key: t.key(p))
        }
        XCTAssertEqual(t.errors.count, 1)
    }

    func testRootDisappearingDuringTheScanIsAnError() {
        let moved = root + "-moved"
        defer { rename(moved, root) }
        let scanner = Scanner(options: ScanOptions(), progress: { _, dir in if dir.isEmpty { rename(self.root, moved) } })
        let tree = scanner.scan(root: root, foldKeys: true)
        XCTAssertFalse(tree.rootIsPresent)
        XCTAssertTrue(tree.errors.contains { $0.message.contains("disappeared") })
    }

    /// A drive mounted inside the source and ejected mid-scan, or a folder renamed just then, reads
    /// as gone. Its backup must not be deleted because of that.
    func testFolderThatDisappearsDuringTheScanKeepsItsBackup() throws {
        let fm = FileManager.default
        let src = root + "/v-src", dst = root + "/v-dst"
        for r in [src, dst] {
            try fm.createDirectory(atPath: r + "/drive/inner", withIntermediateDirectories: true)
            try Data("photo".utf8).write(to: URL(fileURLWithPath: r + "/drive/inner/photo"))
        }
        try Data("old".utf8).write(to: URL(fileURLWithPath: dst + "/really-gone"))
        let scanner = Scanner(options: ScanOptions(), progress: { _, dir in if dir == "drive" { rename(src + "/drive/inner", self.root + "/away") } })
        let s = scanner.scan(root: src, foldKeys: true)
        let d = Scanner(options: ScanOptions()).scan(root: dst, foldKeys: true)
        var o = PlanOptions()
        o.deleteExtraneous = true
        let plan = Planner.plan(source: s, destination: d, options: o)
        XCTAssertEqual(plan.postDeletes.map { $0.relPath }, ["really-gone"])
        XCTAssertEqual(s.vanished, ["drive/inner"], "and it is reported, never passed over in silence")
    }

    /// Ejected after its folder was listed: the mount point is still there and simply reads as empty.
    func testDriveEjectedDuringTheScanIsNotAnEmptyFolder() throws {
        func hdiutil(_ args: String...) throws -> Bool {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
            p.arguments = args
            p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
            try p.run(); p.waitUntilExit()
            return p.terminationStatus == 0
        }
        let src = root + "/m-src", mount = src + "/drive", image = root + "/m.dmg"
        try FileManager.default.createDirectory(atPath: mount, withIntermediateDirectories: true)
        guard try hdiutil("create", "-size", "5m", "-fs", "HFS+", "-volname", "isync-eject", image),
              try hdiutil("attach", image, "-mountpoint", mount, "-nobrowse") else { throw XCTSkip("no disk image") }
        var ejected = false
        defer { if !ejected { _ = try? hdiutil("detach", mount, "-force") } }
        try Data("photo".utf8).write(to: URL(fileURLWithPath: mount + "/photo"))
        let scanner = Scanner(options: ScanOptions(), progress: { _, dir in
            if dir.isEmpty && !ejected { ejected = (try? hdiutil("detach", mount, "-force")) ?? false }
        })
        let tree = scanner.scan(root: src, foldKeys: true)
        XCTAssertTrue(ejected)
        XCTAssertEqual(tree.vanished, ["drive"])
    }

    func testFoldersThatVanishAreAllReportedByParallelWorkers() throws {
        let src = root + "/p-src"
        for i in 0..<20 { try FileManager.default.createDirectory(atPath: "\(src)/Dir\(i)", withIntermediateDirectories: true) }
        let once = NSLock()
        var gone = false
        let scanner = Scanner(options: ScanOptions(jobs: 4), progress: { _, dir in
            once.lock(); defer { once.unlock() }
            if dir.isEmpty && !gone { gone = true; for i in 0..<20 { rmdir("\(src)/Dir\(i)") } }
        })
        XCTAssertEqual(scanner.scan(root: src, foldKeys: true).vanished.count, 20)
    }

    func testPlainPatternsMatchLikeGlobs() {
        for (p, name, hit) in [(".DS_Store", ".DS_Store", true), (".DS_Store", "x.DS_Store", false), ("a", "A", false),
                               ("a?c", "abc", true), ("[ab]", "b", true), ("a\\*", "a*", true), ("a\\*", "ab", false)] {
            XCTAssertEqual(IgnoreRules(patterns: [p]).matches(relPath: "d/" + name, name: name, isDirectory: false), hit, "\(p) vs \(name)")
        }
        XCTAssertTrue(IgnoreRules(patterns: ["/d/x"]).matches(relPath: "d/x", name: "x", isDirectory: false))
    }
}
