import XCTest
@testable import ISyncCore

final class PlannerTests: XCTestCase {
    // MARK: fixtures

    func ts(_ sec: Int, _ nsec: Int = 0) -> timespec { timespec(tv_sec: sec, tv_nsec: nsec) }

    func file(_ path: String, size: Int64 = 10, mtime: timespec? = nil, mode: mode_t = 0o644, flags: UInt32 = 0) -> Entry {
        Entry(relPath: path, kind: .file, size: size, mtime: mtime ?? ts(1_000_000), mode: mode, flags: flags,
              dev: 1, ino: 1, nlink: 1, linkTarget: nil)
    }
    func dir(_ path: String, mtime: timespec? = nil, mode: mode_t = 0o755) -> Entry {
        Entry(relPath: path, kind: .directory, size: 0, mtime: mtime ?? ts(1_000_000), mode: mode, flags: 0,
              dev: 1, ino: 1, nlink: 2, linkTarget: nil)
    }
    func link(_ path: String, to target: String) -> Entry {
        Entry(relPath: path, kind: .symlink, size: 0, mtime: ts(1_000_000), mode: 0o755, flags: 0,
              dev: 1, ino: 1, nlink: 1, linkTarget: LinkTarget(stringLiteral: target))
    }
    func tree(_ entries: [Entry], fold: Bool = false) -> Tree {
        let t = Tree(root: "/x", foldKeys: fold, fsType: "apfs", rootDev: 1)
        for e in entries { t.insert(e) }
        return t
    }
    func plan(_ src: [Entry], _ dst: [Entry], fold: Bool = false, configure: (inout PlanOptions) -> Void = { _ in }) -> Plan {
        var o = PlanOptions()
        configure(&o)
        return Planner.plan(source: tree(src, fold: fold), destination: tree(dst, fold: fold), options: o)
    }
    func kinds(_ actions: [Action]) -> [String: ActionKind] {
        Dictionary(uniqueKeysWithValues: actions.map { ($0.relPath, $0.kind) })
    }

    // MARK: tests

    func testIdenticalTreesProduceNoActions() {
        let entries = [dir("d"), file("d/a"), link("d/l", to: "a")]
        let p = plan(entries, entries)
        XCTAssertTrue(p.isEmpty)
        XCTAssertEqual(p.unchangedFiles, 1)
        XCTAssertEqual(p.unchangedDirs, 1)
        XCTAssertEqual(p.unchangedSymlinks, 1)
    }

    func testNewFileIsCopiedAndParentDirGetsMetadata() {
        let p = plan([dir("d"), file("d/a")], [dir("d")])
        XCTAssertEqual(kinds(p.fileActions)["d/a"], .copy)
        XCTAssertEqual(p.dirMeta.map { $0.relPath }, ["d"])
        XCTAssertEqual(p.dirMeta.first?.reason, "contents changed")
    }

    func testSizeChangeCopiesDirectly() {
        let p = plan([file("a", size: 10)], [file("a", size: 11)])
        XCTAssertEqual(p.fileActions.first?.kind, .copy)
        XCTAssertEqual(p.fileActions.first?.reason, "size changed")
    }

    func testMtimeChangeWithSameSizeHashesInsteadOfCopying() {
        let p = plan([file("a", mtime: ts(200))], [file("a", mtime: ts(100))])
        XCTAssertEqual(p.fileActions.first?.kind, .hashCompare)
    }

    func testExactMtimeComparisonByDefaultOnAPFS() {
        // Same second, different nanoseconds: with window 0 this is a change.
        let p = plan([file("a", mtime: ts(100, 500))], [file("a", mtime: ts(100, 400))])
        XCTAssertEqual(p.fileActions.first?.kind, .hashCompare)
    }

    func testMtimeWindowTreatsCloseTimesAsEqual() {
        let p = plan([file("a", mtime: ts(100, 900_000_000))], [file("a", mtime: ts(101, 100_000_000))]) { $0.mtimeWindow = 1 }
        XCTAssertTrue(p.fileActions.isEmpty)
        XCTAssertEqual(p.unchangedFiles, 1)
    }

