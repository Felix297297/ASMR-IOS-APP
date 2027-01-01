import Foundation
import CryptoKit
import Combine
import UIKit

struct RemoteDownloadProgress: Sendable {
    let bytesDownloaded: Int64
    let totalBytes: Int64?
    let bytesPerSecond: Double

    var fraction: Double? {
        guard let totalBytes, totalBytes > 0 else { return nil }
        return min(max(Double(bytesDownloaded) / Double(totalBytes), 0), 1)
    }

    func formattedStatus(prefix: String) -> String {
        let speedMB = bytesPerSecond / (1024.0 * 1024.0)
        let speedText = speedMB >= 0.1 ? String(format: " · %.1f MB/s", speedMB) : ""
        if let frac = fraction {
            let pct = Int((frac * 100.0).rounded())
            return "\(prefix) \(pct)%\(speedText)"
        } else {
            let mb = Double(bytesDownloaded) / (1024.0 * 1024.0)
            return String(format: "%@ %.1f MB%@", prefix, mb, speedText)
        }
    }
}

enum OfflineWorkCacheStatus: Equatable {
    case notCached
    case cachedAudioOnly
    case cachedComplete

    var isCached: Bool {
        self != .notCached
    }
}

/// Observable MainActor facade for UI views (cache usage meter, offline-pinned works, active work offline download progress).
@MainActor
final class RemoteCacheObserver: ObservableObject {
    static let shared = RemoteCacheObserver()

    @Published private(set) var mediaCacheBytes: Int64 = 0
    @Published private(set) var coverCacheBytes: Int64 = 0
    @Published private(set) var alacCacheBytes: Int64 = 0
    @Published var maxCacheGB: Int = 3 {
        didSet {
            UserDefaults.standard.set(maxCacheGB, forKey: Self.maxCacheGBKey)
            Task {
                await RemoteMediaCache.shared.updateMaxCacheBytes(Int64(maxCacheGB) * 1_000_000_000)
                await refreshStats()
            }
        }
    }

    @Published private(set) var pinnedWorkIDs: Set<String> = []
    @Published private(set) var pinnedWorkFilesSnapshot: [String: Set<String>] = [:]
    @Published private(set) var cachedOfflineStatusByWorkID: [String: OfflineWorkCacheStatus] = [:]
    @Published private(set) var downloadingWorkID: String?
    @Published private(set) var downloadingWorkProgress: Double = 0
    @Published private(set) var downloadingWorkStatus: String?

    private static let maxCacheGBKey = "asmrsleep.remoteMaxCacheGB.v1"
    private var offlineWorkTask: Task<Void, Never>?
    private var bgTaskID: UIBackgroundTaskIdentifier = .invalid
    /// If iOS ever interrupts a multi-file offline cache while in background (e.g. FTP), auto-resumes when returning to app!
    private var pendingResumeJob: (work: WorkItem, preferredAudio: AudioSourceType, includeVideos: Bool)?

