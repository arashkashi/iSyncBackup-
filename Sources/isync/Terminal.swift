import Foundation

/// Everything the program says goes through here. Not `FileHandle.write`: that raises an exception
/// when stderr cannot take the text (its disk is full, the terminal is gone, or another program
/// made it non-blocking and it is busy), which would kill a backup because of its log. A busy
/// stderr is waited for; text that cannot be written at all is dropped.
enum Stderr {
    static func write(_ s: String) {
        Array(s.utf8).withUnsafeBytes { buf in
            var off = 0
            while off < buf.count {
                let n = Darwin.write(STDERR_FILENO, buf.baseAddress! + off, buf.count - off)
                if n > 0 { off += n; continue }
                if n < 0 && errno == EINTR { continue }
                guard n < 0 && errno == EAGAIN else { return }
                var fd = pollfd(fd: STDERR_FILENO, events: Int16(POLLOUT), revents: 0)
                _ = poll(&fd, 1, 1000)
            }
        }
    }

    /// Started with stdin, stdout or stderr closed (`2>&-`), the first file opened would take that
    /// number, and messages would be written into it: a file of the backup. Fill the gaps first.
    static func reserveStandardDescriptors() {
        var fd: Int32
        repeat { fd = open("/dev/null", O_RDWR) } while fd >= 0 && fd <= STDERR_FILENO
        if fd >= 0 { Darwin.close(fd) }
    }
}

/// `s` with control characters made visible. A file name may hold line breaks and escape codes;
/// printed as they are, they could clear the screen, hide a line of a deletion list or fake a verdict.
func visible(_ s: String) -> String {
    func isControl(_ v: UInt32) -> Bool { v < 0x20 || (0x7F...0x9F).contains(v) }
    guard s.unicodeScalars.contains(where: { isControl($0.value) }) else { return s }
    var out = String.UnicodeScalarView()
    for u in s.unicodeScalars {
        switch u.value {
        case ..<0x20: out.append(Unicode.Scalar(0x2400 + u.value)!)   // ␛, ␊, ␍ …
        case 0x7F: out.append("\u{2421}")
        case 0x80...0x9F: out.append("\u{FFFD}")
        default: out.append(u)
        }
    }
    return String(out)
}

/// Minimal ANSI terminal driver: a redrawn live status block at the bottom, with ordinary log
/// lines scrolling above it. Writes to stderr so stdout stays clean for piping. Falls back to
/// plain line output when stderr is not a TTY.
final class Terminal {
    let isTTY: Bool
    let color: Bool
    private let lock = NSLock()
    private var liveLines = 0
    private var timer: DispatchSourceTimer?
    private var renderer: (() -> [String])?
    private let queue = DispatchQueue(label: "isync.terminal")
    /// Permanent lines waiting for the next frame while the live block is showing.
    private var queued: [String] = []

    init(color: Bool) {
        isTTY = isatty(STDERR_FILENO) == 1
        self.color = color && isTTY
    }

    var width: Int {
        var ws = winsize()
        if ioctl(STDERR_FILENO, TIOCGWINSZ, &ws) == 0, ws.ws_col > 0 { return Int(ws.ws_col) }
        return 80
    }

    private func raw(_ s: String) {
        Stderr.write(s)
    }

    /// Text without a line break after it (a question).
    func print(_ s: String) { lock.lock(); raw(s); lock.unlock() }

    /// Print a permanent line (above the live block if one is showing). With a live block the line
    /// appears with the next frame, at most 0.1 s later: redrawing the block for every line made
    /// long listings many times slower than the work they describe.
    func log(_ line: String) {
        lock.lock(); defer { lock.unlock() }
        guard renderer != nil else { raw(line + "\n"); return }
        queued.append(line)
        if queued.count >= 2000 { flushQueuedLocked() }
    }

    private func flushQueuedLocked() {
        guard !queued.isEmpty else { return }
        raw((liveLines > 0 ? "\u{1B}[\(liveLines)A\u{1B}[0J" : "") + queued.joined(separator: "\n") + "\n")
        liveLines = 0
        queued.removeAll(keepingCapacity: true)
    }

