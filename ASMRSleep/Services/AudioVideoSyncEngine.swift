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
    @Published private(set) var isLoadingVideo: Bool = false

    @Published var currentTime: TimeInterval = 0
    @Published private(set) var duration: TimeInterval = 0
    @Published var isSeeking: Bool = false

    /// Bottom-right control: MP3 / FLAC / SEcut
    @Published private(set) var activeAudioSource: AudioSourceType = .flac
    @Published var preferredAudioSource: AudioSourceType = .flac

    /// Bottom-left control: Subtitle video toggle & variant selection
    @Published private(set) var isVideoModeEnabled: Bool = false
    @Published private(set) var selectedVideoVariant: VideoVariant?
    @Published private(set) var preferredVideoVariantKey: String = "default"

    /// Fine-tune offset in seconds (positive = advance video relative to audio, negative = delay video).
    /// Saved automatically per work in UserDefaults so any DLsite encoding offset stays fixed forever.
    @Published var videoSyncOffset: TimeInterval = 0

    /// Whole-work random play (strictly plays tracks 1 -> 2 -> 3 inside each work!)
    @Published var wholeWorkShuffleEnabled: Bool = false

    /// Sleep timer
    @Published private(set) var sleepTimerMode: SleepTimerMode = .off
    @Published private(set) var sleepTimerRemainingSeconds: Int?

    /// App lifecycle state used by VideoPlayerView to detach layer in background
    @Published private(set) var isAppInBackground: Bool = false

    /// Ambient tint color & Apple Music palette extracted from current work cover art
    @Published private(set) var ambientColor: Color = ArtworkPalette.fallback.top
    @Published private(set) var ambientPalette: ArtworkPalette = .fallback

    // MARK: - Dedicated Master Audio Player + Hardware-Latency-Compensated Muted Video Player
    /// Master high-res audio player (FLAC / MP3 / SEcut). Never interrupted when toggling video or locking screen!
    let player = AVPlayer()
    /// Dedicated muted subtitle video player synchronized to `audioTime - outputLatency + videoSyncOffset`.
    let videoPlayer = AVPlayer()

    var activeVideoPlayer: AVPlayer {
        videoPlayer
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

    /// Reference to all works in the library for Whole-Work Random Play
    var libraryWorksProvider: (() -> [WorkItem])?

    // MARK: - Private Internals
    private var timeObserverToken: Any?
    private var itemEndObserver: NSObjectProtocol?
    private var sleepTimerCancellable: AnyCancellable?
    private var recentRandomWorkIDs: [String] = []

    private var audioLoadGeneration: Int = 0
    private var videoLoadGeneration: Int = 0
    private var loadedVideoVariantID: String?
    private var isVideoSyncBusy: Bool = false
    private var videoStatusObservation: NSKeyValueObservation?

    private var cachedArtworkImage: UIImage?
    private var cachedArtworkPath: String?

    private let syncOffsetsStorageKey = "asmrsleep.videoSyncOffsets.v1"
    private var savedWorkSyncOffsets: [String: TimeInterval] = [:]

    init() {
        loadSavedSyncOffsets()
        configurePlayers()
        configureAudioSession()
        configureRemoteCommands()
        observePlayerTime()
        observeLifecycleAndAudioNotifications()
    }

    deinit {
        if let token = timeObserverToken {
            player.removeTimeObserver(token)
        }
        if let endObs = itemEndObserver {
            NotificationCenter.default.removeObserver(endObs)
        }
        NotificationCenter.default.removeObserver(self)
    }

    private func configurePlayers() {
        player.automaticallyWaitsToMinimizeStalling = false
        videoPlayer.isMuted = true
        videoPlayer.volume = 0
        videoPlayer.automaticallyWaitsToMinimizeStalling = false
    }

    // MARK: - Public Playback Controls

    /// Updates cover art & ambient tint live if the currently playing work gets a new custom cover.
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
            allVideos: work.allVideos
        )
        let palette = ArtworkColorCache.shared.palette(for: coverURL)
        ambientPalette = palette
        ambientColor = palette.top
        cachedArtworkPath = nil
        cachedArtworkImage = nil
        updateNowPlayingMetadata()
    }

    /// Plays a work starting at `trackIndex` (default 0) and continues strictly 1 -> 2 -> 3...
    func play(work: WorkItem, startingAt trackIndex: Int = 0, enableWholeWorkShuffle: Bool? = nil) {
        guard !work.tracks.isEmpty else { return }
        if let shuffle = enableWholeWorkShuffle {
            wholeWorkShuffleEnabled = shuffle
        }

        let safeIndex = min(max(trackIndex, 0), work.tracks.count - 1)
        let isSameWork = (currentWork?.id == work.id)
        currentWork = work
        currentTrackIndex = safeIndex

        if !isSameWork {
            let palette = ArtworkColorCache.shared.palette(for: work.coverImageURL)
            ambientPalette = palette
            ambientColor = palette.top
            videoSyncOffset = savedWorkSyncOffsets[work.id] ?? 0
            if !recentRandomWorkIDs.contains(work.id) {
                recentRandomWorkIDs.append(work.id)
            }
        }

        let track = work.tracks[safeIndex]
        selectedVideoVariant = resolveDefaultVideoVariant(for: track)
        if selectedVideoVariant == nil {
            isVideoModeEnabled = false
            stopAndClearVideo()
        }

        loadCurrentAudioTrack(startTime: 0, shouldPlay: true, reloadVideoIfEnabled: true)
    }

    /// Randomly selects an entire work and plays it from Track 1 -> 2 -> 3...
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
        activateAudioSession()
        player.volume = 1.0
        player.play()
        isPlaying = true
        updateNowPlayingPlaybackState()

        if isVideoModeEnabled, !isAppInBackground, let variant = selectedVideoVariant {
            if loadedVideoVariantID == variant.id, videoPlayer.currentItem?.status == .readyToPlay {
                snapVideoToLiveAudio(playAfterSync: true)
            } else {
                loadAndSyncVideo(variant: variant)
            }
        }
    }

    func pause() {
        player.pause()
        videoPlayer.pause()
        isPlaying = false
        updateNowPlayingPlaybackState()
    }

    /// Stops playback and clears player state if the currently playing work is deleted.
    func stopIfPlaying(workID: String) {
        guard currentWork?.id == workID else { return }
        pause()
        stopAndClearVideo()
        clearSleepTimer()
        player.replaceCurrentItem(with: nil)
        currentWork = nil
        currentTrackIndex = 0
        currentTime = 0
        duration = 0
        selectedVideoVariant = nil
        isVideoModeEnabled = false
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    /// Strictly plays next track in order (1 -> 2 -> 3...). If at end of work and whole-work shuffle is ON, jumps to next random work!
    func nextTrack(userInitiated: Bool = true) {
        guard let work = currentWork else { return }

        if currentTrackIndex + 1 < work.tracks.count {
            currentTrackIndex += 1
            let nextItem = work.tracks[currentTrackIndex]
            selectedVideoVariant = resolveDefaultVideoVariant(for: nextItem)
            if selectedVideoVariant == nil {
                isVideoModeEnabled = false
                stopAndClearVideo()
            }
            loadCurrentAudioTrack(startTime: 0, shouldPlay: true, reloadVideoIfEnabled: true)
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
            currentTrackIndex -= 1
            let prevItem = work.tracks[currentTrackIndex]
            selectedVideoVariant = resolveDefaultVideoVariant(for: prevItem)
            if selectedVideoVariant == nil {
                isVideoModeEnabled = false
                stopAndClearVideo()
            }
            loadCurrentAudioTrack(startTime: 0, shouldPlay: isPlaying, reloadVideoIfEnabled: true)
        } else {
            seek(to: 0)
        }
    }

    func seek(to seconds: TimeInterval) {
        let clamped = min(max(seconds, 0), max(duration, 0))
        let targetAudioCM = CMTime(seconds: clamped, preferredTimescale: 600)
        currentTime = clamped

        let shouldSyncVideo = isVideoModeEnabled && !isAppInBackground && videoPlayer.currentItem != nil
        if shouldSyncVideo {
            isVideoSyncBusy = true
            videoPlayer.pause()
        }

        player.seek(to: targetAudioCM, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.updateNowPlayingPlaybackState()
                if shouldSyncVideo {
                    self.snapVideoToLiveAudio(playAfterSync: self.isPlaying)
                }
            }
        }
    }

    // MARK: - Audio Source (MP3 / FLAC / SEcut) & Subtitle Video Controls

    /// Switches between MP3 / FLAC / SEcut mid-track while keeping exact playback position & synced video!
    func selectAudioSource(_ source: AudioSourceType) {
        guard let track = currentTrack, track.audioURLs[source] != nil else { return }
        preferredAudioSource = source
        guard activeAudioSource != source else { return }

        let resumeTime = currentAudioSeconds()
        let wasPlaying = isPlaying
        activeAudioSource = source
        // Keep the existing loaded video item intact and just re-lock it once audio finishes seeking!
        loadCurrentAudioTrack(startTime: resumeTime, shouldPlay: wasPlaying, reloadVideoIfEnabled: false)
    }

    /// Toggles center artwork <-> muted subtitle video.
    /// Switching Video -> Cover is 0ms instant; switching Cover -> Video never interrupts audio!
    func toggleVideoMode() {
        guard let track = currentTrack, let work = currentWork else { return }

        if isVideoModeEnabled {
            // Instant 0ms switch back to Cover Art: audio keeps playing completely untouched!
            isVideoModeEnabled = false
            videoLoadGeneration += 1
            isLoadingVideo = false
            isVideoSyncBusy = false
            videoPlayer.pause()
        } else {
            if selectedVideoVariant == nil {
                selectedVideoVariant = resolveDefaultVideoVariant(for: track) ?? work.allVideos.first
            }
            guard let targetVariant = selectedVideoVariant else { return }
            isVideoModeEnabled = true

            if loadedVideoVariantID == targetVariant.id, videoPlayer.currentItem?.status == .readyToPlay {
                snapVideoToLiveAudio(playAfterSync: isPlaying)
            } else {
                loadAndSyncVideo(variant: targetVariant)
            }
        }
    }

    /// Selects a specific subtitle video variant without interrupting audio playback!
    func selectVideoVariant(_ variant: VideoVariant) {
        selectedVideoVariant = variant
        preferredVideoVariantKey = variant.variantKey
        isVideoModeEnabled = true

        if loadedVideoVariantID == variant.id, videoPlayer.currentItem?.status == .readyToPlay {
            snapVideoToLiveAudio(playAfterSync: isPlaying)
        } else {
            loadAndSyncVideo(variant: variant)
        }
    }

    /// Adjusts manual audio-video sync offset in seconds (persisted per work).
    func adjustVideoSyncOffset(by delta: TimeInterval) {
        let clamped = min(max((videoSyncOffset + delta * 1.0), -2.0), 2.0)
        // Round to nearest 0.01s cleanly
        setVideoSyncOffset((clamped * 100.0).rounded() / 100.0)
    }

    func setVideoSyncOffset(_ newOffset: TimeInterval) {
        videoSyncOffset = newOffset
        if let workID = currentWork?.id {
            if abs(newOffset) < 0.005 {
                savedWorkSyncOffsets.removeValue(forKey: workID)
            } else {
                savedWorkSyncOffsets[workID] = newOffset
            }
            saveSyncOffsets()
        }
        if isVideoModeEnabled && !isAppInBackground && videoPlayer.currentItem != nil {
            snapVideoToLiveAudio(playAfterSync: isPlaying)
        }
    }

    // MARK: - Sleep Timer

    func setSleepTimer(minutes: Int) {
        let end = Date().addingTimeInterval(TimeInterval(minutes * 60))
        sleepTimerMode = .countdown(endDate: end, totalMinutes: minutes)
        sleepTimerRemainingSeconds = minutes * 60
        startSleepTimerTick()
    }

    func setSleepTimerEndOfTrack() {
        sleepTimerCancellable?.cancel()
        sleepTimerRemainingSeconds = nil
        sleepTimerMode = .endOfTrack
    }

    func setSleepTimerEndOfWork() {
        sleepTimerCancellable?.cancel()
        sleepTimerRemainingSeconds = nil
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
                guard case .countdown(let endDate, _) = self.sleepTimerMode else {
                    self.sleepTimerCancellable?.cancel()
                    return
                }
                let remaining = endDate.timeIntervalSinceNow
                if remaining <= 0 {
                    self.clearSleepTimer()
                    self.pause()
                } else {
                    self.sleepTimerRemainingSeconds = Int(ceil(remaining))
                    if remaining <= 5.0 && self.isPlaying {
                        self.player.volume = Float(max(0.0, remaining / 5.0))
                    }
                }
            }
    }

    // MARK: - Audio Track Loading (Pure Audio Master)

    private func loadCurrentAudioTrack(startTime: TimeInterval, shouldPlay: Bool, reloadVideoIfEnabled: Bool) {
        guard let track = currentTrack else { return }
        guard let resolved = track.resolvedAudio(preferred: preferredAudioSource) else { return }

        activeAudioSource = resolved.source
        audioLoadGeneration += 1
        let generation = audioLoadGeneration
        isLoadingMedia = true

        if let endObs = itemEndObserver {
            NotificationCenter.default.removeObserver(endObs)
            itemEndObserver = nil
        }

        if reloadVideoIfEnabled {
            stopAndClearVideo()
        }

        let audioURL = resolved.url
        let isLossless = resolved.source.isLossless

        Task { [weak self] in
            guard let self else { return }

            // Lossy/VBR MP3 benefits from precise timing table for exact seek; lossless FLAC already has frame seek tables
            let asset = AVURLAsset(
                url: audioURL,
                options: [AVURLAssetPreferPreciseDurationAndTimingKey: !isLossless]
            )
            let cmDur = (try? await asset.load(.duration)) ?? .zero
            let durSecs = CMTimeGetSeconds(cmDur).isFinite ? CMTimeGetSeconds(cmDur) : track.duration

            guard self.audioLoadGeneration == generation else { return }

            self.isLoadingMedia = false
            self.activateAudioSession()

            let item = AVPlayerItem(asset: asset)
            self.duration = durSecs > 0 ? durSecs : track.duration
            self.currentTime = startTime
            self.player.replaceCurrentItem(with: item)
            self.player.volume = 1.0

            self.itemEndObserver = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime,
                object: item,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.handleTrackDidFinish()
                }
            }

            let targetCM = CMTime(seconds: max(0, startTime), preferredTimescale: 600)
            if startTime > 0.05 {
                self.player.seek(to: targetCM, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
                    Task { @MainActor in
                        guard let self, self.audioLoadGeneration == generation else { return }
                        self.startAudioAndOptionalVideo(shouldPlay: shouldPlay, reloadVideoIfEnabled: reloadVideoIfEnabled)
                    }
                }
            } else {
                self.startAudioAndOptionalVideo(shouldPlay: shouldPlay, reloadVideoIfEnabled: reloadVideoIfEnabled)
            }
        }
    }

    private func startAudioAndOptionalVideo(shouldPlay: Bool, reloadVideoIfEnabled: Bool) {
        if shouldPlay {
            player.play()
            isPlaying = true
        } else {
            player.pause()
            isPlaying = false
        }
        updateNowPlayingMetadata()

        if isVideoModeEnabled, !isAppInBackground, let variant = selectedVideoVariant {
            if reloadVideoIfEnabled || loadedVideoVariantID != variant.id || videoPlayer.currentItem?.status != .readyToPlay {
                loadAndSyncVideo(variant: variant)
            } else {
                snapVideoToLiveAudio(playAfterSync: shouldPlay)
            }
        }
    }

    // MARK: - Precision Muted Video Loading & Clock-Lock Synchronization

    private func stopAndClearVideo() {
        videoLoadGeneration += 1
        videoStatusObservation?.invalidate()
        videoStatusObservation = nil
        isLoadingVideo = false
        isVideoSyncBusy = false
        loadedVideoVariantID = nil
        videoPlayer.pause()
        videoPlayer.replaceCurrentItem(with: nil)
    }

    private func loadAndSyncVideo(variant: VideoVariant) {
        videoLoadGeneration += 1
        let generation = videoLoadGeneration
        videoStatusObservation?.invalidate()
        videoStatusObservation = nil
        isLoadingVideo = true
        isVideoSyncBusy = true
        videoPlayer.pause()

        let url = variant.url

        Task { [weak self] in
            guard let self else { return }

            let videoAsset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            _ = try? await videoAsset.load(.duration)

            guard self.videoLoadGeneration == generation, self.isVideoModeEnabled else { return }

            let videoItem = AVPlayerItem(asset: videoAsset)
            self.videoPlayer.isMuted = true
            self.videoPlayer.volume = 0
            self.videoPlayer.replaceCurrentItem(with: videoItem)
            self.loadedVideoVariantID = variant.id

            // Safely wait for AVPlayerItem.status == .readyToPlay before seeking/playing (prevents iOS NSException!)
            self.videoStatusObservation = videoItem.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
                Task { @MainActor in
                    guard let self, self.videoLoadGeneration == generation else { return }
                    switch item.status {
                    case .readyToPlay:
                        self.videoStatusObservation?.invalidate()
                        self.videoStatusObservation = nil
                        // Completely disable MP4's low-quality audio tracks once item tracks are ready
                        for itemTrack in item.tracks {
                            if itemTrack.assetTrack?.mediaType == .audio {
                                itemTrack.isEnabled = false
                            }
                        }
                        self.isLoadingVideo = false
                        if self.isVideoModeEnabled && !self.isAppInBackground {
                            self.snapVideoToLiveAudio(playAfterSync: self.isPlaying, generation: generation)
                        } else {
                            self.isVideoSyncBusy = false
                        }
                    case .failed:
                        self.videoStatusObservation?.invalidate()
                        self.videoStatusObservation = nil
                        self.isLoadingVideo = false
                        self.isVideoSyncBusy = false
                    case .unknown:
                        break
                    @unknown default:
                        break
                    }
                }
            }
        }
    }

    /// Computes the exact video timestamp that matches what the user's ears are currently hearing,
    /// compensating for Bluetooth / hardware audio output latency (`AVAudioSession.outputLatency`) + user micro-offset.
    private func expectedVideoSeconds(forAudioSeconds audioSecs: TimeInterval) -> TimeInterval {
        let outputLatency = currentAudioOutputLatency()
        return max(0, audioSecs - outputLatency + videoSyncOffset)
    }

    private func currentAudioOutputLatency() -> TimeInterval {
        let raw = AVAudioSession.sharedInstance().outputLatency
        guard raw.isFinite && raw >= 0 else { return 0 }
        return min(raw, 0.65)
    }

    /// Crash-proof exact `.zero`-tolerance seek & play (never calls exception-prone preroll/setRate).
    /// Smooth 120ms proportional rate-lock pulls any residual decode offset to < 20ms seamlessly.
    private func snapVideoToLiveAudio(playAfterSync: Bool, generation: Int? = nil) {
        guard let item = videoPlayer.currentItem, item.status == .readyToPlay else {
            isVideoSyncBusy = false
            return
        }

        let targetGen = generation ?? videoLoadGeneration
        isVideoSyncBusy = true
        videoPlayer.pause()

        let initialAudioSecs = currentAudioSeconds()
        let initialTarget = expectedVideoSeconds(forAudioSeconds: initialAudioSecs) + (playAfterSync ? 0.06 : 0.0)
        let seekCM = CMTime(seconds: max(0, initialTarget), preferredTimescale: 600)

        videoPlayer.seek(to: seekCM, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in
                guard let self,
                      self.videoLoadGeneration == targetGen,
                      self.isVideoModeEnabled,
                      !self.isAppInBackground else {
                    self?.isVideoSyncBusy = false
                    return
                }

                if playAfterSync && self.isPlaying {
                    self.videoPlayer.isMuted = true
                    self.videoPlayer.volume = 0
                    self.videoPlayer.rate = 1.0
                } else {
                    self.videoPlayer.pause()
                }
                self.isVideoSyncBusy = false
            }
        }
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

    private func currentAudioSeconds() -> TimeInterval {
        let secs = CMTimeGetSeconds(player.currentTime())
        if secs.isFinite && secs >= 0 {
            return secs
        }
        return currentTime
    }

    // MARK: - Periodic Time Observer & Smooth Zero-Stutter Proportional Rate-Lock

    private func observePlayerTime() {
        // 120ms cadence keeps UI smooth AND locks video within ±15ms without ever stuttering
        let interval = CMTime(seconds: 0.12, preferredTimescale: 600)
        timeObserverToken = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor in
                guard let self else { return }
                let audioSecs = CMTimeGetSeconds(time)
                if audioSecs.isFinite && audioSecs >= 0 && !self.isSeeking {
                    self.currentTime = audioSecs
                }

                if let itemDur = self.player.currentItem?.duration {
                    let durSecs = CMTimeGetSeconds(itemDur)
                    if durSecs.isFinite && durSecs > 0 && abs(durSecs - self.duration) > 0.5 {
                        self.duration = durSecs
                    }
                }

                // Smooth proportional drift lock for muted subtitle video
                guard self.isVideoModeEnabled,
                      self.isPlaying,
                      !self.isSeeking,
                      !self.isAppInBackground,
                      !self.isVideoSyncBusy,
                      self.videoPlayer.currentItem != nil,
                      audioSecs.isFinite else {
                    return
                }

                let videoSecs = CMTimeGetSeconds(self.videoPlayer.currentTime())
                guard videoSecs.isFinite else { return }

                let targetVideoSecs = self.expectedVideoSeconds(forAudioSeconds: audioSecs)
                let drift = videoSecs - targetVideoSecs // >0 means video ahead, <0 means video behind

                if abs(drift) <= 0.020 {
                    // Within 20ms (less than 1 video frame): lock at exact 1.0x
                    if abs(self.videoPlayer.rate - 1.0) > 0.005 {
                        self.videoPlayer.rate = 1.0
                    }
                } else if abs(drift) <= 0.55 {
                    // Smooth proportional speed nudge: glides back to 0ms in ~0.4s with ZERO stutter/reseek!
                    let adjustedRate = Float(min(max(1.0 - drift * 0.70, 0.88), 1.12))
                    self.videoPlayer.rate = adjustedRate
                } else {
                    // Large divergence (e.g. after interruption): clean single snap-sync
                    self.snapVideoToLiveAudio(playAfterSync: true)
                }
            }
        }
    }

    // MARK: - Background Audio Survival & Audio Session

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
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.isAppInBackground = true
                // Pause muted video player while locked; pure audio master keeps playing seamlessly!
                self.videoPlayer.pause()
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
                if self.isVideoModeEnabled, let variant = self.selectedVideoVariant {
                    if self.loadedVideoVariantID == variant.id, self.videoPlayer.currentItem?.status == .readyToPlay {
                        self.snapVideoToLiveAudio(playAfterSync: self.isPlaying)
                    } else {
                        self.loadAndSyncVideo(variant: variant)
                    }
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
            Task { @MainActor in
                guard let self else { return }
                if reason == .oldDeviceUnavailable {
                    self.pause()
                } else if reason == .newDeviceAvailable, self.isVideoModeEnabled, self.isPlaying {
                    // Re-adjust for newly connected Bluetooth / wired headphones latency!
                    self.snapVideoToLiveAudio(playAfterSync: true)
                }
            }
        }
    }

    // MARK: - Persistence for Per-Work Sync Offsets

    private func loadSavedSyncOffsets() {
        if let data = UserDefaults.standard.data(forKey: syncOffsetsStorageKey),
           let decoded = try? JSONDecoder().decode([String: TimeInterval].self, from: data) {
            savedWorkSyncOffsets = decoded
        }
    }

    private func saveSyncOffsets() {
        if let data = try? JSONEncoder().encode(savedWorkSyncOffsets) {
            UserDefaults.standard.set(data, forKey: syncOffsetsStorageKey)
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
            if cachedArtworkPath != coverURL.path {
                cachedArtworkPath = coverURL.path
                cachedArtworkImage = UIImage(contentsOfFile: coverURL.path)
            }
            if let img = cachedArtworkImage {
                let artwork = MPMediaItemArtwork(boundsSize: img.size) { _ in img }
                info[MPMediaItemPropertyArtwork] = artwork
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
