import XCTest
import ISyncCore
@testable import isync

final class KeyDecoderTests: XCTestCase {
    func keys(_ s: String) -> [Key] { KeyDecoder.decode(Array(s.utf8)) }

    func testArrowsInBothEncodings() {
        XCTAssertEqual(keys("\u{1B}[A\u{1B}[B\u{1B}[C\u{1B}[D"), [.up, .down, .right, .left])
        XCTAssertEqual(keys("\u{1B}OA\u{1B}OB"), [.up, .down], "application cursor mode")
    }

    func testPagingAndHomeEnd() {
        XCTAssertEqual(keys("\u{1B}[5~\u{1B}[6~\u{1B}[H\u{1B}[F\u{1B}[1~\u{1B}[4~"), [.pageUp, .pageDown, .home, .end, .home, .end])
    }

    func testBareEscapeAndControlKeys() {
        XCTAssertEqual(keys("\u{1B}"), [.escape])
        XCTAssertEqual(keys("\r\n\u{7F}\t \u{03}"), [.enter, .enter, .backspace, .tab, .space, .interrupt])
    }

    func testTypedTextAndUnicodeArriveAsCharacters() {
        XCTAssertEqual(keys("aé🙂ش"), [.char("a"), .char("é"), .char("🙂"), .char("ش")])
    }

    func testUnknownSequenceIsSwallowedNotTyped() {
        XCTAssertEqual(keys("\u{1B}[1;5Px"), [.char("x")])
    }

    func testTruncatedSequenceDoesNotCrash() {
        XCTAssertEqual(keys("\u{1B}["), [.escape])
    }
}

final class CommandLineTests: XCTestCase {
    func testOnlyNonDefaultFlagsAppear() {
        var o = Options()
        o.source = "/Users/me/Documents"; o.destination = "/Volumes/Backup/Documents"
        XCTAssertEqual(o.commandLine(), "isync /Users/me/Documents /Volumes/Backup/Documents")
        o.delete = true; o.oneFileSystem = true; o.compare = .hash; o.excludes = ["*.tmp"]; o.dryRun = true
        XCTAssertEqual(o.commandLine(), "isync -n -x --delete --compare hash --exclude '*.tmp' /Users/me/Documents /Volumes/Backup/Documents")
    }

    func testCommandLineParsesBackToTheSameOptions() throws {
        var o = Options()
        o.source = "/Volumes/My Drive/it's here"; o.destination = "/tmp/b"
        o.delete = true; o.verify = false; o.fsync = false; o.useDefaultExcludes = false; o.excludes = ["a b", "c"]
        let argv = try XCTUnwrap(shellSplit(o.commandLine())).dropFirst()
        let back = try XCTUnwrap(Options.parse(Array(argv)))
        XCTAssertEqual(back.source, o.source)
        XCTAssertEqual(back.destination, o.destination)
        XCTAssertEqual(back.excludes, o.excludes)
        XCTAssertEqual([back.delete, back.verify, back.fsync, back.useDefaultExcludes], [true, false, false, false])
    }

    /// Minimal POSIX shell word splitting for single-quoted words — what `shellQuote` produces.
    func shellSplit(_ s: String) -> [String]? {
        var words: [String] = [], cur = "", inQuote = false, started = false
        var it = s.makeIterator()
        while let c = it.next() {
            if inQuote { if c == "'" { inQuote = false } else { cur.append(c) }; continue }
            switch c {
            case "'": inQuote = true; started = true
            case "\\": if let n = it.next() { cur.append(n); started = true }
            case " ": if started { words.append(cur); cur = ""; started = false }
            default: cur.append(c); started = true
            }
        }
        if inQuote { return nil }
        if started { words.append(cur) }
        return words
    }
}

final class LayoutTests: XCTestCase {
    func testLinesNeverExceedTheWidth() {
        var l = Line(" From  ", "2"); l.add(String(repeating: "x", count: 200), "1")
        let plain = l.render(width: 40, color: false)
        XCTAssertEqual(plain.count, 40)
        XCTAssertTrue(plain.hasSuffix("…"))
    }

