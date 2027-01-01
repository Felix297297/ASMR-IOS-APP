import Foundation
import SwiftUI
import AVFoundation
import MediaPlayer
import Combine
import UIKit

@MainActor
final class AudioVideoSyncEngine: ObservableObject {
    // MARK: - Published State
    @Published private(set) var currentWork: WorkItem?
    @Published private(set) var currentTrackIndex: Int = 0
    @Published private(set) var isPlaying: Bool = false
    @Published private(set) var isLoadingMedia: Bool = false
    @Published private(set) var isSwitchingAudioFormat: Bool = false
    @Published private(set) var remoteLoadingStatus: String?
    @Published private(set) var remoteLoadingProgress: Double?
    @Published var lastPlaybackError: String?

    @Published var currentTime: TimeInterval = 0
    @Published private(set) var duration: TimeInterval = 0
    @Published var isSeeking: Bool = false

    /// Bottom-right control: MP3 / FLAC / SEcut (noSE)
    @Published private(set) var activeAudioSource: AudioSourceType = .flac
    @Published var preferredAudioSource: AudioSourceType = .flac

    /// Bottom-left control: Subtitle video toggle & variant selection
    @Published private(set) var isVideoModeEnabled: Bool = false
    @Published private(set) var selectedVideoVariant: VideoVariant?
    @Published private(set) var preferredVideoVariantKey: String = "default"

    /// Timed Subtitle (.vtt / .srt / .lrc) & Script (.txt 台本) viewer mode
    @Published private(set) var isSubtitleModeEnabled: Bool = false
    @Published private(set) var selectedSubtitle: SubtitleItem?
    @Published private(set) var preferredSubtitleSourceLabel: String = "主資料夾"
    @Published private(set) var subtitleCues: [SubtitleCue] = []
    @Published private(set) var plainScriptText: String?
    @Published private(set) var activeCueID: Int?

    /// Whole-work random play (strictly plays tracks 1 -> 2 -> 3 inside each work!)
    @Published var wholeWorkShuffleEnabled: Bool = false

    /// Sleep timer
    @Published private(set) var sleepTimerMode: SleepTimerMode = .off
    @Published private(set) var sleepTimerRemainingSeconds: Int?

    /// App lifecycle state used by VideoPlayerView to detach AVPlayerLayer in background (Apple QA1668)
    @Published private(set) var isAppInBackground: Bool = false

    /// Ambient tint color & Apple Music palette extracted from current work cover art
    @Published private(set) var ambientColor: Color = ArtworkPalette.fallback.top
    @Published private(set) var ambientPalette: ArtworkPalette = .fallback

    // MARK: - Single Hardware-Locked Master AVPlayer (AVMutableComposition Muxed Video + High-Res Audio)
    let player = AVPlayer()

    var activeVideoPlayer: AVPlayer {
        player
    }

    var currentTrack: TrackItem? {
        guard let work = currentWork,
              currentTrackIndex >= 0,
              currentTrackIndex < work.tracks.count else {
            return nil
        }
        return work.tracks[currentTrackIndex]
    }

    var hasCurrentTrackOrWorkVideo: Bool {
        guard let work = currentWork else { return false }
        if let track = currentTrack, !track.videoVariants.isEmpty {
            return true
        }
        return !work.allVideos.isEmpty
    }

    var hasCurrentTrackOrWorkSubtitles: Bool {
        guard let work = currentWork else { return false }
        if let track = currentTrack, !track.subtitles.isEmpty {
            return true
        }
        return !work.allSubtitles.isEmpty
    }

    var libraryWorksProvider: (() -> [WorkItem])?
    var trackDurationObserver: ((_ trackID: String, _ workID: String, _ duration: TimeInterval) -> Void)?

    // MARK: - Private Internals
    private var syncTimerCancellable: AnyCancellable?
    private var sleepTimerCancellable: AnyCancellable?
    private var itemEndObserver: NSObjectProtocol?
    private var recentRandomWorkIDs: [String] = []

    private var loadGeneration: Int = 0
    private var activeLoadTask: Task<Void, Never>?
    /// The video variant ID currently muxed inside `player.currentItem` (allows 0ms instant Video <-> Cover toggle!)
    private var muxedVideoVariantID: String?
    /// Exact constant offset (`videoTime - audioTime`) currently baked into the active `AVMutableComposition`
    @Published private(set) var currentVideoOffsetSeconds: TimeInterval = 0
    /// Tracks whether the currently loaded FLAC item is already backed by a sample-exact ALAC cache file
    private var isCurrentItemUsingAlacCache: Bool = false
    /// Resolved local file URL for the currently playing audio track (always `file://`, even for remote tracks!)
    private var currentRawAudioURL: URL?

    private var cachedArtworkImage: UIImage?
    private var cachedArtworkPath: String?
    /// When a previous session is restored after killing & reopening the app, holds the resume timestamp until the user taps Play.
    private var pendingRestoredStartTime: TimeInterval?
    private var lastProgressPersistTime: CFAbsoluteTime = 0

    init() {
        configureAudioSession()
        configureRemoteCommands()
        startSyncTimer()
        observeLifecycleAndAudioNotifications()
    }