    func testModeChangeOnlyUpdatesMetadata() {
        let p = plan([file("a", mode: 0o600)], [file("a", mode: 0o644)])
        XCTAssertEqual(p.fileActions.first?.kind, .updateMeta)
    }

    func testPermissionsIgnoredOnLimitedFilesystems() {
        let p = plan([file("a", mode: 0o600)], [file("a", mode: 0o644)]) { $0.comparePermissions = false }
        XCTAssertTrue(p.fileActions.isEmpty)
    }

    func testKernelManagedFlagsAreIgnored() {
        // UF_COMPRESSED on the source (APFS transparent compression) must not cause endless updates.
        let p = plan([file("a", flags: UInt32(UF_COMPRESSED))], [file("a", flags: 0)])
        XCTAssertTrue(p.fileActions.isEmpty)
        let q = plan([file("a", flags: UInt32(UF_HIDDEN))], [file("a", flags: 0)])
        XCTAssertEqual(q.fileActions.first?.kind, .updateMeta)
    }

    func testHashModeHashesEverythingOfEqualSize() {
        let p = plan([file("a"), file("b", size: 5)], [file("a"), file("b", size: 6)]) { $0.compare = .hash }
        XCTAssertEqual(kinds(p.fileActions)["a"], .hashCompare)
        XCTAssertEqual(kinds(p.fileActions)["b"], .copy)
        XCTAssertEqual(p.unchangedFiles, 0)
    }

    func testExtraneousCountedButNotDeletedByDefault() {
        let p = plan([file("a")], [file("a"), file("b", size: 7), dir("e")])
        XCTAssertEqual(p.extraneous, 2)
        XCTAssertEqual(p.extraneousBytes, 7)
        XCTAssertTrue(p.postDeletes.isEmpty)
    }

    func testDeleteOrdersChildrenBeforeParents() {
        let p = plan([], [dir("d"), dir("d/e"), file("d/e/f"), file("d/g")]) { $0.deleteExtraneous = true }
        let paths = p.postDeletes.map { $0.relPath }
        XCTAssertEqual(paths.count, 4)
        XCTAssertLessThan(paths.firstIndex(of: "d/e/f")!, paths.firstIndex(of: "d/e")!)
        XCTAssertLessThan(paths.firstIndex(of: "d/e")!, paths.firstIndex(of: "d")!)
        XCTAssertLessThan(paths.firstIndex(of: "d/g")!, paths.firstIndex(of: "d")!)
    }

    func testReplacedFoldersTakeOnlyTheirOwnContents() {
        let p = plan([link("X1", to: "t"), dir("d"), file("d/y")],
                     [dir("x1"), file("x1/Sub"), dir("x10"), file("x10/keep"), file("x1.txt"), dir("d"), dir("d/y"), file("d/y/in"), file("d/yy")],
                     fold: true) { $0.deleteExtraneous = true }
        XCTAssertEqual(Set(p.preDeletes.map { $0.relPath }), ["x1", "x1/Sub", "d/y", "d/y/in"])
        XCTAssertEqual(Set(p.postDeletes.map { $0.relPath }), ["x10", "x10/keep", "x1.txt", "d/yy"])
    }

    /// Planning once read the whole destination again for every replaced folder (12 s here, now under 1 s).
    func testManyReplacedFoldersPlanQuickly() {
        var s: [Entry] = [], d: [Entry] = []
        for i in 0..<3000 {
            s.append(link("p\(i)", to: "t")); d.append(dir("p\(i)"))
            for j in 0..<15 { d.append(file("p\(i)/f\(j)")) }
        }
        let start = Date()
        XCTAssertEqual(plan(s, d) { $0.deleteExtraneous = true }.preDeletes.count, 48_000)
        XCTAssertEqual(plan(s, d).blocked.count, 3000)
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
    }

