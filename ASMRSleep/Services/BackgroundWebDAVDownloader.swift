import Foundation

/// True iOS out-of-process background URLSession download manager (`URLSessionConfiguration.background`).
/// Continues downloading WebDAV offline-cache tracks at full speed inside Apple's `nsurlsessiond` daemon
/// even when the user swipes out of the app or locks their screen!
final class BackgroundWebDAVDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    static let shared = BackgroundWebDAVDownloader()
    static let sessionIdentifier = "com.asmrsleep.player.bgwebdav.v1"

    private final class PendingTask {
        let destinationURL: URL
        let allowInsecureTLS: Bool
        let onProgress: @Sendable (Int64, Int64?) -> Void
        var continuation: CheckedContinuation<Void, Error>?
        var downloadTask: URLSessionDownloadTask?
        var lastReportTime: CFAbsoluteTime = 0
        var moveError: Error?
        var didMoveFile: Bool = false
        var finished: Bool = false

        init(
            destinationURL: URL,
            allowInsecureTLS: Bool,
            onProgress: @escaping @Sendable (Int64, Int64?) -> Void
        ) {
            self.destinationURL = destinationURL
            self.allowInsecureTLS = allowInsecureTLS
            self.onProgress = onProgress
        }
    }

    private let lock = NSLock()
    private var pendingByTaskID: [Int: PendingTask] = [:]
    private var systemCompletionHandler: (() -> Void)?

    private lazy var backgroundSession: URLSession = {
        let cfg = URLSessionConfiguration.background(withIdentifier: Self.sessionIdentifier)
        cfg.isDiscretionary = false
        cfg.sessionSendsLaunchEvents = true
        cfg.allowsCellularAccess = true
        cfg.allowsConstrainedNetworkAccess = true
        cfg.allowsExpensiveNetworkAccess = true
        cfg.httpMaximumConnectionsPerHost = 6
        cfg.shouldUseExtendedBackgroundIdleMode = true
        cfg.timeoutIntervalForRequest = 60
        cfg.timeoutIntervalForResource = 60 * 60
        return URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
    }()

    private override init() {
        super.init()
        _ = backgroundSession
    }

    func handleBackgroundSessionEvents(identifier: String, completionHandler: @escaping () -> Void) {
        guard identifier == Self.sessionIdentifier else {
            completionHandler()
            return
        }
        lock.lock()
        systemCompletionHandler = completionHandler
        lock.unlock()
        _ = backgroundSession
    }

    func download(
        request: URLRequest,
        to destinationURL: URL,
        allowInsecureTLS: Bool,
        onProgress: @escaping @Sendable (Int64, Int64?) -> Void
    ) async throws {
        try Task.checkCancellation()

        let fm = FileManager.default
        let parentDir = destinationURL.deletingLastPathComponent()
        if !fm.fileExists(atPath: parentDir.path) {
            try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)
        }

        let entry = PendingTask(
            destinationURL: destinationURL,
            allowInsecureTLS: allowInsecureTLS,
            onProgress: onProgress
        )

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                let task = self.backgroundSession.downloadTask(with: request)
                task.priority = URLSessionTask.highPriority

                self.lock.lock()
                if entry.finished {
                    self.lock.unlock()
                    task.cancel()
                    cont.resume(throwing: RemoteClientError.cancelled)
                    return
                }
                entry.continuation = cont
                entry.downloadTask = task
                entry.lastReportTime = CFAbsoluteTimeGetCurrent()
                self.pendingByTaskID[task.taskIdentifier] = entry
                self.lock.unlock()

                onProgress(0, nil)
                task.resume()
            }
        } onCancel: {
            self.cancel(entry: entry)
        }
    }

    private func cancel(entry: PendingTask) {
        lock.lock()
        let task = entry.downloadTask
        if let id = task?.taskIdentifier {
            pendingByTaskID.removeValue(forKey: id)
        }
        guard !entry.finished else {
            lock.unlock()
            return
        }
        entry.finished = true
        let cont = entry.continuation
        entry.continuation = nil
        lock.unlock()

        task?.cancel()
        cont?.resume(throwing: RemoteClientError.cancelled)
    }

    private func finish(taskID: Int, result: Result<Void, Error>) {
        lock.lock()
        guard let entry = pendingByTaskID.removeValue(forKey: taskID), !entry.finished else {
            lock.unlock()
            return
        }
        entry.finished = true
        let cont = entry.continuation
        entry.continuation = nil
        lock.unlock()

        switch result {
        case .success:
            cont?.resume()
        case .failure(let err):
            cont?.resume(throwing: err)
        }
    }

    // MARK: - URLSessionDownloadDelegate

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust {
            lock.lock()
            let allowSelfSigned = pendingByTaskID.values.contains(where: { $0.allowInsecureTLS })
            lock.unlock()
            if allowSelfSigned {
                completionHandler(.useCredential, URLCredential(trust: trust))
                return
            }
        }
        completionHandler(.performDefaultHandling, nil)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        guard let entry = pendingByTaskID[downloadTask.taskIdentifier], !entry.finished else {
            lock.unlock()
            return
        }
        let shouldReport = (now - entry.lastReportTime >= 0.20)
        if shouldReport { entry.lastReportTime = now }
        let cb = entry.onProgress
        lock.unlock()

        if shouldReport {
            let expected: Int64? = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : nil
            cb(totalBytesWritten, expected)
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        lock.lock()
        guard let entry = pendingByTaskID[downloadTask.taskIdentifier] else {
            lock.unlock()
            return
        }
        let dest = entry.destinationURL
        let cb = entry.onProgress
        lock.unlock()

        if let http = downloadTask.response as? HTTPURLResponse {
            if http.statusCode == 401 || http.statusCode == 403 {
                lock.lock()
                entry.moveError = RemoteClientError.authenticationFailed
                lock.unlock()
                return
            }
            if !(200..<300).contains(http.statusCode) {
                lock.lock()
                entry.moveError = RemoteClientError.serverError("下載失敗 (HTTP \(http.statusCode))")
                lock.unlock()
                return
            }
        }

        let fm = FileManager.default
        do {
            let parentDir = dest.deletingLastPathComponent()
            if !fm.fileExists(atPath: parentDir.path) {
                try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)
            }
            if fm.fileExists(atPath: dest.path) {
                try fm.removeItem(at: dest)
            }
            try fm.moveItem(at: location, to: dest)
            let finalSize = (try? fm.attributesOfItem(atPath: dest.path)[.size] as? NSNumber)?.int64Value ?? 0
            cb(finalSize, finalSize > 0 ? finalSize : nil)
            lock.lock()
            entry.didMoveFile = true
            lock.unlock()
        } catch {
            lock.lock()
            entry.moveError = error
            lock.unlock()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let tid = task.taskIdentifier
        lock.lock()
        let entry = pendingByTaskID[tid]
        let savedErr = entry?.moveError
        let moved = entry?.didMoveFile ?? false
        lock.unlock()

        if let savedErr {
            finish(taskID: tid, result: .failure(savedErr))
        } else if let error {
            let nsErr = error as NSError
            if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled {
                finish(taskID: tid, result: .failure(RemoteClientError.cancelled))
            } else if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorTimedOut {
                finish(taskID: tid, result: .failure(RemoteClientError.timeout))
            } else {
                finish(taskID: tid, result: .failure(RemoteClientError.connectionFailed(error.localizedDescription)))
            }
        } else if moved {
            finish(taskID: tid, result: .success(()))
        } else {
            finish(taskID: tid, result: .failure(RemoteClientError.serverError("下載未能完成")))
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        lock.lock()
        let handler = systemCompletionHandler
        systemCompletionHandler = nil
        lock.unlock()
        if let handler {
            DispatchQueue.main.async {
                handler()
            }
        }
    }
}
