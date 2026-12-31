import Foundation
import ISyncCore

// The interactive mode started by `isync` with no arguments. It only *chooses*: its result is
// an ordinary `Options` value that then goes through `execute`, the same path as the command
// line, with every safety check and the same progress display.

struct WizardChoice {
    enum Start { case now, dryRunFirst, twoPass }
    var options: Options
    var start: Start
}

enum WizardOutcome {
    case run(WizardChoice)
    case quit
    case interrupted
}

private struct Cancelled: Error { let interrupted: Bool }

// MARK: - Drawing helpers

/// A line made of styled pieces, cut to the terminal width by visible characters (escape codes
/// are added after cutting, so a long path can never wrap and push the layout down).
struct Line {
    var parts: [(text: String, code: String?)] = []
    private var dropLevel: Int?
    /// What a short window gives up first: 4 spacing, 3 help, 2 notes, 1 commands; 0 never.
    var drop: Int { dropLevel ?? (parts.allSatisfy { $0.text.isEmpty } ? 4 : 0) }
    init(_ text: String = "", _ code: String? = nil, drop: Int? = nil) {
        if !text.isEmpty { parts.append((text, code)) }
        dropLevel = drop
    }
    mutating func add(_ text: String, _ code: String? = nil) { parts.append((text, code)) }
    func render(width: Int, color: Bool, inverse: Bool = false) -> String {
        var out = ""
        var used = 0
        for p in parts {
            let room = width - used
            if room <= 0 { break }
            var t = visible(p.text)
            if columns(t) > room { t = clip(t, room - 1) + "…" }
            used += columns(t)
            // A highlighted row is drawn in reverse video as a whole; per-part colours would cut it up.
            out += color && !inverse && p.code != nil ? "\u{1B}[\(p.code!)m\(t)\u{1B}[0m" : t
        }
        if inverse && color { return "\u{1B}[1;7m" + out + String(repeating: " ", count: max(0, width - used)) + "\u{1B}[0m" }
        return out
    }
}

/// Terminal columns a character takes: 2 for emoji and East Asian wide characters, else 1.
/// (Combining marks are already part of their Character.)
func columns(_ c: Character) -> Int {
    guard let v = c.unicodeScalars.first else { return 0 }
    if v.value < 0x1100 { return 1 }
    if c.unicodeScalars.contains(where: { $0.properties.isEmojiPresentation }) || c.unicodeScalars.contains(where: { $0.value == 0xFE0F }) { return 2 }
    switch v.value {
    case 0x1100...0x115F, 0x2E80...0x303E, 0x3041...0x33FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xA000...0xA4CF,
         0xAC00...0xD7A3, 0xF900...0xFAFF, 0xFE30...0xFE4F, 0xFF00...0xFF60, 0xFFE0...0xFFE6, 0x20000...0x3FFFD:
        return 2
    default:
        return 1
    }
}

func columns(_ s: String) -> Int { s.reduce(0) { $0 + columns($1) } }

/// The longest prefix of `s` that fits in `width` columns.
func clip(_ s: String, _ width: Int) -> String {
    var out = ""
    var used = 0
    for c in s {
        let w = columns(c)
        if used + w > width { break }
        out.append(c); used += w
    }
    return out
}

/// Word-wrap plain text to `width` columns.
func wrap(_ text: String, _ width: Int) -> [String] {
    let w = max(10, width)
    var lines: [String] = []
    var cur = ""
    for word in text.split(separator: " ", omittingEmptySubsequences: false).map(String.init) {
        if cur.isEmpty { cur = word }
        else if cur.count + 1 + word.count <= w { cur += " " + word }
        else { lines.append(cur); cur = word }
        while cur.count > w { lines.append(String(cur.prefix(w))); cur = String(cur.dropFirst(w)) }
    }
    if !cur.isEmpty || lines.isEmpty { lines.append(cur) }
    return lines
}

// MARK: - Lists

enum Target: Equatable {
    case none
    case pair(source: String, destination: String)
    case browse(String)
    case typePath
    case use(String)
    case parent
    case folder(String)
    case setting(Int)
    case start
    case back
}

struct Row {
    var title: String
    var detail: String = ""
    var target: Target = .none
    var header = false
    var code: String? = nil   // colour of the title
    var selectable: Bool { !header && target != .none }
    static func header(_ t: String) -> Row { Row(title: t, header: true) }
    static func blank() -> Row { Row(title: "", header: true) }
}

struct ListState {
    var rows: [Row] = []
    var sel = 0
    var top = 0

    mutating func set(_ rows: [Row], keep: Bool = false) {
        let oldTarget = keep && sel < self.rows.count ? self.rows[sel].target : nil
        self.rows = rows
        if let t = oldTarget, let i = rows.firstIndex(where: { $0.target == t }) { sel = i }
        else { sel = rows.firstIndex(where: { $0.selectable }) ?? 0; top = 0 }
    }
    var current: Row? { sel >= 0 && sel < rows.count && rows[sel].selectable ? rows[sel] : nil }

    mutating func move(_ delta: Int) {
        guard rows.contains(where: { $0.selectable }) else { return }
        var i = sel
        let step = delta > 0 ? 1 : -1
        var remaining = abs(delta)
        while remaining > 0 {
            var j = i + step
            while j >= 0 && j < rows.count && !rows[j].selectable { j += step }
            if j < 0 || j >= rows.count { break }
            i = j; remaining -= 1
        }
        sel = i
    }
    mutating func first() { sel = rows.firstIndex(where: { $0.selectable }) ?? 0 }
    mutating func last() { sel = rows.lastIndex(where: { $0.selectable }) ?? 0 }

