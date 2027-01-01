import Foundation
import Network

/// Lightweight async wrapper around Apple's `Network.NWConnection` for pure-Swift FTP control & data sockets.
/// Guarantees every CheckedContinuation is resumed exactly once and supports instant Task cancellation.
final class AsyncTCPConnection: @unchecked Sendable {
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let bufferLock = NSLock()
    private var readBuffer = Data()
    private var isClosed = false

    init(host: String, port: UInt16, label: String = "com.asmrsleep.ftp") {
        let nwHost = NWEndpoint.Host(host)
        let nwPort = NWEndpoint.Port(rawValue: port) ?? .init(integerLiteral: 21)
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        self.connection = NWConnection(host: nwHost, port: nwPort, using: params)
        self.queue = DispatchQueue(label: "\(label).\(UUID().uuidString)")
    }

    deinit {
        close()
    }

    /// Starts the TCP connection and awaits `.ready` with a timeout.
    func connect(timeout: TimeInterval = 12.0) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let gate = NSLock()
                var finished = false

                func finish(_ result: Result<Void, Error>) {
                    gate.lock()
                    guard !finished else {
                        gate.unlock()
                        return
                    }
                    finished = true
                    gate.unlock()
                    self.connection.stateUpdateHandler = nil
                    switch result {
                    case .success:
                        continuation.resume()
                    case .failure(let err):
                        continuation.resume(throwing: err)
                    }
                }

                let timeoutWork = DispatchWorkItem {
                    self.connection.cancel()
                    finish(.failure(RemoteClientError.timeout))
                }
                self.queue.asyncAfter(deadline: .now() + timeout, execute: timeoutWork)

                self.connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        timeoutWork.cancel()
                        finish(.success(()))
                    case .failed(let error):
                        timeoutWork.cancel()
                        finish(.failure(RemoteClientError.connectionFailed(error.localizedDescription)))
                    case .cancelled:
                        timeoutWork.cancel()
                        finish(.failure(RemoteClientError.cancelled))
                    case .waiting(let error):
                        // On local network permission refusal or unreachable LAN host, let timeout expire or surface error
                        if case .posix(let code) = error, code == .ECONNREFUSED || code == .EHOSTUNREACH || code == .ENETUNREACH {
                            timeoutWork.cancel()
                            self.connection.cancel()
                            finish(.failure(RemoteClientError.connectionFailed(error.localizedDescription)))
                        }
                    default:
                        break
                    }
                }

                self.connection.start(queue: self.queue)
            }
        } onCancel: {
            self.close()
        }
    }

    func send(_ data: Data) async throws {
        try Task.checkCancellation()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                self.connection.send(content: data, completion: .contentProcessed { error in
                    if let error {
                        continuation.resume(throwing: RemoteClientError.connectionFailed(error.localizedDescription))
                    } else {
                        continuation.resume()
                    }
                })
            }
        } onCancel: {
            self.close()
        }
    }

    func sendLine(_ line: String) async throws {
        guard let data = (line + "\r\n").data(using: .utf8) else {
            throw RemoteClientError.invalidConfiguration("無法編碼指令")
        }
        try await send(data)
    }

    /// Reads raw bytes from the TCP stream; returns `(data, isEOF)`.
    func receiveChunk(maxLength: Int = 131072, timeout: TimeInterval = 25.0) async throws -> (Data, Bool) {
        try Task.checkCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(Data, Bool), Error>) in
                let gate = NSLock()
                var finished = false

                func finish(_ result: Result<(Data, Bool), Error>) {
                    gate.lock()
                    guard !finished else {
                        gate.unlock()
                        return
                    }
                    finished = true
                    gate.unlock()
                    switch result {
                    case .success(let value):
                        continuation.resume(returning: value)
                    case .failure(let err):
                        continuation.resume(throwing: err)
                    }
                }

                let timeoutWork = DispatchWorkItem {
                    self.connection.cancel()
                    finish(.failure(RemoteClientError.timeout))
                }
                self.queue.asyncAfter(deadline: .now() + timeout, execute: timeoutWork)

                self.connection.receive(minimumIncompleteLength: 1, maximumLength: maxLength) { content, _, isComplete, error in
                    timeoutWork.cancel()
                    if let error {
                        // Some FTP servers close data socket with ECONNRESET right after EOF
                        if let content, !content.isEmpty {
                            finish(.success((content, true)))
                        } else if isComplete {
                            finish(.success((Data(), true)))
                        } else {
                            finish(.failure(RemoteClientError.connectionFailed(error.localizedDescription)))
                        }
                        return
                    }
                    let chunk = content ?? Data()
                    finish(.success((chunk, isComplete || chunk.isEmpty)))
                }
            }
        } onCancel: {
            self.close()
        }
    }

    /// Reads a single `\n`-terminated control line (preserving leftover bytes across TCP frames).
    func readControlLine(timeout: TimeInterval = 18.0) async throws -> String {
        while true {
            bufferLock.lock()
            if let nlIndex = readBuffer.firstIndex(of: 0x0A) { // '\n'
                let lineData = readBuffer.prefix(upTo: nlIndex)
                readBuffer.removeSubrange(readBuffer.startIndex...nlIndex)
                bufferLock.unlock()

                var trimmedData = Data(lineData)
                if trimmedData.last == 0x0D { // '\r'
                    trimmedData.removeLast()
                }
                return Self.decodeText(trimmedData)
            }
            bufferLock.unlock()

            let (chunk, isEOF) = try await receiveChunk(maxLength: 8192, timeout: timeout)
            if !chunk.isEmpty {
                bufferLock.lock()
                readBuffer.append(chunk)
                bufferLock.unlock()
            }
            if isEOF {
                bufferLock.lock()
                let leftover = readBuffer
                readBuffer.removeAll()
                bufferLock.unlock()
                if !leftover.isEmpty {
                    return Self.decodeText(leftover)
                }
                throw RemoteClientError.connectionFailed("伺服器意外中斷連線")
            }
        }
    }

    func close() {
        bufferLock.lock()
        guard !isClosed else {
            bufferLock.unlock()
            return
        }
        isClosed = true
        bufferLock.unlock()
        connection.stateUpdateHandler = nil
        connection.cancel()
    }

    /// Decodes UTF-8 first, gracefully falling back to GB18030 / Big5 / Shift-JIS / Latin1
    /// so misconfigured router character sets never crash or drop filenames.
    static func decodeText(_ data: Data) -> String {
        if let utf8 = String(data: data, encoding: .utf8) {
            return utf8
        }
        let gbEnc = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
        if let gb = String(data: data, encoding: String.Encoding(rawValue: gbEnc)) {
            return gb
        }
        let big5Enc = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.big5.rawValue))
        if let big5 = String(data: data, encoding: String.Encoding(rawValue: big5Enc)) {
            return big5
        }
        if let sjis = String(data: data, encoding: .shiftJIS) {
            return sjis
        }
        return String(decoding: data, as: UTF8.self)
    }
}

