import Foundation
import Darwin

/// On-device crash capture: returning from the player to the
/// episode list still sometimes drops to the tvOS home
/// screen about a second later, and without a Mac attached
/// there is no crash log to read. So the app records its own
/// last crash (uncaught NSException, or fatal signal such as
/// the SIGTRAP a Swift runtime trap raises) plus a breadcrumb
/// of the last thing it was doing, and shows it on next
/// launch. Dismissing the report clears it.
enum CrashReporter {
    private static var directory: URL {
        let base = FileManager.default.urls(
            for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base
    }
    static var reportURL: URL {
        directory.appendingPathComponent("last-crash.txt")
    }
    private static var breadcrumbURL: URL {
        directory.appendingPathComponent("last-breadcrumb.txt")
    }

    // Precomputed C strings for the signal handler, which may
    // only use async-signal-safe calls (open/write/close,
    // backtrace_symbols_fd): no Foundation, no allocation
    // beyond a fixed stack buffer for the backtrace.
    private static var reportPathC: UnsafeMutablePointer<CChar>?
    private static var breadcrumbPathC: UnsafeMutablePointer<CChar>?
    private static var previousExceptionHandler:
        (@convention(c) (NSException) -> Void)?
    private static var installed = false

    static func install() {
        guard !installed else { return }
        installed = true
        reportPathC = strdup(reportURL.path)
        breadcrumbPathC = strdup(breadcrumbURL.path)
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
        breadcrumb("app launch")
    }

    /// Last thing the app was doing, written synchronously at
    /// a few key points (entering/leaving the player, sheet
    /// presentation, reload). Included in the crash report,
    /// so "died in dismantle" is distinguishable from "died
    /// a second after dismantle finished".
    static func breadcrumb(_ text: String) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        try? "\(stamp) \(text)".write(
            to: breadcrumbURL, atomically: true, encoding: .utf8)
    }

    private static func recordException(_ exception: NSException) {
        var lines = [
            "Suzuhana crash report",
            "time: \(ISO8601DateFormatter().string(from: Date()))",
            "type: NSException \(exception.name.rawValue)",
            "reason: \(exception.reason ?? "-")",
        ]
        if let crumb = try? String(contentsOf: breadcrumbURL,
                                   encoding: .utf8) {
            lines.append("breadcrumb: \(crumb)")
        }
        lines.append("call stack:")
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

    private static func recordSignal(_ sig: Int32) {
        guard let path = reportPathC else { return }
        let fd = open(path, O_WRONLY | O_CREAT | O_APPEND, 0o644)
        guard fd >= 0 else { return }
        writeCString(fd, "\nSuzuhana crash report\ntype: signal ")
        writeCString(fd, signalName(sig))
        writeCString(fd, "\nbreadcrumb: ")
        if let crumbPath = breadcrumbPathC {
            let cfd = open(crumbPath, O_RDONLY)
            if cfd >= 0 {
                var buffer = [UInt8](repeating: 0, count: 512)
                let count = read(cfd, &buffer, buffer.count)
                if count > 0 { _ = write(fd, buffer, count) }
                close(cfd)
            }
        }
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

    /// Report left by the previous run, if it crashed.
    static func pendingReport() -> String? {
        guard let text = try? String(contentsOf: reportURL,
                                     encoding: .utf8),
              !text.trimmingCharacters(
                in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return text
    }

    /// Last breadcrumb, shown in the manual crash
    /// record page even when no report was captured.
    static func lastBreadcrumb() -> String? {
        guard let text = try? String(contentsOf: breadcrumbURL,
                                     encoding: .utf8),
              !text.trimmingCharacters(
                in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return text
    }

    static func clearReport() {
        try? FileManager.default.removeItem(at: reportURL)
    }
}