    deinit {
        if let endObs = itemEndObserver {
            NotificationCenter.default.removeObserver(endObs)
        }
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: - Public Playback Controls

    func updateCover(forWorkID workID: String, coverURL: URL?) {
        guard let work = currentWork, work.id == workID else { return }
        currentWork = WorkItem(
            id: work.id,
            title: work.title,
            circleName: work.circleName,
            folderURL: work.folderURL,
            rootBookmarkID: work.rootBookmarkID,
            coverImageURL: coverURL,
            dateAdded: work.dateAdded,
            tracks: work.tracks,
            allVideos: work.allVideos,
            allSubtitles: work.allSubtitles
        )
        let palette = ArtworkColorCache.shared.palette(for: coverURL)
        ambientPalette = palette
        ambientColor = palette.top
        cachedArtworkPath = nil
        cachedArtworkImage = nil
        updateNowPlayingMetadata()
    }

    /// Restores the last playing work & timestamp after the app is swiped away / restarted (paused, ready to resume in 1 tap!).
    func restoreLastSessionIfNeeded(from works: [WorkItem]) {
        guard currentWork == nil else { return }
        guard let session = PlaybackProgressStore.shared.lastSession else { return }
        guard let matchedWork = works.first(where: { $0.id == session.workID })
            ?? works.first(where: { $0.metadataKey == session.workMetaKey }),
              !matchedWork.tracks.isEmpty else {
            return
        }

        let safeIndex = min(max(session.trackIndex, 0), matchedWork.tracks.count - 1)
        let track = matchedWork.tracks[safeIndex]
        let restoredPos = max(0, session.positionSeconds)

        if let rawSource = session.audioSourceRaw,
           let source = AudioSourceType(rawValue: rawSource),
           track.audioURLs[source] != nil {
            preferredAudioSource = source
            activeAudioSource = source
        } else if let resolved = track.resolvedAudio(preferred: preferredAudioSource) {
            activeAudioSource = resolved.source
        }

        currentWork = matchedWork
        currentTrackIndex = safeIndex
        currentTime = restoredPos
        duration = max(track.duration, restoredPos)
        pendingRestoredStartTime = restoredPos
        isPlaying = false

        let palette = ArtworkColorCache.shared.palette(for: matchedWork.coverImageURL)
        ambientPalette = palette
        ambientColor = palette.top
        if let coverURL = matchedWork.coverImageURL, coverURL.isRemoteASMRURL {
            let targetWorkID = matchedWork.id
            Task { [weak self] in
                let fetchedPalette = await ArtworkColorCache.shared.paletteAsync(for: coverURL)
                guard let self, self.currentWork?.id == targetWorkID else { return }
                self.ambientPalette = fetchedPalette
                self.ambientColor = fetchedPalette.top
            }
        }

        selectedVideoVariant = resolveDefaultVideoVariant(for: track)
        if selectedVideoVariant == nil {
            isVideoModeEnabled = false
        }
        refreshSubtitleSelection(for: track, in: matchedWork)
    }

    /// Plays `work` from saved progress if available ("繼續播放"), or starts fresh from Track 1 ("播放").
    func playOrResume(work: WorkItem) {
        guard !work.tracks.isEmpty else { return }
        if currentWork?.id == work.id {
            if !isPlaying {
                resume()
            }
            return
        }

        if let saved = PlaybackProgressStore.shared.progress(for: work) {
            var targetIndex = min(max(saved.trackIndex, 0), work.tracks.count - 1)
            var targetPos = max(0, saved.positionSeconds)

            if saved.durationSeconds > 5 && targetPos >= saved.durationSeconds - 1.5 {
                if targetIndex + 1 < work.tracks.count {
                    targetIndex += 1
                    targetPos = 0
                } else {
                    targetIndex = 0
                    targetPos = 0
                }
            }

            if let rawSource = saved.audioSourceRaw,
               let source = AudioSourceType(rawValue: rawSource),
               work.tracks[targetIndex].audioURLs[source] != nil {
                preferredAudioSource = source
            }

            play(work: work, startingAt: targetIndex, resumeAt: targetPos)
        } else {
            play(work: work, startingAt: 0)
        }
    }

    /// Plays a work starting at `trackIndex` (default 0) and optional `resumeAt` timestamp, continuing strictly 1 -> 2 -> 3...
    func play(
        work: WorkItem,
        startingAt trackIndex: Int = 0,
        resumeAt startSeconds: TimeInterval = 0,
        enableWholeWorkShuffle: Bool? = nil
    ) {
        guard !work.tracks.isEmpty else { return }
        // Save the previous work's exact playback progress before switching!
        if currentWork != nil {
            persistCurrentProgress(syncNow: false)
        }

        CrashLogger.breadcrumb("play work=\(work.title) trackIndex=\(trackIndex) start=\(startSeconds)")
        if let shuffle = enableWholeWorkShuffle {
            wholeWorkShuffleEnabled = shuffle
        }

        let safeIndex = min(max(trackIndex, 0), work.tracks.count - 1)
        let clampedStart = max(0, startSeconds)
        let isSameWork = (currentWork?.id == work.id)
        pendingRestoredStartTime = nil
        currentWork = work
        currentTrackIndex = safeIndex

        if !isSameWork {
            let palette = ArtworkColorCache.shared.palette(for: work.coverImageURL)
            ambientPalette = palette
            ambientColor = palette.top
            if !recentRandomWorkIDs.contains(work.id) {
                recentRandomWorkIDs.append(work.id)
            }
            if let coverURL = work.coverImageURL, coverURL.isRemoteASMRURL {
                let targetWorkID = work.id
                Task { [weak self] in
                    let fetchedPalette = await ArtworkColorCache.shared.paletteAsync(for: coverURL)
                    guard let self, self.currentWork?.id == targetWorkID else { return }
                    self.ambientPalette = fetchedPalette
                    self.ambientColor = fetchedPalette.top
                    self.cachedArtworkPath = nil
                    self.cachedArtworkImage = nil
                    self.updateNowPlayingMetadata()
                }
            }
        }

        let track = work.tracks[safeIndex]
        selectedVideoVariant = resolveDefaultVideoVariant(for: track)
        if selectedVideoVariant == nil {
            isVideoModeEnabled = false
        }
        refreshSubtitleSelection(for: track, in: work)

        loadCurrentTrack(startTime: clampedStart, shouldPlay: true, isTrackChange: true, isFormatSwitch: false)
        persistCurrentProgress(overridePosition: clampedStart, syncNow: false)
    }

    func playRandomWork(from works: [WorkItem]) {
        guard !works.isEmpty else { return }
        wholeWorkShuffleEnabled = true

        var candidates = works.filter { !recentRandomWorkIDs.contains($0.id) }
        if candidates.isEmpty {
            recentRandomWorkIDs.removeAll()
            candidates = works.filter { $0.id != currentWork?.id }
            if candidates.isEmpty {
                candidates = works
            }
        }

        if let picked = candidates.randomElement() {
            play(work: picked, startingAt: 0, enableWholeWorkShuffle: true)
        }
    }

    func togglePlayPause() {
        if isPlaying {
            pause()
        } else {
            resume()
        }
    }

    func resume() {
        guard currentTrack != nil else { return }
        if player.currentItem == nil && !isLoadingMedia {
            let resumeTime = pendingRestoredStartTime ?? currentTime
            pendingRestoredStartTime = nil
            loadCurrentTrack(startTime: max(0, resumeTime), shouldPlay: true, isTrackChange: true, isFormatSwitch: false)
            return
        }
        activateAudioSession()
        player.volume = 1.0
        player.play()
        isPlaying = true
        updateNowPlayingPlaybackState()
    }

    func pause() {
        player.pause()
        isPlaying = false
        persistCurrentProgress(syncNow: true)
        updateNowPlayingPlaybackState()
    }

    func persistCurrentProgress(overridePosition: TimeInterval? = nil, syncNow: Bool = false) {
        guard let work = currentWork, !work.tracks.isEmpty else { return }
        let pos = overridePosition ?? currentPlaybackSeconds()
        let dur = max(duration, currentTrack?.duration ?? 0)
        lastProgressPersistTime = CFAbsoluteTimeGetCurrent()
        PlaybackProgressStore.shared.saveProgress(
            work: work,
            trackIndex: currentTrackIndex,
            position: pos,
            duration: dur,
            audioSource: activeAudioSource,
            updateLastSession: true,
            syncNow: syncNow
        )
    }

    func stopIfPlaying(workID: String) {
        guard currentWork?.id == workID else { return }
        loadGeneration += 1
        activeLoadTask?.cancel()
        activeLoadTask = nil
        remoteLoadingStatus = nil
        remoteLoadingProgress = nil
        Task {
            await LosslessAlacCache.shared.cancelActiveConversion()
            await RemoteMediaCache.shared.cancelPrefetch()
        }
        pause()
        clearSleepTimer()
        player.replaceCurrentItem(with: nil)
        muxedVideoVariantID = nil
        isCurrentItemUsingAlacCache = false
        currentRawAudioURL = nil
        pendingRestoredStartTime = nil
        currentWork = nil
        currentTrackIndex = 0
        currentTime = 0
        duration = 0
        selectedVideoVariant = nil
        isVideoModeEnabled = false
        selectedSubtitle = nil
        isSubtitleModeEnabled = false
        subtitleCues = []
        plainScriptText = nil
        activeCueID = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    func nextTrack(userInitiated: Bool = true) {
        guard let work = currentWork else { return }

        if currentTrackIndex + 1 < work.tracks.count {
            pendingRestoredStartTime = nil
            currentTrackIndex += 1
            let nextItem = work.tracks[currentTrackIndex]
            selectedVideoVariant = resolveDefaultVideoVariant(for: nextItem)
            if selectedVideoVariant == nil {
                isVideoModeEnabled = false
            }
            refreshSubtitleSelection(for: nextItem, in: work)
            loadCurrentTrack(startTime: 0, shouldPlay: true, isTrackChange: true, isFormatSwitch: false)
            persistCurrentProgress(overridePosition: 0, syncNow: false)
        } else {
            if !userInitiated && sleepTimerMode == .endOfWork {
                clearSleepTimer()
                pause()
                return
            }

            if wholeWorkShuffleEnabled, let allWorks = libraryWorksProvider?(), !allWorks.isEmpty {
                playRandomWork(from: allWorks)
            } else if userInitiated {
                pause()
                seek(to: 0)
            } else {
                pause()
            }
        }
    }

    func previousTrack() {
        guard let work = currentWork else { return }
        if currentTime > 3.5 {
            seek(to: 0)
            return
        }
        if currentTrackIndex > 0 {
            pendingRestoredStartTime = nil
            currentTrackIndex -= 1
            let prevItem = work.tracks[currentTrackIndex]
            selectedVideoVariant = resolveDefaultVideoVariant(for: prevItem)
            if selectedVideoVariant == nil {
                isVideoModeEnabled = false
            }
            refreshSubtitleSelection(for: prevItem, in: work)
            loadCurrentTrack(startTime: 0, shouldPlay: isPlaying, isTrackChange: true, isFormatSwitch: false)
            persistCurrentProgress(overridePosition: 0, syncNow: false)
        } else {
            seek(to: 0)
        }
    }

    func skipForward(seconds: TimeInterval = 5.0) {
        seek(to: currentPlaybackSeconds() + seconds)
    }

    func skipBackward(seconds: TimeInterval = 5.0) {
        seek(to: currentPlaybackSeconds() - seconds)
    }

    func seek(to seconds: TimeInterval) {
        guard !isLoadingMedia, seconds.isFinite else { return }
        let clamped = min(max(seconds, 0), max(duration, 0))
        if player.currentItem == nil {
            guard currentTrack != nil else { return }
            currentTime = clamped
            pendingRestoredStartTime = clamped
            persistCurrentProgress(overridePosition: clamped, syncNow: false)
            return
        }
        CrashLogger.breadcrumb("seek to=\(seconds) dur=\(duration)")
        currentTime = clamped
        persistCurrentProgress(overridePosition: clamped, syncNow: false)

        // If we are on a raw .flac track whose sample-exact ALAC cache just finished building in the background,
        // upgrade to the ALAC cache right on this seek so the scrub lands at 0.000ms precision!
        if !isCurrentItemUsingAlacCache,
           let rawURL = currentRawAudioURL,
           rawURL.pathExtension.lowercased() == "flac" {
            let wasPlaying = isPlaying
            Task { [weak self] in
                guard let self else { return }
                if await LosslessAlacCache.shared.cachedURLIfReady(for: rawURL) != nil {
                    self.loadCurrentTrack(startTime: clamped, shouldPlay: wasPlaying, isTrackChange: false, isFormatSwitch: false)
                } else {
                    self.performDirectSeek(to: clamped)
                }
            }
            return
        }

        performDirectSeek(to: clamped)
    }

    private func performDirectSeek(to seconds: TimeInterval) {
        guard player.currentItem != nil, seconds.isFinite else { return }
        let safeSecs = max(0, seconds)
        let targetCM = CMTime(seconds: safeSecs, preferredTimescale: 600)
        guard targetCM.isValid && targetCM.isNumeric else { return }
        player.seek(to: targetCM, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in
                self?.updateNowPlayingPlaybackState()
            }
        }
    }

    // MARK: - Audio Format Switching (MP3 / FLAC / SEcut)

    func selectAudioSource(_ source: AudioSourceType) {
        guard let track = currentTrack, track.audioURLs[source] != nil else { return }
        preferredAudioSource = source
        guard activeAudioSource != source else { return }

        let oldSourceURL = currentRawAudioURL ?? track.audioURLs[activeAudioSource]
        let resumeTime = currentPlaybackSeconds()
        let wasPlaying = isPlaying
        activeAudioSource = source
        loadCurrentTrack(
            startTime: resumeTime,
            shouldPlay: wasPlaying,
            isTrackChange: false,
            isFormatSwitch: true,
            previousAudioURLForFormatSwitch: oldSourceURL
        )
    }

    // MARK: - Subtitle Video Controls (0ms Instant Toggle Without Ever Blacking Out!)

    func toggleVideoMode() {
        guard let track = currentTrack, let work = currentWork else { return }

        if isVideoModeEnabled {
            // Instant 0ms switch back to Cover Art: SyncedVideoLayerView simply detaches AVPlayerLayer.
            // We do NOT disable AVPlayerItem video tracks (which causes black frames on resume) and we do NOT reload!
            isVideoModeEnabled = false
        } else {
            if selectedVideoVariant == nil {
                selectedVideoVariant = resolveDefaultVideoVariant(for: track) ?? work.allVideos.first
            }
            guard let targetVariant = selectedVideoVariant else { return }
            isSubtitleModeEnabled = false
            isVideoModeEnabled = true

            // Fast path (0ms instant!): if this exact video is ALREADY muxed into the current AVPlayerItem,
            // re-attaching AVPlayerLayer displays immediately; nudge frame if paused so it repaints instantly!
            if muxedVideoVariantID == targetVariant.id, player.currentItem != nil {
                nudgeVideoFrameIfNeeded()
                return
            }

            let resumeTime = currentPlaybackSeconds()
            let wasPlaying = isPlaying
            loadCurrentTrack(startTime: resumeTime, shouldPlay: wasPlaying, isTrackChange: false, isFormatSwitch: false)
        }
    }

    func selectVideoVariant(_ variant: VideoVariant) {
        selectedVideoVariant = variant
        preferredVideoVariantKey = variant.variantKey
        isSubtitleModeEnabled = false
        isVideoModeEnabled = true

        if muxedVideoVariantID == variant.id, player.currentItem != nil {
            nudgeVideoFrameIfNeeded()
            return
        }

        let resumeTime = currentPlaybackSeconds()
        let wasPlaying = isPlaying
        loadCurrentTrack(startTime: resumeTime, shouldPlay: wasPlaying, isTrackChange: false, isFormatSwitch: false)
    }

    /// Forces AVPlayerLayer to immediately paint the current video frame after returning from background or switching from cover while paused.
    private func nudgeVideoFrameIfNeeded() {
        guard isVideoModeEnabled, !isAppInBackground, player.currentItem != nil else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            guard let self, self.isVideoModeEnabled, !self.isAppInBackground, self.player.currentItem != nil else { return }
            let nowCM = self.player.currentTime()
            if nowCM.isValid && nowCM.isNumeric {
                self.player.seek(to: nowCM, toleranceBefore: .zero, toleranceAfter: .zero)
            }
        }
    }

