import Foundation
import ISyncCore

// MARK: - Helpers

func isDirectory(_ path: String) -> Bool {
    var st = stat()
    return stat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR
}

/// Where `path` is below `ancestor`: "" if they are the same folder, nil if it is not inside.
///
/// Compared by identity, not by spelling: macOS shows one folder under several paths (everything in
/// /Users is also in /System/Volumes/Data/Users), and a source inside the destination that goes
/// unnoticed would be erased by --delete.
func relative(_ path: String, to ancestor: String) -> String? {
    var top = stat()
    let known = stat(ancestor, &top) == 0
    var here = path, below: [String] = []
    while true {
        var st = stat()
        if here == ancestor || (known && stat(here, &st) == 0 && st.st_dev == top.st_dev && st.st_ino == top.st_ino) {
            return below.reversed().joined(separator: "/")
        }
        let up = (here as NSString).deletingLastPathComponent
        guard !up.isEmpty, up != here else { return nil }
        below.append((here as NSString).lastPathComponent)
        here = up
    }
}

func isInside(_ path: String, _ ancestor: String) -> Bool { relative(path, to: ancestor) != nil }

/// Why a run ended before it copied anything, for the report.
final class EarlyEnd {
    var reason = "the run ended before anything was copied"
    var reportHandled = false
}

// MARK: - Main

func main() -> Int32 {
    Stderr.reserveStandardDescriptors()
    _ = Interrupts.ignoresHangup
    let argv = Array(CommandLine.arguments.dropFirst())
    // No arguments at a terminal: the interactive mode. Without a terminal (scripts, cron) the
    // old behaviour stays — a usage error, exit 1.
    if argv.isEmpty && isatty(STDIN_FILENO) == 1 && isatty(STDERR_FILENO) == 1 {
        return interactive()
    }
    let opts: Options
    do {
        guard let parsed = try Options.parse(argv) else { return 0 }
        opts = parsed
    } catch {
        Stderr.write("error: " + visible("\(error)") + "\n")
        return 1
    }
    return execute(opts)
}

/// Ctrl-C / SIGTERM / a closed terminal window (SIGHUP): finish the current chunk, clean up temp files, report what was done.
/// Installed once per process (static lets are lazy and thread-safe); every run started
/// afterwards shares the same flag.
enum Interrupts {
    private static var sources: [DispatchSourceSignal] = []
    static let cancellation: Cancellation = {
        let c = Cancellation()
        for sig in handled {
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .global())
            source.setEventHandler { c.cancel() }
            source.resume()
            sources.append(source)
        }
        return c
    }()

    /// Started with SIGHUP ignored (`nohup isync …`): a closed terminal must not stop it. Read once at
    /// the start of the program, before anything changes it.
    static let ignoresHangup: Bool = {
        var now = sigaction()
        sigaction(SIGHUP, nil, &now)
        return unsafeBitCast(now.__sigaction_u.__sa_handler, to: Int.self) == unsafeBitCast(SIG_IGN, to: Int.self)
    }()

    private static let handled = ignoresHangup ? [SIGINT, SIGTERM] : [SIGINT, SIGTERM, SIGHUP]

    /// The default action would end the process before `cancellation` hears of the signal. Needed for
    /// every run: the wizard puts the defaults back each time it hands over the terminal.
    static func arm() {
        for sig in handled { signal(sig, SIG_IGN) }
    }
}

/// One complete run: check paths, scan, plan, copy, verify, report. Both the command line and
/// the interactive wizard end up here, so they share every safety check and the same progress display.
/// `changes`: collects what a dry run would do and shows it by folder, instead of one line per item.
func execute(_ opts: Options, changes: ChangeList? = nil) -> Int32 {
    let started = Date()
    let end = EarlyEnd()
    let exitCode = perform(opts, changes: changes, end: end)
    // A refused run must not leave the last report standing: an unattended job that reads it
    // would find yesterday's "SYNCED".
    if let path = opts.reportPath, !end.reportHandled {
        let report = Report.notRun(version: Scanner.version, startedAt: started, reason: end.reason, exitCode: exitCode,
                                   source: Scanner.canonicalPath(opts.source) ?? opts.source,
                                   destination: Scanner.canonicalPath(opts.destination) ?? opts.destination,
                                   dryRun: opts.dryRun, compare: opts.compare, verify: opts.verify, delete: opts.delete,
                                   fsync: opts.fsync, jobs: opts.jobs, mtimeWindow: opts.mtimeWindow ?? 0, excludes: opts.excludes)
        writeReport(report, to: path, opts, Terminal(color: opts.color))
    }
    return exitCode
}

private func writeReport(_ report: Report, to path: String, _ opts: Options, _ term: Terminal) {
    do { try report.write(to: path); if !opts.quiet { term.log(term.dim("report written to \(visible(path))")) } }
    catch { term.log(term.red("error: ") + visible("cannot write report: \(error)")) }
}

