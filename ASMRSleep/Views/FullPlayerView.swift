import SwiftUI
import UIKit

/// Image 3-inspired Full-Screen Now Playing sheet customized for ASMR sleep playback:
/// - Center switches between 4:3 Cover Art and Muted Subtitle Video (synced with FLAC/MP3/SEcut)
/// - Tap video -> shows bottom-right Fullscreen Expand button; rotating phone horizontally also enters fullscreen
/// - Bottom-Left: Video toggle (tap) / Video variant picker (long-press, like Image 4)
/// - Bottom-Center: AirPlay / Audio Route Picker
/// - Bottom-Right: Audio Quality / Source Switcher (FLAC / MP3 / SEcut)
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

    @State private var dragSeekValue: Double = 0
    @State private var isDraggingSlider: Bool = false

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
                    .padding(.bottom, 16)

                // Center Media Area: Cover Art OR Synchronized Subtitle Video
                centerMediaView
                    .padding(.horizontal, 24)

                Spacer(minLength: 16)

                // Track Info + Sleep Timer + More Menu
                trackInfoRow
                    .padding(.horizontal, 28)

                // Progress Scrubber (0:01 ... -4:11)
                progressScrubber
                    .padding(.horizontal, 28)
                    .padding(.top, 18)

                // Main Transport Controls (<<  |>  >>)
                transportControls
                    .padding(.top, 22)

                // System Volume Slider
                SystemVolumeSlider()
                    .padding(.horizontal, 28)
                    .padding(.top, 24)

                // Custom Bottom 3-Button Row:
                // Left: Video Toggle (tap) / Variant Picker (long-press)
                // Center: AirPlay
                // Right: MP3 / FLAC / SEcut selector
                bottomControlsRow
                    .padding(.horizontal, 36)
                    .padding(.top, 20)
                    .padding(.bottom, 28)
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
    }

    // MARK: - Center Media View (Cover Art vs Subtitle Video)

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

                    // Active variant badge (top-left when overlay visible)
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

                    // Bottom-right Fullscreen Expand button (revealed when tapping the video!)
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
            } else {
                // 4:3 (560x420) DLsite Cover Art with subtle Apple Music play/pause scale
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
        .frame(height: 270)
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
                        Label("選擇字幕影片版本", systemImage: "film.stack")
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
                    Text("同步載入中…")
                } else {
                    Text(TimeFormatterHelper.formatRemaining(current: displayTime, total: engine.duration))
                }
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.white.opacity(0.62))
        }
    }

    // MARK: - Transport Controls

    private var transportControls: some View {
        HStack(spacing: 52) {
            Button {
                engine.previousTrack()
            } label: {
                Image(systemName: "backward.fill")
                    .font(.system(size: 32))
                    .foregroundStyle(.white)
                    .frame(width: 52, height: 52)
            }
            .buttonStyle(.plain)

            Button {
                engine.togglePlayPause()
            } label: {
                Image(systemName: engine.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 46))
                    .foregroundStyle(.white)
                    .frame(width: 68, height: 68)
            }
            .buttonStyle(.plain)

            Button {
                engine.nextTrack(userInitiated: true)
            } label: {
                Image(systemName: "forward.fill")
                    .font(.system(size: 32))
                    .foregroundStyle(.white)
                    .frame(width: 52, height: 52)
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - Custom Bottom 3-Button Row

    private var bottomControlsRow: some View {
        HStack {
            // 1. Bottom-Left: Video Toggle (Tap) + Video Variant Selector (Long-Press!)
            videoToggleButton

            Spacer()

            // 2. Bottom-Center: AirPlay / Audio Output Route
            AirPlayRoutePicker(tintColor: UIColor.white.withAlphaComponent(0.85))
                .frame(width: 36, height: 36)

            Spacer()

            // 3. Bottom-Right: Audio Quality / Source Switcher (MP3 / FLAC / SEcut)
            audioSourceMenuButton
        }
    }

    private var videoToggleButton: some View {
        let enabled = engine.hasCurrentTrackOrWorkVideo
        let active = engine.isVideoModeEnabled
        let variantCount = (engine.currentTrack?.videoVariants.count ?? 0)

        return ZStack(alignment: .topTrailing) {
            VStack(spacing: 3) {
                Image(systemName: active ? "play.rectangle.fill" : "play.rectangle")
                    .font(.system(size: 21, weight: .medium))
                    .foregroundStyle(
                        !enabled
                        ? Color.white.opacity(0.28)
                        : (active ? Color.black : Color.white.opacity(0.85))
                    )
                    .frame(width: 44, height: 36)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(active ? Color.white : Color.clear)
                    )
            }

            // Tiny dot badge indicating multiple video versions are available via long-press
            if enabled && (variantCount > 1 || (engine.currentWork?.allVideos.count ?? 0) > 1) {
                Circle()
                    .fill(active ? Color.accentColor : Color.white.opacity(0.75))
                    .frame(width: 6, height: 6)
                    .offset(x: -2, y: 2)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            guard enabled else { return }
            engine.toggleVideoMode()
        }
        .onLongPressGesture(minimumDuration: 0.35) {
            guard enabled else { return }
            let haptic = UIImpactFeedbackGenerator(style: .medium)
            haptic.impactOccurred()
            showVideoVariantSheet = true
        }
        .accessibilityLabel("播放字幕影片（按住選擇影片版本）")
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
        .disabled(available.count <= 1)
        .opacity(available.count <= 1 ? 0.65 : 1.0)
    }

    // MARK: - Long-Press Video Variant Picker Sheet (Image 4 variants!)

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
                                Label("重新自動對齊所有音軌 (MP3 / FLAC / SEcut)", systemImage: "waveform.badge.magnifyingglass")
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
