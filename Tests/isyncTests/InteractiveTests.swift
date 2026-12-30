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

    /// A paste longer than one read is cut anywhere: every cut that falls inside a key must be
    /// noticed, and no other, or keys are lost or typing waits for nothing.
    func testACutInsideAKeyIsNoticed() {
        for key in ["é", "ش", "日", "🙂", "\u{1B}[A", "\u{1B}OB", "\u{1B}[15~"] {
            let bytes = Array(("a" + key).utf8)
            XCTAssertFalse(KeyDecoder.endsMidKey(bytes), "\(key.debugDescription) is complete")
            for n in 2..<bytes.count { XCTAssertTrue(KeyDecoder.endsMidKey(Array(bytes[..<n])), "\(key.debugDescription) cut after \(n - 1)") }
        }
        XCTAssertFalse(KeyDecoder.endsMidKey(Array("\u{1B}[Aabc".utf8)))
        XCTAssertFalse(KeyDecoder.endsMidKey([]))
        XCTAssertFalse(KeyDecoder.endsMidKey([0x80, 0x80]), "stray bytes are not waited for")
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
    func testControlCharactersInNamesNeverReachTheTerminal() {
        XCTAssertEqual(visible("پوشه\u{200C}ها 📁 é"), "پوشه\u{200C}ها 📁 é", "ordinary names are untouched")
        XCTAssertEqual(visible("a\u{1B}[2J\r\n\t\u{7F}\u{9B}b"), "a␛[2J␍␊␉␡\u{FFFD}b")
        let evil = "x\u{1B}[2J\nSYNCED"
        let gone = Action(kind: .delete, relPath: evil, src: nil,
                          dst: Entry(relPath: evil, kind: .file, size: 1, mtime: timespec(), mode: 0o644, flags: 0, dev: 1, ino: 1, nlink: 1, linkTarget: nil),
                          reason: "not in source")
        let changes = ChangeList()
        changes.add(gone, "delete")
        let term = Terminal(color: false)
        let shown = DeletionSummary([gone]).lines + changes.all(term) + changes.summary(term, maxLines: 5)
            + Route(source: evil, destination: evil).lines(term, width: 80) + [Line(evil).render(width: 80, color: false)]
        for l in shown { XCTAssertFalse(l.contains("\u{1B}") || l.contains("\n"), l.debugDescription) }
    }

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

    // MARK: live view and change summary

    func testStyledLinesAreCutByVisibleWidth() {
        let s = "\u{1B}[1mbold\u{1B}[0m and \u{1B}[31mred text\u{1B}[0m"
        XCTAssertEqual(clipStyled(s, 80), s, "short lines are left alone")
        let cut = clipStyled(s, 11)
        XCTAssertTrue(cut.hasSuffix("\u{1B}[0m"), "a cut line never leaves a colour switched on")
        XCTAssertEqual(cut.replacingOccurrences(of: "\u{1B}\\[[0-9;]*m", with: "", options: .regularExpression), "bold and re")
        XCTAssertEqual(clipStyled("日本語", 5), "日本", "wide characters count two")
    }

    func testChangesAreGroupedByFolder() {
        func e(_ p: String, _ size: Int64, _ kind: EntryKind = .file) -> Entry {
            Entry(relPath: p, kind: kind, size: size, mtime: timespec(), mode: 0o644, flags: 0, dev: 1, ino: 1, nlink: 1, linkTarget: nil)
        }
        let c = ChangeList()
        XCTAssertTrue(c.isEmpty)
        c.add(Action(kind: .copy, relPath: "Docs/a", src: e("Docs/a", 10), dst: nil, reason: "new"), "would copy (new)")
        c.add(Action(kind: .copy, relPath: "Docs/x/b", src: e("Docs/x/b", 5), dst: e("Docs/x/b", 4), reason: "size changed"), "would copy (size changed)")
        c.add(Action(kind: .hashCompare, relPath: "Docs/c", src: e("Docs/c", 5), dst: e("Docs/c", 5), reason: "mtime changed"), "identical by SHA-256 (mtime changed)")
        c.add(Action(kind: .delete, relPath: "Old/z", src: nil, dst: e("Old/z", 7), reason: "not in source"), "delete")
        c.add(Action(kind: .copy, relPath: "top", src: e("top", 1), dst: nil, reason: "new"), "would copy (new)")
        let g = c.groups(depth: 1)
        XCTAssertEqual(Set(g.keys), ["Docs/", "Old/", "(files directly in the folder)"])
        XCTAssertEqual(g["Docs/"]?.new, 1); XCTAssertEqual(g["Docs/"]?.updated, 1); XCTAssertEqual(g["Docs/"]?.details, 1)
        XCTAssertEqual(g["Old/"]?.deletedBytes, 7)
        let lines = c.summary(Terminal(color: false), maxLines: 2)
        XCTAssertTrue(lines[0].hasPrefix("Old/"), "what is lost comes first")
        XCTAssertEqual(lines.last, "… and 1 more folder")
        XCTAssertEqual(Set(c.groups(depth: 2).keys), ["Docs/", "Docs/x/", "Old/", "(files directly in the folder)"])
        XCTAssertEqual(c.all(Terminal(color: false)).count, 5)
    }
}
