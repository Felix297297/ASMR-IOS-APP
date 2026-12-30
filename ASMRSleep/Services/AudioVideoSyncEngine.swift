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
    @Published private(set) var isUsingFallbackDualSync: Bool = false

    /// Whole-work random play (strictly plays tracks 1 -> 2 -> 3 inside each work!)
    @Published var wholeWorkShuffleEnabled: Bool = false

    /// Sleep timer
    @Published private(set) var sleepTimerMode: SleepTimerMode = .off
    @Published private(set) var sleepTimerRemainingSeconds: Int?

    /// App lifecycle state used by VideoPlayerView to detach layer in background so audio never pauses
    @Published private(set) var isAppInBackground: Bool = false

    /// Ambient tint color & Apple Music palette extracted from current work cover art
    @Published private(set) var ambientColor: Color = ArtworkPalette.fallback.top
    @Published private(set) var ambientPalette: ArtworkPalette = .fallback

    // MARK: - Players
    let player = AVPlayer()
    private(set) var fallbackVideoPlayer: AVPlayer?

    var activeVideoPlayer: AVPlayer {
        if isUsingFallbackDualSync, let fb = fallbackVideoPlayer {
            return fb
        }
        return player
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
    private var loadGeneration: Int = 0
    private var loadedVideoVariantID: String?
    private var cachedArtworkImage: UIImage?
    private var cachedArtworkPath: String?

    init() {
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
            if !recentRandomWorkIDs.contains(work.id) {
                recentRandomWorkIDs.append(work.id)
            }
        }

        // Auto-select matching video variant for this track based on user's preferred language/variant
        let track = work.tracks[safeIndex]
        selectedVideoVariant = resolveDefaultVideoVariant(for: track)

        // If the new track has no matched video, turn off video mode gracefully
        if selectedVideoVariant == nil {
            isVideoModeEnabled = false
        }

        loadCurrentTrack(startTime: 0, shouldPlay: true)
    }

    /// Randomly selects an entire work and plays it from Track 1 -> 2 -> 3...
    func playRandomWork(from works: [WorkItem]) {
        guard !works.isEmpty else { return }
        wholeWorkShuffleEnabled = true

        // Filter out already played works in this cycle if possible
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
        if isUsingFallbackDualSync, isVideoModeEnabled, !isAppInBackground, let fb = fallbackVideoPlayer {
            fb.seek(to: player.currentTime(), toleranceBefore: .zero, toleranceAfter: .zero)
            fb.play()
        }
        isPlaying = true
        updateNowPlayingPlaybackState()
    }

    func pause() {
        player.pause()
        fallbackVideoPlayer?.pause()
        isPlaying = false
        updateNowPlayingPlaybackState()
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
            }
            loadCurrentTrack(startTime: 0, shouldPlay: true)
        } else {
            // Reached end of work
            if !userInitiated && sleepTimerMode == .endOfWork {
                clearSleepTimer()
                pause()
                return
            }

            if wholeWorkShuffleEnabled, let allWorks = libraryWorksProvider?(), !allWorks.isEmpty {
                playRandomWork(from: allWorks)
            } else if userInitiated {
                // If user manually taps Next on the last track, restart track 1 paused or playing cleanly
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
            }
            loadCurrentTrack(startTime: 0, shouldPlay: isPlaying)
        } else {
            seek(to: 0)
        }
    }

    func seek(to seconds: TimeInterval) {
        let clamped = min(max(seconds, 0), max(duration, 0))
        let targetCMTime = CMTime(seconds: clamped, preferredTimescale: 600)
        currentTime = clamped

        player.seek(to: targetCMTime, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in
                self?.updateNowPlayingPlaybackState()
            }
        }

        if isUsingFallbackDualSync, let fb = fallbackVideoPlayer {
            fb.seek(to: targetCMTime, toleranceBefore: .zero, toleranceAfter: .zero)
        }
    }

    // MARK: - Audio Source (MP3 / FLAC / SEcut) & Subtitle Video Controls

    /// Switches between MP3 / FLAC / SEcut mid-track while keeping exact playback timestamp & video sync!
    func selectAudioSource(_ source: AudioSourceType) {
        guard let track = currentTrack, track.audioURLs[source] != nil else { return }
        preferredAudioSource = source
        guard activeAudioSource != source else { return }

        let resumeTime = currentPlaybackSeconds()
        let wasPlaying = isPlaying
        activeAudioSource = source
        loadCurrentTrack(startTime: resumeTime, shouldPlay: wasPlaying)
    }

    /// Toggles center artwork <-> muted subtitle video synchronized with current FLAC/MP3 audio.
    /// Switching Video -> Cover (and back to the same video) is instantaneous (0ms) with zero audio interruption!
    func toggleVideoMode() {
        guard let track = currentTrack, let work = currentWork else { return }

        if isVideoModeEnabled {
            // Instant switch back to Cover Art: keep audio playing uninterrupted, just disable video track!
            isVideoModeEnabled = false
            if let item = player.currentItem {
                setVideoTracksEnabled(false, on: item)
            }
            fallbackVideoPlayer?.pause()
        } else {
            // Ensure we have a video variant selected (track's matched video, or first work video)
            if selectedVideoVariant == nil {
                selectedVideoVariant = resolveDefaultVideoVariant(for: track) ?? work.allVideos.first
            }
            guard let targetVariant = selectedVideoVariant else { return }

            // Fast path: if this exact video variant is ALREADY muxed/loaded in the current item,
            // re-enable instantaneously with zero reload!
            if loadedVideoVariantID == targetVariant.id, let item = player.currentItem {
                isVideoModeEnabled = true
                if !isAppInBackground {
                    setVideoTracksEnabled(true, on: item)
                    if isUsingFallbackDualSync, let fb = fallbackVideoPlayer {
                        fb.seek(to: player.currentTime(), toleranceBefore: .zero, toleranceAfter: .zero)
                        if isPlaying {
                            fb.play()
                        }
                    }
                }
                return
            }

            // First time enabling video for this track/variant: mux muted MP4 video + current audio
            let resumeTime = currentPlaybackSeconds()
            let wasPlaying = isPlaying
            isVideoModeEnabled = true
            loadCurrentTrack(startTime: resumeTime, shouldPlay: wasPlaying)
        }
    }

    /// Selects a specific subtitle video variant (triggered via long-press on Video button)
    func selectVideoVariant(_ variant: VideoVariant) {
        selectedVideoVariant = variant
        preferredVideoVariantKey = variant.variantKey

        // Fast path if already loaded in current item
        if loadedVideoVariantID == variant.id, let item = player.currentItem {
            isVideoModeEnabled = true
            if !isAppInBackground {
                setVideoTracksEnabled(true, on: item)
                if isUsingFallbackDualSync, let fb = fallbackVideoPlayer {
                    fb.seek(to: player.currentTime(), toleranceBefore: .zero, toleranceAfter: .zero)
                    if isPlaying {
                        fb.play()
                    }
                }
            }
            return
        }

        let resumeTime = currentPlaybackSeconds()
        let wasPlaying = isPlaying
        isVideoModeEnabled = true
        loadCurrentTrack(startTime: resumeTime, shouldPlay: wasPlaying)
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
                    // Gentle 5-second sleep fade-out
                    if remaining <= 5.0 && self.isPlaying {
                        self.player.volume = Float(max(0.0, remaining / 5.0))
                    }
                }
            }
    }

    // MARK: - Sample-Accurate Audio + Muted Video Muxing Engine

    private func loadCurrentTrack(startTime: TimeInterval, shouldPlay: Bool) {
        guard let track = currentTrack else { return }
        guard let resolved = track.resolvedAudio(preferred: preferredAudioSource) else { return }

        activeAudioSource = resolved.source
        loadGeneration += 1
        let generation = loadGeneration
        isLoadingMedia = true

        // Clean up old end observer & fallback video player
        if let endObs = itemEndObserver {
            NotificationCenter.default.removeObserver(endObs)
            itemEndObserver = nil
        }
        fallbackVideoPlayer?.pause()
        fallbackVideoPlayer = nil
        isUsingFallbackDualSync = false
        loadedVideoVariantID = nil

        let audioURL = resolved.url
        let activeVariant = isVideoModeEnabled ? selectedVideoVariant : nil
        let videoURL = activeVariant?.url

        Task { [weak self] in
            guard let self else { return }

            let builtResult = await Self.prepareSyncedPlayerItem(
                audioURL: audioURL,
                videoURL: videoURL
            )

            guard self.loadGeneration == generation else { return }

            self.isLoadingMedia = false
            self.loadedVideoVariantID = activeVariant?.id
            self.activateAudioSession()

            switch builtResult {
            case .singleItem(let item, let itemDuration):
                self.isUsingFallbackDualSync = false
                self.fallbackVideoPlayer = nil
                self.attachPrimaryItem(
                    item,
                    duration: itemDuration > 0 ? itemDuration : track.duration,
                    startTime: startTime,
                    shouldPlay: shouldPlay
                )

            case .dualSyncFallback(let audioItem, let videoItem, let itemDuration):
                self.isUsingFallbackDualSync = true
                let vPlayer = AVPlayer(playerItem: videoItem)
                vPlayer.isMuted = true
                vPlayer.volume = 0
                vPlayer.automaticallyWaitsToMinimizeStalling = false
                self.fallbackVideoPlayer = vPlayer

                self.attachPrimaryItem(
                    audioItem,
                    duration: itemDuration > 0 ? itemDuration : track.duration,
                    startTime: startTime,
                    shouldPlay: shouldPlay
                )
            }
        }
    }

    private enum PreparedPlayback {
        case singleItem(AVPlayerItem, TimeInterval)
        case dualSyncFallback(audioItem: AVPlayerItem, videoItem: AVPlayerItem, duration: TimeInterval)
    }

    /// Combines the high-quality audio track (FLAC/MP3/SEcut) with ONLY the video track of the MP4
    /// into a single `AVMutableComposition` so both share the exact same hardware AVPlayer clock (0ms drift).
    /// Automatically falls back to muted dual-player sync if an unusual container rejects composition insertion.
    private static func prepareSyncedPlayerItem(audioURL: URL, videoURL: URL?) async -> PreparedPlayback {
        // Using PreferPreciseDurationAndTimingKey: false avoids scanning entire huge FLAC files on load
        let audioAsset = AVURLAsset(url: audioURL, options: [AVURLAssetPreferPreciseDurationAndTimingKey: false])
        let audioDurationCM = (try? await audioAsset.load(.duration)) ?? .zero
        let audioDurationSecs = CMTimeGetSeconds(audioDurationCM).isFinite ? CMTimeGetSeconds(audioDurationCM) : 0

        // Audio-only mode
        guard let videoURL else {
            return .singleItem(AVPlayerItem(asset: audioAsset), audioDurationSecs)
        }

        // Video + High-Res Audio Muxing Mode (omits MP4's low-quality audio track!)
        let videoAsset = AVURLAsset(url: videoURL, options: [AVURLAssetPreferPreciseDurationAndTimingKey: false])

        do {
            let composition = AVMutableComposition()

            let audioTracks = try await audioAsset.loadTracks(withMediaType: .audio)
            let videoTracks = try await videoAsset.loadTracks(withMediaType: .video)
            let videoDurationCM = try await videoAsset.load(.duration)

            guard let sourceAudio = audioTracks.first,
                  let sourceVideo = videoTracks.first,
                  let compAudio = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid),
                  let compVideo = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                throw NSError(domain: "ASMRSleep.Mux", code: 1)
            }

            let audioRange = CMTimeRange(start: .zero, duration: audioDurationCM)
            try compAudio.insertTimeRange(audioRange, of: sourceAudio, at: .zero)

            let videoInsertDuration = (videoDurationCM > audioDurationCM && audioDurationCM > .zero)
                ? audioDurationCM
                : videoDurationCM
            let videoRange = CMTimeRange(start: .zero, duration: videoInsertDuration)
            try compVideo.insertTimeRange(videoRange, of: sourceVideo, at: .zero)

            // Preserve original video rotation/transform
            let transform = try await sourceVideo.load(.preferredTransform)
            compVideo.preferredTransform = transform

            let muxedItem = AVPlayerItem(asset: composition)
            muxedItem.audioTimePitchAlgorithm = .spectral
            return .singleItem(muxedItem, audioDurationSecs)
        } catch {
            // Resilient fallback: play high-res audio on master player + muted MP4 on follower player
            let audioItem = AVPlayerItem(asset: audioAsset)
            let videoItem = AVPlayerItem(asset: videoAsset)
            return .dualSyncFallback(audioItem: audioItem, videoItem: videoItem, duration: audioDurationSecs)
        }
    }

    private func attachPrimaryItem(
        _ item: AVPlayerItem,
        duration: TimeInterval,
        startTime: TimeInterval,
        shouldPlay: Bool
    ) {
        self.duration = duration
        self.currentTime = startTime

        player.replaceCurrentItem(with: item)
        player.volume = 1.0

        // If app is in background or video mode was switched off while loading, keep video tracks disabled!
        if isAppInBackground || !isVideoModeEnabled {
            setVideoTracksEnabled(false, on: item)
        }

        itemEndObserver = NotificationCenter.default.addObserver(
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
            player.seek(to: targetCM, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
                Task { @MainActor in
                    self?.finalizeItemStart(targetCM: targetCM, shouldPlay: shouldPlay)
                }
            }
        } else {
            finalizeItemStart(targetCM: .zero, shouldPlay: shouldPlay)
        }
    }

    private func finalizeItemStart(targetCM: CMTime, shouldPlay: Bool) {
        if isUsingFallbackDualSync, let fb = fallbackVideoPlayer {
            fb.seek(to: targetCM, toleranceBefore: .zero, toleranceAfter: .zero)
        }

        if shouldPlay {
            player.play()
            if isUsingFallbackDualSync, isVideoModeEnabled, !isAppInBackground {
                fallbackVideoPlayer?.play()
            }
            isPlaying = true
        } else {
            player.pause()
            fallbackVideoPlayer?.pause()
            isPlaying = false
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
        let secs = CMTimeGetSeconds(player.currentTime())
        if secs.isFinite && secs >= 0 {
            return secs
        }
        return currentTime
    }

    // MARK: - Periodic Time & Fallback Drift Sync

    private func observePlayerTime() {
        let interval = CMTime(seconds: 0.25, preferredTimescale: 600)
        timeObserverToken = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor in
                guard let self else { return }
                let secs = CMTimeGetSeconds(time)
                if secs.isFinite && secs >= 0 && !self.isSeeking {
                    self.currentTime = secs
                }

                // Update duration if AVPlayerItem resolved a more exact duration
                if let itemDur = self.player.currentItem?.duration {
                    let durSecs = CMTimeGetSeconds(itemDur)
                    if durSecs.isFinite && durSecs > 0 && abs(durSecs - self.duration) > 0.5 {
                        self.duration = durSecs
                    }
                }

                // Fallback dual-player drift guard (only used if AVMutableComposition failed)
                if self.isUsingFallbackDualSync,
                   self.isPlaying,
                   self.isVideoModeEnabled,
                   !self.isAppInBackground,
                   let fb = self.fallbackVideoPlayer {
                    let vSecs = CMTimeGetSeconds(fb.currentTime())
                    if vSecs.isFinite && abs(vSecs - secs) > 0.08 {
                        fb.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
                    }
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
                // Disable video tracks so iOS allows continuous background FLAC/MP3 sleep audio!
                if let item = self.player.currentItem {
                    self.setVideoTracksEnabled(false, on: item)
                }
                self.fallbackVideoPlayer?.pause()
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
                if self.isVideoModeEnabled {
                    if let item = self.player.currentItem {
                        self.setVideoTracksEnabled(true, on: item)
                    }
                    if self.isUsingFallbackDualSync, let fb = self.fallbackVideoPlayer {
                        fb.seek(to: self.player.currentTime(), toleranceBefore: .zero, toleranceAfter: .zero)
                        if self.isPlaying {
                            fb.play()
                        }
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
            if reason == .oldDeviceUnavailable {
                Task { @MainActor in
                    self?.pause()
                }
            }
        }
    }

    private func setVideoTracksEnabled(_ enabled: Bool, on item: AVPlayerItem) {
        for track in item.tracks {
            if track.assetTrack?.mediaType == .video {
                track.isEnabled = enabled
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
