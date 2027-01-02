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

struct OfflineWorkCacheState: Equatable {
    let mainAudioCached: Bool
    let bonusAudioCached: Bool
    let mainVideoCached: Bool
    let bonusVideoCached: Bool
    let hasMainTracks: Bool
    let hasBonusTracks: Bool
    let hasVideos: Bool
    let bonusLabel: String
    let isPinned: Bool
    let cachedTrackCount: Int
    let totalTrackCount: Int
    let cachedBytes: Int64

    static let empty = OfflineWorkCacheState(
        mainAudioCached: false,
        bonusAudioCached: false,
        mainVideoCached: false,
        bonusVideoCached: false,
        hasMainTracks: true,
        hasBonusTracks: false,
        hasVideos: false,
        bonusLabel: "附錄",
        isPinned: false,
        cachedTrackCount: 0,
        totalTrackCount: 0,
        cachedBytes: 0
    )

    static let localComplete = OfflineWorkCacheState(
        mainAudioCached: true,
        bonusAudioCached: true,
        mainVideoCached: true,
        bonusVideoCached: true,
        hasMainTracks: true,
        hasBonusTracks: false,
        hasVideos: false,
        bonusLabel: "附錄",
        isPinned: true,
        cachedTrackCount: 0,
        totalTrackCount: 0,
        cachedBytes: 0
    )

    /// True when the work's primary tracks are completely offline-pinned.
    var isCached: Bool {
        if hasMainTracks {
            return mainAudioCached
        }
        return hasBonusTracks && bonusAudioCached
    }

    /// True if ANY track/video/file of this work is stored on disk (even partially cached or auto-cached while playing!).
    var hasAnyCachedFiles: Bool {
        cachedTrackCount > 0 || cachedBytes > 0 || isPinned
    }

    var isFullyCached: Bool {
        let mainOK = !hasMainTracks || (mainAudioCached && mainVideoCached)
        let bonusOK = !hasBonusTracks || (bonusAudioCached && bonusVideoCached)
        return isCached && mainOK && bonusOK
    }

    func isSelectionAlreadyCached(includeBonus: Bool, includeVideos: Bool) -> Bool {
        let needMainAudio = hasMainTracks
        let needBonusAudio = hasBonusTracks && (includeBonus || !hasMainTracks)
        if needMainAudio && !mainAudioCached { return false }
        if needBonusAudio && !bonusAudioCached { return false }
        if includeVideos {
            if needMainAudio && !mainVideoCached { return false }
            if needBonusAudio && !bonusVideoCached { return false }
        }
        return needMainAudio || needBonusAudio
    }