private func perform(_ opts: Options, changes: ChangeList?, end: EarlyEnd) -> Int32 {
    let term = Terminal(color: opts.color)
    func fail(_ term: Terminal, _ message: String) -> Int32 {
        end.reason = message
        term.log(term.red("error: ") + visible(message))
        return 1
    }
    let stats = Stats()
    let cancellation = Interrupts.cancellation
    Interrupts.arm()
    // A Mac left alone goes to sleep in the middle of a long copy.
    let awake = ProcessInfo.processInfo.beginActivity(options: .idleSystemSleepDisabled, reason: "isync is copying")
    defer { ProcessInfo.processInfo.endActivity(awake) }

    // --- Resolve and sanity-check paths -------------------------------------------------------
    guard let src = Scanner.canonicalPath(opts.source), isDirectory(src) else {
        return fail(term, "source is not an existing directory: \(opts.source)")
    }
    // Without its exclude rules a run copies what should stay out, and --delete erases backup items
    // that only a rule protects. So a rules file that is there but cannot be read stops the run.
    var rules = IgnoreRules(patterns: IgnoreRules.internalPatterns)
    if opts.useDefaultExcludes { rules.add(contentsOf: IgnoreRules.defaultPatterns) }
    rules.add(contentsOf: opts.excludes)
    let ignoreFile = src + "/.isyncignore"
    let ignoreFileLoaded: Bool
    do { ignoreFileLoaded = try rules.loadIfPresent(file: ignoreFile) } catch {
        return fail(term, "cannot read the exclude rules in \(ignoreFile) (\(error)). Nothing was changed. Make the file readable, or remove it if it is not needed.")
    }
    var destinationCreated = false
    if !FileManager.default.fileExists(atPath: opts.destination) {
        let parent = (opts.destination as NSString).deletingLastPathComponent
        guard isDirectory(parent.isEmpty ? "." : parent) else {
            return fail(term, "destination does not exist and neither does its parent: \(opts.destination)")
        }
        if opts.dryRun {
            term.log(term.yellow("note: ") + "destination \(visible(opts.destination)) does not exist; it would be created")
        } else {
            do { try FileOps.makeDirectory(opts.destination) } catch { return fail(term, "cannot create destination: \(error)") }
            destinationCreated = true
        }
    }
    let dst: String
    if destinationCreated || FileManager.default.fileExists(atPath: opts.destination) {
        guard let d = Scanner.canonicalPath(opts.destination), isDirectory(d) else {
            return fail(term, "destination is not a directory: \(opts.destination)")
        }
        dst = d
    } else {
        // dry run against a not-yet-existing destination
        dst = (Scanner.canonicalPath((opts.destination as NSString).deletingLastPathComponent) ?? ".") + "/" + (opts.destination as NSString).lastPathComponent
    }

    if relative(src, to: dst) == "" { return fail(term, "source and destination are the same directory") }
    if isInside(src, dst) {
        return fail(term, "source is inside destination — with --delete this would erase the source. Refusing.")
    }
    var skipRelPaths: Set<String> = []
    let dstVolume = isDirectory(dst) ? dst : (dst as NSString).deletingLastPathComponent
    let dstFS = Scanner.fsTypeName(dstVolume)
    let dstCaseInsensitive = Scanner.isCaseInsensitive(dstVolume)
    let caseInsensitive = Scanner.isCaseInsensitive(src) || dstCaseInsensitive
    // The destination decides which names it cannot hold side by side.
    let fullFold = dstCaseInsensitive && Tree.foldsFully(fsType: dstFS)
    if let rel = relative(dst, to: src) {
        skipRelPaths.insert(caseInsensitive ? Tree.fold(rel, full: fullFold) : rel)
        term.log(term.yellow("note: ") + "destination lives inside source; '\(visible(rel))' is excluded from the scan")
    }

    let srcFS = Scanner.fsTypeName(src)
    let limited = Advisor.limitedFilesystems.contains(srcFS) || Advisor.limitedFilesystems.contains(dstFS)
    // APFS keeps nanosecond mtimes and copyfile() reproduces them exactly, so APFS→APFS can
    // compare exactly. HFS+ stores whole seconds; FAT/exFAT/network shares are coarser still.
    let defaultWindow: Double = limited ? 2.0 : ((srcFS == "apfs" && dstFS == "apfs") ? 0.0 : 1.0)
    let mtimeWindow = opts.mtimeWindow ?? defaultWindow

    // --- Header -------------------------------------------------------------------------------
    if !opts.quiet {
        term.log(term.bold("isync \(Scanner.version)") + (opts.dryRun ? term.yellow("  [dry run]") : ""))
        term.log("  source       \(visible(src))  " + term.dim("(\(srcFS))"))
        term.log("  destination  \(visible(dst))  " + term.dim("(\(dstFS))") + (destinationCreated ? term.yellow("  created") : ""))
        var mode: [String] = []
        mode.append(opts.compare == .hash ? "compare: SHA-256 everything" : (mtimeWindow == 0 ? "compare: size+exact mtime, hash when in doubt" : "compare: size+mtime (±\(mtimeWindow)s), hash when in doubt"))
        mode.append(opts.verify ? "verify copies: on" : "verify copies: OFF")
        mode.append(opts.delete ? "delete extraneous: on" : "delete extraneous: off")
        mode.append("jobs: \(opts.jobs)")
        if caseInsensitive { mode.append("case-insensitive names") }
        if ignoreFileLoaded { mode.append(".isyncignore loaded") }
        term.log("  " + term.dim(mode.joined(separator: " · ")))
        if limited { term.log(term.yellow("  note: ") + "a filesystem in this pair (\(srcFS)/\(dstFS)) cannot store all macOS metadata; permissions are not compared") }
        term.log("")
    }

    // --- Scan ---------------------------------------------------------------------------------
    stats.update { $0.phase = .scanning; $0.scanningSource = ""; $0.scanningDestination = "" }
    let route = Route(source: src, destination: dst)
    let frame = FrameBuilder(term: term, stats: stats, dryRun: opts.dryRun)
    frame.route = route
    frame.cancellation = cancellation
    frame.steps = FrameBuilder.steps(verify: opts.verify && !opts.dryRun, delete: opts.delete && !opts.dryRun)
    // Item counts from the last run of this pair turn the scan into a percentage. Only a display
    // estimate: the scan itself is always complete.
    let history = HistoryStore.standard.load()
    if let last = history.latest(source: src, destination: dst), last.scannedSource > 0 {
        frame.expectedSource = last.scannedSource
        frame.expectedDestination = isDirectory(dst) ? last.scannedDestination : 0
    }
    if !opts.quiet { term.startLive { frame.lines() } }

    var sourceTree: Tree!
    var destTree: Tree!
    let group = DispatchGroup()
    group.enter()
    DispatchQueue.global(qos: .userInitiated).async {
        let scanner = Scanner(options: ScanOptions(excludes: rules, oneFileSystem: opts.oneFileSystem, skipRelPaths: skipRelPaths, jobs: opts.scanJobs),
                              cancelled: { cancellation.isCancelled },
                              progress: { n, dir in stats.update { $0.scannedSource = n; $0.scanningSource = dir } })
        sourceTree = scanner.scan(root: src, foldKeys: caseInsensitive, fullFold: fullFold)
        stats.update { $0.scanningSource = nil }
        group.leave()
    }
    group.enter()
    DispatchQueue.global(qos: .userInitiated).async {
        if isDirectory(dst) {
            let scanner = Scanner(options: ScanOptions(excludes: rules, oneFileSystem: opts.oneFileSystem, jobs: opts.scanJobs),
                                  cancelled: { cancellation.isCancelled },
                                  progress: { n, dir in stats.update { $0.scannedDestination = n; $0.scanningDestination = dir } })
            destTree = scanner.scan(root: dst, foldKeys: caseInsensitive, fullFold: fullFold)
            stats.update { $0.scanningDestination = nil }
        } else {
            destTree = Tree(root: dst, foldKeys: caseInsensitive, fullFold: fullFold, fsType: dstFS, rootDev: 0)
        }
        group.leave()
    }
    group.wait()
    if cancellation.isCancelled {
        term.stopLive()
        end.reason = "interrupted during the scan"
        term.log(term.red("✖ INTERRUPTED during scan — nothing was changed."))
        return 130
    }

    for tree in [sourceTree!, destTree!] where !tree.rootIsPresent {
        term.stopLive()
        return fail(term, "\(tree.root) disappeared during the scan — was the drive disconnected? Nothing was changed.")
    }

    Tree.settleCompanions(source: sourceTree, destination: destTree)

    // --- Plan ---------------------------------------------------------------------------------
    stats.setPhase(.planning)
    var planOptions = PlanOptions()
    planOptions.compare = opts.compare
    planOptions.mtimeWindow = mtimeWindow
    planOptions.deleteExtraneous = opts.delete
    planOptions.comparePermissions = !limited
    // Both only read the trees, so they can run side by side.
    var direction = DirectionCheck()
    let judging = DispatchGroup()
    DispatchQueue.global(qos: .userInitiated).async(group: judging) {
        direction = DirectionCheck.evaluate(source: sourceTree, destination: destTree, window: mtimeWindow,
                                            limitedMetadata: limited, history: history)
    }
    let plan = Planner.plan(source: sourceTree, destination: destTree, options: planOptions)
    judging.wait()
    term.stopLive()

    for e in sourceTree.errors + destTree.errors { stats.error(e) }

    if !opts.quiet {
        term.log(term.bold("Scanned  ") + "source \(Format.count(sourceTree.count)) items · destination \(Format.count(destTree.count)) items"
                 + term.dim("  (excluded \(Format.count(sourceTree.excludedCount + destTree.excludedCount)))"))
        var parts: [String] = []
        let copies = plan.fileActions.filter { $0.kind == .copy }
        let hashes = plan.fileActions.filter { $0.kind == .hashCompare }
        let metas = plan.fileActions.filter { $0.kind == .updateMeta }
        let links = plan.fileActions.filter { $0.kind == .symlink }
        if !plan.renames.isEmpty { parts.append("rename \(Format.count(plan.renames.count))") }
        if !copies.isEmpty { parts.append("copy \(Format.count(copies.count)) files (\(Format.bytes(plan.bytesToCopy)))") }
        if !hashes.isEmpty { parts.append("hash-check \(Format.count(hashes.count)) files (\(Format.bytes(hashes.reduce(0) { $0 + $1.workBytes })))") }
        if !metas.isEmpty { parts.append("metadata \(Format.count(metas.count))") }
        if !links.isEmpty { parts.append("symlinks \(Format.count(links.count))") }
        if !plan.mkdirs.isEmpty { parts.append("mkdir \(Format.count(plan.mkdirs.count))") }
        if plan.deleteCount > 0 { parts.append(term.red("delete \(Format.count(plan.deleteCount)) (\(Format.bytes(plan.deleteBytes)))")) }
        parts.append(term.dim("unchanged \(Format.count(plan.unchangedFiles)) files (\(Format.bytes(plan.unchangedBytes))), \(Format.count(plan.unchangedDirs)) dirs, \(Format.count(plan.unchangedSymlinks)) symlinks"))
        term.log(term.bold("Plan     ") + parts.joined(separator: " · "))
        if plan.typeConflicts > 0 {
            term.log(term.yellow("         \(plan.typeConflicts) path(s) changed type (file/directory/symlink) and will be replaced"))
        }
        let replaced = plan.replacedFolders
        if !replaced.isEmpty {
            let lines = DeletionSummary(replaced).lines
            term.log(term.red("         ▲ \(Format.count(lines.count)) folder(s) \(opts.dryRun ? "would be" : "are") deleted with everything in them before copying, because the source now has a file or link in their place (--delete; not asked separately):"))
            for line in lines.prefix(30) { term.log("           " + line) }
            if lines.count > 30 { term.log(term.dim("           … and \(Format.count(lines.count - 30)) more (a dry run lists every path)")) }
        }
        if !plan.blocked.isEmpty {
            term.log(term.yellow("         ▲ \(Format.count(plan.blocked.count)) item(s) cannot be backed up: a folder with files in it has the same name in the destination, and is kept without --delete:"))
            for e in plan.blocked.prefix(10) { term.log("           " + visible(e.relPath)) }
            if plan.blocked.count > 10 { term.log(term.dim("           … and \(Format.count(plan.blocked.count - 10)) more")) }
        }
        if plan.extraneous > 0 {
            term.log(term.yellow("         \(Format.count(plan.extraneous)) item(s) (\(Format.bytes(plan.extraneousBytes))) exist only in the destination — kept; use --delete to remove them"))
        }
        if !plan.skippedSpecial.isEmpty {
            term.log(term.yellow("         \(plan.skippedSpecial.count) special file(s) (sockets/devices/pipes) cannot be copied and are skipped"))
        }
        for e in sourceTree.errors + destTree.errors { term.log(term.red("  scan error: ") + visible(e.description)) }
        term.log("")
    }

    /// A yes/no question before anything has changed. nil: Ctrl-C. Waiting is not counted as running.
    func confirm(_ question: String, no: String) -> Bool? {
        let asked = Date()
        defer { stats.update { $0.waited += Date().timeIntervalSince(asked) } }
        return term.confirm(term.bold(question) + "  [y] yes   [n] \(no)  (default n): ", cancellation: cancellation)
    }

    // --- Direction check ----------------------------------------------------------------------
    // Are the folders the right way round? Judged from both complete scans, before any change.
    // --yes and --force do not answer this one: they are about deletions.
    if !opts.quiet || direction.verdict == .reversed {
        for line in direction.report(term) { term.log(line) }
        term.log("")
    }
    if direction.verdict == .reversed && !opts.dryRun {
        end.reason = "the destination looks newer than the source, and copying over it was not approved"
        if opts.allowOlderSource {
            term.log(term.yellow("  Continuing: --allow-older-source was given."))
        } else if isatty(STDIN_FILENO) == 1 && isatty(STDERR_FILENO) == 1 {
            for line in route.lines(term, width: term.width) { term.log(line) }
            guard let goAhead = confirm("  Copy in this direction anyway?", no: "no — change nothing") else {
                term.log(term.red("✖ INTERRUPTED — nothing was changed."))
                return 130
            }
            guard goAhead else {
                var swapped = opts
                swapped.source = dst; swapped.destination = src
                swapped.dryRun = true; swapped.yes = false; swapped.force = false
                term.log("  Nothing was changed. To see what the other direction would do:")
                term.log("    " + term.cyan(swapped.commandLine()))
                return 1
            }
        } else {
            term.log(term.red("✖ Refusing: ") + "the destination looks newer than the source, and there is no terminal to ask. Nothing was changed. "
                     + "If this direction is intended (e.g. restoring a backup), re-run with --allow-older-source.")
            return 1
        }
        term.log("")
    }

    // --- Deletion safety gate -----------------------------------------------------------------
    let deletesTooMuch = plan.deleteCount > 0 && !opts.force && destTree.count >= 100 && plan.deleteCount * 4 > destTree.count
    if !opts.dryRun && plan.deleteCount > 0 {
        end.reason = "refused to delete \(Format.count(plan.deleteCount)) of \(Format.count(destTree.count)) destination items"
        if deletesTooMuch {
            term.log(term.red("✖ Refusing: ") + "this would delete \(Format.count(plan.deleteCount)) of \(Format.count(destTree.count)) destination items "
                     + "(\(plan.deleteCount * 100 / destTree.count)%). If the source is really that different, re-run with --force.")
            return 1
        }
        if !sourceTree.errors.isEmpty {
            term.log(term.red("✖ Refusing to delete: ") + "the source scan had errors, so 'missing from source' cannot be trusted. Fix the errors or drop --delete.")
            end.reason = "refused to delete: the source could not be read completely"
            return 1
        }
        if !opts.yes && !plan.postDeletes.isEmpty {
            // Show the list now so it can be reviewed while the copying runs; the question itself is
            // asked by the executor right before the deletions would happen, after all copying and
            // verification — so a slow answer never holds up the real work.
            let extra = plan.postDeletes.count
            let extraBytes = plan.postDeletes.reduce(0) { $0 + ($1.dst?.size ?? 0) }
            term.log(term.bold("  \(Format.count(extra)) item(s) (\(Format.bytes(extraBytes))) exist only in the destination:"))
            let summary = DeletionSummary(plan.postDeletes)
            let maxLines = 30
            for line in summary.lines.prefix(maxLines) { term.log("    " + line) }
            if summary.lines.count > maxLines {
                term.log(term.dim("    … and \(Format.count(summary.lines.count - maxLines)) more entries (answer 'l' at the prompt to list all)"))
            }
            term.log(term.dim("  You will be asked whether to delete them once copying and verification are done."))
            term.log("")
            stats.update { $0.deletesPending = extra }
        }
    }

    // --- Free space ---------------------------------------------------------------------------
    // An estimate (sparse and compressed files take less), so it warns and asks but never refuses.
    let growth = plan.bytesAdded - destTree.leftoverBytes
    let free = FolderProbe.probe(dst).freeBytes
    if growth > free && free > 0 {
        term.log(term.yellow(term.bold("Space     ▲ this needs about \(Format.bytes(growth)) more on the destination, which has \(Format.bytes(free)) free")))
        if !plan.postDeletes.isEmpty { term.log("          Deletions come after copying, so they do not make room in time.") }
        if !opts.dryRun && !opts.yes && isatty(STDIN_FILENO) == 1 && isatty(STDERR_FILENO) == 1 {
            end.reason = "the destination has too little free space, and copying part of it was not approved"
            guard let goAhead = confirm("  Copy as much as fits?", no: "no — change nothing") else {
                term.log(term.red("✖ INTERRUPTED — nothing was changed."))
                return 130
            }
            guard goAhead else { term.log("  Nothing was changed."); return 1 }
        }
        term.log("")
    }

    // The source is not fully backed up while such a folder is in the way, so this cannot end in SYNCED.
    if !opts.dryRun {
        for e in plan.blocked {
            stats.error(SyncError(path: e.relPath, op: "copy", message: "not backed up: the destination has a folder with files in it under this name. It is kept; --delete replaces it"))
        }
    }

    for e in plan.vanished {
        stats.warning(SyncError(path: e.relPath, op: "scan", message: "this source folder disappeared during the scan (renamed, deleted or on an ejected drive?), so it was left out and nothing of it was deleted from the backup; run again"))
    }

    // --- Execute ------------------------------------------------------------------------------
    var execOptions = ExecOptions()
    execOptions.dryRun = opts.dryRun
    execOptions.jobs = opts.jobs
    execOptions.verify = opts.verify
    execOptions.fsync = opts.fsync
    execOptions.flushAtEnd = opts.fsync
    execOptions.comparePermissions = !limited
    // Errors are shown the moment they happen, above the progress block, not just at the end.
    execOptions.onError = { e in term.log(term.red("  error: ") + visible(e.description)) }
    if !opts.yes && !opts.dryRun && !plan.postDeletes.isEmpty {
        let deletions = plan.postDeletes
        execOptions.confirmDeletions = {
            term.stopLive()
            let extra = deletions.count
            let extraBytes = deletions.reduce(0) { $0 + ($1.dst?.size ?? 0) }
            term.log(term.bold("Copying and verification are done. ") + "\(Format.count(extra)) item(s) (\(Format.bytes(extraBytes))) exist only in the destination (listed above).")
            for line in route.lines(term, width: term.width) { term.log(line) }
            var approved = false
            var decided = false
            let asked = Date()
            while !decided {
                // End of input (no terminal, e.g. cron without --yes) counts as "no".
                switch term.ask("  Delete them from the destination?  [y] yes   [n] no — keep them   [l] list every path  (default n): ",
                                cancellation: cancellation) {
                case nil: decided = true   // Ctrl-C: the executor sees the flag and stops
                case "y", "yes":
                    approved = true; decided = true
                case "l", "list":
                    for a in deletions.sorted(by: { $0.relPath < $1.relPath }) {
                        let size = a.dst?.kind == .file ? "  " + Format.bytes(a.dst?.size ?? 0) : (a.dst?.kind == .directory ? "  (dir)" : "  (symlink)")
                        term.log("    " + visible(a.relPath) + term.dim(size))
                    }
                default:
                    term.log(term.dim("  keeping them" + (isatty(STDIN_FILENO) == 1 ? "" : " (no terminal; pass --yes to delete unattended)")))
                    decided = true
                }
            }
            term.log("")
            stats.update { $0.deletesPending = 0; $0.waited += Date().timeIntervalSince(asked) }
            if !opts.quiet { term.startLive { frame.lines() } }
            return approved
        }
    }
    if let changes { execOptions.onAction = changes.add }
    let listActions = (opts.verbose || opts.dryRun) && !opts.quiet && changes == nil
    if listActions {
        execOptions.onAction = { action, outcome in
            let tag = outcome.hasPrefix("ERROR") ? term.red(visible(outcome)) : term.dim(visible(outcome))
            term.log("  \(action.kind.rawValue.padding(toLength: 11, withPad: " ", startingAt: 0)) \(visible(action.relPath))  \(tag)")
        }
    }
    let executor = Executor(plan: plan, source: sourceTree, destination: destTree, options: execOptions, stats: stats, cancellation: cancellation)
    if !opts.quiet { term.startLive { frame.lines() } }
    let completed = executor.run()
    stats.setPhase(completed ? .done : .interrupted)
    term.stopLive()

    // --- Summary & verdict --------------------------------------------------------------------
    let s = stats.snapshot
    let elapsed = s.elapsed
    let extrasLeft = plan.extraneous + s.deletesSkipped + s.deletesHeld + s.keptForExcluded
    if listActions { term.log("") }
    if let changes, !changes.isEmpty {
        term.log(term.bold("Changes by folder"))
        for line in changes.summary(term, maxLines: 20) { term.log("  " + line) }
        term.log("")
    }

    if !opts.quiet {
        for line in route.lines(term, width: term.width) { term.log(line) }
        var lines: [String] = []
        let would = opts.dryRun
        lines.append("\(would ? "would copy" : "copied") \(Format.count(s.filesCopied)) files (\(Format.bytes(s.bytesCopied)))"
                     + (s.filesUpdated > 0 ? ", \(Format.count(s.filesUpdated)) of them \(would ? "replacing" : "replaced") older versions" : ""))
        if s.verified > 0 { lines.append("verified \(Format.count(s.verified)) copies by re-reading the destination (SHA-256)") }
        if s.hashedIdentical > 0 { lines.append("\(Format.count(s.hashedIdentical)) files confirmed identical by SHA-256") }
        if plan.unchangedFiles > 0 { lines.append("\(Format.count(plan.unchangedFiles)) files (\(Format.bytes(plan.unchangedBytes))) unchanged by size+mtime — not re-read") }
        if s.metaUpdated > 0 { lines.append("\(would ? "would refresh metadata" : "metadata refreshed") on \(Format.count(s.metaUpdated)) files") }
        if s.renamed > 0 { lines.append("\(would ? "would rename" : "renamed") \(Format.count(s.renamed)) items to the spelling in the source") }
        if s.symlinks > 0 { lines.append("\(Format.count(s.symlinks)) symlinks") }
        if s.dirsCreated > 0 { lines.append("\(Format.count(s.dirsCreated)) directories \(would ? "to create" : "created")") }
        if s.deleted > 0 { lines.append("\(Format.count(s.deleted)) items \(would ? "would be deleted" : "deleted")") }
        if s.leftoversRemoved > 0 { lines.append("\(would ? "would remove" : "removed") \(Format.count(s.leftoversRemoved)) unfinished temporary files (\(Format.bytes(s.leftoverBytesRemoved))) left by an interrupted run") }
        if s.keptForExcluded > 0 { lines.append(term.yellow("\(Format.count(s.keptForExcluded)) folders not deleted: they still hold items that are excluded from this backup")) }
        if extrasLeft > s.keptForExcluded { lines.append(term.yellow("\(Format.count(extrasLeft - s.keptForExcluded)) extra items remain in the destination" + (s.deletesHeld > 0 ? " (not deleted, see below)" : s.deletesSkipped > 0 ? " (kept at your request)" : " (no --delete)"))) }
        lines.append("elapsed \(Format.duration(elapsed))" + (s.bytesCopied > 0 && elapsed > 0 && !would ? " · \(Format.rate(Double(s.bytesCopied) / elapsed)) effective" : ""))
        term.log(term.bold("Summary  ") + lines.joined(separator: "\n         "))
    }

    if !s.warnings.isEmpty {
        term.log("")
        for w in s.warnings.prefix(50) { term.log(term.yellow("  warning: ") + visible(w.description)) }
        if s.warnings.count > 50 { term.log(term.yellow("  … and \(s.warnings.count - 50) more warnings (see --report)")) }
    }
    if !s.errors.isEmpty {
        term.log("")
        for e in s.errors.prefix(50) { term.log(term.red("  error: ") + visible(e.description)) }
        if s.errors.count > 50 { term.log(term.red("  … and \(s.errors.count - 50) more errors (see --report)")) }
    }
    if s.deletesHeld > 0 {
        term.log("")
        term.log(term.yellow("Extra items were kept (\(Format.count(s.deletesHeld))): ") + "some of the source could not be backed up, and what was due for deletion")
        term.log("may be the only good copy of it (a file that was renamed or moved). The next run without such a problem deletes it;")
        term.log("a source file that can never be read can be left out with --exclude.")
    }
    term.log("")

    var verdict: String
    let exitCode: Int32
    if !completed, let why = s.stoppedBecause {
        verdict = "STOPPED — NOT SYNCED: \(why). \(Format.count(s.actionsDone)) of \(Format.count(s.actionsTotal)) actions were completed. Reconnect it and run again to finish."
        exitCode = 2
        term.log(term.red(term.bold("✖ " + verdict)))
    } else if !completed {
        verdict = "INTERRUPTED — NOT SYNCED. \(Format.count(s.actionsDone)) of \(Format.count(s.actionsTotal)) actions were completed."
            + (s.unfinalized > 0 ? " \(Format.count(s.unfinalized)) copied files were not yet verified; the next run re-checks them." : "")
            + " Run again to finish."
        exitCode = 130
        term.log(term.red(term.bold("✖ " + verdict)))
    } else if !s.errors.isEmpty {
        verdict = "NOT SYNCED — \(s.errors.count) error(s). \(s.deletesHeld > 0 ? "Everything else was copied, but extra items were not deleted" : "Everything else was applied"); fix the errors above and run again."
        exitCode = 2
        term.log(term.red(term.bold("✖ " + verdict)))
    } else if opts.dryRun {
        verdict = plan.isEmpty ? "DRY RUN — already in sync, nothing would change."
                               : "DRY RUN — \(Format.count(plan.totalActions)) action(s) would be performed. Nothing was changed."
        if !plan.blocked.isEmpty {
            verdict = "DRY RUN — \(Format.count(plan.totalActions)) action(s) would be performed, but \(Format.count(plan.blocked.count)) item(s) would NOT be backed up (see above). Nothing was changed."
        }
        if deletesTooMuch {
            verdict += " The real run will REFUSE to start: it would delete \(Format.count(plan.deleteCount)) of \(Format.count(destTree.count)) destination items"
                + " (\(plan.deleteCount * 100 / destTree.count)%). Check that the source is complete; if it is, add --force."
        }
        exitCode = 0
        term.log(term.cyan(term.bold("● " + verdict)))
    } else if !s.warnings.isEmpty {
        verdict = "SYNCED WITH WARNINGS — \(s.warnings.count) item(s) changed or disappeared in the source during the run\(s.deletesHeld > 0 ? ", so extra items were not deleted" : ""). Run again to capture the current state."
        exitCode = 3
        term.log(term.yellow(term.bold("▲ " + verdict)))
    } else {
        let basis: String
        if opts.compare == .hash && !opts.verify && s.filesCopied > 0 {
            basis = "files on both sides were compared by SHA-256; copies were NOT verified (--no-verify)"
        } else if opts.compare == .hash {
            basis = "every file was compared by SHA-256"
        } else if opts.verify {
            basis = "all copies verified by SHA-256; unchanged files matched by size+mtime"
        } else {
            basis = "copies were NOT verified (--no-verify); unchanged files matched by size+mtime"
        }
        verdict = plan.isEmpty && s.filesCopied == 0
            ? "SYNCED — destination already mirrors source (\(basis))."
            : "SYNCED — destination now mirrors source (\(basis))."
        exitCode = 0
        term.log(term.green(term.bold("✔ " + verdict)))
    }

    // --- History ------------------------------------------------------------------------------
    // Settings and outcome only, for the interactive mode's suggestions. Never consulted to skip work.
    let record = RunRecord(date: Date(), source: src, destination: dst, dryRun: opts.dryRun, delete: opts.delete,
                           compare: opts.compare, verify: opts.verify, fsync: opts.fsync, oneFileSystem: opts.oneFileSystem,
                           excludes: opts.excludes, useDefaultExcludes: opts.useDefaultExcludes, exitCode: exitCode,
                           scannedSource: sourceTree.count, scannedDestination: destTree.count,
                           bytesCopied: s.bytesCopied, durationSeconds: elapsed)
    try? HistoryStore.standard.append(record)

    // --- Report -------------------------------------------------------------------------------
    if let path = opts.reportPath {
        let report = Report(
            tool: "isync", version: Scanner.version, startedAt: s.startedAt, finishedAt: Date(), durationSeconds: elapsed,
            verdict: verdict, exitCode: exitCode,
            settings: .init(source: src, destination: dst, dryRun: opts.dryRun, compare: opts.compare, verify: opts.verify,
                            delete: opts.delete, fsync: opts.fsync, jobs: opts.jobs, mtimeWindow: mtimeWindow,
                            excludes: opts.excludes, sourceFilesystem: srcFS, destinationFilesystem: dstFS, caseInsensitive: caseInsensitive),
            counts: .init(scannedSource: sourceTree.count, scannedDestination: destTree.count,
                          unchangedFiles: plan.unchangedFiles, unchangedBytes: plan.unchangedBytes,
                          unchangedSymlinks: plan.unchangedSymlinks, unchangedDirectories: plan.unchangedDirs,
                          filesCopied: s.filesCopied, bytesCopied: s.bytesCopied, filesUpdated: s.filesUpdated,
                          hashedIdentical: s.hashedIdentical, verified: s.verified, metadataUpdated: s.metaUpdated,
                          symlinks: s.symlinks, directoriesCreated: s.dirsCreated, directoryMetadataSet: s.dirMetaSet,
                          deleted: s.deleted, extraneousLeft: extrasLeft, typeConflicts: plan.typeConflicts,
                          skippedSpecial: plan.skippedSpecial.count, renamed: s.renamed, sourceChangedDuringCopy: s.sourceChangedDuringCopy),
            direction: direction,
            errors: s.errors, warnings: s.warnings, skippedSpecial: plan.skippedSpecial.map { $0.relPath })
        end.reportHandled = true
        writeReport(report, to: path, opts, term)
    }
    return exitCode
}

