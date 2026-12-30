import XCTest
@testable import ISyncCore

/// "._name" files hold the attributes of "name" on volumes that cannot store them (exFAT, FAT).
/// Such a volume is imitated here; scripts/smoke-test.sh uses a real one.
final class CompanionTests: XCTestCase {
    var root: String!
    var src: String { root + "/src" }
    var dst: String { root + "/dst" }
    let header = Data([0x00, 0x05, 0x16, 0x07, 0, 2, 0, 0])

    override func setUpWithError() throws {
        root = NSTemporaryDirectory() + "isync-comp-" + UUID().uuidString
        for d in [src, dst] { try FileManager.default.createDirectory(atPath: d + "/sub", withIntermediateDirectories: true) }
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(atPath: root) }

    func write(_ path: String, _ data: Data = Data("x".utf8)) { FileManager.default.createFile(atPath: path, contents: data) }

    func scan(_ path: String, native: Bool, excluding: [String] = []) -> Tree {
        let scanner = Scanner(options: ScanOptions(excludes: IgnoreRules(patterns: excluding)))
        scanner.hasNativeAttributes = { _ in native }
        return scanner.scan(root: path, foldKeys: true)
    }

    func testOnlyAttributeFilesBesideTheirOwnerAreCompanions() {
        write(dst + "/sub/File"); write(dst + "/sub/._File", header)
        write(dst + "/._sub", header)
        write(dst + "/._orphan", header)                        // nothing it could belong to
        write(dst + "/note"); write(dst + "/._note")            // an ordinary file with such a name
        write(dst + "/skip"); write(dst + "/._skip", header)    // the owner is excluded, but there
        XCTAssertEqual(scan(dst, native: false, excluding: ["skip"]).companions, ["sub/._file", "._sub", "._skip"])
        XCTAssertEqual(scan(dst, native: true).companions, [])
    }

    func testCompanionsInTheDestinationAreNotExtraneous() {
        for d in [src, dst] { write(d + "/f") }
        write(dst + "/._f", header)
        let s = scan(src, native: true), d = scan(dst, native: false)
        Tree.settleCompanions(source: s, destination: d)
        var o = PlanOptions(); o.deleteExtraneous = true
        XCTAssertEqual(Planner.plan(source: s, destination: d, options: o).deleteCount, 0)
        XCTAssertTrue(s.errors.isEmpty)
    }

    func testOrdinaryFilesStayFilesBetweenVolumesWithAttributes() {
        write(src + "/f"); write(src + "/._f", header)
        let s = scan(src, native: true), d = scan(dst, native: true)
        Tree.settleCompanions(source: s, destination: d)
        XCTAssertNotNil(s["._f"])
        XCTAssertTrue(s.errors.isEmpty)
    }

    func testNameNeededForAttributesIsAnErrorOnlyWhenThereAreAny() {
        for name in ["with", "without"] { write(src + "/" + name); write(src + "/._" + name) }
        XCTAssertEqual(setxattr(src + "/with", "user.tag", "1", 1, 0, 0), 0)
        let s = scan(src, native: true), d = scan(dst, native: false)
        Tree.settleCompanions(source: s, destination: d)
        XCTAssertNil(s["._with"])
        XCTAssertNotNil(s["._without"])
        XCTAssertEqual(s.errors.map { $0.path }, [s.absolutePath("._with")])
    }
}
