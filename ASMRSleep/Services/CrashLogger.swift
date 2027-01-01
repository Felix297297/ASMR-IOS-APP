import Foundation

/// Lightweight crash & exception diagnostic logger saved to `Documents/ASMRSleep_CrashLog.txt`
/// (accessible via iOS Files app -> On My iPhone -> ASMR Sleep) so any unexpected crash leaves an exact trace.
enum CrashLogger {
    static var logFileURL: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("ASMRSleep_CrashLog.txt")
    }

    private static var lastBreadcrumb: String = "App launched"

    static func install() {
        NSSetUncaughtExceptionHandler { exception in
            let header = "=== UNCAUGHT EXCEPTION (\(Date())) ===\n"
            let body = "Last action: \(CrashLogger.lastBreadcrumb)\nName: \(exception.name.rawValue)\nReason: \(exception.reason ?? "nil")\nStack:\n\(exception.callStackSymbols.joined(separator: "\n"))\n\n"
            CrashLogger.appendSync(header + body)
        }
    }

    static func breadcrumb(_ message: String) {
        lastBreadcrumb = "\(Date()): \(message)"
    }

    static func recordNonFatal(_ context: String, error: Error) {
        let entry = "[\(Date())] \(context): \(error.localizedDescription)\n"
        appendSync(entry)
    }

    static func readLog() -> String? {
        guard let text = try? String(contentsOf: logFileURL, encoding: .utf8), !text.isEmpty else {
            return nil
        }
        return text
    }

    static func clearLog() {
        try? FileManager.default.removeItem(at: logFileURL)
    }

    private static func appendSync(_ text: String) {
        let url = logFileURL
        guard let data = text.data(using: .utf8) else { return }
        if FileManager.default.fileExists(atPath: url.path) {
            if let handle = try? FileHandle(forWritingTo: url) {
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
                try? handle.close()
            }
        } else {
            try? data.write(to: url, options: .atomic)
        }
    }
}
