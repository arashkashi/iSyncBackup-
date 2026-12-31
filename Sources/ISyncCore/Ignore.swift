import Foundation

/// Exclusion rules. Patterns use shell glob syntax (`fnmatch(3)`):
///   - A pattern without "/" matches the file/directory *name* anywhere in the tree (`*.tmp`, `.DS_Store`).
///   - A pattern containing "/" matches the full path relative to the root (`Library/Caches/*`).
///   - A leading "/" ties the pattern to the root: `/build` is only the top-level `build`.
///   - A trailing "/" restricts the pattern to directories.
/// Excluding a directory excludes its whole subtree.
public struct IgnoreRules {
    /// macOS volume housekeeping that should never be part of a backup.
    public static let defaultPatterns: [String] = [
        ".DS_Store",
        ".Spotlight-V100",
        ".fseventsd",
        ".Trashes",
        ".TemporaryItems",
        ".DocumentRevisions-V100",
        ".PKInstallSandboxManager",
        ".PKInstallSandboxManager-SystemSoftware",
        ".com.apple.timemachine.donotpresent",
        ".MobileBackups",
    ]

    /// Our own temp/state names. Always excluded so a crashed run's leftovers are never mirrored.
    public static let internalPatterns: [String] = [
        ".isync-tmp-*",
        ".isync",
    ]

    struct Rule {
        let pattern: String
        let fullPath: Bool
        let dirOnly: Bool
        /// "/name": only an item directly in the root.
        let rootOnly: Bool
        /// No wildcard: a plain comparison decides, much cheaper than fnmatch for every item.
        let literal: Bool
        /// How a letter is stored matters to this pattern: it has an accented one, or "?" or "[".
        let countsLetters: Bool
    }

    private var rules: [Rule] = []

    public init(patterns: [String] = []) {
        for p in patterns { add(p) }
    }

    public mutating func add(_ raw: String) {
        var p = raw.trimmingCharacters(in: .whitespaces)
        guard !p.isEmpty, !p.hasPrefix("#") else { return }
        var dirOnly = false
        if p.hasSuffix("/") { dirOnly = true; p.removeLast() }
        let anchored = p.hasPrefix("/")
        if anchored { p.removeFirst() }
        guard !p.isEmpty else { return }
        p = p.precomposedStringWithCanonicalMapping
        rules.append(Rule(pattern: p, fullPath: p.contains("/"), dirOnly: dirOnly,
                          rootOnly: anchored && !p.contains("/"),
                          literal: !p.contains(where: { "*?[\\".contains($0) }),
                          countsLetters: p.contains("?") || p.contains("[") || !p.utf8.allSatisfy { $0 < 0x80 }))
        _ = IgnoreRules.characterType
    }

    /// Without this fnmatch works on bytes, and "?" does not match an "é" or a Persian letter.
    private static let characterType: Void = { _ = setlocale(LC_CTYPE, "UTF-8") }()

    public mutating func add(contentsOf patterns: [String]) {
        for p in patterns { add(p) }
    }

    /// Load a `.isyncignore`-style file: one pattern per line, `#` comments, blank lines ignored.
    /// Split as bytes: Windows line ends count as one character with "\n" in a String, and one odd
    /// byte must not switch off every other pattern in the file.
    public mutating func load(file path: String) throws {
        var bytes = try Data(contentsOf: URL(fileURLWithPath: path))[...]
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { bytes = bytes.dropFirst(3) }   // byte order mark
        for line in bytes.split(whereSeparator: { $0 == 0x0A || $0 == 0x0D }) {
            add(String(decoding: line, as: UTF8.self))
        }
    }

    /// `load`, if there is such a file (false: there is none). One that exists but cannot be read, such
    /// as a link to a drive that is not connected, is an error: never "no rules".
    public mutating func loadIfPresent(file path: String) throws -> Bool {
        var st = stat()
        if lstat(path, &st) != 0 {
            if errno == ENOENT { return false }
            throw FileOpError("open")
        }
        guard stat(path, &st) == 0 else { throw FileOpError("open") }
        // A folder or pipe of that name holds no rules, but someone may think that it does.
        guard st.st_mode & S_IFMT == S_IFREG else { throw FileOpError("open", "not a file") }
        guard access(path, R_OK) == 0 else { throw FileOpError("open") }
        try load(file: path)
        return true
    }

    public var isEmpty: Bool { rules.isEmpty }
    public var count: Int { rules.count }

    public func matches(relPath: String, name: String, isDirectory: Bool) -> Bool {
        for r in rules {
            if r.dirOnly && !isDirectory { continue }
            if r.rootOnly && relPath.utf8.count != name.utf8.count { continue }
            let subject = r.fullPath ? relPath : name
            // (Swift's "==" already takes both ways to store an accented letter for equal.)
            if r.literal { if r.pattern == subject { return true }; continue }
            let ascii = !r.countsLetters || subject.utf8.allSatisfy { $0 < 0x80 }
            if fnmatch(r.pattern, ascii ? subject : subject.precomposedStringWithCanonicalMapping, 0) == 0 { return true }
        }
        return false
    }
}