    // MARK: - Timed Subtitles (.vtt / .srt / .lrc) & Script (.txt 台本) Controls

    func toggleSubtitleMode() {
        guard let track = currentTrack, let work = currentWork else { return }
        if isSubtitleModeEnabled {
            isSubtitleModeEnabled = false
        } else {
            isVideoModeEnabled = false
            if selectedSubtitle == nil {
                selectedSubtitle = resolveDefaultSubtitle(for: track, in: work)
            }
            guard let item = selectedSubtitle else { return }
            isSubtitleModeEnabled = true
            loadSubtitleContent(item)
        }
    }

    func selectSubtitle(_ item: SubtitleItem) {
        isVideoModeEnabled = false
        selectedSubtitle = item
        preferredSubtitleSourceLabel = item.sourceLabel
        isSubtitleModeEnabled = true
        loadSubtitleContent(item)
    }

    private func refreshSubtitleSelection(for track: TrackItem, in work: WorkItem) {
        let picked = resolveDefaultSubtitle(for: track, in: work)
        selectedSubtitle = picked
        if let picked {
            if isSubtitleModeEnabled {
                loadSubtitleContent(picked)
            } else {
                subtitleCues = []
                plainScriptText = nil
                activeCueID = nil
            }
        } else {
            isSubtitleModeEnabled = false
            subtitleCues = []
            plainScriptText = nil
            activeCueID = nil
        }
    }