    func testFileReplacingDirectoryRemovesSubtreeFirst() {
        let p = plan([file("x")], [dir("x"), file("x/inner"), dir("x/sub"), file("x/sub/deep")]) { $0.deleteExtraneous = true }
        XCTAssertEqual(p.typeConflicts, 1)
        let pre = p.preDeletes.map { $0.relPath }
        XCTAssertEqual(Set(pre), ["x", "x/inner", "x/sub", "x/sub/deep"])
        XCTAssertEqual(pre.last, "x", "the directory itself must go last")
        XCTAssertLessThan(pre.firstIndex(of: "x/sub/deep")!, pre.firstIndex(of: "x/sub")!)
        XCTAssertEqual(kinds(p.fileActions)["x"], .copy)
        XCTAssertEqual(p.extraneous, 0, "subtree members are not double-counted as extraneous")
    }

    func testAFolderWithFilesIsKeptWithoutDelete() {
        let p = plan([file("x"), link("y", to: "t"), file("z")],
                     [dir("x"), dir("x/sub"), file("x/sub/deep"), dir("y"), link("y/l", to: "a"), dir("z"), dir("z/empty")])
        XCTAssertEqual(p.blocked.map { $0.relPath }, ["x", "y"])
        XCTAssertEqual(p.preDeletes.map { $0.relPath }, ["z/empty", "z"], "a folder without files is no loss")
        XCTAssertEqual(p.fileActions.map { $0.relPath }, ["z"])
        XCTAssertEqual(p.extraneous, 5)
        XCTAssertTrue(p.postDeletes.isEmpty)
    }

    func testAnotherSpellingIsRenamedAndDeletionsFollowTheFolder() {
        let p = plan([dir("Photos"), file("Photos/A.jpg"), dir("Photos/In"), dir("Photos/In/deep"), link("L", to: "t"), file("Photos/é")],
                     [dir("photos"), file("photos/a.jpg"), dir("photos/in"), dir("photos/in/deep"), file("photos/in/deep/old"), link("l", to: "t"),
                      file("photos/e\u{301}")],
                     fold: true) { $0.deleteExtraneous = true }
        XCTAssertEqual(p.renames.map { $0.relPath }, ["L", "Photos", "Photos/A.jpg", "Photos/In"], "folders first; accents are only stored differently")
        XCTAssertEqual(p.postDeletes.map { $0.relPath }, ["Photos/In/deep/old"])
        XCTAssertTrue(p.fileActions.isEmpty, "nothing is copied again")
    }

    func testDirectoryReplacingFile() {
        let p = plan([dir("x"), file("x/a")], [file("x")])
        XCTAssertEqual(p.preDeletes.map { $0.relPath }, ["x"])
        XCTAssertEqual(p.mkdirs.map { $0.relPath }, ["x"])
        XCTAssertEqual(kinds(p.fileActions)["x/a"], .copy)
    }

    func testSymlinkTargetChange() {
        let p = plan([link("l", to: "b")], [link("l", to: "a")])
        XCTAssertEqual(p.fileActions.first?.kind, .symlink)
        XCTAssertEqual(p.fileActions.first?.reason, "target changed")
    }

    func testMkdirsShallowFirst() {
        let p = plan([dir("a/b/c"), dir("a"), dir("a/b")], [])
        XCTAssertEqual(p.mkdirs.map { $0.relPath }, ["a", "a/b", "a/b/c"])
        XCTAssertEqual(p.dirMeta.map { $0.relPath }, ["a/b/c", "a/b", "a"], "metadata deepest first")
    }

    func testCaseFoldingMatchesAcrossCaseOnInsensitiveVolumes() {
        let p = plan([file("Readme.MD")], [file("readme.md")], fold: true)
        XCTAssertTrue(p.fileActions.isEmpty && p.extraneous == 0, "same file on a case-insensitive volume; no phantom copy+delete")
        XCTAssertEqual(p.renames.count, 1)
        let q = plan([file("Readme.MD")], [file("readme.md")], fold: false)
        XCTAssertEqual(q.fileActions.count, 1)
        XCTAssertEqual(q.extraneous, 1)
    }

    func testUnicodeNormalizationFolds() {
        let nfc = "caf\u{00E9}.txt"
        let nfd = "cafe\u{0301}.txt"
        XCTAssertEqual(Tree.fold(nfc), Tree.fold(nfd))
    }

