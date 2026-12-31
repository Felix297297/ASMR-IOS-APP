import SwiftUI
import UIKit

/// Full-Screen Now Playing sheet customized for ASMR sleep playback:
/// - Transport Controls matching Image 1: |<  ↺5  ▶/⏸  ↻5  >| (5-second rewind & 5-second fast-forward!)
/// - Center switches between 4:3 Cover Art, Muted Subtitle Video (.mp4), and Live Synced Subtitles / 台本 (.vtt/.lrc/.srt/.txt)
/// - Bottom-Left: Video toggle (if work has video) OR Subtitle/台本 toggle (if work has subtitles/scripts); long-press to pick version
/// - Bottom-Center: AirPlay / Audio Route Picker
/// - Bottom-Right:
///   - On works with NO video & WITH subtitles/台本 (or when viewing subtitles): switches Subtitles / 台本 (主資料夾 .vtt <-> 台本資料夾), with Audio Quality (無損/noSE) inside the menu too!
///   - Otherwise: Audio Quality / Source Switcher (無損 / MP3 / noSE)
struct FullPlayerView: View {
    @EnvironmentObject private var engine: AudioVideoSyncEngine
    @EnvironmentObject private var library: LibraryStore
    @Environment(\.dismiss) private var dismiss

    @ObservedObject private var orientationManager = OrientationManager.shared

    @State private var showVideoExpandOverlay: Bool = false
    @State private var overlayHideTask: DispatchWorkItem?
    @State private var isFullscreenVideoPresented: Bool = false
    @State private var enteredFullscreenByRotation: Bool = false
    @State private var showVideoVariantSheet: Bool = false
    @State private var showSubtitlePickerSheet: Bool = false

    @State private var dragSeekValue: Double = 0
    @State private var isDraggingSlider: Bool = false

    /// Whether the bottom-right button should act as the Subtitle/台本 switcher (Image 4/5 no-video works or while viewing subtitles)
    private var shouldBottomRightSwitchSubtitles: Bool {
        if engine.isSubtitleModeEnabled {
            return true
        }
        return !engine.hasCurrentTrackOrWorkVideo && engine.hasCurrentTrackOrWorkSubtitles
    }