/// Collapses a list of deletions for display: a directory that is deleted whole appears as one
/// line with the number of items inside it, instead of every file under it.
struct DeletionSummary {
    private(set) var lines: [String] = []

    init(_ deletions: [Action]) {
        let deletedDirs = Set(deletions.filter { $0.dst?.kind == .directory }.map { $0.relPath })
        // Top-most deleted ancestor of a path, if any.
        func topDir(_ relPath: String) -> String? {
            var top: String? = nil
            var idx = relPath.startIndex
            while let slash = relPath[idx...].firstIndex(of: "/") {
                let prefix = String(relPath[..<slash])
                if deletedDirs.contains(prefix) { top = prefix; break }
                idx = relPath.index(after: slash)
            }
            return top
        }
        var dirCount: [String: Int] = [:]
        var dirBytes: [String: Int64] = [:]
        var standalone: [(String, String)] = []
        for a in deletions {
            if let t = topDir(a.relPath) {
                dirCount[t, default: 0] += 1
                dirBytes[t, default: 0] += a.dst?.size ?? 0
            } else if a.dst?.kind == .directory {
                dirCount[a.relPath, default: 0] += 0
            } else {
                let size = a.dst?.kind == .file ? Format.bytes(a.dst?.size ?? 0) : "symlink"
                standalone.append((a.relPath, size))
            }
        }
        var rows: [(String, String)] = dirCount.map { dir, n in
            (dir + "/", n == 0 ? "empty directory" : "\(Format.count(n)) items inside, \(Format.bytes(dirBytes[dir] ?? 0))")
        }
        rows += standalone
        rows = rows.map { (visible($0.0), $0.1) }
        rows.sort { $0.0 < $1.0 }
        let width = min(70, rows.map { $0.0.count }.max() ?? 0)
        lines = rows.map { path, note in
            let p = path.count > width ? Format.fit(path, width) : path
            return p.padding(toLength: width, withPad: " ", startingAt: 0) + "  " + note
        }
    }
}