    private init() {
        let saved = UserDefaults.standard.integer(forKey: Self.maxCacheGBKey)
        if saved > 0 {
            self.maxCacheGB = saved
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.resumePendingOfflineJobIfNeeded()
            }
        }
        Task {
            await RemoteMediaCache.shared.updateMaxCacheBytes(Int64(self.maxCacheGB) * 1_000_000_000)
            await refreshStats()
        }
    }

    private func beginOfflineBackgroundTask() {
        endOfflineBackgroundTask()
        bgTaskID = UIApplication.shared.beginBackgroundTask(withName: "ASMRSleep.OfflineCache") { [weak self] in
            Task { @MainActor in
                self?.endOfflineBackgroundTask()
            }
        }
    }

    private func endOfflineBackgroundTask() {
        if bgTaskID != .invalid {
            UIApplication.shared.endBackgroundTask(bgTaskID)
            bgTaskID = .invalid
        }
    }

    private func resumePendingOfflineJobIfNeeded() {
        guard offlineWorkTask == nil, let job = pendingResumeJob else { return }
        pendingResumeJob = nil
        startOfflineDownload(for: job.work, preferredAudio: job.preferredAudio, includeVideos: job.includeVideos)
    }

    var totalCacheBytes: Int64 {
        mediaCacheBytes + coverCacheBytes + alacCacheBytes
    }

    func refreshStats() async {
        let media = await RemoteMediaCache.shared.currentMediaCacheBytes()
        let covers = await RemoteMediaCache.shared.currentCoverCacheBytes()
        let pinnedMap = await RemoteMediaCache.shared.currentValidPinnedMap()
        let alac = await LosslessAlacCache.shared.currentCacheBytes()
        mediaCacheBytes = media
        coverCacheBytes = covers
        alacCacheBytes = alac
        pinnedWorkFilesSnapshot = pinnedMap
        pinnedWorkIDs = Set(pinnedMap.keys)
    }

    func isWorkPinnedOffline(_ workID: String) -> Bool {
        pinnedWorkIDs.contains(workID)
    }

    /// O(1) main-thread-safe read for SwiftUI `body` (NEVER performs disk I/O or SHA256 during view rendering!).
    func cachedOfflineStatus(for workID: String) -> OfflineWorkCacheStatus {
        if let cached = cachedOfflineStatusByWorkID[workID] {
            return cached
        }
        return pinnedWorkIDs.contains(workID) ? .cachedAudioOnly : .notCached
    }

    /// Computes exact offline cache state off the main thread and updates `cachedOfflineStatusByWorkID`.
    func refreshOfflineStatus(for work: WorkItem, preferredAudio: AudioSourceType) {
        guard work.isRemote else {
            cachedOfflineStatusByWorkID[work.id] = .cachedComplete
            return
        }
        let workID = work.id
        let isPinned = pinnedWorkIDs.contains(workID)
        let audioURLs: [URL] = work.tracks.compactMap { $0.resolvedAudio(preferred: preferredAudio)?.url }.filter { $0.isRemoteASMRURL }
        let videoURLs: [URL] = work.tracks.flatMap { $0.videoVariants.map(\.url) }.filter { $0.isRemoteASMRURL }

        Task.detached(priority: .utility) {
            let status: OfflineWorkCacheStatus
            if !isPinned || audioURLs.isEmpty {
                status = .notCached
            } else {
                let allAudio = audioURLs.allSatisfy { RemoteMediaCache.cachedMediaFileURLSync(for: $0) != nil }
                if !allAudio {
                    status = .notCached
                } else if videoURLs.isEmpty {
                    status = .cachedComplete
                } else {
                    let allVideos = videoURLs.allSatisfy { RemoteMediaCache.cachedMediaFileURLSync(for: $0) != nil }
                    status = allVideos ? .cachedComplete : .cachedAudioOnly
                }
            }
            await MainActor.run {
                RemoteCacheObserver.shared.cachedOfflineStatusByWorkID[workID] = status
            }
        }
    }

    /// Returns exact offline cache state for a remote work (used on explicit button taps, never inside `body`).
    func offlineCacheStatus(for work: WorkItem, preferredAudio: AudioSourceType) -> OfflineWorkCacheStatus {
        guard work.isRemote else { return .cachedComplete }
        guard pinnedWorkIDs.contains(work.id) else { return .notCached }

        let audioURLs: [URL] = work.tracks.compactMap { $0.resolvedAudio(preferred: preferredAudio)?.url }.filter { $0.isRemoteASMRURL }
        guard !audioURLs.isEmpty else { return .notCached }
        let allAudioCached = audioURLs.allSatisfy { RemoteMediaCache.cachedMediaFileURLSync(for: $0) != nil }
        guard allAudioCached else { return .notCached }

        let videoURLs: [URL] = work.tracks.flatMap { $0.videoVariants.map(\.url) }.filter { $0.isRemoteASMRURL }
        if videoURLs.isEmpty {
            return .cachedComplete
        }
        let allVideosCached = videoURLs.allSatisfy { RemoteMediaCache.cachedMediaFileURLSync(for: $0) != nil }
        return allVideosCached ? .cachedComplete : .cachedAudioOnly
    }

    func clearAllMediaAndAlacCache() async {
        cancelOfflineWorkDownload()
        cachedOfflineStatusByWorkID.removeAll()
        await RemoteMediaCache.shared.clearAllMediaCache()
        await LosslessAlacCache.shared.clearAll()
        await refreshStats()
    }

    func removeOfflinePin(for workID: String) async {
        cachedOfflineStatusByWorkID[workID] = .notCached
        await RemoteMediaCache.shared.unpinAndRemoveWork(workID: workID)
        await refreshStats()
    }

    func cancelOfflineWorkDownload() {
        pendingResumeJob = nil
        offlineWorkTask?.cancel()
        offlineWorkTask = nil
        endOfflineBackgroundTask()
        downloadingWorkID = nil
        downloadingWorkProgress = 0
        downloadingWorkStatus = nil
    }

    /// Downloads a remote work's tracks (+ subtitles, optionally subtitle videos) for offline playback,
    /// skipping already-cached files and incrementally pinning each file so rolling eviction never deletes them mid-download!
    func startOfflineDownload(
        for work: WorkItem,
        preferredAudio: AudioSourceType,
        includeVideos: Bool
    ) {
        let currentStatus = offlineCacheStatus(for: work, preferredAudio: preferredAudio)
        if currentStatus == .cachedComplete {
            return
        }
        if currentStatus == .cachedAudioOnly && !includeVideos {
            return
        }

        cancelOfflineWorkDownload()
        beginOfflineBackgroundTask()
        downloadingWorkID = work.id
        downloadingWorkProgress = 0
        downloadingWorkStatus = "準備下載離線快取…"

        var urlsToFetch: [URL] = []
        var seen = Set<String>()

        func appendIfRemote(_ url: URL) {
            guard url.isRemoteASMRURL, !seen.contains(url.absoluteString) else { return }
            seen.insert(url.absoluteString)
            urlsToFetch.append(url)
        }

        if let cover = work.coverImageURL {
            appendIfRemote(cover)
        }
        for track in work.tracks {
            if let resolved = track.resolvedAudio(preferred: preferredAudio) {
                appendIfRemote(resolved.url)
            }
            for sub in track.subtitles {
                appendIfRemote(sub.url)
            }
            if includeVideos {
                for vid in track.videoVariants {
                    appendIfRemote(vid.url)
                }
            }
        }
        for sub in work.allSubtitles {
            appendIfRemote(sub.url)
        }

        let totalCount = max(urlsToFetch.count, 1)
        let workID = work.id
        let allProtected = urlsToFetch

        offlineWorkTask = Task { [weak self] in
            var cachedFileNames = await RemoteMediaCache.shared.pinnedFiles(for: workID)
            var completed = 0

            for url in urlsToFetch {
                if Task.isCancelled { break }
                let ext = url.pathExtension.lowercased()
                let isImage = FilenameParser.imageExtensions.contains(ext)

                if isImage {
                    _ = await RemoteMediaCache.shared.resolveCoverFileURL(for: url)
                } else {
                    // Instant skip if already cached on disk!
                    if let existingLocal = RemoteMediaCache.cachedMediaFileURLSync(for: url) {
                        cachedFileNames.insert(existingLocal.lastPathComponent)
                        await RemoteMediaCache.shared.markWorkPinned(workID: workID, fileNames: cachedFileNames)
                    } else {
                        var downloadedSuccessfully = false
                        for attempt in 0..<2 {
                            if Task.isCancelled { break }
                            do {
                                let baseIndex = completed
                                let localURL = try await RemoteMediaCache.shared.resolveMediaFileURL(
                                    for: url,
                                    protectedURLs: allProtected,
                                    skipAutoEviction: true,
                                    useBackgroundSession: true,
                                    onProgress: { prog in
                                        let fileFrac = prog.fraction ?? 0
                                        let overall = (Double(baseIndex) + fileFrac) / Double(totalCount)
                                        Task { @MainActor in
                                            let obs = RemoteCacheObserver.shared
                                            guard obs.downloadingWorkID == workID else { return }
                                            obs.downloadingWorkProgress = overall
                                            obs.downloadingWorkStatus = "快取離線中 (\(baseIndex + 1)/\(totalCount)) · \(Int(overall * 100))%"
                                        }
                                    }
                                )
                                cachedFileNames.insert(localURL.lastPathComponent)
                                await RemoteMediaCache.shared.markWorkPinned(workID: workID, fileNames: cachedFileNames)
                                downloadedSuccessfully = true
                                break
                            } catch {
                                if Task.isCancelled { break }
                                let isInBackground = (UIApplication.shared.applicationState != .active)
                                if isInBackground {
                                    self?.pendingResumeJob = (work: work, preferredAudio: preferredAudio, includeVideos: includeVideos)
                                    self?.downloadingWorkStatus = "背景暫停（返回 App 自動續傳）"
                                    self?.offlineWorkTask = nil
                                    self?.endOfflineBackgroundTask()
                                    await self?.refreshStats()
                                    return
                                }
                                if attempt == 0 {
                                    self?.downloadingWorkStatus = "連線重試中 (\(completed + 1)/\(totalCount))…"
                                    try? await Task.sleep(nanoseconds: 800_000_000)
                                    continue
                                }
                                self?.downloadingWorkStatus = "下載中斷：\(error.localizedDescription)"
                                try? await Task.sleep(nanoseconds: 1_500_000_000)
                                break
                            }
                        }
                        if !downloadedSuccessfully {
                            break
                        }
                    }
                }
                completed += 1
                if self?.downloadingWorkID == workID {
                    self?.downloadingWorkProgress = Double(completed) / Double(totalCount)
                }
            }

            if self?.downloadingWorkID == workID {
                self?.downloadingWorkID = nil
                self?.downloadingWorkProgress = 0
                self?.downloadingWorkStatus = nil
                self?.offlineWorkTask = nil
            }
            self?.endOfflineBackgroundTask()
            await self?.refreshStats()
            self?.refreshOfflineStatus(for: work, preferredAudio: preferredAudio)
        }
    }

    static func formatBytes(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useMB, .useGB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: max(0, bytes))
    }
}