    private func resolveDefaultSubtitle(for track: TrackItem, in work: WorkItem) -> SubtitleItem? {
        if !track.subtitles.isEmpty {
            if let match = track.subtitles.first(where: { $0.sourceLabel == preferredSubtitleSourceLabel }) {
                return match
            }
            return track.subtitles.first
        }
        if !work.allSubtitles.isEmpty {
            if let match = work.allSubtitles.first(where: { $0.sourceLabel == preferredSubtitleSourceLabel }) {
                return match
            }
            return work.allSubtitles.first
        }
        return nil
    }

    private func loadSubtitleContent(_ item: SubtitleItem) {
        let targetID = item.id
        Task { [weak self] in
            let localSubURL: URL
            if item.url.isRemoteASMRURL {
                do {
                    localSubURL = try await RemoteMediaCache.shared.resolveMediaFileURL(for: item.url)
                } catch {
                    guard let self, self.selectedSubtitle?.id == targetID else { return }
                    self.subtitleCues = []
                    self.plainScriptText = "無法從遠端伺服器載入字幕：\(error.localizedDescription)"
                    return
                }
            } else {
                localSubURL = item.url
            }

            let parsed = await Task.detached(priority: .userInitiated) {
                SubtitleParser.load(fromURL: localSubURL)
            }.value
            guard let self, self.selectedSubtitle?.id == targetID else { return }
            switch parsed {
            case .timed(let cues):
                self.subtitleCues = cues
                self.plainScriptText = nil
                let nowSecs = self.currentPlaybackSeconds()
                if let idx = SubtitleParser.activeCueIndex(in: cues, at: nowSecs) {
                    self.activeCueID = cues[idx].id
                } else {
                    self.activeCueID = nil
                }
            case .plainText(let text):
                self.subtitleCues = []
                self.plainScriptText = text
                self.activeCueID = nil
            }
        }
    }

    func seekToSubtitleCue(_ cue: SubtitleCue) {
        seek(to: cue.startTime)
    }

    // MARK: - Sleep Timer

    func setSleepTimer(minutes: Int) {
        let clamped = max(1, minutes)
        let end = Date().addingTimeInterval(TimeInterval(clamped * 60))
        player.volume = 1.0
        sleepTimerMode = .countdown(endDate: end, totalMinutes: clamped)
        sleepTimerRemainingSeconds = clamped * 60
        startSleepTimerTick()
    }