/// Builds the live status block from a stats snapshot.
final class FrameBuilder {
    let term: Terminal
    let stats: Stats
    let dryRun: Bool
    private let byteMeter = RateMeter()
    private let ioMeter = RateMeter()
    private let actionMeter = RateMeter()
    private let verifyMeter = RateMeter()
    private let verifyCountMeter = RateMeter()
    private let srcScanMeter = RateMeter(window: 10)
    private let dstScanMeter = RateMeter(window: 10)
    private var spinnerIndex = 0
    private let spinner = ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"]

    /// Item counts the last run of the same pair found (0: unknown).
    var expectedSource = 0
    var expectedDestination = 0
    /// Shown at the top of the block in every phase, so it is always clear what is copied where.
    var route: Route?
    var cancellation: Cancellation?
    var steps: [(name: String, phases: Set<Phase>)] = []

    init(term: Terminal, stats: Stats, dryRun: Bool) {
        self.term = term; self.stats = stats; self.dryRun = dryRun
    }

    static func steps(verify: Bool, delete: Bool) -> [(name: String, phases: Set<Phase>)] {
        var s: [(String, Set<Phase>)] = [("Scan", [.scanning]), ("Plan", [.planning]),
                                         ("Copy", [.removingConflicts, .creatingDirectories, .syncingFiles])]
        if verify { s.append(("Verify", [.verifying])) }
        if delete { s.append(("Delete", [.confirming, .deleting])) }
        s.append(("Finish", [.directoryMetadata, .flushing]))
        return s
    }