    func startLive(_ render: @escaping () -> [String]) {
        guard isTTY else { return }
        lock.lock()
        renderer = render
        raw("\u{1B}[?25l") // hide cursor
        lock.unlock()
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: .milliseconds(100))
        t.setEventHandler { [weak self] in self?.frame() }
        t.resume()
        timer = t
    }

    private func frame() {
        lock.lock(); defer { lock.unlock() }
        guard let r = renderer else { return }
        flushQueuedLocked()
        drawLocked(r())
    }

    private func drawLocked(_ lines: [String]) {
        // A line that wraps takes two rows, the next frame then moves up too little and the block
        // creeps down the screen: cut every line to the window here, whoever built it. Lines are
        // overwritten in place rather than cleared first, which would flicker.
        let w = width
        var s = liveLines > 0 ? "\u{1B}[\(liveLines)A" : ""
        for l in lines { s += clipStyled(l, w - 1) + "\u{1B}[K\n" }
        raw(s + "\u{1B}[0J")
        liveLines = lines.count
    }

    /// Stop redrawing and erase the live block.
    func stopLive() {
        timer?.cancel()
        timer = nil
        lock.lock(); defer { lock.unlock() }
        renderer = nil
        flushQueuedLocked()
        if liveLines > 0 {
            raw("\u{1B}[\(liveLines)A\u{1B}[0J")
            liveLines = 0
        }
        if isTTY { raw("\u{1B}[?25h") } // show cursor
    }

    // MARK: styling

    private func wrap(_ s: String, _ code: String) -> String { color ? "\u{1B}[\(code)m\(s)\u{1B}[0m" : s }
    func bold(_ s: String) -> String { wrap(s, "1") }
    func dim(_ s: String) -> String { wrap(s, "2") }
    func green(_ s: String) -> String { wrap(s, "32") }
    func red(_ s: String) -> String { wrap(s, "31") }
    func yellow(_ s: String) -> String { wrap(s, "33") }
    func cyan(_ s: String) -> String { wrap(s, "36") }
}

/// `s` cut to `width` terminal columns; colour codes take no room and are always closed.
func clipStyled(_ s: String, _ width: Int) -> String {
    var out = ""
    var used = 0
    var escape = false
    var styled = false
    for c in s {
        if escape { out.append(c); if c.isLetter { escape = false }; continue }
        if c == "\u{1B}" { out.append(c); escape = true; styled = true; continue }
        let w = columns(c)
        if used + w > width { return out + (styled ? "\u{1B}[0m" : "") }
        out.append(c); used += w
    }
    return out
}

enum Format {
    static let numberFormatter: NumberFormatter = {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.groupingSeparator = ","
        f.usesGroupingSeparator = true
        return f
    }()

    static func count(_ n: Int) -> String {
        numberFormatter.string(from: NSNumber(value: n)) ?? String(n)
    }

    static func bytes(_ b: Int64) -> String {
        let units = ["B", "KB", "MB", "GB", "TB", "PB"]
        var v = Double(b)
        var u = 0
        while v >= 1000 && u < units.count - 1 { v /= 1000; u += 1 }
        return u == 0 ? "\(b) B" : String(format: v < 10 ? "%.2f %@" : (v < 100 ? "%.1f %@" : "%.0f %@"), v, units[u])
    }

    static func rate(_ bytesPerSecond: Double) -> String {
        bytesPerSecond > 0 ? bytes(Int64(bytesPerSecond)) + "/s" : "—"
    }

    static func duration(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "--:--" }
        let s = Int(seconds.rounded())
        if s >= 3600 { return String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60) }
        return String(format: "%02d:%02d", s / 60, s % 60)
    }

    /// Shorten a path in the middle so it fits in `width` columns.
    static func fit(_ s: String, _ width: Int) -> String {
        guard width > 5 else { return "" }
        let chars = Array(s)
        if chars.count <= width { return s }
        let keep = width - 1
        let head = keep / 2
        let tail = keep - head
        return String(chars[0..<head]) + "…" + String(chars[(chars.count - tail)...])
    }

    static func bar(fraction: Double, width: Int) -> String {
        let w = max(4, width)
        let f = min(1, max(0, fraction.isFinite ? fraction : 0))
        let filled = Int((Double(w) * f).rounded(.down))
        return String(repeating: "█", count: filled) + String(repeating: "░", count: w - filled)
    }
}

/// Throughput over a sliding window.
final class RateMeter {
    private var samples: [(t: Double, v: Int64)] = []
    private let window: Double
    init(window: Double = 5) { self.window = window }

    func add(_ v: Int64) {
        let now = Date().timeIntervalSinceReferenceDate
        samples.append((now, v))
        while samples.count > 2, now - samples[0].t > window { samples.removeFirst() }
    }

    var rate: Double {
        guard let first = samples.first, let last = samples.last, last.t > first.t else { return 0 }
        return Double(last.v - first.v) / (last.t - first.t)
    }
}
