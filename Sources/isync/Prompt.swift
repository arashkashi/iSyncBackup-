import Foundation
import ISyncCore

extension Terminal {
    /// Asks a question and returns the answer in lower case; "" for just Enter or end of input
    /// (every caller treats that as "no"), nil when the user pressed Ctrl-C.
    ///
    /// Not `readLine()`: that keeps waiting after Ctrl-C, and it accepts keys typed long before the
    /// question appeared — a stray "y" during the copy must not approve a deletion nobody has seen.
    func ask(_ question: String, cancellation: Cancellation) -> String? {
        if isatty(STDIN_FILENO) == 1 { tcflush(STDIN_FILENO, TCIFLUSH) }
        // The bell: a question can come up hours into a copy, with nobody looking at the window.
        print(question + (isTTY ? "\u{07}" : ""))
        var line: [UInt8] = []
        while true {
            if cancellation.isCancelled { print("\n"); return nil }
            var fd = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
            let ready = poll(&fd, 1, 100)
            if ready == 0 || (ready < 0 && errno == EINTR) { continue }
            // One byte at a time: what follows the line (piped answers) belongs to the next question.
            var byte: UInt8 = 0
            let n = ready < 0 ? -1 : read(STDIN_FILENO, &byte, 1)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 || byte == UInt8(ascii: "\n") { break }
            line.append(byte)
        }
        return String(decoding: line, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// `ask`, for questions that are yes or no. nil: Ctrl-C.
    func confirm(_ question: String, cancellation: Cancellation) -> Bool? {
        ask(question, cancellation: cancellation).map { $0 == "y" || $0 == "yes" }
    }
}
