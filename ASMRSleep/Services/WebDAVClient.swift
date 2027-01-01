import Foundation

/// Pure-Swift WebDAV client supporting HTTP/HTTPS, Basic Auth, optional self-signed LAN TLS certs,
/// `PROPFIND` directory listing, and zero-RAM out-of-process `URLSessionDownloadTask` downloads.
final class WebDAVClient: NSObject, @unchecked Sendable {
    let config: RemoteServerConfig
    let password: String

    private var session: URLSession?
    private let sessionLock = NSLock()

    init(config: RemoteServerConfig, password: String) {
        self.config = config
        self.password = password
        super.init()
    }

    deinit {
        close()
    }

    /// Breaks URLSession's strong retain cycle on `self` (delegate) so threads & sockets never leak!
    func close() {
        sessionLock.lock()
        let active = session
        session = nil
        sessionLock.unlock()
        active?.invalidateAndCancel()
    }

    private func activeSession() -> URLSession {
        sessionLock.lock()
        defer { sessionLock.unlock() }
        if let existing = session {
            return existing
        }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 25
        cfg.timeoutIntervalForResource = 60 * 60
        cfg.urlCache = nil
        let created = URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
        session = created
        return created
    }

    func listDirectory(path: String) async throws -> [RemoteDirectoryEntry] {
        let normalized = RemoteURLHelper.normalizeRemotePath(path)
        let dirPath = normalized == "/" ? "/" : normalized + "/"
        guard let url = buildEndpointURL(remotePath: dirPath) else {
            throw RemoteClientError.invalidConfiguration("無法建立 WebDAV 網址")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "PROPFIND"
        request.timeoutInterval = 8
        request.setValue("1", forHTTPHeaderField: "Depth")
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        applyAuthHeader(to: &request)
        request.httpBody = """
        <?xml version="1.0" encoding="utf-8"?>
        <d:propfind xmlns:d="DAV:">
          <d:prop>
            <d:resourcetype/>
            <d:getcontentlength/>
          </d:prop>
        </d:propfind>
        """.data(using: .utf8)

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await activeSession().data(for: request)
        } catch let err as URLError {
            if err.code == .cancelled { throw RemoteClientError.cancelled }
            if err.code == .timedOut { throw RemoteClientError.timeout }
            throw RemoteClientError.connectionFailed(err.localizedDescription)
        }

        guard let http = response as? HTTPURLResponse else {
            throw RemoteClientError.connectionFailed("伺服器回傳無效回應")
        }
        if http.statusCode == 401 || http.statusCode == 403 {
            throw RemoteClientError.authenticationFailed
        }
        guard (200..<300).contains(http.statusCode) || http.statusCode == 207 else {
            throw RemoteClientError.serverError("HTTP \(http.statusCode)")
        }

        return WebDAVResponseXMLParser.parse(data: data, requestedPath: normalized)
    }

    /// Streams directly to disk via `URLSessionDownloadTask` (uses <5 MB RAM even for multi-GB works, preventing iOS OOM crashes).
    /// When `useBackgroundSession` is true (offline work caching), uses Apple's out-of-process background URLSession so
    /// downloads continue uninterrupted even when the user swipes out of the app or locks their screen!
    func downloadFile(
        remotePath: String,
        to destinationURL: URL,
        useBackgroundSession: Bool = false,
        onProgress: @escaping @Sendable (Int64, Int64?) -> Void
    ) async throws {
        guard let url = buildEndpointURL(remotePath: RemoteURLHelper.normalizeRemotePath(remotePath)) else {
            throw RemoteClientError.invalidConfiguration("無法建立檔案下載網址")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        applyAuthHeader(to: &request)

        if useBackgroundSession {
            try await BackgroundWebDAVDownloader.shared.download(
                request: request,
                to: destinationURL,
                allowInsecureTLS: config.allowInsecureTLS,
                onProgress: onProgress
            )
            return
        }

        try await ForegroundWebDAVDownloader.shared.download(
            request: request,
            to: destinationURL,
            allowInsecureTLS: config.allowInsecureTLS,
            onProgress: onProgress
        )
    }

    private func buildEndpointURL(remotePath: String) -> URL? {
        var comps = URLComponents()
        comps.scheme = config.useHTTPS ? "https" : "http"
        comps.host = config.host.trimmingCharacters(in: .whitespacesAndNewlines)
        comps.port = config.port
        comps.path = remotePath
        return comps.url
    }

    private func applyAuthHeader(to request: inout URLRequest) {
        let user = config.username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !user.isEmpty || !password.isEmpty else { return }
        let raw = "\(user):\(password)"
        if let encoded = raw.data(using: .utf8)?.base64EncodedString() {
            request.setValue("Basic \(encoded)", forHTTPHeaderField: "Authorization")
        }
    }
}

extension WebDAVClient: URLSessionDelegate {
    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           config.allowInsecureTLS,
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
            return
        }
        completionHandler(.performDefaultHandling, nil)
    }
}

