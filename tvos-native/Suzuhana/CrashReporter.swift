import Foundation
import Darwin

/// On-device crash capture: returning from the player to the
/// episode list still sometimes drops to the tvOS home
/// screen about a second later, and without a Mac attached
/// there is no crash log to read. So the app records its own
/// last crash (uncaught NSException, or fatal signal such as
/// the SIGTRAP a Swift runtime trap raises) and shows it on
/// next launch. Dismissing the report clears it.
///
/// Breadcrumbs are an append-only session log, not a single
/// overwritten line: each launch opens a new session under a
/// timestamped header, every breadcrumb is appended with its
/// own timestamp, and the most recent `maxSessions` sessions
/// are kept (older ones are pruned when a new session opens).
/// So after a crash and relaunch, the log still shows what
/// the crashed session was doing, not just "app launch".
enum CrashReporter {
    /// Sessions retained in the log, including the current
    /// one. Pruning happens when a new session opens.
    private static let maxSessions = 5
    /// Hard size cap for the log file. Breadcrumbs are few,
    /// but a very long session must not grow the file (or a
    /// crash report embedding it) without bound; past the
    /// cap the oldest content is trimmed to `trimmedBytes`.
    private static let maxLogBytes = 512 * 1024
    private static let trimmedBytes = 256 * 1024
    /// How much of the log tail the signal handler copies
    /// into the crash report.
    private static let signalTailBytes = 4096
    private static let sessionHeaderPrefix = "=== session "