    func testSpecialFilesAreSkippedNotCopied() {
        let fifo = Entry(relPath: "p", kind: .other, size: 0, mtime: ts(1), mode: 0o644, flags: 0, dev: 1, ino: 1, nlink: 1, linkTarget: nil)
        let p = plan([fifo], [])
        XCTAssertTrue(p.fileActions.isEmpty)
        XCTAssertEqual(p.skippedSpecial.map { $0.relPath }, ["p"])
    }

    func testBigFilesScheduledFirst() {
        let p = plan([file("small", size: 1), file("big", size: 1000), file("mid", size: 50)], [])
        XCTAssertEqual(p.fileActions.map { $0.relPath }, ["big", "mid", "small"])
        XCTAssertEqual(p.workBytesTotal, 1051)
    }

    func testLeadingSlashMeansOnlyAtTheRoot() {
        for pattern in ["/build", "/build/", "/bui*"] {
            let r = IgnoreRules(patterns: [pattern])
            XCTAssertTrue(r.matches(relPath: "build", name: "build", isDirectory: true), pattern)
            XCTAssertFalse(r.matches(relPath: "proj/build", name: "build", isDirectory: true), "\(pattern) must not hide deeper items")
        }
        XCTAssertFalse(IgnoreRules(patterns: ["/*.tmp"]).matches(relPath: "a/n.tmp", name: "n.tmp", isDirectory: false))
    }

    /// macOS stores "ü" as one letter or as "u" plus dots, depending on the program that made the name.
    func testExcludePatternsMatchAccentedAndPersianLetters() {
        for (pattern, name) in [("Übung", "Übung"), ("آرشیو", "آرشیو"), ("*Übung*", "alte Übung 2"), ("caf?.txt", "café.txt"),
                                ("caf[éè].txt", "café.txt"), ("????", "کتاب"), ("Fotos/Ü*", "Fotos/Übung"), ("caf*", "café")] {
            let r = IgnoreRules(patterns: [pattern]), typed = IgnoreRules(patterns: [pattern.decomposedStringWithCanonicalMapping])
            for n in [name.precomposedStringWithCanonicalMapping, name.decomposedStringWithCanonicalMapping] {
                let last = (n as NSString).lastPathComponent
                XCTAssertTrue(r.matches(relPath: n, name: last, isDirectory: false), "\(pattern) \(Array(n.unicodeScalars).count)")
                if !pattern.contains("[") { XCTAssertTrue(typed.matches(relPath: n, name: last, isDirectory: false), "typed decomposed: \(pattern)") }
            }
        }
        XCTAssertFalse(IgnoreRules(patterns: ["Übung", "caf?.txt", "caf[ab].txt"]).matches(relPath: "Ubung", name: "Ubung", isDirectory: false))
        XCTAssertFalse(IgnoreRules(patterns: ["cafe.txt", "caf[ab].txt"]).matches(relPath: "café.txt", name: "café.txt", isDirectory: false))
    }

    func testIgnoreFileFromWindowsOrWithOddBytesStillWorks() throws {
        let path = NSTemporaryDirectory() + "isyncignore-" + UUID().uuidString
        defer { try? FileManager.default.removeItem(atPath: path) }
        for bytes in [Array("cache\r\n*.tmp\r\n".utf8), [0xEF, 0xBB, 0xBF] + Array("cache\n*.tmp".utf8),
                      Array("# caf".utf8) + [0xE9] + Array("\ncache\n*.tmp\n".utf8)] {
            FileManager.default.createFile(atPath: path, contents: Data(bytes))
            var r = IgnoreRules()
            try r.load(file: path)
            XCTAssertEqual(r.count, 2)
            XCTAssertTrue(r.matches(relPath: "cache", name: "cache", isDirectory: true))
            XCTAssertTrue(r.matches(relPath: "a/n.tmp", name: "n.tmp", isDirectory: false))
        }
    }