    mutating func render(height: Int, width: Int, color: Bool) -> [String] {
        let h = max(1, height)
        // When everything does not fit, the first and last line become "more" hints and the
        // rows scroll between them, so a hint never covers the selected row.
        let scrolling = rows.count > h && h >= 3
        let area = scrolling ? h - 2 : h
        if sel < top { top = sel }
        if sel >= top + area { top = sel - area + 1 }
        if top > 0 && top == sel && rows[top - 1].header && sel - (top - 1) < area { top -= 1 }
        top = max(0, min(top, max(0, rows.count - area)))
        var out: [String] = []
        if scrolling { out.append(Line(top > 0 ? "   ↑ more" : "", "2").render(width: width, color: color)) }
        for i in top..<min(rows.count, top + area) {
            let r = rows[i]
            var l = Line()
            if r.header {
                l.add(r.title.isEmpty ? "" : " " + r.title, "1;4")
                out.append(l.render(width: width, color: color))
                continue
            }
            let selected = i == sel
            l.add(selected ? " › " : "   ", selected ? "1;36" : nil)
            l.add(r.title, selected ? "1" : r.code)
            if !r.detail.isEmpty { l.add("   " + r.detail, "2") }
            out.append(l.render(width: width, color: color, inverse: selected))
        }
        if scrolling {
            while out.count < h - 1 { out.append("") }
            out.append(Line(top + area < rows.count ? "   ↓ more" : "", "2").render(width: width, color: color))
        }
        while out.count < h { out.append("") }
        return out
    }
}

// MARK: - Wizard

/// What the wizard needs from a terminal. RawTerminal in real use; a scripted one in tests.
protocol Screen: AnyObject {
    var size: (cols: Int, rows: Int) { get }
    func readKey(timeoutMs: Int32) -> Key?
    func draw(_ lines: [String])
    func close()
}
extension RawTerminal: Screen {}

final class Wizard {
    private let term: Screen
    private let color: Bool
    private let history: [RunRecord]
    private let home: String
    private let cwd: String
    /// Timeouts since the lists were last rebuilt. Rebuilding probes every drive and re-reads the
    /// open folder, so it happens every few seconds (to notice a drive coming or going), not on
    /// every 250 ms redraw.
    private var idle = 0
    /// Folder listings while a path is typed: each key would otherwise re-read (and stat every
    /// entry of) the folder being typed into.
    private var listings: [String: [String]] = [:]
    private(set) var source = ""
    private(set) var destination = ""
    private var message: (text: String, code: String)? = nil

    init() {
        color = ProcessInfo.processInfo.environment["NO_COLOR"] == nil
        history = HistoryStore.standard.load()
        home = NSHomeDirectory()
        cwd = FileManager.default.currentDirectoryPath
        term = RawTerminal()
    }

    init(screen: Screen, history: [RunRecord], home: String, cwd: String) {
        color = false
        self.history = history
        self.home = home
        self.cwd = cwd
        term = screen
    }

    /// On a timeout: true every ~3 s, when the caller should rebuild its rows.
    private func rebuildDue() -> Bool {
        idle += 1
        if idle < 12 { return false }
        idle = 0
        return true
    }

    func run() -> WizardOutcome {
        defer { term.close() }
        do {
            var step = 0
            while true {
                switch step {
                case 0:
                    switch try pickSource() {
                    case .some(true): step = 2       // a recent pair: straight to the review
                    case .some(false): step = 1
                    case .none: return .quit
                    }
                case 1:
                    step = try pickDestination() ? 2 : 0
                default:
                    if let choice = try review() { return .run(choice) }
                    step = 1
                }
            }
        } catch let c as Cancelled {
            return c.interrupted ? .interrupted : .quit
        } catch {
            return .quit
        }
    }

    // MARK: frame

    private func title(_ step: Int, _ what: String) -> [Line] {
        var l = Line(" isync \(Scanner.version) ", "1;7")
        l.add("  interactive backup", "2")
        var s = Line()
        for (i, name) in ["What", "Where", "How"].enumerated() {
            let n = i + 1
            if i > 0 { s.add("  ›  ", "2") }
            s.add("\(n) \(name)", n == step ? "1;36" : (n < step ? "32" : "2"))
        }
        s.add("    " + what, "1")
        // From and To stay in view in every step (never dropped in a short window).
        return [l, s] + route(from: step == 1 ? nil : source, to: step == 3 ? destination : nil) + [Line()]
    }

    /// The two folders; nil while that one is still being chosen.
    private func route(from: String?, to: String?) -> [Line] {
        let room = max(16, term.size.cols - 8)
        func line(_ label: String, _ path: String?, _ open: String) -> Line {
            var l = Line(label, "2")
            if let path { l.add(fitColumns(pretty(path), room), "1") } else { l.add(open, "2") }
            return l
        }
        return [line(" From  ", from, "choose below"), line(" To    ", to, from == nil ? "next step" : "choose below")]
    }

