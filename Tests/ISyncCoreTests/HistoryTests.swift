import XCTest
@testable import ISyncCore

final class HistoryTests: XCTestCase {
    var dir: String!

    override func setUpWithError() throws {
        dir = NSTemporaryDirectory() + "isync-history-\(UUID().uuidString)"
    }
    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(atPath: dir)
    }

    func rec(_ src: String, _ dst: String, daysAgo: Double, dry: Bool = false, exit: Int32 = 0) -> RunRecord {
        RunRecord(date: Date(timeIntervalSinceNow: -daysAgo * 86400), source: src, destination: dst, dryRun: dry, exitCode: exit)
    }

    func testMissingFileIsEmptyHistory() {
        XCTAssertEqual(HistoryStore(path: dir + "/none.json").load(), [])
    }

    func testDamagedFileIsEmptyHistoryAndIsReplacedOnAppend() throws {
        let path = dir + "/h.json"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try "not json".write(toFile: path, atomically: true, encoding: .utf8)
        let store = HistoryStore(path: path)
        XCTAssertEqual(store.load(), [])
        try store.append(rec("/a", "/b", daysAgo: 0))
        XCTAssertEqual(store.load().count, 1)
    }

    func testAppendRoundTripsAndCreatesDirectory() throws {
        let store = HistoryStore(path: dir + "/nested/h.json")
        var r = rec("/a", "/b", daysAgo: 1)
        r.delete = true; r.compare = .hash; r.excludes = ["*.tmp"]; r.scannedSource = 42
        try store.append(r)
        let loaded = store.load()
        XCTAssertEqual(loaded.count, 1)
        XCTAssertEqual(loaded[0].excludes, ["*.tmp"])
        XCTAssertEqual(loaded[0].compare, .hash)
        XCTAssertTrue(loaded[0].delete)
        XCTAssertEqual(loaded[0].scannedSource, 42)
        XCTAssertEqual(loaded[0].date.timeIntervalSince1970, r.date.timeIntervalSince1970, accuracy: 1)
    }

    func testHistoryIsCapped() throws {
        let store = HistoryStore(path: dir + "/h.json")
        for i in 0..<(HistoryStore.maxRecords + 5) { try store.append(rec("/a\(i)", "/b", daysAgo: 0)) }
        let loaded = store.load()
        XCTAssertEqual(loaded.count, HistoryStore.maxRecords)
        XCTAssertEqual(loaded.first?.source, "/a5", "oldest records are dropped first")
    }

    func testDisabledStoreNeverWrites() throws {
        let store = HistoryStore(path: nil)
        try store.append(rec("/a", "/b", daysAgo: 0))
        XCTAssertEqual(store.load(), [])
    }

    func testRecentPairsAreDistinctNewestFirstAndPreferRealRuns() {
        let h = [
            rec("/a", "/x", daysAgo: 5),
            rec("/b", "/y", daysAgo: 4),
            rec("/a", "/x", daysAgo: 3, exit: 2),
            rec("/a", "/x", daysAgo: 1, dry: true),   // newest, but a dry run
        ]
        let pairs = h.recentPairs()
        XCTAssertEqual(pairs.map { $0.source }, ["/a", "/b"])
        XCTAssertFalse(pairs[0].dryRun, "the pair is shown with its newest real run")
        XCTAssertEqual(pairs[0].exitCode, 2)
    }

    func testSyncedAndUnfinished() {
        XCTAssertTrue(rec("/a", "/b", daysAgo: 0).synced)
        XCTAssertFalse(rec("/a", "/b", daysAgo: 0, dry: true).synced)
        XCTAssertTrue(rec("/a", "/b", daysAgo: 0, exit: 130).unfinished)
        XCTAssertTrue(rec("/a", "/b", daysAgo: 0, exit: 2).unfinished)
        XCTAssertFalse(rec("/a", "/b", daysAgo: 0, exit: 1).unfinished, "refused to start: nothing was done")
    }
}
