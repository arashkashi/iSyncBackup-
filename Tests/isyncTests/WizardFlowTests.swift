import XCTest
import ISyncCore
@testable import isync

/// A terminal that types a script of keys and keeps every frame drawn. When the script runs
/// out it presses Ctrl-C, so a test can never hang waiting for input.
final class ScriptedScreen: Screen {
    var keys: [Key]
    var frames: [[String]] = []
    var size: (cols: Int, rows: Int)
    init(_ keys: [Key], cols: Int = 100, rows: Int = 30) { self.keys = keys; size = (cols, rows) }
    func readKey(timeoutMs: Int32) -> Key? { keys.isEmpty ? .interrupt : keys.removeFirst() }
    func draw(_ lines: [String]) { frames.append(lines) }
    func close() {}
    var lastFrame: String { frames.last?.joined(separator: "\n") ?? "" }
}

func typed(_ s: String) -> [Key] { s.map { $0 == " " ? .space : .char($0) } }

final class WizardFlowTests: XCTestCase {
    var root: String!
    var home: String { root + "/home" }
    var docs: String { home + "/Docs" }
    var backup: String { root + "/backup" }

    override func setUpWithError() throws {
        let tmp = NSTemporaryDirectory() + "isync-wizard-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: tmp, withIntermediateDirectories: true)
        root = Scanner.canonicalPath(tmp) ?? tmp
        for d in [docs + "/Inner", home + "/My Folder", backup + "/Movies"] {
            try FileManager.default.createDirectory(atPath: d, withIntermediateDirectories: true)
        }
        FileManager.default.createFile(atPath: docs + "/file.txt", contents: Data("x".utf8))
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(atPath: root) }

    /// Starts in `docs`, so the first row of step 1 is "This folder".
    func wizard(_ screen: ScriptedScreen) -> Wizard {
        Wizard(screen: screen, history: [], home: home, cwd: docs)
    }

    func testEnterOnAPlaceChoosesItAndMovesOnToTheDestination() {
        let screen = ScriptedScreen([.enter])
        let w = wizard(screen)
        _ = w.run()
        XCTAssertEqual(w.source, docs)
        XCTAssertTrue(screen.lastFrame.contains("Choose where to back it up"), "Enter must lead straight to step 2")
    }

    func testRightLooksInsideAndEnterChoosesTheHighlightedFolder() {
        let w = wizard(ScriptedScreen([.right, .down, .down, .enter]))   // ✔ this folder, .., Inner/
        _ = w.run()
        XCTAssertEqual(w.source, docs + "/Inner")
    }

    func testBackspaceWithoutAFilterStaysInTheFolder() {
        let w = wizard(ScriptedScreen([.right, .backspace, .backspace, .enter]))
        _ = w.run()
        XCTAssertEqual(w.source, docs)
    }

    func testFilterThenEnterChoosesTheMatch() {
        let w = wizard(ScriptedScreen([.right, .left] + typed("my") + [.enter]))   // up to home, filter "my"
        _ = w.run()
        XCTAssertEqual(w.source, home + "/My Folder")
    }

    func testAPathDraggedFromFinderIsAccepted() {
        let dragged = home.replacingOccurrences(of: " ", with: "\\ ") + "/My\\ Folder "
        let w = wizard(ScriptedScreen(typed(dragged) + [.enter]))
        _ = w.run()
        XCTAssertEqual(w.source, home + "/My Folder")
    }

    func testWholeFlowReturnsTheOptionsToRun() {
        let keys: [Key] = [.enter] + typed(backup + "/Docs") + [.enter, .enter]   // source, typed destination, Start
        let screen = ScriptedScreen(keys)
        guard case .run(let choice) = wizard(screen).run() else { return XCTFail("expected a run:\n" + screen.lastFrame) }
        XCTAssertEqual(choice.options.source, docs)
        XCTAssertEqual(choice.options.destination, backup + "/Docs")
        XCTAssertFalse(choice.options.delete)
        XCTAssertEqual(choice.start, .now, "a new, empty destination needs no dry run first")
    }