/// Pure-Swift FTP session compatible with ASUS RT-AC87U (`vsftpd`), Synology, QNAP, Pure-FTPd, FileZilla Server, etc.
/// Uses `CWD` + bare `LIST` (with `MLSD` fast-path) so spaces, brackets (`【】`), Japanese, and Chinese work seamlessly.
final class FTPSession: @unchecked Sendable {
    let host: String
    let port: UInt16
    let username: String
    let password: String

    private var control: AsyncTCPConnection?
    private var supportsMLSD: Bool = true

    init(host: String, port: Int, username: String, password: String) {
        self.host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        self.port = UInt16(clamping: max(1, min(port, 65535)))
        self.username = username.trimmingCharacters(in: .whitespacesAndNewlines)
        self.password = password
    }

    deinit {
        disconnect()
    }

    func connectAndLogin() async throws {
        disconnect()
        let conn = AsyncTCPConnection(host: host, port: port, label: "com.asmrsleep.ftp.ctrl")
        try await conn.connect(timeout: 12.0)
        self.control = conn

        // 1. Read 220 server greeting
        let greeting = try await readResponse()
        guard greeting.code == 220 else {
            throw RemoteClientError.serverError(greeting.message)
        }

        // 2. Authenticate (USER / PASS)
        let effectiveUser = username.isEmpty ? "anonymous" : username
        let userReply = try await sendCommand("USER \(effectiveUser)")
        if userReply.code == 331 {
            let passReply = try await sendCommand("PASS \(password)")
            guard passReply.code == 230 else {
                throw RemoteClientError.authenticationFailed
            }
        } else if userReply.code != 230 {
            throw RemoteClientError.authenticationFailed
        }

        // 3. Negotiate UTF-8 & Binary transfer mode (ignore errors on minimalist embedded daemons)
        _ = try? await sendCommand("OPTS UTF8 ON")
        let typeReply = try await sendCommand("TYPE I")
        if typeReply.code >= 500 {
            throw RemoteClientError.serverError("伺服器不支援二進位傳輸 (TYPE I)")
        }
    }