    func testIgnoreRules() {
        var r = IgnoreRules(patterns: [".DS_Store", "*.tmp", "Library/Caches/*", "build/", "/top-only"])
        XCTAssertTrue(r.matches(relPath: "a/b/.DS_Store", name: ".DS_Store", isDirectory: false))
        XCTAssertTrue(r.matches(relPath: "x/y.tmp", name: "y.tmp", isDirectory: false))
        XCTAssertTrue(r.matches(relPath: "Library/Caches/foo", name: "foo", isDirectory: true))
        XCTAssertFalse(r.matches(relPath: "Other/Library/Caches/foo", name: "foo", isDirectory: true), "path patterns are root-anchored")
        XCTAssertTrue(r.matches(relPath: "src/build", name: "build", isDirectory: true))
        XCTAssertFalse(r.matches(relPath: "src/build", name: "build", isDirectory: false), "trailing slash means directories only")
        XCTAssertTrue(r.matches(relPath: "top-only", name: "top-only", isDirectory: false))
        r.add("# a comment")
        r.add("   ")
        XCTAssertEqual(r.count, 5)
    }

    func testFastFoldingAgreesWithFullUnicodeFolding() {
        let names = ["", "plain/path.txt", "UPPER/MiXeD_09-~@[`{Z", "Ünïcödé/É", "e\u{301}/E\u{301}", "فایل/پوشه‌ها", "ΣΑΣ/ς", "İstanbul", "🙂/A", "ﬁ/Å/Å", "K"]
        for n in names { XCTAssertEqual(Tree.fold(n), Tree.foldUnicode(n), n) }
        for b in UInt8(0)..<128 { let c = "a" + String(UnicodeScalar(b)) + "Z"; XCTAssertEqual(Array(Tree.fold(c).utf8), Array(Tree.foldUnicode(c).utf8)) }
        XCTAssertEqual(Tree.fold("É"), Tree.fold("e\u{301}"))
    }

    func testFullFoldingMatchesTheTestVolume() throws {
        let dir = NSTemporaryDirectory() + "isync-fold-\(UUID().uuidString)"
        mkdir(dir, 0o755); defer { try? FileManager.default.removeItem(atPath: dir) }
        try XCTSkipUnless(Scanner.fsTypeName(dir) == "apfs" && Scanner.isCaseInsensitive(dir), "needs case-insensitive APFS")
        let pairs = [("Straße", "STRASSE"), ("ẞ", "ß"), ("ς", "Σ"), ("µ", "μ"), ("ﬁn", "FIN"), ("ŉ", "ʼn"), ("ſ", "s"), ("é", "E\u{301}"),
                     ("ı", "i"), ("İ", "i"), ("ı", "I"), ("ø", "o"), ("ᾳ", "αι"), ("Maße", "Mase"), ("ي", "ی")]
        for (a, b) in pairs {
            let fd = open(dir + "/" + a, O_CREAT | O_WRONLY, 0o644); close(fd)
            let same = access(dir + "/" + b, F_OK) == 0
            unlink(dir + "/" + a)
            XCTAssertEqual(Array(Tree.fold(a, full: true).utf8) == Array(Tree.fold(b, full: true).utf8), same, "\(a) / \(b)")
        }
        XCTAssertNotEqual(Tree.fold("Maße"), Tree.fold("Masse"), "two files on HFS+ and FAT")
    }

    /// "No rules" and "rules that cannot be read" must not be mixed up: --delete relies on them.
    func testRulesFileThatCannotBeReadIsAnError() throws {
        let dir = NSTemporaryDirectory() + "isyncignore-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        var rules = IgnoreRules()
        XCTAssertFalse(try rules.loadIfPresent(file: dir + "/none"))
        try Data("keep-*\n".utf8).write(to: URL(fileURLWithPath: dir + "/good"))
        symlink("good", dir + "/link")
        XCTAssertTrue(try rules.loadIfPresent(file: dir + "/link"))
        XCTAssertEqual(rules.count, 1)
        symlink("/nonexistent/rules", dir + "/dangling")
        mkfifo(dir + "/pipe", 0o600)
        try Data("x".utf8).write(to: URL(fileURLWithPath: dir + "/locked"))
        chmod(dir + "/locked", 0)
        for bad in ["dangling", "pipe", "locked"] {
            XCTAssertThrowsError(try rules.loadIfPresent(file: dir + "/" + bad), bad)
        }
    }
}