/// Thread-safe actor managing:
/// 1. Fast local Cover thumbnail cache (`Caches/RemoteCoverCache/`, max 2 concurrent FTP logins so ASUS routers never hit connection limits)
/// 2. Bounded rolling LRU Media cache (`Caches/RemoteMediaCache/`, default 3 GB cap, never fills iPhone storage!)
/// 3. Deduplicated in-flight downloads, instant foreground cancellation, and gentle single-track background prefetch.
actor RemoteMediaCache {
    static let shared = RemoteMediaCache()

    private static let pinnedMapKey = "asmrsleep.remotePinnedFiles.v1"

    private var serversByID: [UUID: RemoteServerConfig] = [:]
    private var maxCacheBytes: Int64 = 3_000_000_000
    private var pinnedWorkFiles: [String: Set<String>] = [:]

    // Active deduplicated download tasks
    private var activeMediaTasks: [String: Task<URL, Error>] = [:]
    private var activeCoverTasks: [String: Task<URL?, Never>] = [:]
    private var activePrefetchTask: Task<Void, Never>?

    // Concurrency gate for cover thumbnails (max 2 simultaneous FTP/WebDAV connections)
    private var activeCoverDownloads: Int = 0
    private var coverWaiters: [CheckedContinuation<Void, Never>] = []
    private let maxConcurrentCovers = 2

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.pinnedMapKey),
           let decoded = try? JSONDecoder().decode([String: [String]].self, from: data) {
            var map: [String: Set<String>] = [:]
            for (k, v) in decoded {
                map[k] = Set(v)
            }
            self.pinnedWorkFiles = map
        }
    }

    // MARK: - Directories & Deterministic Cache Keys

    nonisolated static var coverCacheDirectory: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let dir = caches.appendingPathComponent("RemoteCoverCache", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    nonisolated static var mediaCacheDirectory: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let dir = caches.appendingPathComponent("RemoteMediaCache", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    nonisolated static func hashedFileName(for remoteURL: URL) -> String {
        let digest = SHA256.hash(data: Data(remoteURL.absoluteString.utf8))
        let hex = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
        let ext = remoteURL.pathExtension.lowercased()
        return ext.isEmpty ? hex : "\(hex).\(ext)"
    }

    nonisolated static func cachedCoverFileURLSync(for remoteURL: URL) -> URL? {
        guard remoteURL.isRemoteASMRURL else { return remoteURL }
        let fileURL = coverCacheDirectory.appendingPathComponent(hashedFileName(for: remoteURL))
        return FileManager.default.fileExists(atPath: fileURL.path) ? fileURL : nil
    }

    nonisolated static func cachedMediaFileURLSync(for remoteURL: URL) -> URL? {
        guard remoteURL.isRemoteASMRURL else { return remoteURL }
        let fileURL = mediaCacheDirectory.appendingPathComponent(hashedFileName(for: remoteURL))
        return FileManager.default.fileExists(atPath: fileURL.path) ? fileURL : nil
    }

    // MARK: - Server Registry & Config

    func updateServers(_ servers: [RemoteServerConfig]) {
        serversByID = Dictionary(servers.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
    }

    func updateMaxCacheBytes(_ bytes: Int64) {
        maxCacheBytes = max(500_000_000, bytes)
        evictMediaCacheIfNeeded(protecting: [])
    }

    func currentValidPinnedMap() -> [String: Set<String>] {
        let dir = Self.mediaCacheDirectory
        let fm = FileManager.default
        var valid: [String: Set<String>] = [:]
        for (workID, files) in pinnedWorkFiles {
            let existing = files.filter { fm.fileExists(atPath: dir.appendingPathComponent($0).path) }
            if !existing.isEmpty {
                valid[workID] = existing
            }
        }
        return valid
    }

    func pinnedFiles(for workID: String) -> Set<String> {
        pinnedWorkFiles[workID] ?? []
    }

    func currentPinnedWorkIDs() -> Set<String> {
        Set(currentValidPinnedMap().keys)
    }

    func markWorkPinned(workID: String, fileNames: Set<String>) {
        guard !fileNames.isEmpty else { return }
        pinnedWorkFiles[workID] = fileNames
        savePinnedMap()
    }

    func unpinAndRemoveWork(workID: String) {
        if let files = pinnedWorkFiles.removeValue(forKey: workID) {
            savePinnedMap()
            let dir = Self.mediaCacheDirectory
            let fm = FileManager.default
            for f in files {
                try? fm.removeItem(at: dir.appendingPathComponent(f))
            }
        }
    }

    // MARK: - Cover Thumbnail Resolution (Throttled to Max 2 Concurrent Connections)

    func resolveCoverFileURL(for remoteURL: URL) async -> URL? {
        guard remoteURL.isRemoteASMRURL else { return remoteURL }

        let destination = Self.coverCacheDirectory.appendingPathComponent(Self.hashedFileName(for: remoteURL))
        if FileManager.default.fileExists(atPath: destination.path) {
            return destination
        }

        let key = remoteURL.absoluteString
        if let existing = activeCoverTasks[key] {
            return await existing.value
        }

        guard let serverID = remoteURL.remoteASMRServerID,
              let remotePath = remoteURL.remoteASMRPath,
              let server = serversByID[serverID] else {
            return nil
        }

        let password = RemotePasswordStore.loadPassword(for: serverID)

        let task = Task<URL?, Never> { [weak self] in
            guard let self else { return nil }
            await self.acquireCoverSlot()
            defer {
                Task { await self.releaseCoverSlot() }
            }

            if FileManager.default.fileExists(atPath: destination.path) {
                return destination
            }

            do {
                try await Self.performRawDownload(
                    server: server,
                    password: password,
                    remotePath: remotePath,
                    destination: destination,
                    onProgress: { _, _ in }
                )
                return FileManager.default.fileExists(atPath: destination.path) ? destination : nil
            } catch {
                return nil
            }
        }

        activeCoverTasks[key] = task
        let result = await task.value
        activeCoverTasks.removeValue(forKey: key)
        if result != nil {
            evictCoverCacheIfNeeded(maxBytes: 180_000_000)
        }
        return result
    }

    private func acquireCoverSlot() async {
        if activeCoverDownloads < maxConcurrentCovers {
            activeCoverDownloads += 1
            return
        }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            coverWaiters.append(cont)
        }
    }

    private func releaseCoverSlot() {
        if !coverWaiters.isEmpty {
            let next = coverWaiters.removeFirst()
            next.resume()
        } else {
            activeCoverDownloads = max(0, activeCoverDownloads - 1)
        }
    }

    // MARK: - Media File Resolution (Rolling LRU Cache + Live Progress + Instant Cancel)

    func resolveMediaFileURL(
        for remoteURL: URL,
        protectedURLs: [URL] = [],
        skipAutoEviction: Bool = false,
        useBackgroundSession: Bool = false,
        onProgress: (@Sendable (RemoteDownloadProgress) -> Void)? = nil
    ) async throws -> URL {
        guard remoteURL.isRemoteASMRURL else { return remoteURL }

        let destination = Self.mediaCacheDirectory.appendingPathComponent(Self.hashedFileName(for: remoteURL))
        if FileManager.default.fileExists(atPath: destination.path) {
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: destination.path)
            return destination
        }

        // Pause background prefetch so active foreground track gets 100% of router Wi-Fi bandwidth!
        activePrefetchTask?.cancel()
        activePrefetchTask = nil

        guard let serverID = remoteURL.remoteASMRServerID,
              let remotePath = remoteURL.remoteASMRPath,
              let server = serversByID[serverID] else {
            throw RemoteClientError.invalidConfiguration("找不到對應的遠端伺服器設定")
        }

        let password = RemotePasswordStore.loadPassword(for: serverID)
        let key = remoteURL.absoluteString

        // Reuse existing in-flight task if already downloading the exact same URL
        if let existingTask = activeMediaTasks[key] {
            let result = try await existingTask.value
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: result.path)
            return result
        }

        let startTime = CFAbsoluteTimeGetCurrent()
        let downloadTask = Task<URL, Error> {
            try await Self.performRawDownload(
                server: server,
                password: password,
                remotePath: remotePath,
                destination: destination,
                useBackgroundSession: useBackgroundSession,
                onProgress: { bytes, total in
                    let elapsed = max(0.05, CFAbsoluteTimeGetCurrent() - startTime)
                    let speed = Double(bytes) / elapsed
                    onProgress?(RemoteDownloadProgress(bytesDownloaded: bytes, totalBytes: total, bytesPerSecond: speed))
                }
            )
            return destination
        }

        activeMediaTasks[key] = downloadTask

        do {
            let localURL = try await withTaskCancellationHandler {
                try await downloadTask.value
            } onCancel: {
                downloadTask.cancel()
            }
            activeMediaTasks.removeValue(forKey: key)
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: localURL.path)

            var protectedNames = Set<String>([localURL.lastPathComponent])
            for p in protectedURLs {
                if p.isRemoteASMRURL {
                    protectedNames.insert(Self.hashedFileName(for: p))
                } else {
                    protectedNames.insert(p.lastPathComponent)
                }
            }
            if !skipAutoEviction {
                evictMediaCacheIfNeeded(protecting: protectedNames)
            }
            Task { @MainActor in
                await RemoteCacheObserver.shared.refreshStats()
            }
            return localURL
        } catch {
            activeMediaTasks.removeValue(forKey: key)
            throw error
        }
    }

    /// Gently prefetches the next track in the background so track transitions during sleep have zero delay!
    func prefetchNextTrackInBackground(urls: [URL], protecting currentProtectedURLs: [URL]) {
        activePrefetchTask?.cancel()
        let remoteOnly = urls.filter { url in
            url.isRemoteASMRURL && Self.cachedMediaFileURLSync(for: url) == nil
        }
        guard !remoteOnly.isEmpty else { return }

        var protectedNames = Set<String>()
        for p in currentProtectedURLs {
            protectedNames.insert(p.isRemoteASMRURL ? Self.hashedFileName(for: p) : p.lastPathComponent)
        }

        activePrefetchTask = Task.detached(priority: .utility) { [weak self] in
            // Wait 2.5 seconds after track start so current playback settles cleanly
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard !Task.isCancelled, let self else { return }

            for url in remoteOnly {
                guard !Task.isCancelled else { return }
                await self.prefetchSingle(url: url, protecting: protectedNames)
            }
        }
    }

    func cancelPrefetch() {
        activePrefetchTask?.cancel()
        activePrefetchTask = nil
    }

    private func prefetchSingle(url: URL, protecting protectedNames: Set<String>) async {
        guard url.isRemoteASMRURL else { return }
        let destination = Self.mediaCacheDirectory.appendingPathComponent(Self.hashedFileName(for: url))
        if FileManager.default.fileExists(atPath: destination.path) { return }
        guard activeMediaTasks[url.absoluteString] == nil else { return }

        guard let serverID = url.remoteASMRServerID,
              let remotePath = url.remoteASMRPath,
              let server = serversByID[serverID] else {
            return
        }
        let password = RemotePasswordStore.loadPassword(for: serverID)

        do {
            try await Self.performRawDownload(
                server: server,
                password: password,
                remotePath: remotePath,
                destination: destination,
                onProgress: { _, _ in }
            )
            var keep = protectedNames
            keep.insert(destination.lastPathComponent)
            evictMediaCacheIfNeeded(protecting: keep)
            Task { @MainActor in
                await RemoteCacheObserver.shared.refreshStats()
            }
        } catch {
            // Best-effort prefetch; silently ignore cancellation or network sleep
        }
    }

    // MARK: - Ad-Hoc Remote File Resolution (Works Even Before Server Is Saved!)

    func resolveAdHocFileURL(
        config: RemoteServerConfig,
        password: String,
        remotePath: String,
        isImage: Bool
    ) async throws -> URL {
        let virtualURL = RemoteURLHelper.makeURL(serverID: config.id, remotePath: remotePath)
        let dir = isImage ? Self.coverCacheDirectory : Self.mediaCacheDirectory
        let destination = dir.appendingPathComponent(Self.hashedFileName(for: virtualURL))
        if FileManager.default.fileExists(atPath: destination.path) {
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: destination.path)
            return destination
        }

        if isImage {
            await acquireCoverSlot()
            defer {
                Task { await self.releaseCoverSlot() }
            }
            if FileManager.default.fileExists(atPath: destination.path) {
                return destination
            }
        }

        try await Self.performRawDownload(
            server: config,
            password: password,
            remotePath: remotePath,
            destination: destination,
            useBackgroundSession: false,
            onProgress: { _, _ in }
        )

        if isImage {
            evictCoverCacheIfNeeded(maxBytes: 180_000_000)
        } else {
            evictMediaCacheIfNeeded(protecting: [destination.lastPathComponent])
        }
        return destination
    }

    // MARK: - Raw Transport Dispatch

    private static func performRawDownload(
        server: RemoteServerConfig,
        password: String,
        remotePath: String,
        destination: URL,
        useBackgroundSession: Bool = false,
        onProgress: @escaping @Sendable (Int64, Int64?) -> Void
    ) async throws {
        switch server.protocolType {
        case .ftp:
            let session = FTPSession(
                host: server.host,
                port: server.port,
                username: server.username,
                password: password
            )
            defer { session.disconnect() }
            try await session.connectAndLogin()
            try await session.downloadFile(remotePath: remotePath, to: destination, onProgress: onProgress)

        case .webdav:
            let client = WebDAVClient(config: server, password: password)
            defer { client.close() }
            try await client.downloadFile(
                remotePath: remotePath,
                to: destination,
                useBackgroundSession: useBackgroundSession,
                onProgress: onProgress
            )
        }
    }

    // MARK: - Cache Accounting & Rolling LRU Eviction

    func currentMediaCacheBytes() -> Int64 {
        directorySize(Self.mediaCacheDirectory)
    }

    func currentCoverCacheBytes() -> Int64 {
        directorySize(Self.coverCacheDirectory)
    }

    func clearAllMediaCache() {
        cancelPrefetch()
        for task in activeMediaTasks.values {
            task.cancel()
        }
        activeMediaTasks.removeAll()
        pinnedWorkFiles.removeAll()
        savePinnedMap()

        let fm = FileManager.default
        if let urls = try? fm.contentsOfDirectory(at: Self.mediaCacheDirectory, includingPropertiesForKeys: nil) {
            for u in urls {
                try? fm.removeItem(at: u)
            }
        }
    }

    private func directorySize(_ dir: URL) -> Int64 {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }
        var total: Int64 = 0
        for u in urls {
            if let s = try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                total += Int64(s)
            }
        }
        return total
    }

    private func evictMediaCacheIfNeeded(protecting activeNames: Set<String>) {
        let fm = FileManager.default
        let dir = Self.mediaCacheDirectory
        guard let urls = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }

        // Never auto-evict pinned offline works or actively playing track files
        var allProtected = activeNames
        for files in pinnedWorkFiles.values {
            allProtected.formUnion(files)
        }

        struct CachedFileEntry {
            let url: URL
            let name: String
            let size: Int64
            let modDate: Date
            let isProtected: Bool
        }

        var entries: [CachedFileEntry] = []
        var totalBytes: Int64 = 0
        for u in urls {
            let name = u.lastPathComponent
            if name.hasSuffix(".tmp") { continue }
            let vals = try? u.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let size = Int64(vals?.fileSize ?? 0)
            let date = vals?.contentModificationDate ?? .distantPast
            totalBytes += size
            entries.append(CachedFileEntry(
                url: u,
                name: name,
                size: size,
                modDate: date,
                isProtected: allProtected.contains(name)
            ))
        }

        guard totalBytes > maxCacheBytes else { return }

        let evictable = entries.filter { !$0.isProtected }.sorted { $0.modDate < $1.modDate }
        let targetBytes = Int64(Double(maxCacheBytes) * 0.80)
        for entry in evictable where totalBytes > targetBytes {
            try? fm.removeItem(at: entry.url)
            totalBytes -= entry.size
        }
    }

    private func evictCoverCacheIfNeeded(maxBytes: Int64) {
        let fm = FileManager.default
        let dir = Self.coverCacheDirectory
        guard let urls = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        var items: [(URL, Int64, Date)] = []
        var total: Int64 = 0
        for u in urls where !u.lastPathComponent.hasSuffix(".tmp") {
            let vals = try? u.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let size = Int64(vals?.fileSize ?? 0)
            let date = vals?.contentModificationDate ?? .distantPast
            total += size
            items.append((u, size, date))
        }
        guard total > maxBytes else { return }
        let target = Int64(Double(maxBytes) * 0.75)
        for (url, size, _) in items.sorted(by: { $0.2 < $1.2 }) where total > target {
            try? fm.removeItem(at: url)
            total -= size
        }
    }

    private func savePinnedMap() {
        let encodable = pinnedWorkFiles.mapValues { Array($0) }
        if let data = try? JSONEncoder().encode(encodable) {
            UserDefaults.standard.set(data, forKey: Self.pinnedMapKey)
        }
    }
}