    /// Computes the next upcoming wall-clock occurrence for `(hour, minute)` (today if >5s ahead, otherwise tomorrow).
    static func nextScheduledStopDate(hour: Int, minute: Int, from now: Date = Date()) -> Date {
        let calendar = Calendar.current
        var components = calendar.dateComponents([.year, .month, .day], from: now)
        components.hour = min(max(hour, 0), 23)
        components.minute = min(max(minute, 0), 59)
        components.second = 0

        if let todayCandidate = calendar.date(from: components),
           todayCandidate.timeIntervalSince(now) > 5 {
            return todayCandidate
        }

        let base = calendar.date(from: components) ?? now
        return calendar.date(byAdding: .day, value: 1, to: base) ?? now.addingTimeInterval(3600)
    }

    func setSleepTimer(hour: Int, minute: Int) {
        let clampedHour = min(max(hour, 0), 23)
        let clampedMinute = min(max(minute, 0), 59)
        let targetDate = Self.nextScheduledStopDate(hour: clampedHour, minute: clampedMinute)
        player.volume = 1.0
        sleepTimerMode = .scheduledTime(targetDate: targetDate, hour: clampedHour, minute: clampedMinute)
        sleepTimerRemainingSeconds = max(1, Int(ceil(targetDate.timeIntervalSinceNow)))
        startSleepTimerTick()
    }

    func setSleepTimerEndOfTrack() {
        sleepTimerCancellable?.cancel()
        sleepTimerRemainingSeconds = nil
        player.volume = 1.0
        sleepTimerMode = .endOfTrack
    }

    func setSleepTimerEndOfWork() {
        sleepTimerCancellable?.cancel()
        sleepTimerRemainingSeconds = nil
        player.volume = 1.0
        sleepTimerMode = .endOfWork
    }

    func clearSleepTimer() {
        sleepTimerCancellable?.cancel()
        sleepTimerRemainingSeconds = nil
        sleepTimerMode = .off
        player.volume = 1.0
    }

    private func startSleepTimerTick() {
        sleepTimerCancellable?.cancel()
        sleepTimerCancellable = Timer.publish(every: 1.0, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in
                guard let self else { return }
                guard let endDate = self.sleepTimerMode.scheduledEndDate else {
                    self.sleepTimerCancellable?.cancel()
                    return
                }
                let remaining = endDate.timeIntervalSinceNow
                if remaining <= 0 {
                    self.pause()
                    self.clearSleepTimer()
                } else {
                    self.sleepTimerRemainingSeconds = Int(ceil(remaining))
                    if remaining <= 5.0 && self.isPlaying {
                        self.player.volume = Float(max(0.0, remaining / 5.0))
                    }
                }
            }
    }

    // MARK: - Instant Non-Blocking Single-Clock AVMutableComposition Loader (With Exact Intro/SEcut Offset!)

