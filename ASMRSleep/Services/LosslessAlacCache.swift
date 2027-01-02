import Foundation
import AVFoundation
import CryptoKit

/// Non-blocking, single-task, immediately-cancellable background cache that wraps `.flac` files
/// into bit-for-bit identical Apple Lossless (`ALAC` `.m4a`) with a complete sample-exact `moov` seek table.
/// - NEVER blocks track startup or Next Track (`>|`)!
/// - Only converts ONE active `.flac` track at a time and cancels immediately if the user skips tracks.
actor LosslessAlacCache {
    static let shared = LosslessAlacCache()

    private var activeBackgroundKey: String?
    private var activeBackgroundTask: Task<Void, Never>?
    private let maxCacheBytes: Int64 = 1_500_000_000 // 1.5 GB automatic LRU cap

    private var cacheDirectory: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let dir = caches.appendingPathComponent("ALACLosslessCache", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    /// Instant non-blocking lookup: returns the cached lossless ALAC `.m4a` URL if already built, else `nil`.
    func cachedURLIfReady(for sourceURL: URL) -> URL? {
        guard sourceURL.pathExtension.lowercased() == "flac" else { return nil }
        let key = cacheKey(for: sourceURL)
        let cachedURL = cacheDirectory.appendingPathComponent("\(key).m4a")
        guard FileManager.default.fileExists(atPath: cachedURL.path) else { return nil }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: cachedURL.path)
        return cachedURL
    }

    /// Removes any converted ALAC `.m4a` files corresponding to the given local source `.flac` URLs.
    func removeCachedFiles(for sourceURLs: [URL]) {
        let fm = FileManager.default
        for url in sourceURLs where url.pathExtension.lowercased() == "flac" {
            let key = cacheKey(for: url)
            if activeBackgroundKey == key {
                activeBackgroundTask?.cancel()
                activeBackgroundTask = nil
                activeBackgroundKey = nil
            }
            let cachedURL = cacheDirectory.appendingPathComponent("\(key).m4a")
            if fm.fileExists(atPath: cachedURL.path) {
                try? fm.removeItem(at: cachedURL)
            }
        }
    }

    /// Cancels any previous background conversion and builds a seek-indexed lossless ALAC `.m4a`
    /// strictly for the SINGLE active `.flac` track without ever blocking playback.
    func prepareSingleTrackInBackground(for sourceURL: URL) {
        guard sourceURL.pathExtension.lowercased() == "flac" else {
            cancelActiveConversion()
            return
        }

        let key = cacheKey(for: sourceURL)
        let cachedURL = cacheDirectory.appendingPathComponent("\(key).m4a")
        if FileManager.default.fileExists(atPath: cachedURL.path) {
            return
        }

        if activeBackgroundKey == key, activeBackgroundTask != nil {
            return
        }

        // Cancel any previous track's conversion immediately so rapid Next/Prev taps never pile up!
        activeBackgroundTask?.cancel()
        activeBackgroundKey = key

        let cacheDir = cacheDirectory
        activeBackgroundTask = Task.detached(priority: .utility) { [weak self] in
            do {
                try Self.convertFlacToAlac(inputURL: sourceURL, outputURL: cachedURL, cacheDir: cacheDir)
                await self?.finishBackgroundTask(key: key, protectedURL: cachedURL)
            } catch {
                await self?.finishBackgroundTask(key: key, protectedURL: nil)
            }
        }
    }

    func cancelActiveConversion() {
        activeBackgroundTask?.cancel()
        activeBackgroundTask = nil
        activeBackgroundKey = nil
    }

    func currentCacheBytes() -> Int64 {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: cacheDirectory,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }
        var total: Int64 = 0
        for u in urls {
            if let size = (try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) {
                total += Int64(size)
            }
        }
        return total
    }

    func clearAll() {
        cancelActiveConversion()
        let fm = FileManager.default
        if let urls = try? fm.contentsOfDirectory(at: cacheDirectory, includingPropertiesForKeys: nil) {
            for u in urls {
                try? fm.removeItem(at: u)
            }
        }
    }

    private func finishBackgroundTask(key: String, protectedURL: URL?) {
        if activeBackgroundKey == key {
            activeBackgroundTask = nil
            activeBackgroundKey = nil
        }
        if let protectedURL {
            evictIfNeeded(excluding: protectedURL)
        }
    }

    private func cacheKey(for url: URL) -> String {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        let raw = "\(url.standardizedFileURL.path)#\(size)"
        let digest = SHA256.hash(data: Data(raw.utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    private static func convertFlacToAlac(inputURL: URL, outputURL: URL, cacheDir: URL) throws {
        try Task.checkCancellation()

        let inputFile = try AVAudioFile(forReading: inputURL)
        let totalLength = inputFile.length
        guard totalLength > 0 else { return }

        let processingFormat = inputFile.processingFormat
        let fileFormat = inputFile.fileFormat

        let settingsBits = fileFormat.settings[AVLinearPCMBitDepthKey] as? Int ?? 0
        let descBits = Int(fileFormat.streamDescription.pointee.mBitsPerChannel)
        let detectedBits = max(settingsBits, descBits)
        let bitDepthHint = detectedBits >= 24 ? 24 : 16

        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatAppleLossless,
            AVSampleRateKey: processingFormat.sampleRate,
            AVNumberOfChannelsKey: processingFormat.channelCount,
            AVEncoderBitDepthHintKey: bitDepthHint
        ]

        let tmpURL = cacheDir.appendingPathComponent("\(UUID().uuidString).tmp.m4a")
        defer {
            try? FileManager.default.removeItem(at: tmpURL)
        }

        do {
            let outputFile = try AVAudioFile(
                forWriting: tmpURL,
                settings: outputSettings,
                commonFormat: processingFormat.commonFormat,
                interleaved: processingFormat.isInterleaved
            )

            let chunkFrames: AVAudioFrameCount = 32768
            guard let buffer = AVAudioPCMBuffer(pcmFormat: processingFormat, frameCapacity: chunkFrames) else {
                throw NSError(domain: "ASMRSleep.ALAC", code: 1)
            }

            var lastPosition: AVAudioFramePosition = -1
            while inputFile.framePosition < totalLength {
                try Task.checkCancellation()
                let currentPos = inputFile.framePosition
                // Guard against CoreAudio EOF stall where framePosition stops advancing
                if currentPos == lastPosition { break }
                lastPosition = currentPos

                let remaining = totalLength - currentPos
                guard remaining > 0 else { break }
                let framesToRead = AVAudioFrameCount(min(Int64(chunkFrames), remaining))

                let didFinishChunk: Bool = try autoreleasepool {
                    buffer.frameLength = 0
                    try inputFile.read(into: buffer, frameCount: framesToRead)
                    if buffer.frameLength == 0 {
                        return true
                    }
                    try outputFile.write(from: buffer)
                    return false
                }
                if didFinishChunk {
                    break
                }
            }
        }

        try Task.checkCancellation()

        if FileManager.default.fileExists(atPath: outputURL.path) {
            try? FileManager.default.removeItem(at: outputURL)
        }
        try FileManager.default.moveItem(at: tmpURL, to: outputURL)
    }

    private func evictIfNeeded(excluding protectedURL: URL) {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: cacheDirectory,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }

        struct Entry {
            let url: URL
            let size: Int64
            let modDate: Date
        }

        var entries: [Entry] = []
        var totalBytes: Int64 = 0
        for u in urls where u.pathExtension.lowercased() == "m4a" {
            let vals = try? u.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let size = Int64(vals?.fileSize ?? 0)
            let date = vals?.contentModificationDate ?? .distantPast
            totalBytes += size
            entries.append(Entry(url: u, size: size, modDate: date))
        }

        guard totalBytes > maxCacheBytes else { return }

        let sorted = entries.sorted { $0.modDate < $1.modDate }
        let targetBytes = Int64(Double(maxCacheBytes) * 0.75)
        for entry in sorted where totalBytes > targetBytes {
            if entry.url.standardizedFileURL.path == protectedURL.standardizedFileURL.path {
                continue
            }
            try? fm.removeItem(at: entry.url)
            totalBytes -= entry.size
        }
    }
}