    private static var directory: URL {
        let base = FileManager.default.urls(
            for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base
    }
    static var reportURL: URL {
        directory.appendingPathComponent("last-crash.txt")
    }
    static var sessionLogURL: URL {
        directory.appendingPathComponent("session-log.txt")
    }
    /// Pre-session-log breadcrumb file (single overwritten
    /// line). Migrated into the session log on first use,
    /// then removed.
    private static var legacyBreadcrumbURL: URL {
        directory.appendingPathComponent("last-breadcrumb.txt")
    }

    // Precomputed C strings for the signal handler, which may
    // only use async-signal-safe calls (open/read/write/
    // lseek/close, backtrace_symbols_fd): no Foundation, no
    // locking, no allocation beyond a fixed buffer.
    private static var reportPathC: UnsafeMutablePointer<CChar>?
    private static var sessionLogPathC: UnsafeMutablePointer<CChar>?
    private static var previousExceptionHandler:
        (@convention(c) (NSException) -> Void)?
    private static var installed = false
    private static var sessionStarted = false
    /// Approximate log size, tracked so breadcrumb() only
    /// stats/prunes the file when it may be over the cap.
    private static var approxLogBytes = 0
    /// Serializes session open / breadcrumb append / clear.
    /// The signal handler never takes it; if a signal lands
    /// mid-append it may copy a partial final line, which is
    /// acceptable in a crash report. Recursive because
    /// install() reaches breadcrumb() through helpers that
    /// also lock.
    private static let lock = NSRecursiveLock()

    static func install() {
        lock.lock()
        guard !installed else { lock.unlock(); return }
        installed = true
        ensurePathsLocked()
        previousExceptionHandler = NSGetUncaughtExceptionHandler()
        NSSetUncaughtExceptionHandler { exception in
            CrashReporter.recordException(exception)
            CrashReporter.previousExceptionHandler?(exception)
        }
        for sig in [SIGABRT, SIGSEGV, SIGBUS, SIGILL, SIGFPE,
                    SIGTRAP] {
            signal(sig) { received in
                CrashReporter.recordSignal(received)
                // Restore the default disposition and re-raise
                // so the process still dies the normal way.
                signal(received, SIG_DFL)
                raise(received)
            }
        }
        lock.unlock()
        // Open the new session (pruning old ones, keeping the
        // previous sessions intact) before writing the launch
        // breadcrumb into it. breadcrumb() does both, in
        // that order.
        breadcrumb("app launch")
    }

    /// Last thing the app was doing, appended synchronously
    /// at a few key points (entering/leaving the player,
    /// sheet presentation, reload) as one timestamped line
    /// in the current session. Included in the crash report,
    /// so "died in dismantle" is distinguishable from "died
    /// a second after dismantle finished". Safe to call
    /// before install(): it opens the session itself, and
    /// install()'s launch breadcrumb then joins that session
    /// instead of starting another.
    static func breadcrumb(_ text: String) {
        lock.lock()
        defer { lock.unlock() }
        ensureSessionLocked()
        // One line per breadcrumb, whatever the caller passes.
        let clean = text
            .components(separatedBy: .newlines)
            .joined(separator: " ")
        let line = "\(timestamp()) \(clean)\n"
        appendToLogLocked(line)
        if approxLogBytes > maxLogBytes {
            // Long session: prune/trim in place, keeping the
            // current session's tail. The atomic rewrite
            // means a concurrent signal-handler read sees
            // either the old or the new complete file.
            pruneLogLocked(keepingSessions: maxSessions)
            approxLogBytes = fileSize(sessionLogURL)
        }
    }

    // MARK: - Session log plumbing (lock held by caller)

    private static func ensurePathsLocked() {
        if reportPathC == nil {
            reportPathC = strdup(reportURL.path)
        }
        if sessionLogPathC == nil {
            sessionLogPathC = strdup(sessionLogURL.path)
        }
    }

    /// Open this run's session: migrate any legacy breadcrumb,
    /// prune to the newest `maxSessions - 1` old sessions,
    /// then append the new session header. Previous sessions
    /// are never overwritten by a launch.
    private static func ensureSessionLocked() {
        guard !sessionStarted else { return }
        sessionStarted = true
        ensurePathsLocked()
        migrateLegacyBreadcrumbLocked()
        pruneLogLocked(keepingSessions: maxSessions - 1)
        appendToLogLocked(
            "\(sessionHeaderPrefix)\(timestamp()) ===\n")
        approxLogBytes = fileSize(sessionLogURL)
    }

    private static func migrateLegacyBreadcrumbLocked() {
        // Only migrate into an empty log: if sessions already
        // exist the legacy line is older than all of them and
        // appending it would misplace it as the newest.
        guard readSessionLog() == nil,
              let legacy = try? String(
                contentsOf: legacyBreadcrumbURL, encoding: .utf8),
              !legacy.trimmingCharacters(
                in: .whitespacesAndNewlines).isEmpty
        else {
            try? FileManager.default.removeItem(
                at: legacyBreadcrumbURL)
            return
        }
        let line = legacy.trimmingCharacters(
            in: .whitespacesAndNewlines)
        appendToLogLocked(
            "\(sessionHeaderPrefix)(migrated) ===\n\(line)\n")
        try? FileManager.default.removeItem(at: legacyBreadcrumbURL)
    }

    /// Append via a single O_APPEND write, so lines from
    /// different threads cannot interleave and a crash can
    /// at worst tear the final line.
    private static func appendToLogLocked(_ text: String) {
        ensurePathsLocked()
        guard let path = sessionLogPathC else { return }
        let fd = open(path, O_WRONLY | O_CREAT | O_APPEND, 0o644)
        guard fd >= 0 else { return }
        text.withCString { _ = write(fd, $0, strlen($0)) }
        close(fd)
        approxLogBytes += text.utf8.count
    }

    /// Keep only the newest `keepingSessions` sessions, and
    /// trim oversized content to the newest `trimmedBytes`
    /// (aligned to a line boundary). Rewrites atomically,
    /// and only when something actually changes.
    private static func pruneLogLocked(keepingSessions: Int) {
        guard let content = readSessionLog(), !content.isEmpty
        else { return }
        var chunks = sessionChunks(in: content)
        if chunks.count > keepingSessions {
            chunks = Array(chunks.suffix(keepingSessions))
        }
        var kept = chunks.map { chunk -> String in
            var text = chunk
            while text.hasSuffix("\n") { text.removeLast() }
            return text + "\n"
        }.joined()
        if kept.utf8.count > maxLogBytes {
            kept = tailTrimmed(kept)
        }
        if kept != content {
            try? kept.write(to: sessionLogURL, atomically: true,
                            encoding: .utf8)
        }
    }

    /// Split the log into one chunk per session. Content
    /// before the first header (orphan breadcrumbs, e.g.
    /// after a mid-session clear) counts as its own chunk.
    private static func sessionChunks(in content: String)
        -> [String]
    {
        var chunks: [String] = []
        var current: [String] = []
        func flush() {
            if current.contains(where: { !$0.isEmpty }) {
                chunks.append(current.joined(separator: "\n"))
            }
            current = []
        }
        for line in content.components(separatedBy: "\n") {
            if line.hasPrefix(sessionHeaderPrefix) {
                flush()
            }
            current.append(line)
        }
        flush()
        return chunks
    }

    private static func tailTrimmed(_ content: String) -> String {
        let tail = Data(content.utf8).suffix(trimmedBytes)
        var text = String(decoding: tail, as: UTF8.self)
        // Drop the partial first line (may also start
        // mid-character, decoded as a replacement char).
        if let newline = text.firstIndex(of: "\n") {
            text = String(text[text.index(after: newline)...])
        }
        if !text.hasPrefix(sessionHeaderPrefix) {
            text = "\(sessionHeaderPrefix)(earlier breadcrumbs "
                + "trimmed) ===\n" + text
        }
        if !text.hasSuffix("\n") { text += "\n" }
        return text
    }

    private static func fileSize(_ url: URL) -> Int {
        let attrs = try? FileManager.default.attributesOfItem(
            atPath: url.path)
        return (attrs?[.size] as? NSNumber)?.intValue ?? 0
    }

    private static func timestamp() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime,
                                   .withFractionalSeconds]
        return formatter.string(from: Date())
    }

    // MARK: - Crash recording

    private static func recordException(_ exception: NSException) {
        var lines = [
            "Suzuhana crash report",
            "time: \(timestamp())",
            "type: NSException \(exception.name.rawValue)",
            "reason: \(exception.reason ?? "-")",
            "session log (oldest to newest):",
            readSessionLog() ?? "(none)",
            "call stack:",
        ]
        lines += exception.callStackSymbols
        // Append, not overwrite: the SIGABRT that follows an
        // uncaught exception must not erase this richer record.
        append(lines.joined(separator: "\n") + "\n")
    }

    private static func append(_ text: String) {
        if let handle = try? FileHandle(forWritingTo: reportURL) {
            handle.seekToEndOfFile()
            handle.write(Data(text.utf8))
            try? handle.close()
        } else {
            try? text.write(to: reportURL, atomically: false,
                            encoding: .utf8)
        }
    }

    /// Async-signal-safe only: precomputed paths, fixed
    /// buffer, open/lseek/read/write/close and
    /// backtrace_symbols_fd. Copies the last
    /// `signalTailBytes` of the session log (the crashed
    /// session's breadcrumbs, plus as much before them as
    /// fits) into the report.
    private static func recordSignal(_ sig: Int32) {
        guard let path = reportPathC else { return }
        let fd = open(path, O_WRONLY | O_CREAT | O_APPEND, 0o644)
        guard fd >= 0 else { return }
        writeCString(fd, "\nSuzuhana crash report\ntype: signal ")
        writeCString(fd, signalName(sig))
        writeCString(fd, "\nsession log tail:\n")
        var wroteTail = false
        if let logPath = sessionLogPathC {
            let lfd = open(logPath, O_RDONLY)
            if lfd >= 0 {
                let size = lseek(lfd, 0, SEEK_END)
                if size > 0 {
                    let tail = off_t(signalTailBytes)
                    let offset = size > tail ? size - tail : 0
                    if offset > 0 {
                        writeCString(
                            fd, "...(earlier sessions omitted)\n")
                    }
                    _ = lseek(lfd, offset, SEEK_SET)
                    var buffer = [UInt8](
                        repeating: 0, count: signalTailBytes)
                    let count = read(lfd, &buffer, buffer.count)
                    if count > 0 {
                        // Skip a partial first line when the
                        // tail starts mid-file.
                        var start = 0
                        if offset > 0 {
                            while start < count,
                                  buffer[start] != 0x0A {
                                start += 1
                            }
                            if start < count { start += 1 }
                        }
                        if start < count {
                            buffer.withUnsafeBufferPointer { ptr in
                                if let base = ptr.baseAddress {
                                    _ = write(
                                        fd,
                                        base.advanced(by: start),
                                        count - start)
                                }
                            }
                            wroteTail = true
                        }
                    }
                }
                close(lfd)
            }
        }
        if !wroteTail { writeCString(fd, "(none)\n") }
        writeCString(fd, "\nbacktrace:\n")
        var frames = [UnsafeMutableRawPointer?](
            repeating: nil, count: 64)
        let count = backtrace(&frames, Int32(frames.count))
        if count > 0 {
            backtrace_symbols_fd(&frames, count, fd)
        }
        close(fd)
    }

    private static func writeCString(_ fd: Int32, _ text: String) {
        text.withCString { _ = write(fd, $0, strlen($0)) }
    }

    private static func signalName(_ sig: Int32) -> String {
        switch sig {
        case SIGABRT: return "SIGABRT (abort / NSException)"
        case SIGSEGV: return "SIGSEGV (bad memory access)"
        case SIGBUS: return "SIGBUS (bus error)"
        case SIGILL: return "SIGILL (illegal instruction)"
        case SIGFPE: return "SIGFPE (arithmetic)"
        case SIGTRAP: return "SIGTRAP (Swift runtime trap)"
        default: return "signal \(sig)"
        }
    }

    // MARK: - Reading / clearing

    private static func readSessionLog() -> String? {
        guard let text = try? String(contentsOf: sessionLogURL,
                                     encoding: .utf8),
              !text.trimmingCharacters(
                in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return text
    }

    /// Report left by the previous run, if it crashed.
    /// Includes the session log (full for NSException, last
    /// 4 KB for signals) as it stood at crash time.
    static func pendingReport() -> String? {
        guard let text = try? String(contentsOf: reportURL,
                                     encoding: .utf8),
              !text.trimmingCharacters(
                in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return text
    }

    /// The retained session log: up to the most recent
    /// `maxSessions` sessions (5, including the current
    /// run), oldest first, newest last, exactly as stored:
    ///
    ///     === session 2026-12-21T14:30:00.123Z ===
    ///     2026-12-21T14:30:00.124Z app launch
    ///     2026-12-21T14:31:02.456Z player make
    ///
    /// Nil when no log exists yet. Before the first
    /// install()/breadcrumb() migrates it, a legacy
    /// single-line breadcrumb is returned as-is.
    static func sessionLog() -> String? {
        if let log = readSessionLog() { return log }
        guard let legacy = try? String(
                contentsOf: legacyBreadcrumbURL, encoding: .utf8),
              !legacy.trimmingCharacters(
                in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return legacy
    }

    /// Most recent breadcrumb line (timestamp included),
    /// shown in the manual crash record page even when no
    /// report was captured. After a relaunch this is the
    /// current session's latest breadcrumb; use
    /// sessionLog() for the crashed session's trail.
    static func lastBreadcrumb() -> String? {
        guard let log = sessionLog() else { return nil }
        for line in log.components(separatedBy: "\n").reversed() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty,
               !trimmed.hasPrefix(sessionHeaderPrefix) {
                return trimmed
            }
        }
        return nil
    }

    /// Clear only the crash report. The session log is
    /// kept, so dismissing a report does not erase the
    /// breadcrumb trail.
    static func clearReport() {
        lock.lock()
        defer { lock.unlock() }
        try? FileManager.default.removeItem(at: reportURL)
    }

    /// Clear the crash report and the whole session log
    /// (plus any unmigrated legacy breadcrumb). The next
    /// breadcrumb opens a fresh session header, so the log
    /// never resumes headerless mid-run.
    static func clearAll() {
        lock.lock()
        defer { lock.unlock() }
        try? FileManager.default.removeItem(at: reportURL)
        try? FileManager.default.removeItem(at: sessionLogURL)
        try? FileManager.default.removeItem(
            at: legacyBreadcrumbURL)
        sessionStarted = false
        approxLogBytes = 0
    }
}
