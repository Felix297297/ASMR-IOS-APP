import Foundation

/// Persists per-work playback progress across app kills/restarts for EVERY work (until the work is deleted),
/// plus the last active playback session so reopening the app restores the Mini-Player and exact position immediately.
@MainActor
final class PlaybackProgressStore: ObservableObject {
    static let shared = PlaybackProgressStore()

    @Published private(set) var progressByMetaKey: [String: WorkPlaybackProgress] = [:]
    @Published private(set) var lastSession: LastPlaybackSession?

    private let progressDefaultsKey = "asmrsleep.workPlaybackProgress.v1"
    private let lastSessionDefaultsKey = "asmrsleep.lastPlaybackSession.v1"
    private let ioQueue = DispatchQueue(label: "com.asmrsleep.playbackProgressIO", qos: .utility)

    private struct BackupPayload: Codable {
        let progressByMetaKey: [String: WorkPlaybackProgress]
        let lastSession: LastPlaybackSession?
    }

    private var backupFileURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        if !FileManager.default.fileExists(atPath: appSupport.path) {
            try? FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)
        }
        return appSupport.appendingPathComponent("ASMR_PlaybackProgress.json")
    }

    private init() {
        loadPersistedState()
    }

    /// Returns resumable saved progress for a work (keyed by path-independent `work.metadataKey`).
    func progress(for work: WorkItem) -> WorkPlaybackProgress? {
        guard let saved = progressByMetaKey[work.metadataKey], saved.hasResumableProgress else {
            return nil
        }
        guard !work.tracks.isEmpty else { return nil }
        return saved
    }

    /// Records playback progress for `work` and optionally updates the last active session.
    func saveProgress(
        work: WorkItem,
        trackIndex: Int,
        position: TimeInterval,
        duration: TimeInterval,
        audioSource: AudioSourceType,
        updateLastSession: Bool = true,
        syncNow: Bool = false
    ) {
        guard !work.tracks.isEmpty else { return }
        let safeIndex = min(max(trackIndex, 0), work.tracks.count - 1)
        let safePos = position.isFinite ? max(0, position) : 0
        let safeDur = duration.isFinite ? max(0, duration) : 0
        let now = Date()

        var didChange = false

        if safeIndex > 0 || safePos >= 2.0 {
            let entry = WorkPlaybackProgress(
                workMetaKey: work.metadataKey,
                trackIndex: safeIndex,
                positionSeconds: safePos,
                durationSeconds: safeDur,
                audioSourceRaw: audioSource.rawValue,
                updatedAt: now
            )
            let prev = progressByMetaKey[work.metadataKey]
            if prev?.trackIndex != entry.trackIndex || abs((prev?.positionSeconds ?? -10) - entry.positionSeconds) >= 0.5 || prev?.audioSourceRaw != entry.audioSourceRaw {
                progressByMetaKey[work.metadataKey] = entry
                didChange = true
            }
        }

        if updateLastSession {
            let session = LastPlaybackSession(
                workID: work.id,
                workMetaKey: work.metadataKey,
                trackIndex: safeIndex,
                positionSeconds: safePos,
                audioSourceRaw: audioSource.rawValue,
                updatedAt: now
            )
            let prev = lastSession
            if prev?.workID != session.workID || prev?.workMetaKey != session.workMetaKey || prev?.trackIndex != session.trackIndex || abs((prev?.positionSeconds ?? -10) - session.positionSeconds) >= 0.5 || prev?.audioSourceRaw != session.audioSourceRaw {
                lastSession = session
                didChange = true
            }
        }

        if didChange || syncNow {
            persist(syncNow: syncNow)
        }
    }

    /// Removes saved progress for a deleted (or manually reset) work.
    func clearProgress(for work: WorkItem) {
        var didChange = false
        if progressByMetaKey.removeValue(forKey: work.metadataKey) != nil {
            didChange = true
        }
        if let last = lastSession, last.workMetaKey == work.metadataKey || last.workID == work.id {
            lastSession = nil
            didChange = true
        }
        if didChange {
            persist(syncNow: true)
        }
    }

    private func loadPersistedState() {
        if let data = UserDefaults.standard.data(forKey: progressDefaultsKey),
           let decoded = try? JSONDecoder().decode([String: WorkPlaybackProgress].self, from: data) {
            progressByMetaKey = decoded
        }
        if let data = UserDefaults.standard.data(forKey: lastSessionDefaultsKey),
           let decoded = try? JSONDecoder().decode(LastPlaybackSession.self, from: data) {
            lastSession = decoded
        }

        if progressByMetaKey.isEmpty && lastSession == nil,
           let data = try? Data(contentsOf: backupFileURL),
           let backup = try? JSONDecoder().decode(BackupPayload.self, from: data) {
            progressByMetaKey = backup.progressByMetaKey
            lastSession = backup.lastSession
            persist(syncNow: false)
        }
    }

    private func persist(syncNow: Bool) {
        let mapSnapshot = progressByMetaKey
        let sessionSnapshot = lastSession

        if let mapData = try? JSONEncoder().encode(mapSnapshot) {
            UserDefaults.standard.set(mapData, forKey: progressDefaultsKey)
        }
        if let sessionSnapshot, let sessionData = try? JSONEncoder().encode(sessionSnapshot) {
            UserDefaults.standard.set(sessionData, forKey: lastSessionDefaultsKey)
        } else if sessionSnapshot == nil {
            UserDefaults.standard.removeObject(forKey: lastSessionDefaultsKey)
        }

        if syncNow {
            UserDefaults.standard.synchronize()
        }

        let dest = backupFileURL
        let payload = BackupPayload(progressByMetaKey: mapSnapshot, lastSession: sessionSnapshot)
        ioQueue.async {
            if let encoded = try? JSONEncoder().encode(payload) {
                try? encoded.write(to: dest, options: .atomic)
            }
        }
    }
}