    var pillLabel: String {
        if !isCached {
            if cachedTrackCount > 0 && totalTrackCount > 0 {
                return "已快取部分（\(cachedTrackCount)/\(totalTrackCount) 軌）· 點擊管理"
            }
            if hasAnyCachedFiles {
                return "已有部分快取 · 點擊管理"
            }
            return "遠端伺服器 · 點擊快取離線"
        }
        if isFullyCached {
            return "已完整離線快取"
        }
        var parts: [String] = []
        if hasMainTracks && mainAudioCached {
            parts.append(hasBonusTracks ? "本篇音軌" : "音軌")
        }
        if hasBonusTracks && bonusAudioCached {
            parts.append(bonusLabel)
        }
        if hasVideos && ((hasMainTracks && mainVideoCached) || (hasBonusTracks && bonusVideoCached)) {
            parts.append("影片")
        }
        return parts.isEmpty ? "已離線快取" : "已離線快取（\(parts.joined(separator: "＋"))）"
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
    @Published private(set) var cachedOfflineStateByWorkID: [String: OfflineWorkCacheState] = [:]
    @Published private(set) var downloadingWorkID: String?
    @Published private(set) var downloadingWorkProgress: Double = 0
    @Published private(set) var downloadingWorkStatus: String?

    private static let maxCacheGBKey = "asmrsleep.remoteMaxCacheGB.v1"
    private var offlineWorkTask: Task<Void, Never>?
    private var bgTaskID: UIBackgroundTaskIdentifier = .invalid
    /// If iOS ever interrupts a multi-file offline cache while in background (e.g. FTP), auto-resumes when returning to app!
    private var pendingResumeJob: (work: WorkItem, preferredAudio: AudioSourceType, includeVideos: Bool, includeBonus: Bool)?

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
        startOfflineDownload(
            for: job.work,
            preferredAudio: job.preferredAudio,
            includeVideos: job.includeVideos,
            includeBonus: job.includeBonus
        )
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
    func cachedOfflineState(for workID: String) -> OfflineWorkCacheState {
        if let cached = cachedOfflineStateByWorkID[workID] {
            return cached
        }
        return .empty
    }

    private nonisolated static func computeOfflineState(
        isPinned: Bool,
        mainAudioURLs: [URL],
        bonusAudioURLs: [URL],
        mainVideoURLs: [URL],
        bonusVideoURLs: [URL],
        allRemoteMediaURLs: [URL],
        bonusLabel: String
    ) -> OfflineWorkCacheState {
        let hasMain = !mainAudioURLs.isEmpty
        let hasBonus = !bonusAudioURLs.isEmpty
        let hasVids = !mainVideoURLs.isEmpty || !bonusVideoURLs.isEmpty

        let allTrackURLs = mainAudioURLs + bonusAudioURLs
        let cachedTracks = allTrackURLs.reduce(0) { count, url in
            count + (RemoteMediaCache.cachedMediaFileURLSync(for: url) != nil ? 1 : 0)
        }

        // Compute exact disk bytes occupied by any cached audio/video/subtitle of this work
        var seenLocalPaths = Set<String>()
        var bytes: Int64 = 0
        for url in allRemoteMediaURLs {
            if let local = RemoteMediaCache.cachedMediaFileURLSync(for: url),
               seenLocalPaths.insert(local.path).inserted {
                if let sz = try? local.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                    bytes += Int64(sz)
                }
            }
        }

        guard isPinned else {
            return OfflineWorkCacheState(
                mainAudioCached: false,
                bonusAudioCached: false,
                mainVideoCached: false,
                bonusVideoCached: false,
                hasMainTracks: hasMain,
                hasBonusTracks: hasBonus,
                hasVideos: hasVids,
                bonusLabel: bonusLabel,
                isPinned: false,
                cachedTrackCount: cachedTracks,
                totalTrackCount: allTrackURLs.count,
                cachedBytes: bytes
            )
        }

        let mainAudioOK = hasMain ? mainAudioURLs.allSatisfy { RemoteMediaCache.cachedMediaFileURLSync(for: $0) != nil } : true
        let bonusAudioOK = hasBonus ? bonusAudioURLs.allSatisfy { RemoteMediaCache.cachedMediaFileURLSync(for: $0) != nil } : true
        let mainVideoOK = mainVideoURLs.isEmpty ? true : mainVideoURLs.allSatisfy { RemoteMediaCache.cachedMediaFileURLSync(for: $0) != nil }
        let bonusVideoOK = bonusVideoURLs.isEmpty ? true : bonusVideoURLs.allSatisfy { RemoteMediaCache.cachedMediaFileURLSync(for: $0) != nil }

        return OfflineWorkCacheState(
            mainAudioCached: hasMain && mainAudioOK,
            bonusAudioCached: hasBonus ? bonusAudioOK : true,
            mainVideoCached: mainVideoOK,
            bonusVideoCached: bonusVideoOK,
            hasMainTracks: hasMain,
            hasBonusTracks: hasBonus,
            hasVideos: hasVids,
            bonusLabel: bonusLabel,
            isPinned: true,
            cachedTrackCount: cachedTracks,
            totalTrackCount: allTrackURLs.count,
            cachedBytes: bytes
        )
    }

    private nonisolated static func collectAllRemoteMediaURLs(in work: WorkItem) -> [URL] {
        var result: [URL] = []
        var seen = Set<String>()
        func add(_ url: URL) {
            guard url.isRemoteASMRURL, seen.insert(url.absoluteString).inserted else { return }
            result.append(url)
        }
        for track in work.tracks {
            for u in track.audioURLs.values { add(u) }
            for v in track.videoVariants { add(v.url) }
            for s in track.subtitles { add(s.url) }
        }
        for v in work.allVideos { add(v.url) }
        for s in work.allSubtitles { add(s.url) }
        return result
    }