    private func show(header: [Line], list: inout ListState, footer: [Line]) {
        let (w, h) = term.size
        var head = header
        var foot = footer
        if let m = message { foot.insert(Line(" " + m.text, m.code), at: max(0, foot.count - 1)) }
        // In a short window, give up optional lines until the list keeps a usable height.
        let listNeed = min(max(1, list.rows.count), 6)
        for level in [4, 3, 2, 1] {
            while head.count + foot.count + listNeed > h {
                // Commands go as a whole: half a command line would be worse than none.
                if level == 1, foot.contains(where: { $0.drop == 1 }) { foot.removeAll { $0.drop == 1 }; continue }
                if let i = foot.lastIndex(where: { $0.drop == level }) { foot.remove(at: i) }
                else if let i = head.lastIndex(where: { $0.drop == level }) { head.remove(at: i) }
                else { break }
            }
        }
        var lines = head.map { $0.render(width: w, color: color) }
        let listHeight = max(1, h - lines.count - foot.count)
        lines += list.render(height: listHeight, width: w, color: color)
        lines += foot.map { $0.render(width: w, color: color) }
        term.draw(Array(lines.prefix(max(h, 1))))
    }

    private func keyHints(_ pairs: [(String, String)]) -> Line {
        var l = Line(" ")
        for (i, p) in pairs.enumerated() {
            if i > 0 { l.add("  ") }
            l.add(p.0, "1;36"); l.add(" " + p.1, "2")
        }
        return l
    }

    /// Next key; nil on a timeout (the caller redraws, which picks up a resized window).
    private func key() throws -> Key? {
        guard let k = term.readKey(timeoutMs: 250) else { return nil }
        idle = 0
        if k == .interrupt { throw Cancelled(interrupted: true) }
        return k
    }

    private func pretty(_ path: String) -> String {
        path == home ? "~" : (path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path)
    }

    // MARK: places

    private struct Volume { let path: String; let name: String; let probe: FolderProbe }