    var body: some View {
        ZStack {
            // Dynamic ambient cover-tinted background (Image 3 style)
            GeometryReader { geo in
                ZStack {
                    LinearGradient(
                        stops: [
                            .init(color: engine.ambientPalette.top, location: 0.0),
                            .init(color: engine.ambientPalette.middle, location: 0.55),
                            .init(color: engine.ambientPalette.bottom, location: 1.0)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )

                    if let coverURL = engine.currentWork?.coverImageURL {
                        CoverImageView(
                            url: coverURL,
                            cornerRadius: 0,
                            aspectRatio: 4.0 / 3.0,
                            maxPixelSize: 160
                        )
                        .scaledToFill()
                        .frame(width: geo.size.width, height: geo.size.height)
                        .blur(radius: 76)
                        .opacity(0.24)
                        .clipped()
                    }

                    Color.black.opacity(0.20)
                }
                .frame(width: geo.size.width, height: geo.size.height)
                .clipped()
            }
            .ignoresSafeArea()

            VStack(spacing: 0) {
                // Top grabber capsule
                Capsule()
                    .fill(.white.opacity(0.35))
                    .frame(width: 40, height: 5)
                    .padding(.top, 12)
                    .padding(.bottom, 14)

                // Center Media Area: Cover Art OR Synchronized Subtitle Video OR Live Synced Subtitles / 台本
                centerMediaView
                    .padding(.horizontal, 24)

                Spacer(minLength: 14)

                // Track Info + Sleep Timer + More Menu
                trackInfoRow
                    .padding(.horizontal, 28)

                // Progress Scrubber (0:01 ... -4:11)
                progressScrubber
                    .padding(.horizontal, 28)
                    .padding(.top, 16)

                // Main 5-Button Transport Controls matching Image 1 (|<  ↺5  ▶/⏸  ↻5  >|)
                transportControls
                    .padding(.top, 20)

                // System Volume Slider
                SystemVolumeSlider()
                    .padding(.horizontal, 28)
                    .padding(.top, 22)

                // Bottom 3-Button Row
                bottomControlsRow
                    .padding(.horizontal, 32)
                    .padding(.top, 18)
                    .padding(.bottom, 26)
            }
        }
        .preferredColorScheme(.dark)
        .onAppear {
            updateAllowedOrientations()
        }
        .onDisappear {
            overlayHideTask?.cancel()
            OrientationManager.shared.setAllowedOrientations(.portrait, preferred: .portrait)
        }
        .onChange(of: engine.isVideoModeEnabled) { _ in
            updateAllowedOrientations()
        }
        .onChange(of: orientationManager.isLandscapeDevice) { isLandscape in
            guard engine.isVideoModeEnabled else { return }
            if isLandscape && !isFullscreenVideoPresented {
                enteredFullscreenByRotation = true
                isFullscreenVideoPresented = true
            } else if !isLandscape && isFullscreenVideoPresented && enteredFullscreenByRotation {
                enteredFullscreenByRotation = false
                isFullscreenVideoPresented = false
            }
        }
        .fullScreenCover(isPresented: $isFullscreenVideoPresented) {
            FullscreenVideoPlayerView(engine: engine) {
                enteredFullscreenByRotation = false
                isFullscreenVideoPresented = false
            }
        }
        .sheet(isPresented: $showVideoVariantSheet) {
            videoVariantPickerSheet
        }
        .sheet(isPresented: $showSubtitlePickerSheet) {
            subtitlePickerSheet
        }
    }

    // MARK: - Center Media View (Cover Art vs Subtitle Video vs Live Synced Subtitles / 台本)

    private var centerMediaView: some View {
        ZStack {
            if engine.isVideoModeEnabled {
                ZStack(alignment: .bottomTrailing) {
                    SyncedVideoLayerView(
                        player: engine.activeVideoPlayer,
                        isDetached: engine.isAppInBackground || isFullscreenVideoPresented || !engine.isVideoModeEnabled,
                        videoGravity: .resizeAspect
                    )
                    .aspectRatio(16.0 / 9.0, contentMode: .fit)
                    .background(Color.black)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .shadow(color: .black.opacity(0.45), radius: 18, x: 0, y: 10)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            showVideoExpandOverlay.toggle()
                        }
                        if showVideoExpandOverlay {
                            scheduleOverlayAutoHide()
                        }
                    }

                    if showVideoExpandOverlay, let variant = engine.selectedVideoVariant {
                        VStack {
                            HStack {
                                Text(variant.displayLabel)
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(.black.opacity(0.6), in: Capsule())
                                    .lineLimit(1)
                                Spacer()
                            }
                            Spacer()
                        }
                        .padding(10)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                    }

                    if showVideoExpandOverlay {
                        Button {
                            overlayHideTask?.cancel()
                            enteredFullscreenByRotation = false
                            isFullscreenVideoPresented = true
                        } label: {
                            Image(systemName: "arrow.up.left.and.arrow.down.right")
                                .font(.system(size: 15, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(10)
                                .background(.black.opacity(0.65), in: Circle())
                                .overlay(
                                    Circle().stroke(.white.opacity(0.25), lineWidth: 0.75)
                                )
                        }
                        .padding(12)
                        .transition(.opacity.combined(with: .scale(scale: 0.9)))
                    }

                    if engine.isLoadingMedia || engine.isLoadingVideo {
                        ProgressView()
                            .tint(.white)
                            .padding(12)
                            .background(.black.opacity(0.55), in: Circle())
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            } else if engine.isSubtitleModeEnabled {
                liveSubtitleReaderView
            } else {
                // 4:3 (560x420) DLsite Cover Art
                CoverImageView(
                    url: engine.currentWork?.coverImageURL,
                    cornerRadius: 16,
                    aspectRatio: 4.0 / 3.0,
                    maxPixelSize: 1080
                )
                .shadow(color: .black.opacity(0.45), radius: 24, x: 0, y: 14)
                .scaleEffect(engine.isPlaying ? 1.0 : 0.92)
                .animation(.spring(response: 0.45, dampingFraction: 0.78), value: engine.isPlaying)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: engine.isSubtitleModeEnabled ? 310 : 270)
    }

    /// Apple Music Lyrics-inspired live auto-scrolling `.vtt`/`.srt`/`.lrc` viewer & `.txt` 台本 reader!
    private var liveSubtitleReaderView: some View {
        VStack(spacing: 8) {
            // Subtle header showing active subtitle / script source
            if let sub = engine.selectedSubtitle {
                HStack(spacing: 6) {
                    Text(sub.sourceLabel)
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.white.opacity(0.9))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(.white.opacity(0.16), in: Capsule())

                    Text(sub.displayLabel)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.75))
                        .lineLimit(1)

                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.top, 10)
            }

            if !engine.subtitleCues.isEmpty {
                ScrollViewReader { proxy in
                    ScrollView(showsIndicators: false) {
                        LazyVStack(alignment: .leading, spacing: 14) {
                            Spacer().frame(height: 18)

                            ForEach(engine.subtitleCues) { cue in
                                let isActive = (engine.activeCueID == cue.id)
                                Button {
                                    engine.seekToSubtitleCue(cue)
                                } label: {
                                    Text(cue.text)
                                        .font(isActive ? .title3.weight(.bold) : .body.weight(.medium))
                                        .foregroundStyle(isActive ? Color.white : Color.white.opacity(0.42))
                                        .multilineTextAlignment(.leading)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .scaleEffect(isActive ? 1.0 : 0.96, anchor: .leading)
                                        .animation(.easeInOut(duration: 0.22), value: isActive)
                                }
                                .buttonStyle(.plain)
                                .id(cue.id)
                            }

                            Spacer().frame(height: 60)
                        }
                        .padding(.horizontal, 14)
                    }
                    .onChange(of: engine.activeCueID) { newID in
                        guard let newID else { return }
                        withAnimation(.easeInOut(duration: 0.32)) {
                            proxy.scrollTo(newID, anchor: .center)
                        }
                    }
                    .onAppear {
                        if let currentID = engine.activeCueID {
                            proxy.scrollTo(currentID, anchor: .center)
                        }
                    }
                }
            } else if let text = engine.plainScriptText {
                ScrollView {
                    Text(text)
                        .font(.body)
                        .foregroundStyle(.white.opacity(0.92))
                        .lineSpacing(6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                }
            } else {
                Spacer()
                ProgressView()
                    .tint(.white)
                Spacer()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(.black.opacity(0.28))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(.white.opacity(0.14), lineWidth: 0.75)
                )
        )
    }

    // MARK: - Track Info Row

    private var trackInfoRow: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(engine.currentTrack?.title ?? "未播放")
                    .font(.title3.weight(.bold))
                    .foregroundStyle(.white)
                    .lineLimit(2)

                if let work = engine.currentWork {
                    Text("\(work.circleName) · \(work.title)")
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.68))
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 8)

