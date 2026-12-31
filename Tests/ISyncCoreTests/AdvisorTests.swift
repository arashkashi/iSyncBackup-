import XCTest
@testable import ISyncCore

final class AdvisorTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    func ago(_ days: Double) -> Date { now.addingTimeInterval(-days * 86400) }

    let src = FolderProbe(path: "/Users/me/Documents", exists: true, names: ["a", "b", "c", "d"])
    func dst(_ names: Set<String>, exists: Bool = true, path: String = "/Volumes/Backup/Documents", fs: String = "apfs") -> FolderProbe {
        FolderProbe(path: path, exists: exists, names: names, fsType: fs)
    }
    func run(_ daysAgo: Double, exit: Int32 = 0, dry: Bool = false, delete: Bool = false, compare: CompareMode = .quick,
             verify: Bool = true, excludes: [String] = [], dst: String = "/Volumes/Backup/Documents") -> RunRecord {
        RunRecord(date: ago(daysAgo), source: "/Users/me/Documents", destination: dst, dryRun: dry, delete: delete,
                  compare: compare, verify: verify, excludes: excludes, exitCode: exit)
    }
    func has(_ s: Suggestion, _ level: Suggestion.Level, _ fragment: String) -> Bool {
        s.notes.contains { $0.level == level && $0.text.contains(fragment) }
    }

    // MARK: no history

    func testFirstCopyIntoMissingDestination() {
        let s = Advisor.suggest(source: src, destination: dst([], exists: false), history: [], now: now)
        XCTAssertFalse(s.delete)
        XCTAssertFalse(s.dryRunFirst, "nothing to protect in an empty destination")
        XCTAssertTrue(s.offerTwoPass, "external drive: the two-pass first copy is worth offering")
        XCTAssertTrue(has(s, .info, "will be created"))
        XCTAssertNil(s.saferDestination)
    }

    func testFirstCopyOnInternalDiskDoesNotOfferTwoPass() {
        let s = Advisor.suggest(source: src, destination: dst([], path: "/Users/me/Backup"), history: [], now: now)
        XCTAssertFalse(s.offerTwoPass)
        XCTAssertTrue(has(s, .info, "empty"))
    }

    func testDestinationThatLooksLikeAnEarlierBackup() {
        let s = Advisor.suggest(source: src, destination: dst(["a", "b", "c", "old"]), history: [], now: now)
        XCTAssertTrue(s.dryRunFirst)
        XCTAssertFalse(s.delete, "never preselect deleting on an unknown destination")
        XCTAssertNil(s.saferDestination)
        XCTAssertTrue(has(s, .info, "3 of the source's 4"))
    }

    func testUnrelatedDestinationWarnsAndProposesSubfolder() {
        let s = Advisor.suggest(source: src, destination: dst(["Movies", "Music", "a"], path: "/Volumes/Backup"), history: [], now: now)
        XCTAssertTrue(s.dryRunFirst)
        XCTAssertFalse(s.delete)
        XCTAssertEqual(s.saferDestination, "/Volumes/Backup/Documents")
        XCTAssertTrue(has(s, .warning, "2 item(s) that are not in the source"))
    }

    func testEmptySourceIsFlagged() {
        let empty = FolderProbe(path: "/Volumes/Archive", exists: true, names: [])
        let s = Advisor.suggest(source: empty, destination: dst(["x"]), history: [], now: now)
        XCTAssertTrue(has(s, .warning, "source folder is empty"))
    }

    func testVolumeRootSourceStaysOnOneFileSystem() {
        var vol = src; vol.isVolumeRoot = true
        let s = Advisor.suggest(source: vol, destination: dst([], exists: false), history: [], now: now)
        XCTAssertTrue(s.oneFileSystem)
    }

    func testLimitedFilesystemIsExplained() {
        let s = Advisor.suggest(source: src, destination: dst([], fs: "exfat"), history: [], now: now)
        XCTAssertTrue(has(s, .warning, "exfat"))
    }

    // MARK: with history

    func testAPairLastRunTheOtherWayIsFlagged() {
        let back = RunRecord(date: ago(1), source: "/Volumes/Backup/Documents", destination: "/Users/me/Documents")
        let s = Advisor.suggest(source: src, destination: dst(["a", "b"]), history: [run(5, delete: true), back], now: now)
        XCTAssertTrue(has(s, .warning, "OTHER way"))
        XCTAssertTrue(s.dryRunFirst)
        XCTAssertFalse(s.delete, "Mirror is never preselected in a doubtful direction")
        let ok = Advisor.suggest(source: src, destination: dst(["a", "b"]), history: [back, run(0.5)], now: now)
        XCTAssertFalse(has(ok, .warning, "OTHER way"), "the newest run counts")
    }

    func testKnownPairRepeatsWhatToMirrorButNotSpeedShortcuts() {
        let h = [run(3, delete: true, excludes: ["node_modules"])]
        let s = Advisor.suggest(source: src, destination: dst(["a"]), history: h, now: now)
        XCTAssertTrue(s.delete)
        XCTAssertEqual(s.excludes, ["node_modules"])
        XCTAssertTrue(s.verify); XCTAssertTrue(s.fsync)
        XCTAssertFalse(s.dryRunFirst, "a known pair needs no dry run")
        XCTAssertEqual(s.previous, h[0])
        XCTAssertTrue(has(s, .info, "3 days ago, SYNCED"))
        XCTAssertTrue(has(s, .info, "you are asked before anything is deleted"))
    }

    func testDryRunsDoNotCountAsPreviousBackup() {
        let s = Advisor.suggest(source: src, destination: dst([], exists: false), history: [run(1, dry: true, delete: true)], now: now)
        XCTAssertNil(s.previous)
        XCTAssertFalse(s.delete)
    }

    func testUnfinishedRunSuggestsFinishing() {
        let s = Advisor.suggest(source: src, destination: dst(["a"]), history: [run(0.1, exit: 130)], now: now)
        XCTAssertTrue(has(s, .warning, "interrupted"))
        XCTAssertTrue(has(s, .warning, "Run it again to finish"))
    }

    func testUnverifiedBulkCopyLeadsToAuditPreselected() {
        let s = Advisor.suggest(source: src, destination: dst(["a"]), history: [run(1, verify: false)], now: now)
        XCTAssertEqual(s.compare, .hash)
    }

    func testAuditReminderOnlyWhenDue() {
        let fresh = Advisor.suggest(source: src, destination: dst(["a"]), history: [run(10, compare: .hash), run(1)], now: now)
        XCTAssertFalse(fresh.notes.contains { $0.level == .tip }, "audited 10 days ago: no reminder")
        XCTAssertEqual(fresh.compare, .quick, "an audit is offered, never forced")
        let stale = Advisor.suggest(source: src, destination: dst(["a"]), history: [run(45, compare: .hash), run(1)], now: now)
        XCTAssertTrue(has(stale, .tip, "Last full SHA-256 audit: 45 days ago"))
        let never = Advisor.suggest(source: src, destination: dst(["a"]), history: [run(1)], now: now)
        XCTAssertTrue(has(never, .tip, "never had a full SHA-256 audit"))
    }

    func testKnownPairWithEmptySourceNeverMirrors() {
        let empty = FolderProbe(path: "/Users/me/Documents", exists: true, names: [])
        let s = Advisor.suggest(source: empty, destination: dst(["a"]), history: [run(1, delete: true)], now: now)
        XCTAssertFalse(s.delete, "mirroring an empty source would empty the backup")
        XCTAssertTrue(s.dryRunFirst)
        XCTAssertTrue(has(s, .warning, "source folder is empty"))
    }

    func testKnownPairWhoseDestinationIsGoneWarnsInsteadOfReassuring() {
        for d in [dst([], exists: false), dst([])] {
            let s = Advisor.suggest(source: src, destination: d, history: [run(1, delete: true)], now: now)
            XCTAssertFalse(s.delete)
            XCTAssertTrue(s.dryRunFirst)
            XCTAssertTrue(has(s, .warning, "Is the drive connected?"))
            XCTAssertFalse(has(s, .info, "only differences"), "must not claim an incremental run")
        }
    }

    func testSameDiskDestinationIsFlagged() {
        var a = src; a.disk = "disk3"
        var b = dst([], exists: false); b.disk = "disk3"
        XCTAssertTrue(has(Advisor.suggest(source: a, destination: b, history: [], now: now), .warning, "same disk as the source (it would be created there)"))
        b.disk = "disk5"
        XCTAssertFalse(has(Advisor.suggest(source: a, destination: b, history: [], now: now), .warning, "same disk"))
    }

    // MARK: destination candidates

    func testCandidatesListPreviousDestinationsThenOtherVolumes() {
        let h = [run(5, dst: "/Volumes/Old/Docs"), run(2)]
        let c = Advisor.destinationCandidates(source: "/Users/me/Documents", history: h,
                                              volumes: ["/Volumes/Backup", "/Volumes/Spare"],
                                              exists: { $0 == "/Volumes/Spare/Documents" }, now: now)
        XCTAssertEqual(c.map { $0.path }, ["/Volumes/Backup/Documents", "/Volumes/Old/Docs", "/Volumes/Spare/Documents"])
        XCTAssertEqual(c[0].reason, "used before · SYNCED 2 days ago")
        XCTAssertEqual(c[2].reason, "folder exists on this drive")
    }

    func testCandidatesSkipTheSourcesOwnVolume() {
        let c = Advisor.destinationCandidates(source: "/Volumes/Shared", history: [],
                                              volumes: ["/Volumes/Shared", "/Volumes/Seagate"], exists: { _ in false }, now: now)
        XCTAssertEqual(c.map { $0.path }, ["/Volumes/Seagate/Shared"])
        XCTAssertEqual(c[0].reason, "new folder on this drive")
    }

    func testRelativeAge() {
        XCTAssertEqual(Advisor.relativeAge(now.addingTimeInterval(-30), now: now), "just now")
        XCTAssertEqual(Advisor.relativeAge(now.addingTimeInterval(-600), now: now), "10 min ago")
        XCTAssertEqual(Advisor.relativeAge(now.addingTimeInterval(-3600), now: now), "1 hour ago")
        XCTAssertEqual(Advisor.relativeAge(ago(1.2), now: now), "yesterday")
        XCTAssertEqual(Advisor.relativeAge(ago(90), now: now), "3 months ago")
    }

    func testProbeOfRealFolders() throws {
        let dir = NSTemporaryDirectory() + "isync-probe-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try FileManager.default.createDirectory(atPath: dir + "/sub", withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: dir + "/.DS_Store", contents: nil)
        FileManager.default.createFile(atPath: dir + "/file", contents: nil)
        let p = FolderProbe.probe(dir)
        XCTAssertTrue(p.exists)
        XCTAssertEqual(p.names, ["sub", "file"], ".DS_Store is not content")
        XCTAssertFalse(p.isVolumeRoot)
        XCTAssertGreaterThan(p.totalBytes, 0)
        let missing = FolderProbe.probe(dir + "/nope")
        XCTAssertFalse(missing.exists)
        XCTAssertGreaterThan(missing.freeBytes, 0, "free space of the volume it would be created on")
        XCTAssertTrue(FolderProbe.probe("/").isVolumeRoot)
        XCTAssertTrue(FolderProbe.probe("/").disk.hasPrefix("disk"))
    }

    func testWholeDisk() {
        XCTAssertEqual(FolderProbe.wholeDisk("/dev/disk3s5"), "disk3")
        XCTAssertEqual(FolderProbe.wholeDisk("/dev/disk12s1s1"), "disk12")
        XCTAssertEqual(FolderProbe.wholeDisk("/dev/disk4"), "disk4")
        XCTAssertEqual(FolderProbe.wholeDisk("//me@nas/share"), "//me@nas/share")
    }

    func testAnAuditThatWasCutOffIsProposedAgain() {
        // The two-pass first copy: pass 1 unverified, pass 2 (the audit) interrupted or with errors.
        for exit: Int32 in [130, 2] {
            let s = Advisor.suggest(source: src, destination: dst(["a"]),
                                    history: [run(2, verify: false), run(1, exit: exit, compare: .hash)], now: now)
            XCTAssertEqual(s.compare, .hash, "the copies of pass 1 have still not been read back (exit \(exit))")
            XCTAssertTrue(has(s, .tip, "not been checked"))
        }
        // A later quick run trusts size and time, so it does not check them either.
        let quick = Advisor.suggest(source: src, destination: dst(["a"]), history: [run(2, verify: false), run(1)], now: now)
        XCTAssertEqual(quick.compare, .hash)
        // Also when the unverified copy itself was cut off.
        let cut = Advisor.suggest(source: src, destination: dst(["a"]), history: [run(2, exit: 130, verify: false)], now: now)
        XCTAssertEqual(cut.compare, .hash)
    }

    func testAFinishedAuditSettlesEarlierUnverifiedCopies() {
        for exit: Int32 in [0, 3] {   // 3: only files that changed during the run are left over
            let s = Advisor.suggest(source: src, destination: dst(["a"]),
                                    history: [run(3, verify: false), run(2, exit: exit, compare: .hash), run(1)], now: now)
            XCTAssertEqual(s.compare, .quick, "exit \(exit)")
        }
        // Dry runs and runs refused at the start copied nothing.
        let nothing = Advisor.suggest(source: src, destination: dst(["a"]),
                                      history: [run(3), run(2, dry: true, verify: false), run(1, exit: 1, verify: false)], now: now)
        XCTAssertEqual(nothing.compare, .quick)
    }
}