    func testFromAndToAreShownInEveryStepEvenInASmallWindow() {
        let screen = ScriptedScreen([.right, .left, .escape, .enter, .right, .escape] + typed(backup) + [.enter], cols: 200, rows: 11)
        _ = wizard(screen).run()
        for f in screen.frames {
            XCTAssertEqual(f.filter { $0.hasPrefix(" From  ") }.count, 1, f.joined(separator: "\n"))
            XCTAssertEqual(f.filter { $0.hasPrefix(" To    ") }.count, 1, f.joined(separator: "\n"))
        }
        XCTAssertTrue(screen.lastFrame.contains(" From  ~/Docs"))
        XCTAssertTrue(screen.lastFrame.contains(" To    " + backup))
    }

    func testWarningsStayVisibleInASmallWindow() {
        // `backup` holds Movies, which is not in the source: the review warns about it.
        let screen = ScriptedScreen([.enter] + typed(backup) + [.enter], cols: 60, rows: 11)
        let w = wizard(screen)
        _ = w.run()
        XCTAssertEqual(w.destination, backup)
        let review = screen.frames.last { $0.joined().contains("Check the settings") }?.joined(separator: "\n") ?? ""
        XCTAssertTrue(review.contains("▲"), "the warning was dropped:\n" + review)
    }

    func testTypingAPathListsMatchingFoldersAndArrowsPickOne() {
        let screen = ScriptedScreen(typed(home + "/m") + [.down, .enter], cols: 300)
        let w = wizard(screen)
        _ = w.run()
        XCTAssertEqual(w.source, home + "/My Folder")
        let typing = screen.frames.first { $0.joined().contains("Path  " + home + "/m") }?.joined(separator: "\n") ?? ""
        XCTAssertTrue(typing.contains("My Folder/"), "matches are listed while typing:\n" + typing)
        XCTAssertFalse(typing.contains("Docs/"), "only matching folders are listed")
    }

    func testTabOnAPickedFolderGoesInsideIt() {
        let screen = ScriptedScreen(typed(home + "/D") + [.down, .tab, .down, .enter])   // Docs/ → Inner/
        let w = wizard(screen)
        _ = w.run()
        XCTAssertEqual(w.source, docs + "/Inner")
    }

    func testTabWithoutAPickCompletesAndEnterUsesTheTypedPath() {
        let w = wizard(ScriptedScreen(typed(home + "/my") + [.tab, .enter]))
        _ = w.run()
        XCTAssertEqual(w.source, home + "/My Folder")
    }

    func testEscapedSpacesStillMatch() {
        let screen = ScriptedScreen(typed(home + "/My\\ F"))
        _ = wizard(screen).run()
        XCTAssertTrue(screen.lastFrame.contains("My Folder/"), screen.lastFrame)
    }

    func testEscFromAPickReturnsToTheTypedText() {
        let w = wizard(ScriptedScreen(typed(docs) + [.down, .escape, .enter]))
        _ = w.run()
        XCTAssertEqual(w.source, docs, "Esc drops the highlight, Enter then uses what was typed")
    }

    func testFoldersThatOnlyContainTheTextComeAfterAndCanBePicked() {
        let screen = ScriptedScreen(typed(home + "/ol") + [.down, .enter], cols: 300)   // "My Folder" contains "ol"
        let w = wizard(screen)
        _ = w.run()
        XCTAssertEqual(w.source, home + "/My Folder")
        XCTAssertTrue(screen.frames.contains { $0.joined().contains("Also containing “ol”") })
    }

    func testUnescape() {
        XCTAssertEqual(Wizard.unescape("/Users/me/My\\ Folder "), "/Users/me/My Folder")
        XCTAssertEqual(Wizard.unescape("'/Volumes/My Disk'"), "/Volumes/My Disk")
        XCTAssertEqual(Wizard.unescape("\"/a b\""), "/a b")
        XCTAssertEqual(Wizard.unescape("/a\\(1\\)"), "/a(1)")
        XCTAssertEqual(Wizard.unescape("  ~/Docs  "), "~/Docs")
    }