// MARK: - High-Throughput Pooled Keep-Alive Foreground Downloader (Reuses TCP Connections!)

private final class ForegroundWebDAVDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    static let shared = ForegroundWebDAVDownloader()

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

    private lazy var pooledSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 60 * 60
        cfg.urlCache = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.httpMaximumConnectionsPerHost = 8
        cfg.allowsConstrainedNetworkAccess = true
        cfg.allowsExpensiveNetworkAccess = true
        return URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
    }()

    private override init() {
        super.init()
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
                let task = self.pooledSession.downloadTask(with: request)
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
        case .failure(let error):
            cont?.resume(throwing: error)
        }
    }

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
        let shouldReport = (now - entry.lastReportTime >= 0.16)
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
}

// MARK: - WebDAV MultiStatus XML Parser

private final class WebDAVResponseXMLParser: NSObject, XMLParserDelegate {
    private var entries: [RemoteDirectoryEntry] = []
    private let requestedNormalized: String

    private var inResponse = false
    private var inResourceType = false
    private var currentElement = ""
    private var currentText = ""

    private var currentHref = ""
    private var currentIsCollection = false
    private var currentSize: Int64 = 0

    static func parse(data: Data, requestedPath: String) -> [RemoteDirectoryEntry] {
        let parserDelegate = WebDAVResponseXMLParser(requestedPath: requestedPath)
        let xml = XMLParser(data: data)
        xml.delegate = parserDelegate
        xml.parse()
        return parserDelegate.entries
    }

    private init(requestedPath: String) {
        self.requestedNormalized = RemoteURLHelper.normalizeRemotePath(requestedPath)
        super.init()
    }

    private func localTagName(_ elementName: String) -> String {
        if let colon = elementName.lastIndex(of: ":") {
            return String(elementName[elementName.index(after: colon)...]).lowercased()
        }
        return elementName.lowercased()
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let tag = localTagName(elementName)
        currentElement = tag
        currentText = ""

        if tag == "response" {
            inResponse = true
            inResourceType = false
            currentHref = ""
            currentIsCollection = false
            currentSize = 0
        } else if inResponse && tag == "resourcetype" {
            inResourceType = true
        } else if inResponse && inResourceType && tag == "collection" {
            currentIsCollection = true
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentText += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let tag = localTagName(elementName)
        let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)

        if inResponse {
            switch tag {
            case "href":
                currentHref = trimmed
            case "getcontentlength":
                if let parsed = Int64(trimmed) {
                    currentSize = parsed
                }
            case "resourcetype":
                inResourceType = false
            case "response":
                finalizeCurrentResponse()
                inResponse = false
            default:
                break
            }
        }
        currentText = ""
    }

    private func finalizeCurrentResponse() {
        guard !currentHref.isEmpty else { return }

        let extractedPath: String
        if let fullURL = URL(string: currentHref), fullURL.scheme != nil {
            extractedPath = fullURL.path
        } else {
            extractedPath = currentHref.removingPercentEncoding ?? currentHref
        }

        let isDir = currentIsCollection || currentHref.hasSuffix("/")
        let normalized = RemoteURLHelper.normalizeRemotePath(extractedPath)

        guard normalized != requestedNormalized else { return }

        let name = RemoteURLHelper.lastPathComponent(of: normalized)
        guard !name.isEmpty, !name.hasPrefix(".") else { return }

        entries.append(RemoteDirectoryEntry(name: name, path: normalized, isDirectory: isDir, size: currentSize))
    }
}
