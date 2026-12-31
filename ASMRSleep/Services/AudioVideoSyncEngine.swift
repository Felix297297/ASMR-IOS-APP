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
    @Published private(set) var isLoadingVideo: Bool = false

    /// Auto-alignment status for the current track's audio formats & subtitle video
    @Published private(set) var isAligningTracks: Bool = false
    @Published private(set) var currentAutoAlignment: AudioAlignmentMapping = .identity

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

    /// Timed Subtitle (.vtt / .srt / .lrc) & Script (.txt 台本) viewer mode
    @Published private(set) var isSubtitleModeEnabled: Bool = false
    @Published private(set) var selectedSubtitle: SubtitleItem?
    @Published private(set) var preferredSubtitleSourceLabel: String = "主資料夾"
    @Published private(set) var subtitleCues: [SubtitleCue] = []
    @Published private(set) var plainScriptText: String?
    @Published private(set) var activeCueID: Int?

    /// Manual fine-tune offset in seconds stacked on top of automatic alignment (saved per work).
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

    // MARK: - Dual Crossfade Audio Players + Dedicated Muted Video Player
    private let audioPlayerA = AVPlayer()
    private let audioPlayerB = AVPlayer()
    private var usingPlayerB: Bool = false

    var player: AVPlayer {
        usingPlayerB ? audioPlayerB : audioPlayerA
    }

    private var standbyAudioPlayer: AVPlayer {
        usingPlayerB ? audioPlayerA : audioPlayerB
    }

    /// Dedicated muted subtitle video player synchronized to the canonical reference timeline.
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

    var hasCurrentTrackOrWorkSubtitles: Bool {
        guard let work = currentWork else { return false }
        if let track = currentTrack, !track.subtitles.isEmpty {
            return true
        }
        return !work.allSubtitles.isEmpty
    }

    var libraryWorksProvider: (() -> [WorkItem])?

    // MARK: - Private Internals
    private var syncTimerCancellable: AnyCancellable?
    private var sleepTimerCancellable: AnyCancellable?
    private var crossfadeTask: Task<Void, Never>?
    private var alignmentTask: Task<Void, Never>?

    private var itemEndObserver: NSObjectProtocol?
    private var standbyStatusObservation: NSKeyValueObservation?
    private var videoStatusObservation: NSKeyValueObservation?

    private var recentRandomWorkIDs: [String] = []
    private var audioLoadGeneration: Int = 0
    private var switchGeneration: Int = 0
    private var videoLoadGeneration: Int = 0
    private var loadedVideoVariantID: String?
    private var isVideoSyncBusy: Bool = false

    /// Computed alignments for the current track: AudioSourceType -> Mapping relative to Reference URL
    private var trackAlignments: [AudioSourceType: AudioAlignmentMapping] = [:]
    private var currentReferenceURL: URL?

    private var cachedArtworkImage: UIImage?
    private var cachedArtworkPath: String?

    private let syncOffsetsStorageKey = "asmrsleep.videoSyncOffsets.v1"
    private var savedWorkSyncOffsets: [String: TimeInterval] = [:]

    init() {
        loadSavedSyncOffsets()
        configurePlayers()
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

    private func configurePlayers() {
        audioPlayerA.automaticallyWaitsToMinimizeStalling = false
        audioPlayerB.automaticallyWaitsToMinimizeStalling = false
        videoPlayer.isMuted = true
        videoPlayer.volume = 0
        videoPlayer.automaticallyWaitsToMinimizeStalling = false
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
        refreshSubtitleSelection(for: track, in: work)

        loadCurrentAudioTrack(startTime: 0, shouldPlay: true, reloadVideoIfEnabled: true)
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
        cancelPendingFormatSwitch()
        player.pause()
        standbyAudioPlayer.pause()
        videoPlayer.pause()
        isPlaying = false
        updateNowPlayingPlaybackState()
    }

    func stopIfPlaying(workID: String) {
        guard currentWork?.id == workID else { return }
        alignmentTask?.cancel()
        pause()
        stopAndClearVideo()
        clearSleepTimer()
        audioPlayerA.replaceCurrentItem(with: nil)
        audioPlayerB.replaceCurrentItem(with: nil)
        trackAlignments.removeAll()
        currentReferenceURL = nil
        currentAutoAlignment = .identity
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
            currentTrackIndex += 1
            let nextItem = work.tracks[currentTrackIndex]
            selectedVideoVariant = resolveDefaultVideoVariant(for: nextItem)
            if selectedVideoVariant == nil {
                isVideoModeEnabled = false
                stopAndClearVideo()
            }
            refreshSubtitleSelection(for: nextItem, in: work)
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
            refreshSubtitleSelection(for: prevItem, in: work)
            loadCurrentAudioTrack(startTime: 0, shouldPlay: isPlaying, reloadVideoIfEnabled: true)
        } else {
            seek(to: 0)
        }
    }

    func skipForward(seconds: TimeInterval = 5.0) {
        seek(to: currentAudioSeconds() + seconds)
    }

    func skipBackward(seconds: TimeInterval = 5.0) {
        seek(to: currentAudioSeconds() - seconds)
    }

    func seek(to seconds: TimeInterval) {
        let clamped = min(max(seconds, 0), max(duration, 0))
        let targetAudioCM = CMTime(seconds: clamped, preferredTimescale: 600)
        currentTime = clamped

        let shouldSyncVideo = isVideoModeEnabled && !isAppInBackground && videoPlayer.currentItem?.status == .readyToPlay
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

    // MARK: - Seamless Aligned Crossfade Audio Format Switching (MP3 <-> FLAC <-> SEcut)

    /// Smoothly switches between MP3 / FLAC / SEcut onto the EXACT aligned spoken syllable
    /// with a 120ms dual-player crossfade (zero silence gap, zero subtitle video jump!).
    func selectAudioSource(_ source: AudioSourceType) {
        guard let track = currentTrack, let targetURL = track.audioURLs[source] else { return }
        preferredAudioSource = source
        guard activeAudioSource != source else { return }

        cancelPendingFormatSwitch()
        switchGeneration += 1
        let gen = switchGeneration
        isSwitchingAudioFormat = true

        let refURL = resolveReferenceURL(for: track, preferredVideo: selectedVideoVariant)
        let oldSource = activeAudioSource
        let wasPlaying = isPlaying

        Task { [weak self] in
            guard let self else { return }

            // Ensure both old and target formats are aligned to the canonical reference timeline
            var oldMapping = self.trackAlignments[oldSource]
            var newMapping = self.trackAlignments[source]

            if let refURL {
                if oldMapping == nil, let oldURL = track.audioURLs[oldSource] {
                    oldMapping = await AudioTrackAligner.shared.align(referenceURL: refURL, targetURL: oldURL)
                    self.trackAlignments[oldSource] = oldMapping
                }
                if newMapping == nil {
                    newMapping = await AudioTrackAligner.shared.align(referenceURL: refURL, targetURL: targetURL)
                    self.trackAlignments[source] = newMapping
                }
            }

            guard self.switchGeneration == gen, self.currentTrack?.id == track.id else { return }

            let resolvedOldMapping = oldMapping ?? .identity
            let resolvedNewMapping = newMapping ?? .identity

            let asset = AVURLAsset(
                url: targetURL,
                options: [AVURLAssetPreferPreciseDurationAndTimingKey: !source.isLossless]
            )
            let durCM = (try? await asset.load(.duration)) ?? .zero
            let newDurSecs = CMTimeGetSeconds(durCM).isFinite ? CMTimeGetSeconds(durCM) : track.duration

            guard self.switchGeneration == gen, self.currentTrack?.id == track.id else { return }

            let newItem = AVPlayerItem(asset: asset)
            let incomingPlayer = self.standbyAudioPlayer
            incomingPlayer.pause()
            incomingPlayer.volume = 0.0
            incomingPlayer.replaceCurrentItem(with: newItem)

            // Wait safely for incomingPlayer item to reach .readyToPlay while current audio keeps playing!
            self.standbyStatusObservation = newItem.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
                Task { @MainActor in
                    guard let self, self.switchGeneration == gen else { return }
                    switch item.status {
                    case .readyToPlay:
                        self.standbyStatusObservation?.invalidate()
                        self.standbyStatusObservation = nil

                        // Compute exact aligned target timestamp from LIVE playback position right now!
                        let liveOldAudioSecs = self.currentAudioSeconds()
                        let liveRefSecs = resolvedOldMapping.referenceTime(fromTarget: liveOldAudioSecs)
                        let lead: TimeInterval = (wasPlaying && self.isPlaying) ? 0.04 : 0.0
                        let alignedTargetSecs = min(
                            max(0, resolvedNewMapping.targetTime(fromReference: liveRefSecs) + lead),
                            max(newDurSecs - 0.1, 0)
                        )
                        let targetCM = CMTime(seconds: alignedTargetSecs, preferredTimescale: 600)

                        incomingPlayer.seek(to: targetCM, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
                            Task { @MainActor in
                                guard let self, self.switchGeneration == gen else { return }
                                self.completeAudioCrossfade(
                                    to: source,
                                    newItem: newItem,
                                    newDuration: newDurSecs > 0 ? newDurSecs : track.duration,
                                    newMapping: resolvedNewMapping,
                                    shouldPlay: self.isPlaying
                                )
                            }
                        }

                    case .failed:
                        self.standbyStatusObservation?.invalidate()
                        self.standbyStatusObservation = nil
                        self.isSwitchingAudioFormat = false
                        incomingPlayer.replaceCurrentItem(with: nil)

                    case .unknown:
                        break
                    @unknown default:
                        break
                    }
                }
            }
        }
    }

    private func completeAudioCrossfade(
        to newSource: AudioSourceType,
        newItem: AVPlayerItem,
        newDuration: TimeInterval,
        newMapping: AudioAlignmentMapping,
        shouldPlay: Bool
    ) {
        let outgoing = player
        let incoming = standbyAudioPlayer

        // Swap active player pointer immediately and update metadata
        usingPlayerB.toggle()
        activeAudioSource = newSource
        currentAutoAlignment = newMapping
        duration = newDuration
        isSwitchingAudioFormat = false

        // Attach end-of-track observer to the new active item
        if let endObs = itemEndObserver {
            NotificationCenter.default.removeObserver(endObs)
            itemEndObserver = nil
        }
        itemEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: newItem,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleTrackDidFinish()
            }
        }

        if shouldPlay {
            incoming.volume = 0.0
            incoming.play()

            // Smooth 120ms crossfade (6 steps x 20ms) for zero click/pop and butter-smooth transition!
            crossfadeTask?.cancel()
            crossfadeTask = Task { @MainActor in
                let steps = 6
                for step in 1...steps {
                    if Task.isCancelled { break }
                    let progress = Float(step) / Float(steps)
                    incoming.volume = progress
                    outgoing.volume = 1.0 - progress
                    try? await Task.sleep(nanoseconds: 20_000_000)
                }
                outgoing.pause()
                outgoing.volume = 1.0
                outgoing.replaceCurrentItem(with: nil)
                incoming.volume = 1.0
            }
        } else {
            incoming.volume = 1.0
            incoming.pause()
            outgoing.pause()
            outgoing.replaceCurrentItem(with: nil)
            currentTime = currentAudioSeconds()
        }

        updateNowPlayingMetadata()
    }

    private func cancelPendingFormatSwitch() {
        switchGeneration += 1
        standbyStatusObservation?.invalidate()
        standbyStatusObservation = nil
        crossfadeTask?.cancel()
        crossfadeTask = nil
        isSwitchingAudioFormat = false
        standbyAudioPlayer.pause()
        standbyAudioPlayer.volume = 1.0
    }

    // MARK: - Automatic Background Track Alignment (MP4 / MP3 / FLAC / SEcut)

    /// Resolves the canonical Reference URL for a track:
    /// Prefers the selected subtitle video's audio track (so ALL audio formats align directly to the video!),
    /// falling back to MP3, then the first available audio source.
    private func resolveReferenceURL(for track: TrackItem, preferredVideo: VideoVariant?) -> URL? {
        if let videoURL = preferredVideo?.url ?? track.videoVariants.first?.url {
            return videoURL
        }
        if let mp3URL = track.audioURLs[.mp3] {
            return mp3URL
        }
        if let flacURL = track.audioURLs[.flac] {
            return flacURL
        }
        return track.audioURLs.values.first
    }

    /// Pre-aligns all audio sources (MP3, FLAC, SEcut) of the current track against the reference timeline
    /// in the background so video sync AND format switching are instantaneously aligned!
    func alignCurrentTrackSources(forceRecompute: Bool = false) {
        guard let track = currentTrack else { return }
        guard let refURL = resolveReferenceURL(for: track, preferredVideo: selectedVideoVariant) else { return }

        alignmentTask?.cancel()
        currentReferenceURL = refURL

        if forceRecompute {
            var allURLs = Array(track.audioURLs.values)
            allURLs.append(refURL)
            AudioTrackAligner.shared.clearCache(forTrackURLs: allURLs)
            trackAlignments.removeAll()
        }

        // Populate immediately from cache if already known
        var missingSources: [(AudioSourceType, URL)] = []
        for (source, url) in track.audioURLs {
            if let cached = AudioTrackAligner.shared.cachedMapping(referenceURL: refURL, targetURL: url) {
                trackAlignments[source] = cached
            } else {
                missingSources.append((source, url))
            }
        }
        currentAutoAlignment = trackAlignments[activeAudioSource] ?? .identity

        guard !missingSources.isEmpty else {
            isAligningTracks = false
            return
        }

        let trackID = track.id
        isAligningTracks = true

        // Prioritize the currently active audio source first so video locks on ASAP!
        let orderedMissing = missingSources.sorted { lhs, rhs in
            if lhs.0 == activeAudioSource { return true }
            if rhs.0 == activeAudioSource { return false }
            return lhs.0.sortOrder < rhs.0.sortOrder
        }

        alignmentTask = Task { [weak self] in
            guard let self else { return }
            for (source, url) in orderedMissing {
                if Task.isCancelled { return }
                let mapping = await AudioTrackAligner.shared.align(
                    referenceURL: refURL,
                    targetURL: url,
                    forceRecompute: forceRecompute
                )
                if Task.isCancelled || self.currentTrack?.id != trackID { return }

                self.trackAlignments[source] = mapping
                if source == self.activeAudioSource {
                    self.currentAutoAlignment = mapping
                    // If video is currently visible, smoothly glide/snap onto the newly discovered exact alignment!
                    if self.isVideoModeEnabled && !self.isAppInBackground && self.videoPlayer.currentItem?.status == .readyToPlay {
                        let refNow = self.currentReferenceSeconds()
                        let vNow = CMTimeGetSeconds(self.videoPlayer.currentTime())
                        if vNow.isFinite && abs(vNow - self.expectedVideoSeconds(forReferenceSeconds: refNow)) > 0.35 {
                            self.snapVideoToLiveAudio(playAfterSync: self.isPlaying)
                        }
                    }
                }
            }
            if !Task.isCancelled && self.currentTrack?.id == trackID {
                self.isAligningTracks = false
            }
        }
    }

    // MARK: - Subtitle Video Controls

    func toggleVideoMode() {
        guard let track = currentTrack, let work = currentWork else { return }

        if isVideoModeEnabled {
            // Instant 0ms switch back to Cover Art: audio keeps playing completely untouched!
            isVideoModeEnabled = false
            videoLoadGeneration += 1
            videoStatusObservation?.invalidate()
            videoStatusObservation = nil
            isLoadingVideo = false
            isVideoSyncBusy = false
            videoPlayer.pause()
        } else {
            if selectedVideoVariant == nil {
                selectedVideoVariant = resolveDefaultVideoVariant(for: track) ?? work.allVideos.first
            }
            guard let targetVariant = selectedVideoVariant else { return }
            isSubtitleModeEnabled = false
            isVideoModeEnabled = true

            // Make sure alignment uses this video as reference!
            if currentReferenceURL?.standardizedFileURL.path != targetVariant.url.standardizedFileURL.path {
                alignCurrentTrackSources(forceRecompute: false)
            }

            if loadedVideoVariantID == targetVariant.id, videoPlayer.currentItem?.status == .readyToPlay {
                snapVideoToLiveAudio(playAfterSync: isPlaying)
            } else {
                loadAndSyncVideo(variant: targetVariant)
            }
        }
    }

    func selectVideoVariant(_ variant: VideoVariant) {
        let variantChanged = (selectedVideoVariant?.id != variant.id)
        selectedVideoVariant = variant
        preferredVideoVariantKey = variant.variantKey
        isSubtitleModeEnabled = false
        isVideoModeEnabled = true

        if variantChanged {
            alignCurrentTrackSources(forceRecompute: false)
        }

        if loadedVideoVariantID == variant.id, videoPlayer.currentItem?.status == .readyToPlay {
            snapVideoToLiveAudio(playAfterSync: isPlaying)
        } else {
            loadAndSyncVideo(variant: variant)
        }
    }

    func adjustVideoSyncOffset(by delta: TimeInterval) {
        let clamped = min(max(videoSyncOffset + delta, -2.0), 2.0)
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
        if isVideoModeEnabled && !isAppInBackground && videoPlayer.currentItem?.status == .readyToPlay {
            snapVideoToLiveAudio(playAfterSync: isPlaying)
        }
    }

    // MARK: - Timed Subtitles (.vtt / .srt / .lrc) & Script (.txt 台本) Controls

    func toggleSubtitleMode() {
        guard let track = currentTrack, let work = currentWork else { return }
        if isSubtitleModeEnabled {
            isSubtitleModeEnabled = false
        } else {
            if isVideoModeEnabled {
                isVideoModeEnabled = false
                videoPlayer.pause()
            }
            if selectedSubtitle == nil {
                selectedSubtitle = resolveDefaultSubtitle(for: track, in: work)
            }
            guard let item = selectedSubtitle else { return }
            isSubtitleModeEnabled = true
            loadSubtitleContent(item)
        }
    }

    func selectSubtitle(_ item: SubtitleItem) {
        if isVideoModeEnabled {
            isVideoModeEnabled = false
            videoPlayer.pause()
        }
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
            let parsed = await Task.detached(priority: .userInitiated) {
                SubtitleParser.load(from: item)
            }.value
            guard let self, self.selectedSubtitle?.id == targetID else { return }
            switch parsed {
            case .timed(let cues):
                self.subtitleCues = cues
                self.plainScriptText = nil
                let refSecs = self.currentReferenceSeconds()
                if let idx = SubtitleParser.activeCueIndex(in: cues, at: refSecs) {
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
        let mapping = trackAlignments[activeAudioSource] ?? .identity
        let audioTarget = mapping.targetTime(fromReference: cue.startTime)
        seek(to: audioTarget)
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

    // MARK: - Initial Audio Track Loading

    private func loadCurrentAudioTrack(startTime: TimeInterval, shouldPlay: Bool, reloadVideoIfEnabled: Bool) {
        guard let track = currentTrack else { return }
        guard let resolved = track.resolvedAudio(preferred: preferredAudioSource) else { return }

        cancelPendingFormatSwitch()
        activeAudioSource = resolved.source
        audioLoadGeneration += 1
        let generation = audioLoadGeneration
        isLoadingMedia = true
        trackAlignments.removeAll()
        currentAutoAlignment = .identity

        if let endObs = itemEndObserver {
            NotificationCenter.default.removeObserver(endObs)
            itemEndObserver = nil
        }

        if reloadVideoIfEnabled {
            stopAndClearVideo()
        }

        // Kick off background FFT audio alignment immediately for all formats of this track!
        alignCurrentTrackSources(forceRecompute: false)

        let audioURL = resolved.url
        let isLossless = resolved.source.isLossless

        Task { [weak self] in
            guard let self else { return }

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
            self.standbyAudioPlayer.pause()
            self.standbyAudioPlayer.replaceCurrentItem(with: nil)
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

    // MARK: - Crash-Proof Muted Video Sync (Using Canonical Aligned Reference Timeline)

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

            self.videoStatusObservation = videoItem.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
                Task { @MainActor in
                    guard let self, self.videoLoadGeneration == generation else { return }
                    switch item.status {
                    case .readyToPlay:
                        self.videoStatusObservation?.invalidate()
                        self.videoStatusObservation = nil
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

    /// Maps the currently playing audio file's timestamp into the canonical Video/Reference timeline!
    private func currentReferenceSeconds() -> TimeInterval {
        let audioSecs = currentAudioSeconds()
        let mapping = trackAlignments[activeAudioSource] ?? .identity
        return mapping.referenceTime(fromTarget: audioSecs)
    }

    private func expectedVideoSeconds(forReferenceSeconds refSecs: TimeInterval) -> TimeInterval {
        let outputLatency = currentAudioOutputLatency()
        return max(0, refSecs - outputLatency + videoSyncOffset)
    }

    private func currentAudioOutputLatency() -> TimeInterval {
        let raw = AVAudioSession.sharedInstance().outputLatency
        guard raw.isFinite && raw >= 0 else { return 0 }
        return min(raw, 0.65)
    }

    private func snapVideoToLiveAudio(playAfterSync: Bool, generation: Int? = nil) {
        guard let item = videoPlayer.currentItem, item.status == .readyToPlay else {
            isVideoSyncBusy = false
            return
        }

        let targetGen = generation ?? videoLoadGeneration
        isVideoSyncBusy = true
        videoPlayer.pause()

        let refSecs = currentReferenceSeconds()
        let initialTarget = expectedVideoSeconds(forReferenceSeconds: refSecs) + (playAfterSync ? 0.06 : 0.0)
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

    // MARK: - Periodic UI + Zero-Stutter Video Rate-Lock Timer

    private func startSyncTimer() {
        syncTimerCancellable = Timer.publish(every: 0.12, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in
                guard let self, self.currentTrack != nil else { return }

                let audioSecs = CMTimeGetSeconds(self.player.currentTime())
                if audioSecs.isFinite && audioSecs >= 0 && !self.isSeeking {
                    self.currentTime = audioSecs
                }

                if let itemDur = self.player.currentItem?.duration {
                    let durSecs = CMTimeGetSeconds(itemDur)
                    if durSecs.isFinite && durSecs > 0 && abs(durSecs - self.duration) > 0.5 {
                        self.duration = durSecs
                    }
                }

                // Update active synced subtitle cue highlight (.vtt / .srt / .lrc)
                if self.isSubtitleModeEnabled && !self.subtitleCues.isEmpty && audioSecs.isFinite {
                    let mapping = self.trackAlignments[self.activeAudioSource] ?? .identity
                    let refSecs = mapping.referenceTime(fromTarget: audioSecs)
                    let newCueID: Int?
                    if let idx = SubtitleParser.activeCueIndex(in: self.subtitleCues, at: refSecs) {
                        newCueID = self.subtitleCues[idx].id
                    } else {
                        newCueID = nil
                    }
                    if self.activeCueID != newCueID {
                        self.activeCueID = newCueID
                    }
                }

                guard self.isVideoModeEnabled,
                      self.isPlaying,
                      !self.isSeeking,
                      !self.isAppInBackground,
                      !self.isVideoSyncBusy,
                      self.videoPlayer.currentItem?.status == .readyToPlay,
                      audioSecs.isFinite else {
                    return
                }

                let videoSecs = CMTimeGetSeconds(self.videoPlayer.currentTime())
                guard videoSecs.isFinite else { return }

                let mapping = self.trackAlignments[self.activeAudioSource] ?? .identity
                let refSecs = mapping.referenceTime(fromTarget: audioSecs)
                let targetVideoSecs = self.expectedVideoSeconds(forReferenceSeconds: refSecs)
                let drift = videoSecs - targetVideoSecs

                if abs(drift) <= 0.020 {
                    if abs(self.videoPlayer.rate - 1.0) > 0.005 {
                        self.videoPlayer.rate = 1.0
                    }
                } else if abs(drift) <= 0.55 {
                    let adjustedRate = Float(min(max(1.0 - drift * 0.70, 0.88), 1.12))
                    self.videoPlayer.rate = adjustedRate
                } else {
                    self.snapVideoToLiveAudio(playAfterSync: true)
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
                    self.snapVideoToLiveAudio(playAfterSync: true)
                }
            }
        }
    }

    // MARK: - Persistence for Per-Work Manual Sync Offsets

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