    private func loadCurrentTrack(
        startTime: TimeInterval,
        shouldPlay: Bool,
        isTrackChange: Bool,
        isFormatSwitch: Bool,
        previousAudioURLForFormatSwitch: URL? = nil
    ) {
        guard let work = currentWork, let track = currentTrack else { return }
        guard let resolved = track.resolvedAudio(preferred: preferredAudioSource) else { return }

        activeAudioSource = resolved.source
        loadGeneration += 1
        let generation = loadGeneration

        // Immediately cancel any previous in-flight FTP/WebDAV download so track skipping responds in <50ms!
        activeLoadTask?.cancel()
        activeLoadTask = nil
        remoteLoadingStatus = nil
        remoteLoadingProgress = nil

        // On track change, clear old player item immediately so previous track's video frame never freezes behind new title!
        if isTrackChange {
            player.pause()
            player.replaceCurrentItem(with: nil)
            muxedVideoVariantID = nil
            currentVideoOffsetSeconds = 0
            currentRawAudioURL = nil
            currentTime = max(0, startTime)
            duration = max(track.duration, startTime)
        }

        if isFormatSwitch {
            isSwitchingAudioFormat = true
        } else {
            isLoadingMedia = true
        }

        let sourceAudioURL = resolved.url
        let sourceKindBadge = resolved.source.shortBadge
        let activeVideo = isVideoModeEnabled ? selectedVideoVariant : nil
        let protectedRemoteURLs: [URL] = [sourceAudioURL] + (activeVideo.map { [$0.url] } ?? [])

        activeLoadTask = Task { [weak self] in
            guard let self else { return }

            // 0. Resolve remote FTP / WebDAV URLs into our bounded rolling local cache (0ms if already cached!)
            let localAudioURL: URL
            if sourceAudioURL.isRemoteASMRURL {
                if let cached = RemoteMediaCache.cachedMediaFileURLSync(for: sourceAudioURL) {
                    localAudioURL = cached
                } else {
                    self.remoteLoadingStatus = "連接遠端伺服器載入 \(sourceKindBadge)…"
                    self.remoteLoadingProgress = 0
                    do {
                        localAudioURL = try await RemoteMediaCache.shared.resolveMediaFileURL(
                            for: sourceAudioURL,
                            protectedURLs: protectedRemoteURLs,
                            onProgress: { prog in
                                Task { @MainActor [weak self] in
                                    guard let self, self.loadGeneration == generation else { return }
                                    self.remoteLoadingProgress = prog.fraction
                                    self.remoteLoadingStatus = prog.formattedStatus(prefix: "載入 \(sourceKindBadge)")
                                }
                            }
                        )
                    } catch {
                        guard self.loadGeneration == generation else { return }
                        if case RemoteClientError.cancelled = error {
                            self.isLoadingMedia = false
                            self.isSwitchingAudioFormat = false
                            self.remoteLoadingStatus = nil
                            self.remoteLoadingProgress = nil
                            return
                        }
                        if error is CancellationError {
                            self.isLoadingMedia = false
                            self.isSwitchingAudioFormat = false
                            self.remoteLoadingStatus = nil
                            self.remoteLoadingProgress = nil
                            return
                        }
                        // Offline resilience: if preferred quality isn't cached while Wi-Fi is off,
                        // automatically fall back to ANY locally cached audio variant of this track!
                        if let fallback = AudioSourceType.allCases.compactMap({ variant -> (AudioSourceType, URL)? in
                            guard let candidateURL = track.audioURLs[variant],
                                  let localHit = RemoteMediaCache.cachedMediaFileURLSync(for: candidateURL) else {
                                return nil
                            }
                            return (variant, localHit)
                        }).first {
                            self.activeAudioSource = fallback.0
                            localAudioURL = fallback.1
                        } else {
                            self.isLoadingMedia = false
                            self.isSwitchingAudioFormat = false
                            self.remoteLoadingStatus = nil
                            self.remoteLoadingProgress = nil
                            self.lastPlaybackError = "無法載入遠端音軌（請確認已連上 Wi-Fi，或先為此作品點擊「快取離線」）：\(error.localizedDescription)"
                            return
                        }
                    }
                }
            } else {
                localAudioURL = sourceAudioURL
            }
            guard self.loadGeneration == generation, !Task.isCancelled else { return }

            var localVideoURL: URL? = nil
            if let videoURL = activeVideo?.url {
                if videoURL.isRemoteASMRURL {
                    if let cached = RemoteMediaCache.cachedMediaFileURLSync(for: videoURL) {
                        localVideoURL = cached
                    } else {
                        self.remoteLoadingStatus = "載入字幕影片中…"
                        self.remoteLoadingProgress = 0
                        do {
                            localVideoURL = try await RemoteMediaCache.shared.resolveMediaFileURL(
                                for: videoURL,
                                protectedURLs: protectedRemoteURLs,
                                onProgress: { prog in
                                    Task { @MainActor [weak self] in
                                        guard let self, self.loadGeneration == generation else { return }
                                        self.remoteLoadingProgress = prog.fraction
                                        self.remoteLoadingStatus = prog.formattedStatus(prefix: "載入字幕影片")
                                    }
                                }
                            )
                        } catch {
                            guard self.loadGeneration == generation else { return }
                            if case RemoteClientError.cancelled = error { return }
                            if error is CancellationError { return }
                            // Video failed: gracefully continue audio-only and report error
                            self.isVideoModeEnabled = false
                            self.lastPlaybackError = "無法載入字幕影片（已切回純音訊）：\(error.localizedDescription)"
                            localVideoURL = nil
                        }
                    }
                } else {
                    localVideoURL = videoURL
                }
            }
            guard self.loadGeneration == generation, !Task.isCancelled else { return }

            self.remoteLoadingStatus = nil
            self.remoteLoadingProgress = nil
            self.currentRawAudioURL = localAudioURL

            // 1. Instant non-blocking ALAC lookup: if already cached use immediately; else start on localAudioURL now!
            let cachedAlac = await LosslessAlacCache.shared.cachedURLIfReady(for: localAudioURL)
            guard self.loadGeneration == generation, !Task.isCancelled else { return }

            let playableAudioURL = cachedAlac ?? localAudioURL
            let usingAlac = (cachedAlac != nil)

            // Only convert raw .flac -> ALAC in background when no heavy offline download is competing for memory/CPU
            if !usingAlac && localAudioURL.pathExtension.lowercased() == "flac" && RemoteCacheObserver.shared.downloadingWorkID == nil {
                await LosslessAlacCache.shared.prepareSingleTrackInBackground(for: localAudioURL)
            } else {
                await LosslessAlacCache.shared.cancelActiveConversion()
            }

            // 2. Measure exact constant start-time difference `delta = videoTime - audioTime` using 0..105s sequential prefix!
            var videoDelta: TimeInterval = 0
            if let videoURL = localVideoURL {
                videoDelta = await PrefixOffsetAligner.shared.computeOffset(
                    baseURL: localAudioURL,
                    targetURL: videoURL
                )
                guard self.loadGeneration == generation, !Task.isCancelled else { return }
            }

            // If switching between formats (e.g. MP3 <-> SEcut which differ by -6.45s or -8.35s!),
            // compute the exact syllable-level timestamp shift between oldAudio and newAudio!
            var formatShift: TimeInterval = 0
            if isFormatSwitch, let oldURL = previousAudioURLForFormatSwitch {
                let resolvedOldURL: URL? = oldURL.isRemoteASMRURL
                    ? RemoteMediaCache.cachedMediaFileURLSync(for: oldURL)
                    : oldURL
                if let resolvedOldURL {
                    formatShift = await PrefixOffsetAligner.shared.computeOffset(
                        baseURL: resolvedOldURL,
                        targetURL: localAudioURL
                    )
                    guard self.loadGeneration == generation, !Task.isCancelled else { return }
                }
            }

            // 3. Build single-clock AVMutableComposition with the exact measured videoDelta baked right into the timeline!
            let built = await Self.buildSingleClockItem(
                audioURL: playableAudioURL,
                videoURL: localVideoURL,
                videoOffsetSeconds: videoDelta
            )
            guard self.loadGeneration == generation, !Task.isCancelled else { return }

            self.isLoadingMedia = false
            self.isSwitchingAudioFormat = false
            self.activateAudioSession()

            // Preserve live playback timestamp + formatShift for seamless MP3 <-> FLAC <-> SEcut switching
            let baseStart: TimeInterval
            if !isTrackChange && isFormatSwitch && self.isPlaying && self.player.currentItem != nil {
                let live = self.currentPlaybackSeconds()
                baseStart = live > 0.05 ? live : startTime
            } else {
                baseStart = startTime
            }
            let effectiveDur = built.duration > 0 ? built.duration : track.duration
            let effectiveStart = min(max(0, baseStart + formatShift), max(effectiveDur - 0.1, 0))

            if built.duration > 0.5 && track.duration <= 0.5 {
                self.trackDurationObserver?(track.id, work.id, built.duration)
            }

            if let endObs = self.itemEndObserver {
                NotificationCenter.default.removeObserver(endObs)
                self.itemEndObserver = nil
            }

            self.isCurrentItemUsingAlacCache = usingAlac
            self.muxedVideoVariantID = built.didMuxVideo ? activeVideo?.id : nil
            self.currentVideoOffsetSeconds = built.didMuxVideo ? videoDelta : 0
            self.duration = effectiveDur
            self.currentTime = effectiveStart

            self.player.replaceCurrentItem(with: built.item)
            self.player.volume = 1.0

            self.itemEndObserver = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime,
                object: built.item,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.handleTrackDidFinish()
                }
            }

