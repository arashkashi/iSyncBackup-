import Foundation
import ISyncCore

/// What a dry run found, kept so it can be shown folder by folder first and item by item on
/// request. A first look at a big backup is about "what kind of changes, and where" — thousands of
/// single lines scroll the answer away.
final class ChangeList {
    private let lock = NSLock()
    private var items: [(action: Action, outcome: String)] = []

    /// May be called from any thread.
    func add(_ action: Action, _ outcome: String) { lock.lock(); items.append((action, outcome)); lock.unlock() }

    var isEmpty: Bool { lock.lock(); defer { lock.unlock() }; return items.isEmpty }

    func all(_ term: Terminal) -> [String] {
        items.sorted { $0.action.relPath < $1.action.relPath }.map {
            "\($0.action.kind.rawValue.padding(toLength: 11, withPad: " ", startingAt: 0)) \(visible($0.action.relPath))  " + term.dim(visible($0.outcome))
        }
    }

    struct Group {
        var folders = 0, new = 0, updated = 0, deleted = 0, renamed = 0, details = 0
        var newBytes: Int64 = 0, updatedBytes: Int64 = 0, deletedBytes: Int64 = 0
    }

    /// Changes per folder, `depth` path components deep; items above that depth count as "(this folder)".
    func groups(depth: Int) -> [String: Group] {
        var out: [String: Group] = [:]
        for (a, outcome) in items {
            // The mtime of a folder follows from what changes inside it: not news of its own.
            if a.kind == .dirMeta && a.reason != "metadata changed" { continue }
            var folder = a.relPath.split(separator: "/")
            if (a.src ?? a.dst)?.kind != .directory { folder.removeLast() }
            let key = folder.isEmpty ? "(files directly in the folder)" : folder.prefix(depth).joined(separator: "/") + "/"
            var g = out[key] ?? Group()
            switch a.kind {
            case .copy, .symlink, .hashCompare:
                if outcome.hasPrefix("identical") { g.details += 1 }
                else if a.dst == nil { g.new += 1; g.newBytes += a.src?.size ?? 0 }
                else { g.updated += 1; g.updatedBytes += a.src?.size ?? 0 }
            case .delete: g.deleted += 1; g.deletedBytes += a.dst?.size ?? 0
            case .updateMeta, .dirMeta: g.details += 1
            case .rename: g.renamed += 1
            case .mkdir: g.folders += 1
            }
            out[key] = g
        }
        return out
    }

    func summary(_ term: Terminal, maxLines: Int) -> [String] {
        var g = groups(depth: 1)
        if g.count == 1 { g = groups(depth: 2) }
        // Folders that lose something first, then the biggest changes.
        let rows = g.sorted {
            ($0.value.deleted, $0.value.newBytes + $0.value.updatedBytes, $1.key) > ($1.value.deleted, $1.value.newBytes + $1.value.updatedBytes, $0.key)
        }
        let shown = rows.prefix(maxLines)
        let width = max(8, min(44, shown.map { columns($0.key) }.max() ?? 0))
        var lines = shown.map { key, v -> String in
            var parts: [String] = []
            if v.new > 0 { parts.append("\(Format.count(v.new)) new (\(Format.bytes(v.newBytes)))") }
            if v.updated > 0 { parts.append("\(Format.count(v.updated)) updated (\(Format.bytes(v.updatedBytes)))") }
            if v.deleted > 0 { parts.append(term.red("\(Format.count(v.deleted)) deleted (\(Format.bytes(v.deletedBytes)))")) }
            if v.renamed > 0 { parts.append("\(Format.count(v.renamed)) renamed") }
            if v.folders > 0 { parts.append("\(Format.count(v.folders)) new folder\(v.folders == 1 ? "" : "s")") }
            if v.details > 0 { parts.append(term.dim("\(Format.count(v.details)) dates or permissions")) }
            let name = fitColumns(key, width)
            return name + String(repeating: " ", count: max(0, width - columns(name))) + "  " + parts.joined(separator: " · ")
        }
        if rows.count > maxLines { lines.append(term.dim("… and \(Format.count(rows.count - maxLines)) more folder\(rows.count - maxLines == 1 ? "" : "s")")) }
        return lines
    }
}
