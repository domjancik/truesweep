import AppKit
import Foundation
import os

/// Crash logging. Everything goes to ~/Library/Logs/TrueSweep/truesweep.log:
/// - a line per notable action (scan, delete, update), so a crash has context;
/// - stderr, which carries Swift's "Fatal error: …" message on a runtime trap;
/// - a backtrace from a signal handler when the process crashes.
/// The handler re-raises the signal, so macOS still writes its own .ips report to
/// ~/Library/Logs/DiagnosticReports. On the next launch the app offers to report it.
enum Diagnostics {
    static let logDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/TrueSweep")
    static let logFile = logDir.appendingPathComponent("truesweep.log")
    static let reportsDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/DiagnosticReports")
    static let repo = "domjancik/truesweep"

    static var version: String {
        let info = Bundle.main.infoDictionary ?? [:]
        return info["CFBundleShortVersionString"] as? String ?? "dev"
    }

    private static let logger = Logger(subsystem: "dev.local.truesweep", category: "app")
    private static let lock = NSLock()
    private static var handle: FileHandle?
    private static let stamp: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    static func start() {
        let fm = FileManager.default
        try? fm.createDirectory(at: logDir, withIntermediateDirectories: true)
        // Keep one previous log; a home scan logs a handful of lines, so 2 MB is weeks of use.
        if let size = (try? fm.attributesOfItem(atPath: logFile.path))?[.size] as? Int, size > 2_000_000 {
            let old = logDir.appendingPathComponent("truesweep.1.log")
            try? fm.removeItem(at: old)
            try? fm.moveItem(at: logFile, to: old)
        }
        if !fm.fileExists(atPath: logFile.path) { fm.createFile(atPath: logFile.path, contents: nil) }
        handle = try? FileHandle(forWritingTo: logFile)
        handle?.seekToEndOfFile()

        // Swift prints the reason for a runtime trap to stderr; send it to the log.
        let fd = open(logFile.path, O_WRONLY | O_APPEND)
        if fd >= 0 {
            dup2(fd, STDERR_FILENO)
            close(fd)
        }
        _ = crashFrames
        for sig in [SIGTRAP, SIGILL, SIGSEGV, SIGBUS, SIGABRT, SIGFPE] {
            signal(sig, crashHandler)
        }
        NSSetUncaughtExceptionHandler { e in
            Diagnostics.log("uncaught exception \(e.name.rawValue): \(e.reason ?? "")\n" + e.callStackSymbols.joined(separator: "\n"))
        }
        let os = ProcessInfo.processInfo.operatingSystemVersionString
        log("launch \(version) on macOS \(os), \(ProcessInfo.processInfo.processorCount) cores, args \(CommandLine.arguments.dropFirst())")
    }

    static func log(_ message: String) {
        logger.info("\(message, privacy: .public)")
        let line = "\(stamp.string(from: Date())) \(message)\n"
        lock.lock(); defer { lock.unlock() }
        handle?.write(Data(line.utf8))
    }

    // MARK: Crash reports from earlier runs

    struct CrashReport: Identifiable {
        let url: URL
        let date: Date
        let summary: String
        var id: String { url.path }
    }

    private static let seenKey = "lastSeenCrashReport"