    /// Computes exact offline cache state off the main thread and updates `cachedOfflineStateByWorkID`.
    func refreshOfflineStatus(for work: WorkItem, preferredAudio: AudioSourceType) {
        guard work.isRemote else {
            cachedOfflineStateByWorkID[work.id] = .localComplete
            return
        }
        let workID = work.id
        let isPinned = pinnedWorkIDs.contains(workID)
        let mainTracks = work.mainTracks
        let bonusTracks = work.bonusTracks
        let mainAudioURLs = mainTracks.compactMap { $0.resolvedAudio(preferred: preferredAudio)?.url }.filter { $0.isRemoteASMRURL }
        let bonusAudioURLs = bonusTracks.compactMap { $0.resolvedAudio(preferred: preferredAudio)?.url }.filter { $0.isRemoteASMRURL }
        let mainVideoURLs = mainTracks.flatMap { $0.videoVariants.map(\.url) }.filter { $0.isRemoteASMRURL }
        let bonusVideoURLs = bonusTracks.flatMap { $0.videoVariants.map(\.url) }.filter { $0.isRemoteASMRURL }
        let allRemote = Self.collectAllRemoteMediaURLs(in: work)
        let bonusLabel = work.bonusSectionDisplayName

        Task.detached(priority: .utility) {
            let state = Self.computeOfflineState(
                isPinned: isPinned,
                mainAudioURLs: mainAudioURLs,
                bonusAudioURLs: bonusAudioURLs,
                mainVideoURLs: mainVideoURLs,
                bonusVideoURLs: bonusVideoURLs,
                allRemoteMediaURLs: allRemote,
                bonusLabel: bonusLabel
            )
            await MainActor.run {
                RemoteCacheObserver.shared.cachedOfflineStateByWorkID[workID] = state
            }
        }
    }

    /// Returns exact offline cache state for a remote work (used on explicit button taps, never inside `body`).
    func offlineCacheState(for work: WorkItem, preferredAudio: AudioSourceType) -> OfflineWorkCacheState {
        guard work.isRemote else { return .localComplete }
        let mainTracks = work.mainTracks
        let bonusTracks = work.bonusTracks
        return Self.computeOfflineState(
            isPinned: pinnedWorkIDs.contains(work.id),
            mainAudioURLs: mainTracks.compactMap { $0.resolvedAudio(preferred: preferredAudio)?.url }.filter { $0.isRemoteASMRURL },
            bonusAudioURLs: bonusTracks.compactMap { $0.resolvedAudio(preferred: preferredAudio)?.url }.filter { $0.isRemoteASMRURL },
            mainVideoURLs: mainTracks.flatMap { $0.videoVariants.map(\.url) }.filter { $0.isRemoteASMRURL },
            bonusVideoURLs: bonusTracks.flatMap { $0.videoVariants.map(\.url) }.filter { $0.isRemoteASMRURL },
            allRemoteMediaURLs: Self.collectAllRemoteMediaURLs(in: work),
            bonusLabel: work.bonusSectionDisplayName
        )
    }

    func clearAllMediaAndAlacCache() async {
        cancelOfflineWorkDownload()
        cachedOfflineStateByWorkID.removeAll()
        OfflinePinnedCatalogStore.clearAll()
        await RemoteMediaCache.shared.clearAllMediaCache()
        await LosslessAlacCache.shared.clearAll()
        await refreshStats()
    }

    func removeOfflinePin(for workID: String) async {
        if downloadingWorkID == workID {
            cancelOfflineWorkDownload()
        }
        cachedOfflineStateByWorkID[workID] = .empty
        OfflinePinnedCatalogStore.removeWork(workID: workID)
        await RemoteMediaCache.shared.unpinAndRemoveWork(workID: workID)
        await refreshStats()
    }

