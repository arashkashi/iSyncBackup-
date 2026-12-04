import Foundation

/// One finished run, as remembered for later suggestions ("you backed this up 3 days ago with
/// --delete"). Only settings and outcome are stored — never anything about the destination's
/// contents — so the history can make suggestions but can never make a run skip work.
public struct RunRecord: Codable, Equatable {
    public var date: Date
    public var source: String
    public var destination: String
    public var dryRun: Bool
    public var delete: Bool
    public var compare: CompareMode
    public var verify: Bool
    public var fsync: Bool
    public var oneFileSystem: Bool
    public var excludes: [String]
    public var useDefaultExcludes: Bool
    public var exitCode: Int32
    public var scannedSource: Int
    public var scannedDestination: Int
    public var bytesCopied: Int64
    public var durationSeconds: Double

    public init(date: Date, source: String, destination: String, dryRun: Bool = false, delete: Bool = false,
                compare: CompareMode = .quick, verify: Bool = true, fsync: Bool = true, oneFileSystem: Bool = false,
                excludes: [String] = [], useDefaultExcludes: Bool = true, exitCode: Int32 = 0,
                scannedSource: Int = 0, scannedDestination: Int = 0, bytesCopied: Int64 = 0, durationSeconds: Double = 0) {
        self.date = date; self.source = source; self.destination = destination; self.dryRun = dryRun
        self.delete = delete; self.compare = compare; self.verify = verify; self.fsync = fsync
        self.oneFileSystem = oneFileSystem; self.excludes = excludes; self.useDefaultExcludes = useDefaultExcludes
        self.exitCode = exitCode; self.scannedSource = scannedSource; self.scannedDestination = scannedDestination
        self.bytesCopied = bytesCopied; self.durationSeconds = durationSeconds
    }

    /// Exit 0 of a real run: the destination mirrored the source at `date`.
    public var synced: Bool { !dryRun && exitCode == 0 }
    /// A real run whose verdict was not SYNCED (errors, warnings, interrupted).
    public var unfinished: Bool { !dryRun && exitCode != 0 && exitCode != 1 }
}

/// Run history in a small JSON file. Reading never fails loudly (a missing or damaged file is an
/// empty history); writing is atomic so a crash cannot leave half a file.
public struct HistoryStore {
    public let path: String?
    public static let maxRecords = 200

    public init(path: String?) { self.path = path }

    /// `~/Library/Application Support/isync/history.json`. `ISYNC_HISTORY` overrides the path;
    /// `ISYNC_HISTORY=off` (or empty) disables the history entirely.
    public static var standard: HistoryStore {
        if let env = ProcessInfo.processInfo.environment["ISYNC_HISTORY"] {
            return HistoryStore(path: env.isEmpty || env == "off" ? nil : env)
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory() + "/Library/Application Support")
        return HistoryStore(path: base.appendingPathComponent("isync/history.json").path)
    }

    public func load() -> [RunRecord] {
        guard let path, let data = FileManager.default.contents(atPath: path) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([RunRecord].self, from: data)) ?? []
    }

    public func append(_ record: RunRecord) throws {
        guard let path else { return }
        var records = load()
        records.append(record)
        if records.count > Self.maxRecords { records.removeFirst(records.count - Self.maxRecords) }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let dir = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try encoder.encode(records).write(to: URL(fileURLWithPath: path), options: .atomic)
    }
}

extension Array where Element == RunRecord {
    /// Newest record for this exact pair (dry runs included unless `realOnly`).
    public func latest(source: String, destination: String, realOnly: Bool = false) -> RunRecord? {
        last { $0.source == source && $0.destination == destination && (!realOnly || !$0.dryRun) }
    }

    /// Distinct source→destination pairs, newest first, judged by their newest real run
    /// (falling back to a dry run when a pair was only ever tried).
    public func recentPairs(limit: Int = 6) -> [RunRecord] {
        var seen = Set<String>()
        var out: [RunRecord] = []
        for r in reversed() {
            let key = r.source + "\u{0}" + r.destination
            if seen.contains(key) { continue }
            seen.insert(key)
            out.append(latest(source: r.source, destination: r.destination, realOnly: true) ?? r)
            if out.count == limit { break }
        }
        return out
    }
}