    /// The newest macOS crash report for TrueSweep the user has not dismissed yet.
    static func unseenCrash() -> CrashReport? {
        let seen = UserDefaults.standard.object(forKey: seenKey) as? Date ?? .distantPast
        let files = (try? FileManager.default.contentsOfDirectory(at: reportsDir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let newest = files
            .filter { $0.lastPathComponent.hasPrefix("TrueSweep-") && $0.pathExtension == "ips" }
            .compactMap { url -> (URL, Date)? in
                guard let d = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else { return nil }
                return (url, d)
            }
            .filter { $0.1 > seen }
            .max { $0.1 < $1.1 }
        guard let (url, date) = newest else { return nil }
        return CrashReport(url: url, date: date, summary: summarize(url))
    }

    static func markSeen(_ report: CrashReport) {
        UserDefaults.standard.set(report.date, forKey: seenKey)
    }

    /// Exception type and the faulting thread's top frames, read from the .ips JSON.
    static func summarize(_ url: URL) -> String {
        guard let text = try? String(contentsOf: url, encoding: .utf8),
              let split = text.firstIndex(of: "\n"),
              let header = try? JSONSerialization.jsonObject(with: Data(text[..<split].utf8)) as? [String: Any],
              let body = try? JSONSerialization.jsonObject(with: Data(text[text.index(after: split)...].utf8)) as? [String: Any]
        else { return "(could not read \(url.lastPathComponent))" }
        var lines: [String] = []
        lines.append("Version: \(header["app_version"] as? String ?? "?")  OS: \(header["os_version"] as? String ?? "?")")
        if let e = body["exception"] as? [String: Any] {
            lines.append("Exception: \(e["type"] as? String ?? "?") (\(e["signal"] as? String ?? "?"))")
        }
        let images = body["usedImages"] as? [[String: Any]] ?? []
        let threads = body["threads"] as? [[String: Any]] ?? []
        let faulting = body["faultingThread"] as? Int ?? 0
        if faulting < threads.count, let frames = threads[faulting]["frames"] as? [[String: Any]] {
            lines.append("Thread \(faulting):")
            for f in frames.prefix(14) {
                let image = (f["imageIndex"] as? Int).flatMap { $0 < images.count ? images[$0]["name"] as? String : nil } ?? "?"
                var line = "  \(image)  \(f["symbol"] as? String ?? "?")"
                if let file = f["sourceFile"] as? String, let n = f["sourceLine"] as? Int { line += "  \(file):\(n)" }
                lines.append(line)
            }
        }
        return lines.joined(separator: "\n")
    }

    /// A prefilled "new issue" page. Nothing is sent until the user submits it on GitHub.
    static func issueURL(for report: CrashReport) -> URL {
        let firstFrame = report.summary.split(separator: "\n").first { $0.contains("TrueSweep  ") && !$0.contains("Swift runtime failure") }
        let title = "Crash: " + (firstFrame.map { String($0).trimmingCharacters(in: .whitespaces) } ?? report.url.lastPathComponent)
        let tail = (try? String(contentsOf: logFile, encoding: .utf8))?.split(separator: "\n").suffix(30).joined(separator: "\n") ?? ""
        let body = """
        **What were you doing when it crashed?**


        **Crash report** (`\(report.url.lastPathComponent)`)
        ```
        \(report.summary)
        ```

        <details><summary>Last log lines</summary>

        ```
        \(tail)
        ```
        </details>
        """
        var c = URLComponents(string: "https://github.com/\(repo)/issues/new")!
        c.queryItems = [URLQueryItem(name: "title", value: String(title.prefix(120))),
                        URLQueryItem(name: "body", value: String(body.prefix(6000)))]
        return c.url!
    }
}

/// Allocated in `Diagnostics.start()`; the handler must not allocate.
private let crashFrames = UnsafeMutablePointer<UnsafeMutableRawPointer?>.allocate(capacity: 64)

/// Writes the signal and a backtrace to stderr (the log), then lets the default action
/// run so macOS writes its crash report. Only async-signal-safe calls.
private func crashHandler(_ sig: Int32) {
    let msg: StaticString = "\n=== crashed with signal "
    write(STDERR_FILENO, msg.utf8Start, msg.utf8CodeUnitCount)
    var digits: (UInt8, UInt8, UInt8) = (UInt8(48 + sig / 10), UInt8(48 + sig % 10), 10)
    withUnsafeBytes(of: &digits) { _ = write(STDERR_FILENO, $0.baseAddress, 3) }
    let n = backtrace(crashFrames, 64)
    backtrace_symbols_fd(crashFrames, n, STDERR_FILENO)
    signal(sig, SIG_DFL)
    raise(sig)
}