    func disconnect() {
        control?.close()
        control = nil
    }

    /// Lists entries inside `path` using `CWD` + `MLSD` (with automatic `LIST` fallback for ASUS `vsftpd`).
    func listDirectory(path: String) async throws -> [RemoteDirectoryEntry] {
        let normalized = RemoteURLHelper.normalizeRemotePath(path)
        let cwdReply = try await sendCommand("CWD \(normalized)")
        guard (200..<300).contains(cwdReply.code) else {
            throw RemoteClientError.serverError("找不到目錄 \(normalized) (\(cwdReply.code))")
        }

        if supportsMLSD {
            do {
                let rawData = try await performDataListing(command: "MLSD")
                let parsed = Self.parseMLSD(data: rawData, parentPath: normalized)
                return parsed
            } catch let err as RemoteClientError {
                if case .cancelled = err { throw err }
                // ASUS `vsftpd` does not implement MLSD (returns 500/502) -> permanently switch session to LIST
                supportsMLSD = false
            }
        }

        let rawData = try await performDataListing(command: "LIST")
        return Self.parseUnixOrDOSList(data: rawData, parentPath: normalized)
    }

    /// Downloads a remote file to a local destination URL with live byte progress and instant cancellation.
    func downloadFile(
        remotePath: String,
        to destinationURL: URL,
        onProgress: @escaping @Sendable (Int64, Int64?) -> Void
    ) async throws {
        let normalized = RemoteURLHelper.normalizeRemotePath(remotePath)
        let parentDir = RemoteURLHelper.parentDirectory(of: normalized)
        let fileName = RemoteURLHelper.lastPathComponent(of: normalized)

        let cwdReply = try await sendCommand("CWD \(parentDir)")
        guard (200..<300).contains(cwdReply.code) else {
            throw RemoteClientError.serverError("無法進入資料夾 \(parentDir)")
        }

        // Best-effort SIZE query for progress bar
        var expectedSize: Int64? = nil
        if let sizeReply = try? await sendCommand("SIZE \(fileName)"), sizeReply.code == 213 {
            let numStr = sizeReply.message.trimmingCharacters(in: .whitespacesAndNewlines)
            if let bytes = Int64(numStr), bytes > 0 {
                expectedSize = bytes
            }
        }

        let dataPort = try await enterPassiveMode()
        let dataConn = AsyncTCPConnection(host: host, port: dataPort, label: "com.asmrsleep.ftp.data")
        defer { dataConn.close() }

        // Start passive data connection and issue RETR
        try await dataConn.connect(timeout: 12.0)
        let retrReply = try await sendCommand("RETR \(fileName)")
        guard retrReply.code == 150 || retrReply.code == 125 else {
            throw RemoteClientError.serverError("無法下載檔案 \(fileName) (\(retrReply.code))")
        }

        let fm = FileManager.default
        let parentLocal = destinationURL.deletingLastPathComponent()
        if !fm.fileExists(atPath: parentLocal.path) {
            try fm.createDirectory(at: parentLocal, withIntermediateDirectories: true)
        }

        let tmpURL = parentLocal.appendingPathComponent("\(UUID().uuidString).ftp.tmp")
        fm.createFile(atPath: tmpURL.path, contents: nil)
        defer {
            try? fm.removeItem(at: tmpURL)
        }

        let handle = try FileHandle(forWritingTo: tmpURL)
        var downloaded: Int64 = 0
        var lastReportTime = CFAbsoluteTimeGetCurrent()
        onProgress(0, expectedSize)

        do {
            while true {
                try Task.checkCancellation()
                let (chunk, isEOF) = try await dataConn.receiveChunk(maxLength: 262144, timeout: 30.0)
                if !chunk.isEmpty {
                    try autoreleasepool {
                        try handle.write(contentsOf: chunk)
                    }
                    downloaded += Int64(chunk.count)
                    let now = CFAbsoluteTimeGetCurrent()
                    if now - lastReportTime >= 0.18 {
                        lastReportTime = now
                        onProgress(downloaded, expectedSize)
                    }
                }
                if isEOF {
                    break
                }
            }
            try handle.close()
        } catch {
            try? handle.close()
            throw error
        }

        dataConn.close()
        // Drain final 226 transfer complete response
        _ = try? await readResponse(timeout: 10.0)
        onProgress(downloaded, expectedSize ?? downloaded)

        if fm.fileExists(atPath: destinationURL.path) {
            try? fm.removeItem(at: destinationURL)
        }
        try fm.moveItem(at: tmpURL, to: destinationURL)
    }