    func testListKeepsTheSelectionVisibleWhenScrolling() {
        var list = ListState()
        list.set((0..<30).map { Row(title: "row \($0)", target: .folder("/\($0)")) })
        list.last()
        let out = list.render(height: 8, width: 30, color: false)
        XCTAssertEqual(out.count, 8)
        XCTAssertTrue(out.contains { $0.contains("› row 29") }, "selected row is drawn, not covered by a hint")
        XCTAssertTrue(out.first!.contains("↑ more"))
    }

    func testWrap() {
        XCTAssertEqual(wrap("one two three four five", 12), ["one two", "three four", "five"])
    }
}

final class ProgressTests: XCTestCase {
    func testBarFollowsTheSlowerOfBytesAndItems() {
        // The one big file is done, thousands of small ones are not.
        XCTAssertEqual(FrameBuilder.fraction(bytes: 400, of: 400, items: 27_000, of: 30_000), 0.9, accuracy: 1e-9)
        XCTAssertEqual(FrameBuilder.fraction(bytes: 100, of: 400, items: 29_000, of: 30_000), 0.25, accuracy: 1e-9)
        XCTAssertEqual(FrameBuilder.fraction(bytes: 0, of: 0, items: 0, of: 0), 1, "nothing to do is done")
        XCTAssertEqual(FrameBuilder.fraction(bytes: 0, of: 0, items: 5, of: 10), 0.5, "metadata-only work counts by items")
    }

    func testTheLiveViewNamesBothFoldersInEveryPhaseAndFits() {
        let stats = Stats()
        let term = Terminal(color: false)
        let frame = FrameBuilder(term: term, stats: stats, dryRun: false)
        let long = "/Volumes/" + String(repeating: "写真", count: 80)
        frame.route = Route(source: "/Users/me/Docs", destination: long)
        for phase in [Phase.scanning, .planning, .syncingFiles, .verifying, .deleting, .flushing] {
            stats.setPhase(phase)
            let l = frame.lines()
            XCTAssertTrue(l[0].contains("From  /Users/me/Docs"), l[0])
            XCTAssertTrue(l[1].contains("To    /Volumes/"), l[1])
            XCTAssertLessThan(columns(l[1]), term.width)
        }
    }

    func testAllowOlderSourceIsWrittenAndParsed() throws {
        var o = Options(); o.source = "a"; o.destination = "b"; o.allowOlderSource = true
        XCTAssertEqual(o.commandLine(), "isync --allow-older-source a b")
        XCTAssertEqual(try Options.parse(["--allow-older-source", "a", "b"])?.allowOlderSource, true)
    }

    func testStepsMatchTheRun() {
        XCTAssertEqual(FrameBuilder.steps(verify: true, delete: true).map { $0.name }, ["Scan", "Plan", "Copy", "Verify", "Delete", "Finish"])
        XCTAssertEqual(FrameBuilder.steps(verify: false, delete: false).map { $0.name }, ["Scan", "Plan", "Copy", "Finish"])
    }
}

final class WidthTests: XCTestCase {
    func testWideCharactersCountTwoColumns() {
        XCTAssertEqual(columns("abc"), 3)
        XCTAssertEqual(columns("فارسی"), 5, "Arabic-script letters are one column each")
        XCTAssertEqual(columns("🙂"), 2)
        XCTAssertEqual(columns("日本"), 4)
        XCTAssertEqual(columns("é"), 1)
    }

    func testClippingNeverOverflowsWithWideCharacters() {
        var l = Line(String(repeating: "🙂", count: 50))
        XCTAssertLessThanOrEqual(columns(l.render(width: 21, color: false)), 21)
        l = Line("پوشه 📁 " + String(repeating: "日", count: 30))
        XCTAssertLessThanOrEqual(columns(l.render(width: 30, color: false)), 30)
    }
}