    /// Share of the work done. Big files go first, so bytes finish long before the many small
    /// files do: the bar follows whichever of bytes and items is further behind, so it never
    /// shows 100% while thousands of files are still to go.
    static func fraction(bytes: Int64, of totalBytes: Int64, items: Int, of totalItems: Int) -> Double {
        let b = totalBytes > 0 ? Double(bytes) / Double(totalBytes) : 1
        let i = totalItems > 0 ? Double(items) / Double(totalItems) : 1
        return min(b, i)
    }

    /// "Scan ✔ › Plan ✔ › Copy › Verify › Finish" with the current step highlighted.
    private func stepLine(_ phase: Phase) -> String? {
        guard !steps.isEmpty, let current = steps.firstIndex(where: { $0.phases.contains(phase) }) else { return nil }
        return "  " + steps.enumerated().map { i, step in
            i < current ? term.green(step.name + " ✔") : (i == current ? term.bold(term.cyan(step.name)) : term.dim(step.name))
        }.joined(separator: term.dim(" › "))
    }

    private func scanCount(_ n: Int, of expected: Int) -> String {
        guard expected > 0 else { return Format.count(n) + " items" }
        let pct = min(99, n * 100 / expected)
        return "\(Format.count(n)) of ~\(Format.count(expected)) items (\(pct)%)"
    }

