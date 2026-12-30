import Foundation
import ISyncCore

/// `s` shortened in the middle to at most `width` terminal columns (wide characters count two),
/// so a line of the live block can never wrap and break the redraw. Control characters are made visible.
func fitColumns(_ s: String, _ width: Int) -> String {
    let s = visible(s)
    var n = width
    var out = Format.fit(s, n)
    while n > 6 && columns(out) > width { n -= 1; out = Format.fit(s, n) }
    return out
}

/// The two folders of a run, named the same way everywhere: in the live view, above every
/// question and in the summary.
struct Route {
    let source: String
    let destination: String

    func lines(_ term: Terminal, width: Int) -> [String] {
        [("From", source), ("To  ", destination)].map { label, path in
            "  " + term.dim(label) + "  " + term.bold(fitColumns(path, max(8, width - 10)))
        }
    }
}

extension DirectionCheck {
    private static func day(_ d: Date?) -> String {
        guard let d else { return "—" }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f.string(from: d)
    }

    private static func files(_ n: Int) -> String { "\(Format.count(n)) file\(n == 1 ? "" : "s")" }

    /// What the check found, in one sentence.
    var finding: String {
        switch verdict {
        case .firstCopy: return "the destination has no files yet, so nothing can be overwritten"
        case .nothingShared: return "the two folders have no file in common, so there is nothing to compare"
        case .sourceNewer: return "the source is the newer side (\(Self.files(sourceEvidence)) newer there, none in the destination)"
        case .noNewerFiles: return "the destination has no newer files that a copy would replace"
        case .mixed: return "the source is mostly newer (\(Self.files(sourceEvidence))), but \(Self.files(destinationEvidence)) in the destination \(destinationEvidence == 1 ? "is" : "are") newer"
        case .reversed: return "source and destination may be SWAPPED"
        }
    }

    /// The lines shown after planning: always the result, and the evidence when something is odd.
    func report(_ term: Terminal) -> [String] {
        let label = term.bold("Direction ")
        var out: [String]
        switch verdict {
        case .reversed: out = [label + term.red(term.bold("▲ " + finding))]
        case .mixed: out = [label + term.yellow("▲ " + finding)]
        case .nothingShared: out = [label + term.yellow("– " + finding)]
        default: out = [label + term.green("✔ ") + finding]
        }
        let pad = "          "
        if destinationFiles > 0 {
            out.append(pad + term.dim("source      \(Self.files(sourceFiles)), newest \(Self.day(newestSource))"))
            out.append(pad + term.dim("destination \(Self.files(destinationFiles)), newest \(Self.day(newestDestination))"))
        }
        guard verdict == .reversed || verdict == .mixed else { return out }
        if let d = oppositeRun { out.append(pad + "The last run of these two folders (\(Self.day(d))) went the other way.") }
        if newerInDestination > 0 {
            out.append(pad + "\(Self.files(newerInDestination)) would be replaced by an OLDER version (\(Format.count(newerInSource)) by a newer one).")
        }
        if newOnlyInDestination > 0 {
            out.append(pad + "\(Self.files(newOnlyInDestination)) exist\(newOnlyInDestination == 1 ? "s" : "") only in the destination and \(newOnlyInDestination == 1 ? "is" : "are") newer than anything in the source.")
        }
        for e in examples {
            let what = e.sourceDate == nil ? "only in the destination, \(Self.day(e.destinationDate))"
                                           : "destination \(Self.day(e.destinationDate)), source \(Self.day(e.sourceDate))"
            out.append(pad + "  \(fitColumns(e.path, 50))  " + term.dim(what))
        }
        return out
    }
}