    // MARK: - Low-Level FTP Control Helpers

    private struct FTPResponse {
        let code: Int
        let message: String
    }

    private func sendCommand(_ command: String) async throws -> FTPResponse {
        guard let control else {
            throw RemoteClientError.connectionFailed("尚未建立連線")
        }
        try await control.sendLine(command)
        return try await readResponse()
    }

    private func readResponse(timeout: TimeInterval = 18.0) async throws -> FTPResponse {
        guard let control else {
            throw RemoteClientError.connectionFailed("尚未建立連線")
        }
        let firstLine = try await control.readControlLine(timeout: timeout)
        guard firstLine.count >= 3, let code = Int(firstLine.prefix(3)) else {
            return FTPResponse(code: 0, message: firstLine)
        }

        let isMultiLine = firstLine.count >= 4 && firstLine[firstLine.index(firstLine.startIndex, offsetBy: 3)] == "-"
        if !isMultiLine {
            let msg = firstLine.count > 4 ? String(firstLine.dropFirst(4)) : ""
            return FTPResponse(code: code, message: msg)
        }

        // RFC 959 multi-line reply: keep reading until `<code_3_digits> `
        let terminator = String(firstLine.prefix(3)) + " "
        var lines = [firstLine]
        while true {
            let nextLine = try await control.readControlLine(timeout: timeout)
            lines.append(nextLine)
            if nextLine.hasPrefix(terminator) {
                break
            }
        }
        return FTPResponse(code: code, message: lines.joined(separator: "\n"))
    }

    private func enterPassiveMode() async throws -> UInt16 {
        // Prefer PASV first (100% native on ASUS RT-AC87U vsftpd), fallback to EPSV
        let pasvReply = try await sendCommand("PASV")
        if pasvReply.code == 227, let port = Self.parsePASVPort(from: pasvReply.message) {
            return port
        }

        let epsvReply = try await sendCommand("EPSV")
        if epsvReply.code == 229, let port = Self.parseEPSVPort(from: epsvReply.message) {
            return port
        }

        throw RemoteClientError.serverError("無法進入被動模式 (PASV/EPSV)：\(pasvReply.message)")
    }

    private func performDataListing(command: String) async throws -> Data {
        let dataPort = try await enterPassiveMode()
        let dataConn = AsyncTCPConnection(host: host, port: dataPort, label: "com.asmrsleep.ftp.list")
        defer { dataConn.close() }

        try await dataConn.connect(timeout: 12.0)
        let reply = try await sendCommand(command)
        guard reply.code == 150 || reply.code == 125 else {
            throw RemoteClientError.serverError("\(command) 失敗 (\(reply.code))")
        }

        var buffer = Data()
        while true {
            try Task.checkCancellation()
            let (chunk, isEOF) = try await dataConn.receiveChunk(maxLength: 65536, timeout: 18.0)
            if !chunk.isEmpty {
                buffer.append(chunk)
            }
            if isEOF {
                break
            }
        }
        dataConn.close()
        _ = try? await readResponse(timeout: 10.0)
        return buffer
    }

    // MARK: - Passive Port & Directory Listing Parsers

    private static func parsePASVPort(from text: String) -> UInt16? {
        let pattern = #"(\d+),(\d+),(\d+),(\d+),(\d+),(\d+)"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let p1Range = Range(match.range(at: 5), in: text),
              let p2Range = Range(match.range(at: 6), in: text),
              let p1 = Int(text[p1Range]),
              let p2 = Int(text[p2Range]) else {
            return nil
        }
        let port = p1 * 256 + p2
        return (port > 0 && port <= 65535) ? UInt16(port) : nil
    }

    private static func parseEPSVPort(from text: String) -> UInt16? {
        let pattern = #"\(\|\|\|(\d+)\|\)"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let r = Range(match.range(at: 1), in: text),
              let port = Int(text[r]),
              port > 0 && port <= 65535 else {
            return nil
        }
        return UInt16(port)
    }