    /// Cancels any active download for `work` AND deletes ALL cached media/video/subtitle/ALAC files
    /// belonging to `work` (whether fully cached, partially cached, or auto-cached from playback!).
    func removeAllCache(for work: WorkItem, preferredAudio: AudioSourceType) async {
        if downloadingWorkID == work.id {
            cancelOfflineWorkDownload()
        }
        let remoteURLs = Self.collectAllRemoteMediaURLs(in: work)
        let localFilesBeforeDelete = remoteURLs.compactMap { RemoteMediaCache.cachedMediaFileURLSync(for: $0) }
        OfflinePinnedCatalogStore.removeWork(workID: work.id)
        await RemoteMediaCache.shared.removeAllFiles(forWorkID: work.id, remoteURLs: remoteURLs)
        await LosslessAlacCache.shared.removeCachedFiles(for: localFilesBeforeDelete)
        await refreshStats()
        refreshOfflineStatus(for: work, preferredAudio: preferredAudio)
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

    /// Downloads a remote work's tracks (+ subtitles, optionally bonus/appendix tracks and subtitle videos) for offline playback,
    /// skipping already-cached files and incrementally pinning each file so rolling eviction never deletes them mid-download!
    func startOfflineDownload(
        for work: WorkItem,
        preferredAudio: AudioSourceType,
        includeVideos: Bool,
        includeBonus: Bool = true
    ) {
        let currentState = offlineCacheState(for: work, preferredAudio: preferredAudio)
        if currentState.isSelectionAlreadyCached(includeBonus: includeBonus, includeVideos: includeVideos) {
            cachedOfflineStateByWorkID[work.id] = currentState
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

        let targetTracks: [TrackItem]
        if includeBonus || work.mainTracks.isEmpty {
            targetTracks = work.tracks
        } else {
            targetTracks = work.mainTracks
        }

        if let cover = work.coverImageURL {
            appendIfRemote(cover)
        }
        for track in targetTracks {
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
        if includeBonus || !work.hasBonusTracks {
            for sub in work.allSubtitles {
                appendIfRemote(sub.url)
            }
        }

        let totalCount = max(urlsToFetch.count, 1)
        let workID = work.id
        let allProtected = urlsToFetch
        let serverID = work.remoteServerID

        let tracker = OfflineBatchProgressTracker(totalCount: totalCount)

        offlineWorkTask = Task { [weak self] in
            let maxConcurrent = await RemoteMediaCache.shared.preferredOfflineConcurrency(for: serverID)

            let hadBackgroundInterrupt = await withTaskGroup(of: Bool.self, returning: Bool.self) { group in
                var nextIndex = 0
                var interruptedInBackground = false

                func enqueue(index idx: Int, into group: inout TaskGroup<Bool>) {
                    let url = urlsToFetch[idx]
                    group.addTask {
                        if Task.isCancelled { return false }
                        let ext = url.pathExtension.lowercased()
                        let isImage = FilenameParser.imageExtensions.contains(ext)

                        if isImage {
                            _ = await RemoteMediaCache.shared.resolveCoverFileURL(for: url, persistOffline: true)
                            let snap = tracker.markCompleted(index: idx)
                            await MainActor.run {
                                let obs = RemoteCacheObserver.shared
                                guard obs.downloadingWorkID == workID else { return }
                                obs.downloadingWorkProgress = snap.fraction
                                obs.downloadingWorkStatus = snap.formattedLabel
                            }
                            return false
                        }

                        // Instant skip if already cached on disk (and promote to persistent offline directory)!
                        if let existingLocal = RemoteMediaCache.cachedMediaFileURLSync(for: url) {
                            await RemoteMediaCache.shared.appendPinnedFile(workID: workID, fileName: existingLocal.lastPathComponent)
                            OfflinePinnedCatalogStore.saveWork(work)
                            let snap = tracker.markCompleted(index: idx)
                            await MainActor.run {
                                let obs = RemoteCacheObserver.shared
                                guard obs.downloadingWorkID == workID else { return }
                                obs.downloadingWorkProgress = snap.fraction
                                obs.downloadingWorkStatus = snap.formattedLabel
                            }
                            return false
                        }

                        for attempt in 0..<2 {
                            if Task.isCancelled { return false }
                            do {
                                let localURL = try await RemoteMediaCache.shared.resolveMediaFileURL(
                                    for: url,
                                    protectedURLs: allProtected,
                                    skipAutoEviction: true,
                                    useBackgroundSession: true,
                                    persistOffline: true,
                                    onProgress: { prog in
                                        if let snap = tracker.update(index: idx, fraction: prog.fraction ?? 0, bytesDownloaded: prog.bytesDownloaded) {
                                            Task { @MainActor in
                                                let obs = RemoteCacheObserver.shared
                                                guard obs.downloadingWorkID == workID else { return }
                                                obs.downloadingWorkProgress = snap.fraction
                                                obs.downloadingWorkStatus = snap.formattedLabel
                                            }
                                        }
                                    }
                                )
                                await RemoteMediaCache.shared.appendPinnedFile(workID: workID, fileName: localURL.lastPathComponent)
                                OfflinePinnedCatalogStore.saveWork(work)
                                let snap = tracker.markCompleted(index: idx)
                                await MainActor.run {
                                    let obs = RemoteCacheObserver.shared
                                    guard obs.downloadingWorkID == workID else { return }
                                    obs.downloadingWorkProgress = snap.fraction
                                    obs.downloadingWorkStatus = snap.formattedLabel
                                }
                                return false
                            } catch {
                                if Task.isCancelled { return false }
                                let isInBackground = await MainActor.run {
                                    UIApplication.shared.applicationState != .active
                                }
                                if isInBackground {
                                    return true
                                }
                                if attempt == 0 {
                                    try? await Task.sleep(nanoseconds: 600_000_000)
                                    continue
                                }
                                await MainActor.run {
                                    let obs = RemoteCacheObserver.shared
                                    if obs.downloadingWorkID == workID {
                                        obs.downloadingWorkStatus = "下載中斷：\(error.localizedDescription)"
                                    }
                                }
                                return false
                            }
                        }
                        return false
                    }
                }

                while nextIndex < min(maxConcurrent, urlsToFetch.count) {
                    enqueue(index: nextIndex, into: &group)
                    nextIndex += 1
                }

                while let bgInterrupted = await group.next() {
                    if bgInterrupted {
                        interruptedInBackground = true
                        group.cancelAll()
                        break
                    }
                    if nextIndex < urlsToFetch.count && !Task.isCancelled {
                        enqueue(index: nextIndex, into: &group)
                        nextIndex += 1
                    }
                }
                return interruptedInBackground
            }

            if hadBackgroundInterrupt {
                self?.pendingResumeJob = (work: work, preferredAudio: preferredAudio, includeVideos: includeVideos, includeBonus: includeBonus)
                self?.downloadingWorkStatus = "背景暫停（返回 App 自動續傳）"
                self?.offlineWorkTask = nil
                self?.endOfflineBackgroundTask()
                await self?.refreshStats()
                return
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

/// Thread-safe progress & aggregate transfer speed aggregator across parallel offline download workers.
private final class OfflineBatchProgressTracker: @unchecked Sendable {
    struct Snapshot: Sendable {
        let fraction: Double
        let formattedLabel: String
    }

    private let lock = NSLock()
    private let totalCount: Int
    private var completedCount: Int = 0
    private var inFlightFractions: [Int: Double] = [:]
    private var inFlightBytes: [Int: Int64] = [:]
    private var completedBytes: Int64 = 0
    private var lastReportTime: CFAbsoluteTime = 0
    private var lastSpeedSampleTime: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
    private var lastSpeedSampleBytes: Int64 = 0
    private var emaBytesPerSecond: Double = 0

    init(totalCount: Int) {
        self.totalCount = max(totalCount, 1)
    }

    func update(index: Int, fraction: Double, bytesDownloaded: Int64) -> Snapshot? {
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        inFlightFractions[index] = min(max(fraction, 0), 1)
        if bytesDownloaded > (inFlightBytes[index] ?? 0) {
            inFlightBytes[index] = bytesDownloaded
        }
        guard now - lastReportTime >= 0.18 else {
            lock.unlock()
            return nil
        }
        lastReportTime = now
        let snap = buildSnapshotLocked(now: now)
        lock.unlock()
        return snap
    }

    func markCompleted(index: Int) -> Snapshot {
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        if let finalBytes = inFlightBytes.removeValue(forKey: index) {
            completedBytes += finalBytes
        }
        inFlightFractions.removeValue(forKey: index)
        completedCount = min(completedCount + 1, totalCount)
        lastReportTime = now
        let snap = buildSnapshotLocked(now: now)
        lock.unlock()
        return snap
    }

    private func buildSnapshotLocked(now: CFAbsoluteTime) -> Snapshot {
        let totalBytesNow = completedBytes + inFlightBytes.values.reduce(0, +)
        let dt = now - lastSpeedSampleTime
        if dt >= 0.45 {
            let delta = max(0, totalBytesNow - lastSpeedSampleBytes)
            let instant = Double(delta) / dt
            emaBytesPerSecond = emaBytesPerSecond > 0 ? (emaBytesPerSecond * 0.65 + instant * 0.35) : instant
            lastSpeedSampleTime = now
            lastSpeedSampleBytes = totalBytesNow
        }

        let sumInFlight = inFlightFractions.values.reduce(0, +)
        let overall = min(max((Double(completedCount) + sumInFlight) / Double(totalCount), 0), 1)
        let pct = Int((overall * 100.0).rounded())
        let shownIndex = min(completedCount + max(1, inFlightFractions.count), totalCount)
        let speedMB = emaBytesPerSecond / (1024.0 * 1024.0)
        let speedSuffix = speedMB >= 0.2 ? String(format: " · %.1f MB/s", speedMB) : ""
        let label = "快取離線中 (\(shownIndex)/\(totalCount)) · \(pct)%\(speedSuffix)"
        return Snapshot(fraction: overall, formattedLabel: label)
    }
}

/// Persists full `WorkItem` snapshots of explicitly offline-pinned remote works in Application Support
/// so offline works NEVER disappear even when Wi-Fi disconnects or server settings change.
enum OfflinePinnedCatalogStore {
    private static let lock = NSLock()
    private static let ioQueue = DispatchQueue(label: "com.asmrsleep.offlineCatalogIO", qos: .utility)
    private static var memoryCache: [String: WorkItem]?

    private static var catalogFileURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        if !FileManager.default.fileExists(atPath: appSupport.path) {
            try? FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)
        }
        return appSupport.appendingPathComponent("ASMR_OfflinePinnedCatalog.json")
    }

    private static func loadLocked() -> [String: WorkItem] {
        if let existing = memoryCache {
            return existing
        }
        if let data = try? Data(contentsOf: catalogFileURL),
           let decoded = try? JSONDecoder().decode([String: WorkItem].self, from: data) {
            memoryCache = decoded
            return decoded
        }
        memoryCache = [:]
        return [:]
    }

    private static func persistAsync(_ snapshot: [String: WorkItem]) {
        let dest = catalogFileURL
        ioQueue.async {
            if let encoded = try? JSONEncoder().encode(snapshot) {
                try? encoded.write(to: dest, options: .atomic)
            }
        }
    }

    static func loadAll() -> [String: WorkItem] {
        lock.lock()
        defer { lock.unlock() }
        return loadLocked()
    }

    static func saveWork(_ work: WorkItem) {
        saveWorks([work])
    }

    static func saveWorks(_ works: [WorkItem]) {
        guard !works.isEmpty else { return }
        lock.lock()
        var map = loadLocked()
        var changed = false
        for w in works {
            if map[w.id] != w {
                map[w.id] = w
                changed = true
            }
        }
        if changed {
            memoryCache = map
        }
        lock.unlock()
        if changed {
            persistAsync(map)
        }
    }

    static func removeWork(workID: String) {
        lock.lock()
        var map = loadLocked()
        let removed = map.removeValue(forKey: workID) != nil
        if removed {
            memoryCache = map
        }
        lock.unlock()
        if removed {
            persistAsync(map)
        }
    }

    static func clearAll() {
        lock.lock()
        memoryCache = [:]
        lock.unlock()
        let dest = catalogFileURL
        ioQueue.async {
            try? FileManager.default.removeItem(at: dest)
        }
    }
}

/// Thread-safe actor managing:
/// 1. Persistent offline storage (`Application Support/ASMR_OfflineMedia/` & `ASMR_OfflineCovers/`, excluded from iCloud backup so iOS never purges pinned works!)
/// 2. Fast local Cover thumbnail cache (`Caches/RemoteCoverCache/`, max 2 concurrent connections)
/// 3. Bounded rolling LRU Media cache (`Caches/RemoteMediaCache/`, default 3 GB cap, never fills iPhone storage!)
/// 4. Deduplicated in-flight downloads, instant foreground cancellation, and gentle single-track background prefetch.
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
            // Promote any legacy pinned files from Caches/ into persistent Application Support/ASMR_OfflineMedia/
            let fm = FileManager.default
            let oldDir = Self.mediaCacheDirectory
            let persistentDir = Self.offlineMediaDirectory
            for files in map.values {
                for name in files {
                    let src = oldDir.appendingPathComponent(name)
                    let dst = persistentDir.appendingPathComponent(name)
                    if fm.fileExists(atPath: src.path) && !fm.fileExists(atPath: dst.path) {
                        try? fm.moveItem(at: src, to: dst)
                    }
                }
            }
        }
    }

    // MARK: - Directories & Deterministic Cache Keys

    private nonisolated static func ensurePersistentDirectory(named folderName: String) -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        var dir = appSupport.appendingPathComponent(folderName, isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        try? dir.setResourceValues(resourceValues)
        return dir
    }

    /// Persistent offline storage for explicitly cached works (immune to iOS `Library/Caches/` purging & excluded from iCloud backup).
    nonisolated static var offlineMediaDirectory: URL {
        ensurePersistentDirectory(named: "ASMR_OfflineMedia")
    }

    /// Persistent offline cover storage for explicitly cached works.
    nonisolated static var offlineCoverDirectory: URL {
        ensurePersistentDirectory(named: "ASMR_OfflineCovers")
    }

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
        let name = hashedFileName(for: remoteURL)
        let offlineURL = offlineCoverDirectory.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: offlineURL.path) {
            return offlineURL
        }
        let cacheURL = coverCacheDirectory.appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: cacheURL.path) ? cacheURL : nil
    }

    nonisolated static func cachedMediaFileURLSync(for remoteURL: URL) -> URL? {
        guard remoteURL.isRemoteASMRURL else { return remoteURL }
        let name = hashedFileName(for: remoteURL)
        let offlineURL = offlineMediaDirectory.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: offlineURL.path) {
            return offlineURL
        }
        let cacheURL = mediaCacheDirectory.appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: cacheURL.path) ? cacheURL : nil
    }

    // MARK: - Server Registry & Config

    func updateServers(_ servers: [RemoteServerConfig]) {
        serversByID = Dictionary(servers.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
    }

    func preferredOfflineConcurrency(for serverID: UUID?) -> Int {
        guard let serverID, let server = serversByID[serverID] else { return 2 }
        switch server.protocolType {
        case .webdav: return 3
        case .ftp: return 1
        }
    }

    func updateMaxCacheBytes(_ bytes: Int64) {
        maxCacheBytes = max(500_000_000, bytes)
        evictMediaCacheIfNeeded(protecting: [])
    }

    func currentValidPinnedMap() -> [String: Set<String>] {
        let offlineDir = Self.offlineMediaDirectory
        let cacheDir = Self.mediaCacheDirectory
        let fm = FileManager.default
        var valid: [String: Set<String>] = [:]
        for (workID, files) in pinnedWorkFiles {
            let existing = files.filter {
                fm.fileExists(atPath: offlineDir.appendingPathComponent($0).path) ||
                fm.fileExists(atPath: cacheDir.appendingPathComponent($0).path)
            }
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
        let fm = FileManager.default
        let cacheDir = Self.mediaCacheDirectory
        let offlineDir = Self.offlineMediaDirectory
        for name in fileNames {
            let src = cacheDir.appendingPathComponent(name)
            let dst = offlineDir.appendingPathComponent(name)
            if fm.fileExists(atPath: src.path) && !fm.fileExists(atPath: dst.path) {
                try? fm.moveItem(at: src, to: dst)
            }
        }
        pinnedWorkFiles[workID] = fileNames
        savePinnedMap()
    }

    func appendPinnedFile(workID: String, fileName: String) {
        let fm = FileManager.default
        let src = Self.mediaCacheDirectory.appendingPathComponent(fileName)
        let dst = Self.offlineMediaDirectory.appendingPathComponent(fileName)
        if fm.fileExists(atPath: src.path) && !fm.fileExists(atPath: dst.path) {
            try? fm.moveItem(at: src, to: dst)
        }
        var existing = pinnedWorkFiles[workID] ?? []
        if existing.insert(fileName).inserted {
            pinnedWorkFiles[workID] = existing
            savePinnedMap()
        }
    }

    func unpinAndRemoveWork(workID: String) {
        if let files = pinnedWorkFiles.removeValue(forKey: workID) {
            savePinnedMap()
            let offlineDir = Self.offlineMediaDirectory
            let cacheDir = Self.mediaCacheDirectory
            let fm = FileManager.default
            for f in files {
                try? fm.removeItem(at: offlineDir.appendingPathComponent(f))
                try? fm.removeItem(at: cacheDir.appendingPathComponent(f))
            }
        }
    }

    /// Cancels any active tasks for `remoteURLs` and removes EVERY cached file for this work from BOTH offline & rolling caches.
    func removeAllFiles(forWorkID workID: String, remoteURLs: [URL]) {
        var fileNames = pinnedWorkFiles.removeValue(forKey: workID) ?? []
        savePinnedMap()

        for url in remoteURLs {
            let key = url.absoluteString
            if let task = activeMediaTasks.removeValue(forKey: key) {
                task.cancel()
            }
            fileNames.insert(Self.hashedFileName(for: url))
        }

        let offlineDir = Self.offlineMediaDirectory
        let cacheDir = Self.mediaCacheDirectory
        let fm = FileManager.default
        for name in fileNames {
            try? fm.removeItem(at: offlineDir.appendingPathComponent(name))
            try? fm.removeItem(at: cacheDir.appendingPathComponent(name))
        }
    }

    // MARK: - Cover Thumbnail Resolution (Throttled to Max 2 Concurrent Connections)

    func resolveCoverFileURL(for remoteURL: URL, persistOffline: Bool = false) async -> URL? {
        guard remoteURL.isRemoteASMRURL else { return remoteURL }

        let fileName = Self.hashedFileName(for: remoteURL)
        let offlineDest = Self.offlineCoverDirectory.appendingPathComponent(fileName)
        let cacheDest = Self.coverCacheDirectory.appendingPathComponent(fileName)

        if FileManager.default.fileExists(atPath: offlineDest.path) {
            return offlineDest
        }
        if FileManager.default.fileExists(atPath: cacheDest.path) {
            if persistOffline {
                try? FileManager.default.copyItem(at: cacheDest, to: offlineDest)
                if FileManager.default.fileExists(atPath: offlineDest.path) {
                    return offlineDest
                }
            }
            return cacheDest
        }

        let destination = persistOffline ? offlineDest : cacheDest
        let key = remoteURL.absoluteString
        if let existing = activeCoverTasks[key] {
            let resolved = await existing.value
            if persistOffline, let resolved, resolved != offlineDest, !FileManager.default.fileExists(atPath: offlineDest.path) {
                try? FileManager.default.copyItem(at: resolved, to: offlineDest)
                return FileManager.default.fileExists(atPath: offlineDest.path) ? offlineDest : resolved
            }
            return resolved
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
        if result != nil && !persistOffline {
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
        persistOffline: Bool = false,
        onProgress: (@Sendable (RemoteDownloadProgress) -> Void)? = nil
    ) async throws -> URL {
        guard remoteURL.isRemoteASMRURL else { return remoteURL }

        let fileName = Self.hashedFileName(for: remoteURL)
        let offlineDest = Self.offlineMediaDirectory.appendingPathComponent(fileName)
        let cacheDest = Self.mediaCacheDirectory.appendingPathComponent(fileName)

        if FileManager.default.fileExists(atPath: offlineDest.path) {
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: offlineDest.path)
            return offlineDest
        }
        if FileManager.default.fileExists(atPath: cacheDest.path) {
            if persistOffline {
                try? FileManager.default.moveItem(at: cacheDest, to: offlineDest)
                if FileManager.default.fileExists(atPath: offlineDest.path) {
                    try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: offlineDest.path)
                    return offlineDest
                }
            }
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: cacheDest.path)
            return cacheDest
        }

        let destination = persistOffline ? offlineDest : cacheDest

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
        if Self.cachedMediaFileURLSync(for: url) != nil { return }
        let destination = Self.mediaCacheDirectory.appendingPathComponent(Self.hashedFileName(for: url))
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
        directorySize(Self.offlineMediaDirectory) + directorySize(Self.mediaCacheDirectory)
    }

    func currentCoverCacheBytes() -> Int64 {
        directorySize(Self.offlineCoverDirectory) + directorySize(Self.coverCacheDirectory)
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
        for dir in [Self.offlineMediaDirectory, Self.mediaCacheDirectory, Self.offlineCoverDirectory] {
            if let urls = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
                for u in urls {
                    try? fm.removeItem(at: u)
                }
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