    func lines() -> [String] {
        let s = stats.snapshot
        let width = term.width
        spinnerIndex = (spinnerIndex + 1) % spinner.count
        let spin = term.cyan(spinner[spinnerIndex])
        let elapsed = s.elapsed
        var out: [String] = route?.lines(term, width: width) ?? []
        if let line = stepLine(s.phase) { out.append(line) }
        if cancellation?.isCancelled == true {
            out.append("\(spin) " + term.yellow(term.bold("Stopping…") + "  putting unfinished files away; run again later to continue"))
            return out
        }

        switch s.phase {
        case .scanning, .planning:
            srcScanMeter.add(Int64(s.scannedSource))
            dstScanMeter.add(Int64(s.scannedDestination))
            out.append("\(spin) \(term.bold(s.phase == .scanning ? "Scanning" : "Planning"))   " + term.dim("elapsed \(Format.duration(elapsed))"))
            let srcState = s.scanningSource == nil ? term.green("done") : term.dim("\(Int(srcScanMeter.rate))/s")
            let dstState = s.scanningDestination == nil ? term.green("done") : term.dim("\(Int(dstScanMeter.rate))/s")
            if expectedSource > 0 && s.phase == .scanning {
                // Both sides are read at once; the bar follows the side that is further behind.
                let fs = Double(s.scannedSource) / Double(expectedSource)
                let fd = expectedDestination > 0 ? Double(s.scannedDestination) / Double(expectedDestination) : 1
                let f = min(0.99, min(s.scanningSource == nil ? 1 : fs, s.scanningDestination == nil ? 1 : fd))
                out.append("  " + term.green(Format.bar(fraction: f, width: max(10, min(50, width - 52))))
                           + term.dim("  estimated from the last run of this pair"))
            }
            out.append("  source \(s.scanningSource == nil ? Format.count(s.scannedSource) + " items" : scanCount(s.scannedSource, of: expectedSource)) \(srcState)"
                       + " · destination \(s.scanningDestination == nil ? Format.count(s.scannedDestination) + " items" : scanCount(s.scannedDestination, of: expectedDestination)) \(dstState)")
            if let d = s.scanningSource { out.append("  " + term.dim(Format.fit("src: " + (d.isEmpty ? "/" : visible(d)), width - 4))) }
            if let d = s.scanningDestination { out.append("  " + term.dim(Format.fit("dst: " + (d.isEmpty ? "/" : visible(d)), width - 4))) }
        default:
            ioMeter.add(s.ioBytes)
            let eta: Double
            let fraction: Double
            let volume: String
            if s.phase == .verifying {
                verifyMeter.add(s.finalizeBytesDone)
                verifyCountMeter.add(Int64(s.finalizeDone))
                let bRate = verifyMeter.rate, cRate = verifyCountMeter.rate
                eta = max(bRate > 0 ? Double(s.finalizeBytesTotal - s.finalizeBytesDone) / bRate : 0,
                          cRate > 0 ? Double(s.finalizeTotal - s.finalizeDone) / cRate : 0)
                fraction = FrameBuilder.fraction(bytes: s.finalizeBytesDone, of: s.finalizeBytesTotal, items: s.finalizeDone, of: s.finalizeTotal)
                volume = "\(Format.bytes(s.finalizeBytesDone)) / \(Format.bytes(s.finalizeBytesTotal))"
            } else {
                byteMeter.add(s.workBytesDone)
                actionMeter.add(Int64(s.actionsDone))
                // Big files run first, so bytes finish long before the many small files do.
                // Take the more pessimistic of the two estimates.
                let byteRate = byteMeter.rate, actionRate = actionMeter.rate
                let byteETA = byteRate > 0 ? Double(s.workBytesTotal - s.workBytesDone) / byteRate : 0
                let actionETA = actionRate > 0 ? Double(s.actionsTotal - s.actionsDone) / actionRate : 0
                eta = max(byteETA, actionETA)
                fraction = FrameBuilder.fraction(bytes: s.workBytesDone, of: s.workBytesTotal, items: s.actionsDone, of: s.actionsTotal)
                volume = "\(Format.bytes(s.workBytesDone)) / \(Format.bytes(s.workBytesTotal))"
            }
            let phaseName: String
            switch s.phase {
            case .removingConflicts: phaseName = "Renaming and removing replaced items"
            case .creatingDirectories: phaseName = "Creating directories"
            case .syncingFiles: phaseName = dryRun ? "Checking files (dry run)" : "Copying files"
            case .verifying: phaseName = "Verifying copies (reading them back)"
            case .deleting: phaseName = "Deleting extraneous items"
            case .directoryMetadata: phaseName = "Applying directory metadata"
            case .flushing: phaseName = "Flushing destination to disk"
            case .confirming: phaseName = "Waiting for your answer"
            default: phaseName = s.phase.rawValue
            }
            out.append("\(spin) \(term.bold(phaseName))   " + term.dim("elapsed \(Format.duration(elapsed))")
                       + ((s.phase == .syncingFiles || s.phase == .verifying) && eta > 0 ? term.dim(" · ETA \(Format.duration(eta))") : ""))
            let pct = String(format: "%5.1f%%", fraction * 100)
            let right = " \(pct)  \(volume)  " + term.dim("I/O \(Format.rate(ioMeter.rate))")
            let barWidth = max(10, min(50, width - 52))
            out.append("  " + term.green(Format.bar(fraction: fraction, width: barWidth)) + right)
            var counters = s.phase == .verifying
                ? ["verified \(Format.count(s.finalizeDone))/\(Format.count(s.finalizeTotal))"]
                : ["actions \(Format.count(s.actionsDone))/\(Format.count(s.actionsTotal))", "copied \(Format.count(s.filesCopied))"]
            if s.hashedIdentical > 0 { counters.append("identical \(Format.count(s.hashedIdentical))") }
            if s.metaUpdated > 0 { counters.append("meta \(Format.count(s.metaUpdated))") }
            if s.deleted > 0 { counters.append("deleted \(Format.count(s.deleted))") }
            counters.append(s.errors.isEmpty ? term.dim("errors 0") : term.red("errors \(s.errors.count)"))
            out.append("  " + counters.joined(separator: " · "))
            for (_, text) in s.current.sorted(by: { $0.key < $1.key }).prefix(3) {
                out.append("  " + term.dim(Format.fit(visible(text), width - 4)))
            }
            if s.deletesPending > 0 {
                out.append("  " + term.yellow("▲ \(Format.count(s.deletesPending)) deletions await your approval — you will be asked when copying is done"))
            }
        }
        return out
    }
}

