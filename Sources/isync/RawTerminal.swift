import Foundation

enum Key: Equatable {
    case up, down, left, right, pageUp, pageDown, home, end
    case enter, escape, backspace, tab, space
    case char(Character)
    case interrupt          // Ctrl-C
}

/// Turns raw bytes from a terminal into keys. Several keys can arrive in one read (fast typing,
/// a paste), and an escape sequence is one key.
enum KeyDecoder {
    static func decode(_ bytes: [UInt8]) -> [Key] {
        var keys: [Key] = []
        var i = 0
        while i < bytes.count {
            let b = bytes[i]
            switch b {
            case 0x1B:
                if i + 1 < bytes.count, bytes[i + 1] == UInt8(ascii: "[") || bytes[i + 1] == UInt8(ascii: "O") {
                    // CSI / SS3: parameters, then a final byte in @…~
                    var j = i + 2
                    while j < bytes.count, !(0x40...0x7E).contains(bytes[j]) { j += 1 }
                    guard j < bytes.count else { keys.append(.escape); i = bytes.count; break }
                    let params = String(decoding: bytes[(i + 2)..<j], as: UTF8.self)
                    switch (bytes[j], params) {
                    case (UInt8(ascii: "A"), _): keys.append(.up)
                    case (UInt8(ascii: "B"), _): keys.append(.down)
                    case (UInt8(ascii: "C"), _): keys.append(.right)
                    case (UInt8(ascii: "D"), _): keys.append(.left)
                    case (UInt8(ascii: "H"), _): keys.append(.home)
                    case (UInt8(ascii: "F"), _): keys.append(.end)
                    case (UInt8(ascii: "~"), "1"), (UInt8(ascii: "~"), "7"): keys.append(.home)
                    case (UInt8(ascii: "~"), "4"), (UInt8(ascii: "~"), "8"): keys.append(.end)
                    case (UInt8(ascii: "~"), "5"): keys.append(.pageUp)
                    case (UInt8(ascii: "~"), "6"): keys.append(.pageDown)
                    default: break   // unknown sequence: swallow it rather than type garbage
                    }
                    i = j + 1
                } else {
                    keys.append(.escape)
                    i += 1
                }
            case 0x0D, 0x0A: keys.append(.enter); i += 1
            case 0x7F, 0x08: keys.append(.backspace); i += 1
            case 0x09: keys.append(.tab); i += 1
            case 0x03: keys.append(.interrupt); i += 1
            case 0x20: keys.append(.space); i += 1
            case 0x0E: keys.append(.down); i += 1     // Ctrl-N
            case 0x10: keys.append(.up); i += 1       // Ctrl-P
            case ..<0x20: i += 1                      // other control keys: ignore
            default:
                // One UTF-8 encoded character.
                let len = b >= 0xF0 ? 4 : b >= 0xE0 ? 3 : b >= 0xC0 ? 2 : 1
                let end = min(bytes.count, i + len)
                if let c = String(bytes: bytes[i..<end], encoding: .utf8)?.first { keys.append(.char(c)) }
                i = end
            }
        }
        return keys
    }

    /// Whether `bytes` stops in the middle of a character or an escape sequence. A long paste
    /// arrives in several reads, and a cut can fall anywhere.
    static func endsMidKey(_ bytes: [UInt8]) -> Bool {
        guard let last = bytes.last else { return false }
        if last == 0x1B { return true }   // Esc itself, or the start of an arrow key
        // An escape sequence: ESC [ or ESC O, then parameters, and no final byte yet.
        if let esc = bytes.lastIndex(of: 0x1B), bytes[esc + 1] == UInt8(ascii: "[") || bytes[esc + 1] == UInt8(ascii: "O"),
           !bytes[(esc + 2)...].contains(where: { (0x40...0x7E).contains($0) }) { return true }
        // A UTF-8 character: its first byte says how many follow.
        guard last >= 0x80, let lead = bytes.lastIndex(where: { $0 >= 0xC0 }) else { return false }
        let length = bytes[lead] >= 0xF0 ? 4 : bytes[lead] >= 0xE0 ? 3 : 2
        return bytes.count - lead < length
    }
}