    private static func parseMLSD(data: Data, parentPath: String) -> [RemoteDirectoryEntry] {
        let text = AsyncTCPConnection.decodeText(data)
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")

        var results: [RemoteDirectoryEntry] = []
        for rawLine in lines {
            guard !rawLine.isEmpty, let spaceIdx = rawLine.firstIndex(of: " ") else { continue }
            let factsStr = String(rawLine[..<spaceIdx])
            let name = String(rawLine[rawLine.index(after: spaceIdx)...])
            guard !name.isEmpty, name != ".", name != ".." else { continue }

            var isDir = false
            var skipEntry = false
            var size: Int64 = 0

            for part in factsStr.split(separator: ";") {
                let kv = part.split(separator: "=", maxSplits: 1)
                guard kv.count == 2 else { continue }
                let key = kv[0].lowercased()
                let val = kv[1].lowercased()
                if key == "type" {
                    if val == "dir" {
                        isDir = true
                    } else if val == "cdir" || val == "pdir" {
                        skipEntry = true
                    }
                } else if key == "size", let parsedSize = Int64(val) {
                    size = parsedSize
                }
            }
            guard !skipEntry else { continue }

            let fullPath = RemoteURLHelper.join(parent: parentPath, child: name)
            results.append(RemoteDirectoryEntry(name: name, path: fullPath, isDirectory: isDir, size: size))
        }
        return results
    }

    private static func parseUnixOrDOSList(data: Data, parentPath: String) -> [RemoteDirectoryEntry] {
        let text = AsyncTCPConnection.decodeText(data)
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")

        // Matches Unix `ls -l` (ASUS vsftpd, Linux, macOS, BusyBox) while preserving ALL spaces & CJK characters in filenames!
        let unixRegex = try? NSRegularExpression(
            pattern: #"^([d\-lcbps][rwxstST\-]{9}[+@.]?)\s+\d+\s+(?:\S+\s+){1,2}(\d+)\s+(?:[A-Za-z]{3}\s+\d{1,2}\s+(?:\d{2}:\d{2}|\d{4})|\d{4}-\d{2}-\d{2}\s+\d{2}:\d{2})\s+(.+)$"#
        )
        // Matches DOS / Windows IIS FTP LIST output
        let dosRegex = try? NSRegularExpression(
            pattern: #"^\d{2}-\d{2}-\d{2,4}\s+\d{2}:\d{2}(?:AM|PM)?\s+(<DIR>|\d+)\s+(.+)$"#,
            options: [.caseInsensitive]
        )

        var results: [RemoteDirectoryEntry] = []

        for line in lines {
            guard !line.isEmpty else { continue }
            if line.hasPrefix("total ") { continue }
            let range = NSRange(line.startIndex..., in: line)

            if let unixRegex,
               let match = unixRegex.firstMatch(in: line, range: range),
               let permRange = Range(match.range(at: 1), in: line),
               let sizeRange = Range(match.range(at: 2), in: line),
               let nameRange = Range(match.range(at: 3), in: line) {
                let perm = String(line[permRange])
                let size = Int64(line[sizeRange]) ?? 0
                var name = String(line[nameRange])
                let firstChar = perm.first ?? "-"

                if firstChar == "l" {
                    if let arrowRange = name.range(of: " -> ") {
                        name = String(name[..<arrowRange.lowerBound])
                    }
                }

                guard !name.isEmpty, name != ".", name != ".." else { continue }
                let isDir = (firstChar == "d")
                let fullPath = RemoteURLHelper.join(parent: parentPath, child: name)
                results.append(RemoteDirectoryEntry(name: name, path: fullPath, isDirectory: isDir, size: size))
                continue
            }

            if let dosRegex,
               let match = dosRegex.firstMatch(in: line, range: range),
               let kindRange = Range(match.range(at: 1), in: line),
               let nameRange = Range(match.range(at: 2), in: line) {
                let kindToken = String(line[kindRange])
                let name = String(line[nameRange])
                guard !name.isEmpty, name != ".", name != ".." else { continue }
                let isDir = kindToken.uppercased() == "<DIR>"
                let size = isDir ? 0 : (Int64(kindToken) ?? 0)
                let fullPath = RemoteURLHelper.join(parent: parentPath, child: name)
                results.append(RemoteDirectoryEntry(name: name, path: fullPath, isDirectory: isDir, size: size))
            }
        }

        return results
    }
}
