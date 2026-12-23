import Foundation

/// Answers "are source and destination the right way round?" from two complete scans, before
/// anything is changed. Copying an old backup over live data is the one mistake every other check
/// lets through: each file would be copied and verified perfectly, in the wrong direction.
///
/// Copies keep the modification time of the original, so a healthy backup never holds a file that
/// is newer than its source. File *counts* are shown but not judged: a backup made without
/// `--delete` keeps files the source no longer has, so it is normally the bigger side.
public struct DirectionCheck: Codable, Equatable {
    public enum Verdict: String, Codable {
        /// The destination holds no files yet.
        case firstCopy
        /// No file exists on both sides, so there is nothing to compare.
        case nothingShared
        /// Only the source has newer files: the normal case.
        case sourceNewer
        /// Neither side has newer files.
        case noNewerFiles
        /// Both sides have newer files, the source more of them.
        case mixed
        /// The destination looks like the live side: source and destination may be swapped.
        case reversed
    }

    public struct Example: Codable, Equatable {
        public var path: String
        /// Nil when the file exists only in the destination.
        public var sourceDate: Date?
        public var destinationDate: Date
    }

    public var verdict: Verdict = .noNewerFiles
    public var sourceFiles = 0
    public var destinationFiles = 0
    public var sharedFiles = 0
    /// Files on both sides whose newer version is in the source / in the destination.
    public var newerInSource = 0
    public var newerInDestination = 0
    /// Files on one side only that are newer than everything on the other side.
    public var newOnlyInSource = 0
    public var newOnlyInDestination = 0
    public var newestSource: Date?
    public var newestDestination: Date?
    /// The last real run of these two folders went the other way, at this time.
    public var oppositeRun: Date?
    /// A few of the destination's newer files, newest first.
    public var examples: [Example] = []

    public init() {}

    public var sourceEvidence: Int { newerInSource + newOnlyInSource }
    public var destinationEvidence: Int { newerInDestination + newOnlyInDestination }

    /// - Parameters:
    ///   - window: timestamps this close count as equal (never less than 2 s here).
    ///   - limitedMetadata: a side cannot store permissions, see `unstamped`.
    ///   - history: earlier runs; only used to avoid false alarms and to spot a flipped pair.
    public static func evaluate(source: Tree, destination: Tree, window: Double = 0, limitedMetadata: Bool = false,
                                history: [RunRecord] = [], now: Date = Date()) -> DirectionCheck {
        var c = DirectionCheck()
        let slack = max(window, 2)
        // A file dated in the future (a camera or PC with a wrong clock) says nothing about age.
        let limit = now.timeIntervalSince1970 + 86400
        func usable(_ e: Entry) -> Bool { e.kind == .file && e.name != ".DS_Store" && e.mtime.seconds <= limit }

        var newestS = -Double.infinity, newestD = -Double.infinity
        for e in source.entries.values where e.kind == .file {
            c.sourceFiles += 1
            if usable(e) { newestS = max(newestS, e.mtime.seconds) }
        }
        for e in destination.entries.values where e.kind == .file {
            c.destinationFiles += 1
            if usable(e) { newestD = max(newestD, e.mtime.seconds) }
        }
        if newestS.isFinite { c.newestSource = Date(timeIntervalSince1970: newestS) }
        if newestD.isFinite { c.newestDestination = Date(timeIntervalSince1970: newestD) }

        let same = history.last { $0.synced && $0.source == source.root && $0.destination == destination.root }
        // Whatever the destination held when this pair last synced came from this source, so an old
        // date there is no sign of a swap (e.g. a file since deleted from, or reverted in, the source).
        let settled = same.map { $0.date.timeIntervalSince1970 + 1 } ?? -Double.infinity
        let lastRun = history.last { !$0.dryRun && ($0.source == source.root && $0.destination == destination.root
                                                    || $0.source == destination.root && $0.destination == source.root) }
        if let r = lastRun, r.source == destination.root { c.oppositeRun = r.date }

        /// Same size but a fresh time and mode 0600: a copy that an interrupted run had not stamped
        /// yet. Where permissions cannot be stored, any same-size difference may be one.
        func unstamped(_ e: Entry, _ other: Entry) -> Bool {
            e.size == other.size && (limitedMetadata || (e.mode == 0o600 && other.mode != 0o600))
        }

        var newer: [Example] = []
        var differences = 0
        for (key, d) in destination.entries where usable(d) {
            let t = d.mtime.seconds
            if let s = source.entries[key] {
                guard s.kind == .file else { differences += 1; continue }
                c.sharedFiles += 1
                if s.size != d.size || abs(s.mtime.seconds - t) > slack { differences += 1 }
                guard usable(s) else { continue }
                if s.mtime.seconds - t > slack {
                    if !unstamped(s, d) { c.newerInSource += 1 }
                } else if t - s.mtime.seconds > slack, t > settled, !unstamped(d, s) {
                    c.newerInDestination += 1
                    newer.append(Example(path: d.relPath, sourceDate: Date(timeIntervalSince1970: s.mtime.seconds),
                                         destinationDate: Date(timeIntervalSince1970: t)))
                }
            } else {
                differences += 1
                if newestS.isFinite, t > newestS + slack, t > settled {
                    c.newOnlyInDestination += 1
                    newer.append(Example(path: d.relPath, sourceDate: nil, destinationDate: Date(timeIntervalSince1970: t)))
                }
            }
        }
        for (key, s) in source.entries where usable(s) && destination.entries[key] == nil {
            differences += 1
            if newestD.isFinite, s.mtime.seconds > newestD + slack { c.newOnlyInSource += 1 }
        }
        // Overwritten files matter more than extra ones, then the newest first.
        c.examples = Array(newer.sorted {
            ($0.sourceDate != nil ? 1 : 0, $0.destinationDate, $1.path) > ($1.sourceDate != nil ? 1 : 0, $1.destinationDate, $0.path)
        }.prefix(5))

        let src = c.sourceEvidence, dst = c.destinationEvidence
        if c.destinationFiles == 0 {
            c.verdict = .firstCopy
        } else if c.oppositeRun != nil && differences > 0 && src <= dst {
            c.verdict = .reversed
        } else if c.sharedFiles == 0 {
            c.verdict = .nothingShared
        } else if dst > 0 {
            c.verdict = dst >= src ? .reversed : .mixed
        } else {
            c.verdict = src > 0 ? .sourceNewer : .noNewerFiles
        }
        return c
    }
}