/// Owns the terminal while the interactive mode runs: no echo, keys one at a time, the
/// alternate screen (so the user's scrollback is left as it was). `close()` — and a crash-safe
/// handler for SIGTERM/SIGHUP — always put it back, so the shell is never left broken.
final class RawTerminal {
    private static var saved = termios()
    private static var active = false
    private var pending: [Key] = []
    private var drawn: (lines: [String], cols: Int, rows: Int)? = nil

    init() {
        tcgetattr(STDIN_FILENO, &RawTerminal.saved)
        var raw = RawTerminal.saved
        // ISIG off: Ctrl-C arrives as a key and leaves the wizard cleanly through close().
        raw.c_lflag &= ~tcflag_t(ICANON | ECHO | ISIG | IEXTEN)
        raw.c_iflag &= ~tcflag_t(IXON | ICRNL)
        withUnsafeMutablePointer(to: &raw.c_cc) {
            $0.withMemoryRebound(to: cc_t.self, capacity: Int(NCCS)) { cc in
                cc[Int(VMIN)] = 1
                cc[Int(VTIME)] = 0
            }
        }
        tcsetattr(STDIN_FILENO, TCSAFLUSH, &raw)
        RawTerminal.active = true
        for sig in [SIGTERM, SIGHUP] {
            signal(sig) { s in
                RawTerminal.restoreForExit()
                _exit(128 + s)
            }
        }
        atexit { RawTerminal.restoreForExit() }
        RawTerminal.write("\u{1B}[?1049h\u{1B}[?25l\u{1B}[H\u{1B}[2J")
    }

    /// Leave the alternate screen and give the terminal back exactly as it was found.
    func close() {
        RawTerminal.restoreForExit()
        for sig in [SIGTERM, SIGHUP] { signal(sig, SIG_DFL) }
    }

    private static func restoreForExit() {
        guard active else { return }
        active = false
        write("\u{1B}[?25h\u{1B}[?1049l")
        tcsetattr(STDIN_FILENO, TCSAFLUSH, &saved)
    }

    static func write(_ s: String) {
        Stderr.write(s)
    }

    var size: (cols: Int, rows: Int) {
        var ws = winsize()
        if ioctl(STDERR_FILENO, TIOCGWINSZ, &ws) == 0, ws.ws_col > 0, ws.ws_row > 0 { return (Int(ws.ws_col), Int(ws.ws_row)) }
        return (80, 24)
    }

    /// Next key, or nil after `timeoutMs` without one (lets the caller notice a resize).
    func readKey(timeoutMs: Int32 = 250) -> Key? {
        if !pending.isEmpty { return pending.removeFirst() }
        var fds = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
        guard poll(&fds, 1, timeoutMs) > 0 else { return nil }
        var buf = [UInt8](repeating: 0, count: 256)
        var n = read(STDIN_FILENO, &buf, buf.count)
        if n <= 0 { return .interrupt }   // stdin closed: treat as cancel
        var bytes = Array(buf[0..<n])
        // The rest of the last key may still be in flight; a real Esc has nothing after it.
        while KeyDecoder.endsMidKey(bytes) {
            var more = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
            guard poll(&more, 1, 40) > 0 else { break }
            n = read(STDIN_FILENO, &buf, buf.count)
            guard n > 0 else { break }
            bytes += buf[0..<n]
        }
        pending = KeyDecoder.decode(bytes)
        return pending.isEmpty ? nil : pending.removeFirst()
    }

    /// Draw a whole frame: every line cleared to the end, nothing below it left over.
    func draw(_ lines: [String]) {
        // The wizard redraws 4 times a second to notice a resize; most frames are the same.
        let (cols, rows) = size
        if let d = drawn, d.cols == cols, d.rows == rows, d.lines == lines { return }
        drawn = (lines, cols, rows)
        var s = "\u{1B}[H"
        for (i, l) in lines.enumerated() {
            s += l + "\u{1B}[K"
            if i < lines.count - 1 { s += "\r\n" }
        }
        s += "\u{1B}[J"
        RawTerminal.write(s)
    }
}