    func testReviewSaysWhatEnterDoesAndSStartsFromAnyRow() {
        let screen = ScriptedScreen([.enter] + typed(backup + "/Docs") + [.enter, .up, .home, .char("s")])
        guard case .run(let choice) = wizard(screen).run() else { return XCTFail("s must start:\n" + screen.lastFrame) }
        XCTAssertEqual(choice.options.destination, backup + "/Docs")
        XCTAssertFalse(choice.options.delete, "s must not change the setting it was pressed on")
        let review = screen.frames.filter { $0.joined().contains("Check the settings") }.map { $0.joined(separator: "\n") }
        XCTAssertTrue(review.first!.contains("Enter start"))
        XCTAssertTrue(review.last!.contains("Enter change"))
    }

    /// Names a shell would have to quote. Each has a sibling that a careless reading would choose instead.
    private func makeAwkwardFolders() throws {
        for d in ["Box", "Box ", "a\\b", "ab"] {
            try FileManager.default.createDirectory(atPath: root + "/odd/" + d + "/In", withIntermediateDirectories: true)
        }
    }

    func testPickingAFolderFromTheListUsesExactlyThatFolder() throws {
        try makeAwkwardFolders()
        for (text, name) in [("Box", "Box "), ("a", "a\\b")] {
            let screen = ScriptedScreen(typed(root + "/odd/" + text), cols: 300)
            _ = wizard(screen).run()
            let rows = screen.frames.last!.filter { $0.hasPrefix("   ") && $0.contains("/") }
            let row = try XCTUnwrap(rows.firstIndex { $0.hasPrefix("   " + name + "/") }, screen.lastFrame)
            let w = wizard(ScriptedScreen(typed(root + "/odd/" + text) + Array(repeating: .down, count: row + 1) + [.enter]))
            _ = w.run()
            XCTAssertEqual(w.source, root + "/odd/" + name)
        }
    }

    func testCompletingAFolderNameWithABackslashKeepsIt() throws {
        try makeAwkwardFolders()
        let w = wizard(ScriptedScreen(typed(root + "/odd/a\\\\") + [.tab] + typed("I") + [.tab, .enter]))
        _ = w.run()
        XCTAssertEqual(w.source, root + "/odd/a\\b/In")
    }

    func testADraggedFolderWhoseNameEndsInASpaceIsNotCutShort() throws {
        try makeAwkwardFolders()
        let w = wizard(ScriptedScreen(typed(root + "/odd/Box\\  ") + [.enter]))
        _ = w.run()
        XCTAssertEqual(w.source, root + "/odd/Box ")
    }

    func testLookingAtTheExcludeListWithoutChangingItKeepsIt() {
        let last = RunRecord(date: Date(), source: docs, destination: backup, excludes: ["Smith, John", "*.tmp"])
        let screen = ScriptedScreen([.enter, .up, .up, .enter, .enter, .char("s")])   // recent pair, Exclude, unchanged, start
        guard case .run(let choice) = Wizard(screen: screen, history: [last], home: home, cwd: docs).run() else {
            return XCTFail("expected a run:\n" + screen.lastFrame)
        }
        XCTAssertTrue(screen.frames.contains { $0.joined().contains("Exclude (comma separated)") })
        XCTAssertEqual(choice.options.excludes, ["Smith, John", "*.tmp"])
    }

    func testAddingAPatternDoesNotSplitTheOneWithAComma() {
        let last = RunRecord(date: Date(), source: docs, destination: backup, excludes: ["Smith, John", "a\\*b"])
        let screen = ScriptedScreen([.enter, .up, .up, .enter] + typed(", foo,x\\,y") + [.enter, .char("s")])
        guard case .run(let choice) = Wizard(screen: screen, history: [last], home: home, cwd: docs).run() else {
            return XCTFail("expected a run:\n" + screen.lastFrame)
        }
        XCTAssertEqual(choice.options.excludes, ["Smith, John", "a\\*b", "foo", "x,y"])
    }
}