/// Runs what the wizard chose: the plain run, a dry run followed by a question, or the two-pass
/// first copy. Each run prints the command it corresponds to, so it can be repeated by hand.
func interactive() -> Int32 {
    let choice: WizardChoice
    switch Wizard().run() {
    case .run(let c): choice = c
    case .quit:
        Stderr.write("Nothing was changed.\n")
        return 0
    case .interrupted:
        Stderr.write("Cancelled — nothing was changed.\n")
        return 130
    }
    let opts = choice.options
    let term = Terminal(color: opts.color)
    func announce(_ o: Options, _ what: String) {
        term.log(term.bold("▶ " + what) + "   " + term.cyan(o.commandLine()))
        term.log("")
    }

    switch choice.start {
    case .now:
        announce(opts, "Running")
        return execute(opts)

    case .dryRunFirst:
        var dry = opts
        dry.dryRun = true
        announce(dry, "Dry run — nothing will be changed")
        let changes = ChangeList()
        let rc = execute(dry, changes: changes)
        guard rc == 0 else { return rc }
        term.log("")
        if changes.isEmpty { return 0 }   // already in sync: nothing to run for real
        for line in Route(source: opts.source, destination: opts.destination).lines(term, width: term.width) { term.log(line) }
        var answer: String?
        repeat {
            answer = term.ask(term.bold("Run it for real now?") + "  [y] yes   [n] no   [l] list every change  (default n): ",
                              cancellation: Interrupts.cancellation)
            if answer == "l" || answer == "list" { for line in changes.all(term) { term.log("  " + line) } }
        } while answer == "l" || answer == "list"
        if answer == nil { return 130 }
        guard answer == "y" || answer == "yes" else {
            term.log(term.dim("Nothing was changed. To run it later:  ") + term.cyan(opts.commandLine()))
            return 0
        }
        term.log("")
        announce(opts, "Running")
        return execute(opts)

    case .twoPass:
        var fast = opts
        fast.fsync = false; fast.verify = false; fast.compare = .quick
        announce(fast, "Pass 1 of 2 — fast copy (no per-file flush or read-back)")
        let rc = execute(fast)
        guard rc == 0 || rc == 3 else {
            term.log(term.yellow("Pass 1 did not finish, so pass 2 was not started. Run again to continue."))
            return rc
        }
        term.log("")
        var audit = opts
        audit.compare = .hash; audit.verify = true; audit.fsync = true
        audit.allowOlderSource = true   // pass 1 has already checked the direction, or asked
        var shown = audit
        shown.allowOlderSource = false   // internal; not something to repeat by hand
        announce(shown, "Pass 2 of 2 — full SHA-256 audit of every file")
        return execute(audit)
    }
}

exit(main())