            let targetCM = CMTime(seconds: max(0, effectiveStart), preferredTimescale: 600)
            if effectiveStart > 0.05 {
                self.player.seek(to: targetCM, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
                    Task { @MainActor in
                        guard let self, self.loadGeneration == generation else { return }
                        self.finishItemActivation(shouldPlay: shouldPlay)
                        self.scheduleNextTrackPrefetchIfRemote(protectedURLs: protectedRemoteURLs)
                    }
                }
            } else {
                self.finishItemActivation(shouldPlay: shouldPlay)
                self.scheduleNextTrackPrefetchIfRemote(protectedURLs: protectedRemoteURLs)
            }
        }
    }

    private func scheduleNextTrackPrefetchIfRemote(protectedURLs: [URL]) {
        guard let work = currentWork, work.isRemote else { return }
        let nextIndex = currentTrackIndex + 1
        guard nextIndex < work.tracks.count else { return }
        let nextTrack = work.tracks[nextIndex]

        var urlsToPrefetch: [URL] = []
        if let resolvedNext = nextTrack.resolvedAudio(preferred: preferredAudioSource) {
            urlsToPrefetch.append(resolvedNext.url)
        }
        if isVideoModeEnabled, let nextVideo = resolveDefaultVideoVariant(for: nextTrack) {
            urlsToPrefetch.append(nextVideo.url)
        }
        guard !urlsToPrefetch.isEmpty else { return }

        Task {
            await RemoteMediaCache.shared.prefetchNextTrackInBackground(
                urls: urlsToPrefetch,
                protecting: protectedURLs
            )
        }
    }

    private struct BuiltPlayerItem {
        let item: AVPlayerItem
        let duration: TimeInterval
        let didMuxVideo: Bool
    }

    /// Combines the high-res audio track (`0 ... audioDur`) with the muted MP4 video shifted by `videoOffsetSeconds`
    /// (`videoTime = audioTime + videoOffsetSeconds`) into ONE single-clock `AVMutableComposition`!
    /// - If `videoOffsetSeconds > 0` (e.g. +9.55s MP4 intro or +16.03s SEcut): starts video at `videoOffsetSeconds` -> `at: .zero`.
    /// - If `videoOffsetSeconds < 0`: inserts video from `.zero` -> `at: abs(videoOffsetSeconds)`.
    private static func buildSingleClockItem(
        audioURL: URL,
        videoURL: URL?,
        videoOffsetSeconds: TimeInterval
    ) async -> BuiltPlayerItem {
        let isRawFlac = (audioURL.pathExtension.lowercased() == "flac")
        let audioAsset = AVURLAsset(url: audioURL, options: [AVURLAssetPreferPreciseDurationAndTimingKey: !isRawFlac])
        let audioDurationCM = (try? await audioAsset.load(.duration)) ?? .zero
        let audioDurationSecs = CMTimeGetSeconds(audioDurationCM).isFinite ? CMTimeGetSeconds(audioDurationCM) : 0

        guard let videoURL else {
            return BuiltPlayerItem(item: AVPlayerItem(asset: audioAsset), duration: audioDurationSecs, didMuxVideo: false)
        }

        let videoAsset = AVURLAsset(url: videoURL, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])

        do {
            let composition = AVMutableComposition()
            let audioTracks = try await audioAsset.loadTracks(withMediaType: .audio)
            let videoTracks = try await videoAsset.loadTracks(withMediaType: .video)
            let videoDurationCM = try await videoAsset.load(.duration)

            guard let sourceAudio = audioTracks.first,
                  let sourceVideo = videoTracks.first,
                  let compAudio = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid),
                  let compVideo = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                throw NSError(domain: "ASMRSleep.Composition", code: 1)
            }

            let audioRange = CMTimeRange(start: .zero, duration: audioDurationCM)
            try compAudio.insertTimeRange(audioRange, of: sourceAudio, at: .zero)

            let videoDurSecs = CMTimeGetSeconds(videoDurationCM).isFinite ? CMTimeGetSeconds(videoDurationCM) : 0

            if videoOffsetSeconds >= 0 {
                let startSec = min(videoOffsetSeconds, max(0, videoDurSecs - 0.1))
                let availableVideoSecs = max(0, videoDurSecs - startSec)
                let insertDurSecs = (audioDurationSecs > 0) ? min(availableVideoSecs, audioDurationSecs) : availableVideoSecs
                if insertDurSecs > 0.05 {
                    let vStart = CMTime(seconds: startSec, preferredTimescale: 600)
                    let vDur = CMTime(seconds: insertDurSecs, preferredTimescale: 600)
                    try compVideo.insertTimeRange(CMTimeRange(start: vStart, duration: vDur), of: sourceVideo, at: .zero)
                }
            } else {
                let delaySec = min(-videoOffsetSeconds, max(0, audioDurationSecs - 0.1))
                let availableAudioSecs = max(0, audioDurationSecs - delaySec)
                let insertDurSecs = (audioDurationSecs > 0) ? min(videoDurSecs, availableAudioSecs) : videoDurSecs
                if insertDurSecs > 0.05 {
                    let vAt = CMTime(seconds: delaySec, preferredTimescale: 600)
                    let vDur = CMTime(seconds: insertDurSecs, preferredTimescale: 600)
                    try compVideo.insertTimeRange(CMTimeRange(start: .zero, duration: vDur), of: sourceVideo, at: vAt)
                }
            }

            let transform = try await sourceVideo.load(.preferredTransform)
            compVideo.preferredTransform = transform

            let muxedItem = AVPlayerItem(asset: composition)
            muxedItem.audioTimePitchAlgorithm = .spectral
            return BuiltPlayerItem(item: muxedItem, duration: audioDurationSecs, didMuxVideo: true)
        } catch {
            return BuiltPlayerItem(item: AVPlayerItem(asset: audioAsset), duration: audioDurationSecs, didMuxVideo: false)
        }
    }

    private func finishItemActivation(shouldPlay: Bool) {
        if shouldPlay {
            player.play()
            isPlaying = true
        } else {
            player.pause()
            isPlaying = false
            nudgeVideoFrameIfNeeded()
        }
        updateNowPlayingMetadata()
    }

    private func handleTrackDidFinish() {
        if sleepTimerMode == .endOfTrack {
            clearSleepTimer()
            pause()
            return
        }
        nextTrack(userInitiated: false)
    }

    private func resolveDefaultVideoVariant(for track: TrackItem) -> VideoVariant? {
        guard !track.videoVariants.isEmpty else { return nil }
        if let preferredMatch = track.videoVariants.first(where: { $0.variantKey == preferredVideoVariantKey }) {
            return preferredMatch
        }
        return track.videoVariants.first
    }

    private func currentPlaybackSeconds() -> TimeInterval {
        guard player.currentItem != nil, !isLoadingMedia else {
            return currentTime
        }
        let secs = CMTimeGetSeconds(player.currentTime())
        if secs.isFinite && secs >= 0 {
            return secs
        }
        return currentTime
    }

    // MARK: - Periodic UI & Synced Subtitle Highlight Timer

    private func startSyncTimer() {
        syncTimerCancellable = Timer.publish(every: 0.15, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in
                guard let self, self.currentTrack != nil, self.player.currentItem != nil, !self.isLoadingMedia else { return }

                let secs = CMTimeGetSeconds(self.player.currentTime())
                if secs.isFinite && secs >= 0 && !self.isSeeking {
                    self.currentTime = secs
                    if self.isPlaying {
                        let now = CFAbsoluteTimeGetCurrent()
                        if now - self.lastProgressPersistTime >= 3.0 {
                            self.persistCurrentProgress(overridePosition: secs, syncNow: false)
                        }
                    }
                }

                if let itemDur = self.player.currentItem?.duration {
                    let durSecs = CMTimeGetSeconds(itemDur)
                    if durSecs.isFinite && durSecs > 0 && abs(durSecs - self.duration) > 0.5 {
                        self.duration = durSecs
                    }
                }

                // Update active synced subtitle cue highlight (.vtt / .srt / .lrc)
                if self.isSubtitleModeEnabled && !self.subtitleCues.isEmpty && secs.isFinite {
                    let newCueID: Int?
                    if let idx = SubtitleParser.activeCueIndex(in: self.subtitleCues, at: secs) {
                        newCueID = self.subtitleCues[idx].id
                    } else {
                        newCueID = nil
                    }
                    if self.activeCueID != newCueID {
                        self.activeCueID = newCueID
                    }
                }
            }
    }

    // MARK: - Background Audio Survival (Apple QA1668: Detach Layer Only, Never Black Out Video!)

    private func configureAudioSession() {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [])
        } catch {
            // Best effort
        }
    }

    private func activateAudioSession() {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [])
            try session.setActive(true)
        } catch {
            // Best effort
        }
    }

    private func observeLifecycleAndAudioNotifications() {
        let nc = NotificationCenter.default

        nc.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                // Immediately flush exact playback timestamp before user can swipe-kill the app in App Switcher!
                self?.persistCurrentProgress(syncNow: true)
            }
        }

        nc.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                // Detach AVPlayerLayer (via isAppInBackground = true) so iOS keeps background audio playing
                // WITHOUT disabling AVPlayerItem video tracks!
                self?.isAppInBackground = true
                self?.persistCurrentProgress(syncNow: true)
            }
        }

        nc.addObserver(
            forName: UIApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.persistCurrentProgress(syncNow: true)
            }
        }

        nc.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.isAppInBackground = false
                self.nudgeVideoFrameIfNeeded()
            }
        }

        nc.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if self.isAppInBackground {
                    self.isAppInBackground = false
                }
                if self.isVideoModeEnabled && !self.isPlaying {
                    self.nudgeVideoFrameIfNeeded()
                }
            }
        }

        nc.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let info = notification.userInfo,
                  let typeRaw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else {
                return
            }
            Task { @MainActor in
                guard let self else { return }
                switch type {
                case .began:
                    self.pause()
                case .ended:
                    if let optsRaw = info[AVAudioSessionInterruptionOptionKey] as? UInt {
                        let opts = AVAudioSession.InterruptionOptions(rawValue: optsRaw)
                        if opts.contains(.shouldResume) {
                            self.resume()
                        }
                    }
                @unknown default:
                    break
                }
            }
        }

        nc.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let info = notification.userInfo,
                  let reasonRaw = info[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  let reason = AVAudioSession.RouteChangeReason(rawValue: reasonRaw) else {
                return
            }
            if reason == .oldDeviceUnavailable {
                Task { @MainActor in
                    self?.pause()
                }
            }
        }
    }

    // MARK: - Lock Screen & Control Center

    private func configureRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()

        center.playCommand.isEnabled = true
        center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.resume() }
            return .success
        }

        center.pauseCommand.isEnabled = true
        center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.pause() }
            return .success
        }

        center.togglePlayPauseCommand.isEnabled = true
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.togglePlayPause() }
            return .success
        }

        center.nextTrackCommand.isEnabled = true
        center.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.nextTrack(userInitiated: true) }
            return .success
        }

        center.previousTrackCommand.isEnabled = true
        center.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.previousTrack() }
            return .success
        }

        center.changePlaybackPositionCommand.isEnabled = true
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let posEvent = event as? MPChangePlaybackPositionCommandEvent else {
                return .commandFailed
            }
            Task { @MainActor in self?.seek(to: posEvent.positionTime) }
            return .success
        }
    }

    private func updateNowPlayingMetadata() {
        guard let work = currentWork, let track = currentTrack else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }

        var info: [String: Any] = [
            MPMediaItemPropertyTitle: track.title,
            MPMediaItemPropertyArtist: work.circleName,
            MPMediaItemPropertyAlbumTitle: work.title,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTime,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0
        ]

        if let coverURL = work.coverImageURL {
            let resolvedCoverPath: String? = coverURL.isRemoteASMRURL
                ? RemoteMediaCache.cachedCoverFileURLSync(for: coverURL)?.path
                : coverURL.path
            if let path = resolvedCoverPath {
                if cachedArtworkPath != path {
                    cachedArtworkPath = path
                    cachedArtworkImage = UIImage(contentsOfFile: path)
                }
                if let img = cachedArtworkImage {
                    let artwork = MPMediaItemArtwork(boundsSize: img.size) { _ in img }
                    info[MPMediaItemPropertyArtwork] = artwork
                }
            }
        }

        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func updateNowPlayingPlaybackState() {
        guard var info = MPNowPlayingInfoCenter.default().nowPlayingInfo else {
            updateNowPlayingMetadata()
            return
        }
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = currentTime
        info[MPMediaItemPropertyPlaybackDuration] = duration
        info[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? 1.0 : 0.0
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
}
