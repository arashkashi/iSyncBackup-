import XCTest
@testable import ISyncCore

final class DirectionTests: XCTestCase {
    let day = 86400
    let base = 1_700_000_000
    var now: Date { Date(timeIntervalSince1970: Double(base + 100 * day)) }

    /// `at`: days after `base`.
    func file(_ path: String, at days: Int, size: Int64 = 10, mode: mode_t = 0o644) -> Entry {
        Entry(relPath: path, kind: .file, size: size, mtime: timespec(tv_sec: base + days * day, tv_nsec: 0), mode: mode,
              flags: 0, dev: 1, ino: 1, nlink: 1, linkTarget: nil)
    }
    func tree(_ root: String, _ entries: [Entry]) -> Tree {
        let t = Tree(root: root, foldKeys: false, fsType: "apfs", rootDev: 1)
        entries.forEach(t.insert)
        return t
    }
    func check(_ src: [Entry], _ dst: [Entry], limited: Bool = false, history: [RunRecord] = []) -> DirectionCheck {
        DirectionCheck.evaluate(source: tree("/live", src), destination: tree("/backup", dst), limitedMetadata: limited,
                                history: history, now: now)
    }
    func run(_ s: String, _ d: String, at days: Int, exit: Int32 = 0, dry: Bool = false) -> RunRecord {
        RunRecord(date: Date(timeIntervalSince1970: Double(base + days * day)), source: s, destination: d, dryRun: dry, exitCode: exit)
    }

    let old = [("a", 1), ("b", 1), ("c", 2)]
    var backup: [Entry] { old.map { file($0.0, at: $0.1) } }
    /// The same folder later: one file edited, one added.
    var live: [Entry] { [file("a", at: 1), file("b", at: 9, size: 12), file("c", at: 2), file("new", at: 10)] }

    func testNormalBackupIsRecognised() {
        let c = check(live, backup)
        XCTAssertEqual(c.verdict, .sourceNewer)
        XCTAssertEqual(c.newerInSource, 1)
        XCTAssertEqual(c.newOnlyInSource, 1)
        XCTAssertEqual(c.destinationEvidence, 0)
    }

    func testSwappedFoldersAreRecognised() {
        let c = check(backup, live)
        XCTAssertEqual(c.verdict, .reversed)
        XCTAssertEqual(c.examples.map { $0.path }, ["b", "new"], "files that would be overwritten come first")
        XCTAssertNil(c.examples[1].sourceDate)
    }

    func testSwapWithOnlyNewFilesIsRecognised() {
        XCTAssertEqual(check(backup, backup + [file("new", at: 10)]).verdict, .reversed)
    }

    func testABackupWithMoreFilesThanTheSourceIsNotASwap() {
        let kept = (0..<50).map { file("deleted-\($0)", at: 1) }
        XCTAssertEqual(check(live, backup + kept).verdict, .sourceNewer)
        XCTAssertEqual(check(backup, backup + kept).verdict, .noNewerFiles)
    }

    func testAFewNewerFilesInTheDestinationAreMixed() {
        let c = check(live + [file("x", at: 3)], backup + [file("x", at: 5)])
        XCTAssertEqual(c.verdict, .mixed)
        XCTAssertEqual(c.examples.map { $0.path }, ["x"])
    }

    func testEmptyAndUnrelatedDestinations() {
        XCTAssertEqual(check(live, []).verdict, .firstCopy)
        XCTAssertEqual(check(live, [file("other", at: 50)]).verdict, .nothingShared)
        XCTAssertEqual(check([], live).verdict, .nothingShared)
    }

    func testInterruptedRunIsNotASwap() {
        // Pass 1 done, not stamped: same size, fresh time, mode 0600.
        let half = backup.map { file($0.relPath, at: 20, mode: 0o600) }
        XCTAssertEqual(check(backup, half).verdict, .noNewerFiles)
        XCTAssertEqual(check(backup, backup.map { file($0.relPath, at: 20) }, limited: true).verdict, .noNewerFiles)
    }

    func testFilesFromBeforeTheLastSyncAreNoEvidence() {
        // "new" was backed up on day 11 and then deleted from an otherwise idle source.
        let dst = backup + [file("new", at: 10)]
        XCTAssertEqual(check(backup, dst, history: [run("/live", "/backup", at: 11)]).verdict, .noNewerFiles)
        XCTAssertEqual(check(backup, dst, history: [run("/live", "/backup", at: 11, exit: 2)]).verdict, .reversed, "not synced: proves nothing")
        // Work done in the backup after that sync still counts.
        XCTAssertEqual(check(backup, live, history: [run("/live", "/backup", at: 8)]).verdict, .reversed)
    }

    func testAPairLastRunTheOtherWayIsReversed() {
        let extra = backup + [file("deleted", at: 1)]
        let c = check(extra, backup, history: [run("/backup", "/live", at: 5)])
        XCTAssertEqual(c.verdict, .reversed)
        XCTAssertNotNil(c.oppositeRun)
        XCTAssertEqual(check(extra, backup, history: [run("/backup", "/live", at: 5, dry: true)]).verdict, .noNewerFiles, "dry runs do not count")
        XCTAssertEqual(check(backup, backup, history: [run("/backup", "/live", at: 5)]).verdict, .noNewerFiles, "identical: nothing at stake")
        // After a restore, new work in the live folder settles the direction again.
        XCTAssertEqual(check(live, backup, history: [run("/backup", "/live", at: 5)]).verdict, .sourceNewer)
    }

    func testFutureDatesAreIgnored() {
        XCTAssertEqual(check(backup, backup + [file("camera", at: 9000)]).verdict, .noNewerFiles)
    }
}