            // Sleep Timer Menu Button
            Menu {
                Section("睡眠定時停止") {
                    Button("15 分鐘") { engine.setSleepTimer(minutes: 15) }
                    Button("30 分鐘") { engine.setSleepTimer(minutes: 30) }
                    Button("45 分鐘") { engine.setSleepTimer(minutes: 45) }
                    Button("60 分鐘") { engine.setSleepTimer(minutes: 60) }
                    Button("90 分鐘") { engine.setSleepTimer(minutes: 90) }
                }

                Section {
                    Button("本音軌結束後停止") { engine.setSleepTimerEndOfTrack() }
                    Button("本作品結束後停止") { engine.setSleepTimerEndOfWork() }
                }

                if engine.sleepTimerMode.isActive {
                    Section {
                        Button(role: .destructive) {
                            engine.clearSleepTimer()
                        } label: {
                            Label("關閉睡眠定時", systemImage: "xmark.circle")
                        }
                    }
                }
            } label: {
                sleepTimerBadgeView
            }

            // More Menu (`...`)
            Menu {
                Button {
                    engine.wholeWorkShuffleEnabled.toggle()
                } label: {
                    if engine.wholeWorkShuffleEnabled {
                        Label("隨機連續播放作品：開", systemImage: "checkmark")
                    } else {
                        Label("隨機連續播放作品：關", systemImage: "shuffle")
                    }
                }

                if !library.works.isEmpty {
                    Button {
                        engine.playRandomWork(from: library.works)
                    } label: {
                        Label("立即隨機切換下一個作品", systemImage: "shuffle")
                    }
                }

                if engine.hasCurrentTrackOrWorkVideo {
                    Button {
                        showVideoVariantSheet = true
                    } label: {
                        Label("字幕影片與同步設定", systemImage: "film.stack")
                    }
                }

                if engine.hasCurrentTrackOrWorkSubtitles {
                    Button {
                        showSubtitlePickerSheet = true
                    } label: {
                        Label("選擇字幕 / 台本", systemImage: "captions.bubble")
                    }
                }

                if let sources = engine.currentTrack?.availableAudioSources, sources.count > 1 {
                    Section("音質 / 音軌來源") {
                        ForEach(sources) { source in
                            Button {
                                engine.selectAudioSource(source)
                            } label: {
                                if engine.activeAudioSource == source {
                                    Label(source.displayName, systemImage: "checkmark")
                                } else {
                                    Text(source.displayName)
                                }
                            }
                        }
                    }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(width: 34, height: 34)
                    .background(.white.opacity(0.14), in: Circle())
            }
        }
    }

    @ViewBuilder
    private var sleepTimerBadgeView: some View {
        switch engine.sleepTimerMode {
        case .off:
            Image(systemName: "moon.zzz")
                .font(.body.weight(.medium))
                .foregroundStyle(.white.opacity(0.85))
                .frame(width: 34, height: 34)
                .background(.white.opacity(0.14), in: Circle())

        case .countdown:
            let secs = engine.sleepTimerRemainingSeconds ?? 0
            let mins = max(1, Int(ceil(Double(secs) / 60.0)))
            Text("\(mins)m")
                .font(.caption.weight(.bold).monospacedDigit())
                .foregroundStyle(.black)
                .padding(.horizontal, 10)
                .frame(height: 34)
                .background(Color.white, in: Capsule())

        case .endOfTrack:
            Text("軌末")
                .font(.caption.weight(.bold))
                .foregroundStyle(.black)
                .padding(.horizontal, 10)
                .frame(height: 34)
                .background(Color.white, in: Capsule())

        case .endOfWork:
            Text("作末")
                .font(.caption.weight(.bold))
                .foregroundStyle(.black)
                .padding(.horizontal, 10)
                .frame(height: 34)
                .background(Color.white, in: Capsule())
        }
    }

    // MARK: - Progress Scrubber

    private var progressScrubber: some View {
        let displayTime = isDraggingSlider ? dragSeekValue : engine.currentTime
        let total = max(engine.duration, 1)

        return VStack(spacing: 8) {
            GeometryReader { geo in
                let width = max(geo.size.width, 1)
                let progress = min(max(displayTime / total, 0), 1)
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(.white.opacity(0.24))
                        .frame(height: isDraggingSlider ? 9 : 6)

                    Capsule()
                        .fill(.white.opacity(0.92))
                        .frame(width: width * progress, height: isDraggingSlider ? 9 : 6)
                }
                .frame(maxHeight: .infinity, alignment: .center)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            isDraggingSlider = true
                            engine.isSeeking = true
                            let ratio = min(max(value.location.x / width, 0), 1)
                            dragSeekValue = ratio * total
                        }
                        .onEnded { value in
                            let ratio = min(max(value.location.x / width, 0), 1)
                            let target = ratio * total
                            engine.seek(to: target)
                            isDraggingSlider = false
                            engine.isSeeking = false
                        }
                )
            }
            .frame(height: 24)

            HStack {
                Text(TimeFormatterHelper.format(displayTime))
                Spacer()
                if engine.isLoadingMedia {
                    Text("載入中…")
                } else {
                    Text(TimeFormatterHelper.formatRemaining(current: displayTime, total: engine.duration))
                }
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.white.opacity(0.62))
        }
    }

    // MARK: - 5-Button Transport Controls (Image 1 Layout with 5s Rewind & 5s Fast-Forward!)

    private var transportControls: some View {
        HStack(spacing: 26) {
            // Previous Track (`|<`)
            Button {
                engine.previousTrack()
            } label: {
                Image(systemName: "backward.end.fill")
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 48)
            }
            .buttonStyle(.plain)

            // Rewind 5s (`↺5`)
            Button {
                engine.skipBackward(seconds: 5)
            } label: {
                Image(systemName: "gobackward.5")
                    .font(.system(size: 29, weight: .medium))
                    .foregroundStyle(.white)
                    .frame(width: 48, height: 48)
            }
            .buttonStyle(.plain)

            // Play / Pause (`▶` / `⏸`)
            Button {
                engine.togglePlayPause()
            } label: {
                Image(systemName: engine.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 46))
                    .foregroundStyle(.white)
                    .frame(width: 64, height: 64)
            }
            .buttonStyle(.plain)

            // Fast-Forward 5s (`↻5`)
            Button {
                engine.skipForward(seconds: 5)
            } label: {
                Image(systemName: "goforward.5")
                    .font(.system(size: 29, weight: .medium))
                    .foregroundStyle(.white)
                    .frame(width: 48, height: 48)
            }
            .buttonStyle(.plain)

            // Next Track (`>|`)
            Button {
                engine.nextTrack(userInitiated: true)
            } label: {
                Image(systemName: "forward.end.fill")
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 48)
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - Bottom 3-Button Row

    private var bottomControlsRow: some View {
        HStack {
            // 1. Bottom-Left: Video toggle (if video exists) OR Subtitle/台本 toggle (if subtitles exist)
            leftMediaToggleButton

            Spacer()

            // 2. Bottom-Center: AirPlay / Audio Output Route
            AirPlayRoutePicker(tintColor: UIColor.white.withAlphaComponent(0.85))
                .frame(width: 36, height: 36)

            Spacer()

            // 3. Bottom-Right: Subtitle/台本 Switcher (on no-video subtitle works / when viewing subtitles)
            //    OR Audio Quality Switcher (FLAC / MP3 / noSE)
            if shouldBottomRightSwitchSubtitles {
                subtitleSwitcherMenuButton
            } else {
                audioSourceMenuButton
            }
        }
    }

    private var leftMediaToggleButton: some View {
        let hasVideo = engine.hasCurrentTrackOrWorkVideo
        let hasSub = engine.hasCurrentTrackOrWorkSubtitles
        let isEnabled = hasVideo || hasSub
        let isActive = engine.isVideoModeEnabled || engine.isSubtitleModeEnabled
        let iconName: String = {
            if hasVideo {
                return engine.isVideoModeEnabled ? "play.rectangle.fill" : "play.rectangle"
            } else {
                return engine.isSubtitleModeEnabled ? "captions.bubble.fill" : "captions.bubble"
            }
        }()
        let hasMultiple = (engine.currentTrack?.videoVariants.count ?? 0) > 1
            || (engine.currentWork?.allVideos.count ?? 0) > 1
            || (engine.currentTrack?.subtitles.count ?? 0) > 1
            || (engine.currentWork?.allSubtitles.count ?? 0) > 1

        return ZStack(alignment: .topTrailing) {
            Image(systemName: iconName)
                .font(.system(size: 21, weight: .medium))
                .foregroundStyle(
                    !isEnabled
                    ? Color.white.opacity(0.28)
                    : (isActive ? Color.black : Color.white.opacity(0.85))
                )
                .frame(width: 44, height: 36)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(isActive ? Color.white : Color.clear)
                )

            if isEnabled && hasMultiple {
                Circle()
                    .fill(isActive ? Color.accentColor : Color.white.opacity(0.75))
                    .frame(width: 6, height: 6)
                    .offset(x: -2, y: 2)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            guard isEnabled else { return }
            if hasVideo {
                engine.toggleVideoMode()
            } else if hasSub {
                engine.toggleSubtitleMode()
            }
        }
        .onLongPressGesture(minimumDuration: 0.35) {
            guard isEnabled else { return }
            let haptic = UIImpactFeedbackGenerator(style: .medium)
            haptic.impactOccurred()
            if hasVideo {
                showVideoVariantSheet = true
            } else if hasSub {
                showSubtitlePickerSheet = true
            }
        }
    }

    /// Bottom-right button converted into Subtitle/台本 switcher when viewing subtitles or on Image 4/5 no-video works!
    private var subtitleSwitcherMenuButton: some View {
        let trackSubs = engine.currentTrack?.subtitles ?? []
        let trackSubIDs = Set(trackSubs.map(\.id))
        let otherWorkSubs = (engine.currentWork?.allSubtitles ?? []).filter { !trackSubIDs.contains($0.id) }
        let availableAudio = engine.currentTrack?.availableAudioSources ?? []

        return Menu {
            if !trackSubs.isEmpty {
                Section("此音軌字幕 / 台本") {
                    ForEach(trackSubs) { sub in
                        Button {
                            engine.selectSubtitle(sub)
                        } label: {
                            let label = "[\(sub.sourceLabel)] \(sub.displayLabel)"
                            if engine.isSubtitleModeEnabled && engine.selectedSubtitle?.id == sub.id {
                                Label(label, systemImage: "checkmark")
                            } else {
                                Text(label)
                            }
                        }
                    }
                }
            }

            if !otherWorkSubs.isEmpty {
                Section("本作品其他台本 / 字幕") {
                    ForEach(otherWorkSubs) { sub in
                        Button {
                            engine.selectSubtitle(sub)
                        } label: {
                            let label = "[\(sub.sourceLabel)] \(sub.displayLabel)"
                            if engine.isSubtitleModeEnabled && engine.selectedSubtitle?.id == sub.id {
                                Label(label, systemImage: "checkmark")
                            } else {
                                Text(label)
                            }
                        }
                    }
                }
            }

            if engine.isSubtitleModeEnabled {
                Section {
                    Button {
                        engine.toggleSubtitleMode()
                    } label: {
                        Label("切回封面顯示", systemImage: "photo")
                    }
                }
            }

            if availableAudio.count > 1 {
                Section("切換音質 / noSE") {
                    ForEach(availableAudio) { source in
                        Button {
                            engine.selectAudioSource(source)
                        } label: {
                            if engine.activeAudioSource == source {
                                Label(source.displayName, systemImage: "checkmark")
                            } else {
                                Text(source.displayName)
                            }
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 5) {
                if engine.isSwitchingAudioFormat {
                    ProgressView()
                        .scaleEffect(0.65)
                        .tint(.white)
                } else {
                    Image(systemName: "captions.bubble.fill")
                        .font(.system(size: 11, weight: .bold))
                }
                Text(engine.selectedSubtitle?.sourceLabel ?? "字幕")
                    .font(.caption.weight(.bold))
                    .lineLimit(1)
            }
            .foregroundStyle(engine.isSubtitleModeEnabled ? .black : .white)
            .padding(.horizontal, 11)
            .padding(.vertical, 7)
            .background(
                Capsule()
                    .fill(engine.isSubtitleModeEnabled ? Color.white : Color.white.opacity(0.16))
                    .overlay(
                        Capsule()
                            .strokeBorder(.white.opacity(0.28), lineWidth: 0.75)
                    )
            )
        }
    }

    private var audioSourceMenuButton: some View {
        let available = engine.currentTrack?.availableAudioSources ?? [engine.activeAudioSource]

        return Menu {
            Section("選擇音質 / 音軌") {
                ForEach(available) { source in
                    Button {
                        engine.selectAudioSource(source)
                    } label: {
                        if engine.activeAudioSource == source {
                            Label(source.displayName, systemImage: "checkmark")
                        } else {
                            Text(source.displayName)
                        }
                    }
                }
            }

            if engine.hasCurrentTrackOrWorkSubtitles {
                Section {
                    Button {
                        showSubtitlePickerSheet = true
                    } label: {
                        Label("切換至字幕 / 台本閱讀", systemImage: "captions.bubble")
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                if engine.isSwitchingAudioFormat {
                    ProgressView()
                        .scaleEffect(0.65)
                        .tint(.white)
                } else if engine.activeAudioSource.isLossless {
                    Image(systemName: "waveform")
                        .font(.system(size: 10, weight: .bold))
                }
                Text(engine.activeAudioSource.shortBadge)
                    .font(.caption.weight(.bold))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 11)
            .padding(.vertical, 7)
            .background(
                Capsule()
                    .fill(.white.opacity(0.16))
                    .overlay(
                        Capsule()
                            .strokeBorder(.white.opacity(0.28), lineWidth: 0.75)
                    )
            )
        }
        .disabled(available.count <= 1 && !engine.hasCurrentTrackOrWorkSubtitles)
        .opacity(available.count <= 1 && !engine.hasCurrentTrackOrWorkSubtitles ? 0.65 : 1.0)
    }

    // MARK: - Long-Press Video Variant Picker Sheet

    private var videoVariantPickerSheet: some View {
        let matchedVariants = engine.currentTrack?.videoVariants ?? []
        let matchedIDs = Set(matchedVariants.map(\.id))
        let otherWorkVideos = (engine.currentWork?.allVideos ?? []).filter { !matchedIDs.contains($0.id) }

        return NavigationStack {
            List {
                if !matchedVariants.isEmpty {
                    Section("此音軌對應的字幕影片") {
                        ForEach(matchedVariants) { variant in
                            videoVariantRow(variant)
                        }
                    }
                }

                if !otherWorkVideos.isEmpty {
                    Section("本作品其他影片") {
                        ForEach(otherWorkVideos) { variant in
                            videoVariantRow(variant)
                        }
                    }
                }

                if engine.hasCurrentTrackOrWorkSubtitles {
                    Section("文字字幕 / 台本") {
                        Button {
                            showVideoVariantSheet = false
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                                showSubtitlePickerSheet = true
                            }
                        } label: {
                            Label("選擇 .vtt / 台本檔案", systemImage: "captions.bubble")
                        }
                    }
                }

                if engine.isVideoModeEnabled {
                    Section {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Text("自動波形對齊 (\(engine.activeAudioSource.shortBadge))")
                                    .font(.subheadline.weight(.medium))
                                Spacer()
                                if engine.isAligningTracks {
                                    ProgressView()
                                        .scaleEffect(0.75)
                                } else {
                                    Text(String(format: "%+.2f 秒", engine.currentAutoAlignment.offset))
                                        .font(.subheadline.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                            }

                            HStack {
                                Text("手動音畫微調")
                                    .font(.subheadline.weight(.medium))
                                Spacer()
                                Text(String(format: "%+.2f 秒", engine.videoSyncOffset))
                                    .font(.subheadline.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }

                            HStack(spacing: 6) {
                                Button("-0.1s") { engine.adjustVideoSyncOffset(by: -0.10) }
                                Button("-0.05s") { engine.adjustVideoSyncOffset(by: -0.05) }
                                Button("歸零") { engine.setVideoSyncOffset(0) }
                                Button("+0.05s") { engine.adjustVideoSyncOffset(by: 0.05) }
                                Button("+0.1s") { engine.adjustVideoSyncOffset(by: 0.10) }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .font(.caption2.monospacedDigit())

                            Button {
                                engine.alignCurrentTrackSources(forceRecompute: true)
                            } label: {
                                Label("重新自動對齊所有音軌 (MP3 / FLAC / SEcut)", systemImage: "arrow.triangle.2.circlepath")
                                    .font(.caption)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            Text("系統會自動用人聲波形將 MP3、FLAC、SEcut 全數對齊到字幕影片，切換音質時自動平滑淡入淡出無縫銜接。")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 4)
                    }

                    Section {
                        Button(role: .destructive) {
                            engine.toggleVideoMode()
                            showVideoVariantSheet = false
                        } label: {
                            Label("關閉影片，切回封面顯示", systemImage: "photo")
                        }
                    }
                }
            }
            .navigationTitle("選擇字幕影片")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") {
                        showVideoVariantSheet = false
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func videoVariantRow(_ variant: VideoVariant) -> some View {
        let isSelected = engine.isVideoModeEnabled && engine.selectedVideoVariant?.id == variant.id

        return Button {
            engine.selectVideoVariant(variant)
            showVideoVariantSheet = false
        } label: {
            HStack(spacing: 12) {
                Image(systemName: isSelected ? "play.rectangle.fill" : "film")
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)

                VStack(alignment: .leading, spacing: 2) {
                    Text(variant.displayLabel)
                        .font(.body)
                        .foregroundStyle(.primary)
                    if variant.duration > 0 {
                        Text(TimeFormatterHelper.format(variant.duration))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer()

                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                }
            }
        }
    }

    // MARK: - Subtitle / 台本 Picker Sheet

    private var subtitlePickerSheet: some View {
        let matchedSubs = engine.currentTrack?.subtitles ?? []
        let matchedIDs = Set(matchedSubs.map(\.id))
        let otherSubs = (engine.currentWork?.allSubtitles ?? []).filter { !matchedIDs.contains($0.id) }

        return NavigationStack {
            List {
                if !matchedSubs.isEmpty {
                    Section("此音軌對應字幕 / 台本") {
                        ForEach(matchedSubs) { sub in
                            subtitlePickerRow(sub)
                        }
                    }
                }

                if !otherSubs.isEmpty {
                    Section("本作品其他台本 / 字幕檔案") {
                        ForEach(otherSubs) { sub in
                            subtitlePickerRow(sub)
                        }
                    }
                }

                if engine.isSubtitleModeEnabled {
                    Section {
                        Button(role: .destructive) {
                            engine.toggleSubtitleMode()
                            showSubtitlePickerSheet = false
                        } label: {
                            Label("關閉字幕，切回封面顯示", systemImage: "photo")
                        }
                    }
                }
            }
            .navigationTitle("選擇字幕 / 台本")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") {
                        showSubtitlePickerSheet = false
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func subtitlePickerRow(_ sub: SubtitleItem) -> some View {
        let isSelected = engine.isSubtitleModeEnabled && engine.selectedSubtitle?.id == sub.id
        return Button {
            engine.selectSubtitle(sub)
            showSubtitlePickerSheet = false
        } label: {
            HStack(spacing: 12) {
                Image(systemName: sub.kind == .timed ? "captions.bubble" : "doc.text")
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)

                VStack(alignment: .leading, spacing: 2) {
                    Text(sub.displayLabel)
                        .font(.body)
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                    Text("\(sub.sourceLabel) · \(sub.kind == .timed ? "時間軸同步字幕" : "純文字台本")")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                }
            }
        }
    }

    // MARK: - Helpers

    private func scheduleOverlayAutoHide() {
        overlayHideTask?.cancel()
        let task = DispatchWorkItem {
            withAnimation(.easeInOut(duration: 0.25)) {
                showVideoExpandOverlay = false
            }
        }
        overlayHideTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.5, execute: task)
    }

    private func updateAllowedOrientations() {
        if engine.isVideoModeEnabled {
            OrientationManager.shared.setAllowedOrientations([.portrait, .landscapeLeft, .landscapeRight])
        } else {
            OrientationManager.shared.setAllowedOrientations(.portrait, preferred: .portrait)
        }
    }
}