    private func volumes() -> [Volume] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: "/Volumes") else { return [] }
        return names.sorted().compactMap { name in
            if name.hasPrefix(".") { return nil }
            let p = "/Volumes/" + name
            guard Scanner.canonicalPath(p) == p else { return nil }   // the startup disk is a link to /
            let probe = FolderProbe.probe(p)
            return probe.exists && probe.isVolumeRoot ? Volume(path: p, name: name, probe: probe) : nil
        }
    }

    private func space(_ p: FolderProbe) -> String {
        p.totalBytes > 0 ? "\(p.fsType) · \(Format.bytes(p.freeBytes)) free of \(Format.bytes(p.totalBytes))" : p.fsType
    }

    private func placeRows() -> [Row] {
        var rows: [Row] = []
        if cwd != home && cwd != "/" { rows.append(Row(title: "This folder", detail: pretty(cwd), target: .browse(cwd))) }
        rows.append(Row(title: "Home", detail: "~", target: .browse(home)))
        for v in volumes() { rows.append(Row(title: v.name, detail: "\(v.path) · \(space(v.probe))", target: .browse(v.path))) }
        rows.append(Row(title: "Startup disk", detail: "/ · " + space(FolderProbe.probe("/")), target: .browse("/")))
        rows.append(Row(title: "Type a path…", target: .typePath))
        return rows
    }

    // MARK: step 1 — source

    /// true: a recent pair was picked (source and destination set); false: source set; nil: quit.
    private func pickSource() throws -> Bool? {
        var list = ListState()
        func build() {
            var rows: [Row] = []
            let pairs = history.recentPairs()
            if !pairs.isEmpty {
                rows.append(.header("Repeat a recent backup"))
                for r in pairs {
                    let status = r.synced ? "SYNCED" : (r.dryRun ? "dry run only" : "NOT finished")
                    let room = max(12, (term.size.cols - 34) / 2)
                    rows.append(Row(title: "\(Format.fit(pretty(r.source), room))  →  \(Format.fit(pretty(r.destination), room))",
                                    detail: "\(status) · \(Advisor.relativeAge(r.date))",
                                    target: .pair(source: r.source, destination: r.destination),
                                    code: r.synced ? nil : "33"))
                }
                rows.append(.blank())
            }
            rows.append(.header("Back up a folder or drive"))
            rows += placeRows()
            list.set(rows, keep: true)
        }
        build()
        while true {
            show(header: title(1, "Choose what to back up"), list: &list,
                 footer: [Line(), keyHints([("↑↓", "move"), ("Enter", "back up this"), ("→", "look inside"), ("/", "type a path"), ("q", "quit")])])
            guard let k = try key() else { if rebuildDue() { build() }; continue }
            message = nil
            switch k {
            case .up: list.move(-1)
            case .down: list.move(1)
            case .pageUp: list.move(-10)
            case .pageDown: list.move(10)
            case .home: list.first()
            case .end: list.last()
            case .char("q"), .escape: return nil
            case .char(let c) where c == "/" || c == "~":
                if let chosen = try typePath(forSource: true, initial: String(c)) { source = chosen; return false }
                build()
            case .enter, .right:
                switch list.current?.target {
                case .pair(let s, let d)?:
                    guard FileManager.default.fileExists(atPath: s) else {
                        message = ("▲ \(s) is not available — is the drive connected?", "33"); continue
                    }
                    source = s; destination = d; return true
                case .browse(let p)?:
                    // Enter takes the place itself; → looks inside it to pick a folder there.
                    if k == .enter { source = Scanner.canonicalPath(p) ?? p; return false }
                    if let chosen = try browse(p, forSource: true) { source = chosen; return false }
                case .typePath?:
                    if let chosen = try typePath(forSource: true, initial: "") { source = chosen; return false }
                default: break
                }
                build()
            default: break
            }
        }
    }

    // MARK: step 2 — destination

    private func pickDestination() throws -> Bool {
        var list = ListState()
        func build() {
            var rows: [Row] = []
            // A volume on the source's own disk fails with it: not a backup, so not suggested.
            let srcDisk = FolderProbe.probe(source).disk
            let vols = volumes().filter { $0.probe.disk != srcDisk }.map { $0.path }
            let candidates = Advisor.destinationCandidates(source: source, history: history, volumes: vols,
                                                           exists: { FileManager.default.fileExists(atPath: $0) })
            if !candidates.isEmpty {
                rows.append(.header("Suggested"))
                for c in candidates { rows.append(Row(title: pretty(c.path), detail: c.reason, target: .use(c.path))) }
                rows.append(.blank())
            }
            rows.append(.header("Choose a folder"))
            rows += placeRows().map { r in
                var r = r
                if case .browse(let p) = r.target, FolderProbe.probe(p).disk == srcDisk {
                    r.detail += " · same disk as the source"
                }
                return r
            }
            list.set(rows, keep: true)
        }
        build()
        while true {
            show(header: title(2, "Choose where to back it up"), list: &list,
                 footer: [Line(), keyHints([("↑↓", "move"), ("Enter", "back up here"), ("→", "look inside"), ("/", "type a path"), ("Esc", "back"), ("q", "quit")])])
            guard let k = try key() else { if rebuildDue() { build() }; continue }
            message = nil
            switch k {
            case .up: list.move(-1)
            case .down: list.move(1)
            case .pageUp: list.move(-10)
            case .pageDown: list.move(10)
            case .home: list.first()
            case .end: list.last()
            case .escape, .left: return false
            case .char("q"): throw Cancelled(interrupted: false)
            case .char(let c) where c == "/" || c == "~":
                if let chosen = try typePath(forSource: false, initial: String(c)) { destination = chosen; return true }
                build()
            case .enter, .right:
                switch list.current?.target {
                case .use(let p)?:
                    destination = p; return true
                case .browse(let p)?:
                    if k == .enter { destination = Scanner.canonicalPath(p) ?? p; return true }
                    if let chosen = try browse(p, forSource: false) { destination = chosen; return true }
                case .typePath?:
                    if let chosen = try typePath(forSource: false, initial: "") { destination = chosen; return true }
                default: break
                }
                build()
            default: break
            }
        }
    }

    // MARK: folder browser

    private func subdirectories(_ dir: String, hidden: Bool) -> (names: [String], error: String?) {
        do {
            let names = try FileManager.default.contentsOfDirectory(atPath: dir)
            let dirs = names.filter { name in
                if !hidden && name.hasPrefix(".") { return false }
                var st = stat()
                let p = dir == "/" ? "/" + name : dir + "/" + name
                return stat(p, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR
            }
            return (dirs.sorted { $0.localizedStandardCompare($1) == .orderedAscending }, nil)
        } catch {
            return ([], (error as NSError).localizedFailureReason ?? error.localizedDescription)
        }
    }

    private func join(_ dir: String, _ name: String) -> String { dir == "/" ? "/" + name : dir + "/" + name }

    private func browse(_ start: String, forSource: Bool) throws -> String? {
        var dir = Scanner.canonicalPath(start) ?? start
        var filter = ""
        var hidden = false
        var list = ListState()
        let srcName = Advisor.folderName(source)
        // Typing a filter rebuilds on every key: read the folder once, not once per key.
        var cache: (key: String, names: [String], error: String?)? = nil
        func build(keep: Bool, reread: Bool = false) {
            let key = (hidden ? "." : "") + dir
            if reread || cache?.key != key { let r = subdirectories(dir, hidden: hidden); cache = (key, r.names, r.error) }
            let names = cache!.names, error = cache!.error
            var rows: [Row] = []
            if forSource {
                rows.append(Row(title: "✔ Back up this folder", detail: pretty(dir), target: .use(dir), code: "32"))
            } else {
                let sub = join(dir, srcName)
                if !FileManager.default.fileExists(atPath: sub) && sub != source {
                    rows.append(Row(title: "✔ Back up into a new folder “\(srcName)” here", detail: pretty(sub), target: .use(sub), code: "32"))
                }
                rows.append(Row(title: "✔ Back up into this folder", detail: pretty(dir), target: .use(dir), code: "32"))
            }
            if dir != "/" { rows.append(Row(title: "..", detail: "up to " + pretty((dir as NSString).deletingLastPathComponent), target: .parent)) }
            if let error { rows.append(Row(title: "cannot read this folder: \(error)", header: true)) }
            let shown = filter.isEmpty ? names : names.filter { $0.localizedCaseInsensitiveContains(filter) }
            for n in shown {
                let p = join(dir, n)
                var detail = ""
                if !forSource && n == srcName { detail = "same name as the source" }
                if p == source { detail = "the source" }
                rows.append(Row(title: n + "/", detail: detail, target: .folder(p)))
            }
            if shown.isEmpty && error == nil {
                rows.append(Row(title: filter.isEmpty ? "(no folders inside)" : "(no folder matches “\(filter)”)", header: true))
            }
            list.set(rows, keep: keep)
            // While filtering, jump to the first match so Enter opens it.
            if !filter.isEmpty, let i = rows.firstIndex(where: { if case .folder = $0.target { return true }; return false }) { list.sel = i }
        }
        func go(_ path: String) { dir = path; filter = ""; build(keep: false) }
        build(keep: false)
        while true {
            var head = title(forSource ? 1 : 2, forSource ? "Choose what to back up" : "Choose where to back it up")
            var here = Line(" In  ", "2"); here.add(pretty(dir), "1;36")
            head.append(here)
            if !filter.isEmpty { var f = Line(" Filter  ", "2"); f.add(filter + "▏", "1;33"); head.append(f) }
            head.append(Line())
            show(header: head, list: &list, footer: [Line(), keyHints([("↑↓", "move"), ("Enter", forSource ? "back up this" : "back up here"),
                                                                       ("→", "look inside"), ("←", "up"), ("Esc", "back"), ("type", "filter"),
                                                                       ("/", "path"), (".", hidden ? "hide hidden" : "show hidden")])])
            guard let k = try key() else { if rebuildDue() { build(keep: true, reread: true) }; continue }
            message = nil
            switch k {
            case .up: list.move(-1)
            case .down: list.move(1)
            case .pageUp: list.move(-10)
            case .pageDown: list.move(10)
            case .home: list.first()
            case .end: list.last()
            case .escape:
                if filter.isEmpty { return nil }
                filter = ""; build(keep: false)
            case .left:
                if dir != "/" { go((dir as NSString).deletingLastPathComponent) }
            case .backspace:
                // Only edits the filter: one Backspace too many must not leave the folder.
                if !filter.isEmpty { filter.removeLast(); build(keep: false) }
            case .right:
                if case .folder(let p)? = list.current?.target { go(p) }
                else if case .parent? = list.current?.target { go((dir as NSString).deletingLastPathComponent) }
            case .enter:
                switch list.current?.target {
                case .use(let p)?: return p
                case .parent?: go((dir as NSString).deletingLastPathComponent)
                case .folder(let p)?: return p
                default: break
                }
            case .char(let c) where filter.isEmpty && (c == "/" || c == "~"):
                if let p = try typePath(forSource: forSource, initial: c == "~" ? "~/" : "/") { return p }
            case .char(".") where filter.isEmpty:
                hidden.toggle(); build(keep: true)
            case .char(let c):
                filter.append(c); build(keep: false)
            case .space:
                filter.append(" "); build(keep: false)
            default: break
            }
        }
    }

    // MARK: typed path

    private func expand(_ s: String) -> String {
        var p = Wizard.unescape(s)
        if p == "~" { p = home } else if p.hasPrefix("~/") { p = home + p.dropFirst(1) }
        if !p.hasPrefix("/") { p = cwd + "/" + p }
        return (p as NSString).standardizingPath
    }

    /// A path as a shell or Finder writes it: a folder dragged into Terminal arrives as
    /// `/Users/me/My\ Folder ` (backslash escapes, trailing space), some apps quote it instead.
    static func unescape(_ s: String) -> String {
        var t = s.trimmingCharacters(in: .whitespaces)
        // `/a/Box\  `: the folder is called "Box ", only the last space is not part of its name.
        if s.contains(t + " "), t.reversed().prefix(while: { $0 == "\\" }).count % 2 == 1 { t += " " }
        if t.count >= 2, let q = t.first, q == "'" || q == "\"", t.last == q { return String(t.dropFirst().dropLast()) }
        return unbackslash(t)
    }

    /// Removes shell backslash escapes, keeping spaces (a name being typed may end in one).
    static func unbackslash(_ s: String) -> String {
        guard s.contains("\\") else { return s }
        var out = ""
        var escaped = false
        for c in s {
            if escaped { out.append(c); escaped = false }
            else if c == "\\" { escaped = true }
            else { out.append(c) }
        }
        if escaped { out.append("\\") }
        return out
    }

    /// Exclude patterns as one line to edit. A comma inside a pattern is written `\,`; every other
    /// backslash belongs to the pattern.
    static func patternList(_ patterns: [String]) -> String {
        patterns.map { $0.replacingOccurrences(of: ",", with: "\\,") }.joined(separator: ", ")
    }

    static func patterns(in line: String) -> [String] {
        var out = [""]
        for c in line {
            if c != "," { out[out.count - 1].append(c) }
            else if out[out.count - 1].hasSuffix("\\") { out[out.count - 1].removeLast(); out[out.count - 1].append(c) }
            else { out.append("") }
        }
        return out.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// A real name as it has to stand in the typed text, so that reading it back gives the same name.
    private static func backslashed(_ s: String) -> String { s.replacingOccurrences(of: "\\", with: "\\\\") }

    /// Folders that could finish the path being typed. `head` is the text up to and including
    /// the last "/" (escapes removed), `dir` the folder it names; folders whose name starts with
    /// what follows come first, then those that only contain it.
    struct Matches { var head: String; var dir: String; var partial: String; var names: [String]; var starting: Int }

    private func matches(_ text: String) -> Matches {
        let t = Wizard.unbackslash(text.hasPrefix(" ") ? String(text.drop { $0 == " " }) : text)
        let slash = t.lastIndex(of: "/")
        let head = slash.map { String(t[...$0]) } ?? ""
        let partial = slash.map { String(t[t.index(after: $0)...]) } ?? t
        var dir = head.isEmpty ? cwd : head
        if dir == "~/" || dir.hasPrefix("~/") { dir = home + dir.dropFirst(1) }
        if !dir.hasPrefix("/") { dir = cwd + "/" + dir }
        if dir.count > 1 && dir.hasSuffix("/") { dir.removeLast() }
        dir = (dir as NSString).standardizingPath
        let key = (partial.hasPrefix(".") ? "." : "") + dir
        let all = listings[key] ?? subdirectories(dir, hidden: partial.hasPrefix(".")).names
        listings[key] = all
        let p = partial.lowercased()
        let starts = all.filter { $0.lowercased().hasPrefix(p) }
        // One letter matches half the folder; "contains" helps only once the text is specific.
        let contains = p.count < 2 ? [] : all.filter { !$0.lowercased().hasPrefix(p) && $0.lowercased().contains(p) }
        return Matches(head: head, dir: dir, partial: partial, names: starts + contains, starting: starts.count)
    }

    /// Tab without a highlighted folder: extend the text as far as all matches agree.
    private func complete(_ text: String) -> String {
        let m = matches(text)
        let starts = Array(m.names.prefix(m.starting))
        guard let first = starts.first else { return text }
        if starts.count == 1 { return Wizard.backslashed(m.head + first) + "/" }
        var common = first
        for n in starts.dropFirst() { while !n.lowercased().hasPrefix(common.lowercased()) { common.removeLast() } }
        return common.count > m.partial.count ? Wizard.backslashed(m.head + common) : text
    }

    private func typePath(forSource: Bool, initial: String) throws -> String? {
        var text = initial
        listings = [:]
        var pick: Int? = nil          // highlighted folder in the list; nil: the typed text
        var error: String? = nil
        var list = ListState()
        while true {
            let m = matches(text)
            var head = title(forSource ? 1 : 2, forSource ? "Type the folder to back up" : "Type where to back it up")
            var input = Line(" Path  ", "2"); input.add(text, "1"); input.add("▏", "36")
            head.append(input)
            if let error { head.append(Line(" ▲ " + error, "33")) }
            head.append(Line())
            var rows: [Row] = [.header(m.names.isEmpty
                ? (m.partial.isEmpty ? "No folders in \(pretty(m.dir))" : "No folder in \(pretty(m.dir)) matches “\(m.partial)”")
                : "Folders in \(pretty(m.dir))")]
            for (i, n) in m.names.enumerated() {
                if i == m.starting { rows.append(.header("Also containing “\(m.partial)”")) }
                rows.append(Row(title: n + "/", target: .folder(join(m.dir, n))))
            }
            list.rows = rows
            if let i = pick { pick = min(i, m.names.count - 1); if pick! < 0 { pick = nil } }
            list.sel = pick.map { $0 + 1 + ($0 >= m.starting ? 1 : 0) } ?? -1
            if pick == nil { list.top = 0 }
            show(header: head, list: &list, footer: [Line(), keyHints([("↑↓", "pick"), ("Tab →", "complete"),
                                                                       ("Enter", "use this path"), ("Esc", "back")])])
            guard let k = try key() else { continue }
            error = nil
            func use(_ p: String) -> String? {
                var st = stat()
                if stat(p, &st) == 0 {
                    guard (st.st_mode & S_IFMT) == S_IFDIR else { error = "\(p) is not a folder"; return nil }
                    return Scanner.canonicalPath(p) ?? p
                }
                if forSource { error = "\(p) does not exist"; return nil }
                let parent = (p as NSString).deletingLastPathComponent
                guard let cp = Scanner.canonicalPath(parent), stat(cp, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else {
                    error = "neither \(p) nor its parent folder exists"; return nil
                }
                return join(cp, (p as NSString).lastPathComponent)   // created when the run starts
            }
            switch k {
            case .escape:
                if pick != nil { pick = nil } else { return nil }
            case .down: if !m.names.isEmpty { pick = min((pick ?? -1) + 1, m.names.count - 1) }
            case .up: if let i = pick { pick = i == 0 ? nil : i - 1 }
            case .pageDown: if !m.names.isEmpty { pick = min((pick ?? -1) + 10, m.names.count - 1) }
            case .pageUp: if let i = pick { pick = i < 10 ? nil : i - 10 }
            case .tab, .right:
                if let i = pick { text = Wizard.backslashed(m.head + m.names[i]) + "/"; pick = nil }
                else { text = complete(text) }
            case .backspace: if !text.isEmpty { text.removeLast() }; pick = nil
            case .char(let c): text.append(c); pick = nil
            case .space: text.append(" "); pick = nil
            case .enter:
                // A folder picked from the list is a real name, not typed text: nothing in it is an escape.
                if let p = use(pick.map { join(m.dir, m.names[$0]) } ?? expand(text)) { return p }
            default: break
            }
        }
    }

    // MARK: step 3 — review and options

    private enum Check: Int { case quick, hash, twoPass }

    private func review() throws -> WizardChoice? {
        var srcProbe = FolderProbe.probe(source)
        var dstProbe = FolderProbe.probe(destination)
        var suggestion = Advisor.suggest(source: srcProbe, destination: dstProbe, history: history)

        var o = Options()
        var check = Check.quick
        var start = WizardChoice.Start.now
        func applySuggestion() {
            o = Options()
            o.source = source; o.destination = destination
            o.delete = suggestion.delete
            o.compare = suggestion.compare
            o.verify = suggestion.verify
            o.fsync = suggestion.fsync
            o.oneFileSystem = suggestion.oneFileSystem
            o.excludes = suggestion.excludes
            o.useDefaultExcludes = suggestion.useDefaultExcludes
            check = suggestion.compare == .hash ? .hash : .quick
            start = suggestion.dryRunFirst ? .dryRunFirst : .now
        }
        applySuggestion()
        let suggestedCheck = check
        let suggestedStart = start

        // Same refusals `execute` would make, shown before the user presses Start.
        func problem() -> String? {
            if relative(source, to: destination) == "" { return "Source and destination are the same folder." }
            if isInside(source, destination) { return "The source is inside the destination. Choose another destination." }
            return nil
        }

        var list = ListState()
        func yesNo(_ b: Bool) -> String { b ? "on" : "off" }
        func build() {
            var rows: [Row] = []
            if let safer = suggestion.saferDestination {
                rows.append(Row(title: "Use \(pretty(safer)) instead", detail: "a folder of its own — recommended", target: .setting(100), code: "33"))
                rows.append(.blank())
            }
            // Rows start at the suggested values; only a change away from a suggestion is marked.
            func setting(_ id: Int, _ label: String, _ value: String, suggested: Bool, locked: Bool = false) {
                rows.append(Row(title: label.padding(toLength: 22, withPad: " ", startingAt: 0) + value,
                                detail: locked ? "set by the 2-pass copy" : (suggested ? "" : "★ changed from the suggestion"),
                                target: .setting(id), code: locked ? "2" : (suggested ? nil : "33")))
            }
            let two = check == .twoPass
            setting(0, "Mode", o.delete ? "Mirror — also delete what is gone from the source" : "Back up — keep files that are only in the backup",
                    suggested: o.delete == suggestion.delete)
            setting(1, "Check files", check == .quick ? "Quick — size and time, hash when in doubt"
                                    : check == .hash ? "Full audit — SHA-256 of every file, both sides"
                                                     : "Fast first copy, then full audit (2 passes)",
                    suggested: check == suggestedCheck)
            setting(2, "Verify each copy", two ? "on, in pass 2" : yesNo(o.verify), suggested: o.verify == suggestion.verify, locked: two)
            setting(3, "Flush each file", two ? "off in pass 1" : yesNo(o.fsync), suggested: o.fsync == suggestion.fsync, locked: two)
            setting(4, "Stay on this volume", yesNo(o.oneFileSystem), suggested: o.oneFileSystem == suggestion.oneFileSystem)
            setting(5, "Skip macOS clutter", yesNo(o.useDefaultExcludes), suggested: o.useDefaultExcludes == suggestion.useDefaultExcludes)
            setting(6, "Exclude", o.excludes.isEmpty ? "nothing else" : Wizard.patternList(o.excludes), suggested: o.excludes == suggestion.excludes)
            setting(7, "Start with", start == .dryRunFirst ? "a dry run, then ask before changing anything" : "the real run",
                    suggested: start == suggestedStart || two)
            rows.append(.blank())
            rows.append(Row(title: "▶  Start", detail: problem() ?? "", target: .start, code: problem() == nil ? "1;32" : "2"))
            rows.append(Row(title: "‹  Back to destination", target: .back))
            list.set(rows, keep: true)
        }
        build()
        list.sel = list.rows.firstIndex { $0.target == .start } ?? 0

        func help(_ id: Int) -> String {
            switch id {
            case 100: return "The destination holds other things. A folder named after the source keeps the backup separate, so Mirror can never touch them."
            case 0: return o.delete
                ? "Items that exist only in the backup are listed, and you are asked before they are deleted (after copying and verifying). A folder that became a file or link is replaced without asking."
                : "Nothing is ever deleted from the backup. Files you deleted in the source stay in the backup."
            case 1: switch check {
                case .quick: return "Files with the same size and time are trusted; new and changed files are copied and read back to verify."
                case .hash: return "Reads every byte on both sides and repairs what differs. Catches silent corruption (bit rot); takes as long as reading everything."
                case .twoPass: return "Pass 1 copies without per-file flush and read-back (fast on hard drives); pass 2 re-reads everything and compares SHA-256."
                }
            case 2: return "Read each copied file back from the destination and compare its SHA-256 with the source."
            case 3: return "Force each file to disk before it counts as done. Safer if the drive is unplugged or power fails mid-run."
            case 4: return "Do not descend into other drives mounted inside the source (-x)."
            case 5: return "Skip .DS_Store, .Spotlight-V100, .fseventsd, .Trashes and similar volume housekeeping."
            case 6: return "Names or paths to skip, comma separated: node_modules, *.tmp, Library/Caches. Write a comma inside a name as “\\,”. Enter to edit."
            case 7: return start == .dryRunFirst
                ? "First prints everything that would change, without changing anything. Then asks whether to run for real."
                : "Starts copying right away."
            default: return ""
            }
        }

        func commands() -> [String] {
            var a = o, b = o
            switch check {
            case .twoPass:
                a.fsync = false; a.verify = false; a.compare = .quick
                b.compare = .hash
                return [a.commandLine(), b.commandLine()]
            default:
                if start == .dryRunFirst { a.dryRun = true; return [a.commandLine(), b.commandLine()] }
                return [o.commandLine()]
            }
        }

        while true {
            let (w, _) = term.size
            var head = title(3, "Check the settings and start")
            let room = max(16, w - 40)
            var l1 = Line(" From  ", "2"); l1.add(fitColumns(pretty(source), room), "1"); l1.add("   " + srcProbe.fsType + (srcProbe.isVolumeRoot ? " · whole volume" : ""), "2")
            var l2 = Line(" To    ", "2"); l2.add(fitColumns(pretty(destination), room), "1")
            l2.add("   " + (dstProbe.exists ? (dstProbe.isEmpty ? "empty" : "\(dstProbe.names.count) items at top level") : "will be created")
                   + " · " + space(dstProbe), "2")
            head.replaceSubrange(2...3, with: [l1, l2])   // the same two lines, with more detail
            for n in suggestion.notes {
                let (mark, code) = n.level == .warning ? ("▲ ", "33") : (n.level == .tip ? ("★ ", "32") : ("ℹ ", "36"))
                for (i, t) in wrap(n.text, w - 4).enumerated() {
                    var l = Line(" " + (i == 0 ? mark : "  "), code, drop: n.level == .warning ? 0 : 2)
                    l.add(t, n.level == .warning ? "33" : nil)
                    head.append(l)
                }
            }
            if !suggestion.notes.isEmpty { head.append(Line()) }

            let enterHint: String
            switch list.current?.target {
            case .start?: enterHint = "start"
            case .back?: enterHint = "go back"
            case .setting(6)?: enterHint = "edit"
            case .setting(100)?: enterHint = "use it"
            default: enterHint = "change"
            }
            var foot: [Line] = [Line()]
            if case .setting(let id)? = list.current?.target {
                for t in wrap(help(id), w - 4).prefix(3) { foot.append(Line("  " + t, "2", drop: 3)) }
            } else if list.current?.target == .start, let p = problem() {
                foot.append(Line("  ▲ " + p, "33"))
            }
            foot.append(Line(" Command" + (commands().count > 1 ? "s" : ""), "2", drop: 1))
            let cmds = commands()
            for (i, c) in cmds.enumerated() {
                let prefix = cmds.count > 1 ? (i == 0 ? "1. " : (start == .dryRunFirst && check != .twoPass ? "2. if you say yes: " : "2. ")) : ""
                for t in wrap(prefix + c, w - 4).prefix(3) { foot.append(Line("   " + t, "36", drop: 1)) }
            }
            foot.append(keyHints([("↑↓", "move"), ("←→ Space", "change"), ("Enter", enterHint), ("s", "start"), ("r", "reset"), ("Esc", "back")]))
            show(header: head, list: &list, footer: foot)

            guard let k = try key() else { continue }
            message = nil
            var delta = 0
            if k == .char("s") { list.sel = list.rows.firstIndex { $0.target == .start } ?? list.sel }
            switch k {
            case .up: list.move(-1)
            case .down: list.move(1)
            case .home: list.first()
            case .end: list.last()
            case .escape: return nil
            case .char("q"): throw Cancelled(interrupted: false)
            case .char("r"): applySuggestion(); build()
            case .left: delta = -1
            case .right, .space: delta = 1
            case .enter, .char("s"):
                switch list.current?.target {
                case .start?:
                    if let p = problem() { message = ("▲ " + p, "33"); continue }
                    o.source = source; o.destination = destination
                    return WizardChoice(options: o, start: check == .twoPass ? .twoPass : start)
                case .back?: return nil
                case .setting(6)?:
                    let before = Wizard.patternList(o.excludes)
                    if let edited = try editLine(prompt: "Exclude (comma separated)", initial: before), edited != before {
                        o.excludes = Wizard.patterns(in: edited)
                    }
                    build()
                case .setting(100)?:
                    if let safer = suggestion.saferDestination {
                        destination = safer
                        srcProbe = FolderProbe.probe(source)
                        dstProbe = FolderProbe.probe(destination)
                        suggestion = Advisor.suggest(source: srcProbe, destination: dstProbe, history: history)
                        applySuggestion(); build()
                        list.sel = list.rows.firstIndex { $0.target == .start } ?? 0
                    }
                case .setting?: delta = 1
                default: break
                }
            default: break
            }
            if delta != 0, case .setting(let id)? = list.current?.target {
                switch id {
                case 0: o.delete.toggle()
                case 1:
                    check = Check(rawValue: (check.rawValue + delta + 3) % 3)!
                    o.compare = check == .hash ? .hash : .quick
                    if check == .twoPass { start = .now }
                case 2: if check != .twoPass { o.verify.toggle() }
                case 3: if check != .twoPass { o.fsync.toggle() }
                case 4: o.oneFileSystem.toggle()
                case 5: o.useDefaultExcludes.toggle()
                case 7: if check != .twoPass { start = start == .now ? .dryRunFirst : .now }
                default: break
                }
                build()
            }
        }
    }

    private func editLine(prompt: String, initial: String) throws -> String? {
        var text = initial
        var list = ListState()
        while true {
            var head = title(3, prompt)
            var input = Line(" ", nil); input.add(text, "1"); input.add("▏", "36")
            head += [input, Line()]
            show(header: head, list: &list, footer: [Line(), keyHints([("Enter", "done"), ("Esc", "cancel")])])
            guard let k = try key() else { continue }
            switch k {
            case .escape: return nil
            case .enter: return text
            case .backspace: if !text.isEmpty { text.removeLast() }
            case .char(let c): text.append(c)
            case .space: text.append(" ")
            default: break
            }
        }
    }
}
