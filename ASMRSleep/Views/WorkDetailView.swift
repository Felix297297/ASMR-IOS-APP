import SwiftUI
import UIKit

/// Image 5-inspired Work Detail page + Image 3-inspired Tags & Voice Actor chips (in our dark Apple Music glass aesthetic):
/// - Full edge-to-edge Apple Music cover-colored ambient backdrop
/// - Native left-edge swipe-to-go-back gesture
/// - Centered 4:3 (560x420) cover art (tappable to add/change custom cover)
/// - Wrapping Tag chips & Voice Actor chips with `+` add buttons
/// - Action row: Favorite ♥ | ▶ 播放 (strict 1->2->3) | + 播放列表
struct WorkDetailView: View {
    let work: WorkItem
    var onTapTag: ((String) -> Void)? = nil
    var onTapVoiceActor: ((String) -> Void)? = nil

    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var engine: AudioVideoSyncEngine
    @ObservedObject private var cacheObserver = RemoteCacheObserver.shared
    @ObservedObject private var progressStore = PlaybackProgressStore.shared
    @Environment(\.dismiss) private var dismiss

    @State private var palette: ArtworkPalette = .fallback
    @State private var showCoverSourceDialog: Bool = false
    @State private var showPhotoLibraryPicker: Bool = false
    @State private var showDocumentImagePicker: Bool = false
    @State private var showDeleteConfirmDialog: Bool = false
    @State private var showOfflineCacheDialog: Bool = false
    @State private var showTagEditor: Bool = false
    @State private var showVoiceActorEditor: Bool = false
    @State private var showPlaylistPicker: Bool = false
    @State private var workBrowserSource: FileBrowserSource?

    private var liveWork: WorkItem {
        library.works.first(where: { $0.id == work.id }) ?? work
    }

    private var effectiveCoverURL: URL? {
        library.coverURL(for: liveWork)
    }

    private var workTags: [String] {
        library.tags(for: work.id)
    }

    private var workVoiceActors: [String] {
        library.voiceActors(for: work.id)
    }

    private struct TrackDisplaySection: Identifiable {
        let id: String
        let title: String?
        let items: [(flatIndex: Int, displayNumber: Int, track: TrackItem)]
    }

    private var trackSections: [TrackDisplaySection] {
        let tracks = liveWork.tracks
        let hasNamedSection = tracks.contains { !($0.sectionName ?? "").isEmpty }
        guard hasNamedSection else {
            let items = tracks.enumerated().map { idx, trk in
                (flatIndex: idx, displayNumber: trk.orderIndex, track: trk)
            }
            return [TrackDisplaySection(id: "main", title: nil, items: items)]
        }

        var sections: [TrackDisplaySection] = []
        var currentKey: String?
        var currentItems: [(flatIndex: Int, displayNumber: Int, track: TrackItem)] = []

        for (idx, trk) in tracks.enumerated() {
            let rawSection = (trk.sectionName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let key = rawSection.isEmpty ? "本篇" : rawSection
            if key != currentKey {
                if let prevKey = currentKey, !currentItems.isEmpty {
                    sections.append(TrackDisplaySection(
                        id: "\(sections.count)-\(prevKey)",
                        title: prevKey,
                        items: currentItems
                    ))
                }
                currentKey = key
                currentItems = []
            }
            currentItems.append((flatIndex: idx, displayNumber: currentItems.count + 1, track: trk))
        }
        if let lastKey = currentKey, !currentItems.isEmpty {
            sections.append(TrackDisplaySection(
                id: "\(sections.count)-\(lastKey)",
                title: lastKey,
                items: currentItems
            ))
        }
        return sections
    }

    private var isFavorited: Bool {
        library.isFavorite(work.id)
    }

    private var savedProgress: WorkPlaybackProgress? {
        if engine.currentWork?.id == liveWork.id {
            if engine.currentTrackIndex > 0 || engine.currentTime >= 2.0 {
                return WorkPlaybackProgress(
                    workMetaKey: liveWork.metadataKey,
                    trackIndex: engine.currentTrackIndex,
                    positionSeconds: engine.currentTime,
                    durationSeconds: engine.duration,
                    audioSourceRaw: engine.activeAudioSource.rawValue,
                    updatedAt: Date()
                )
            }
        }
        return progressStore.progress(for: liveWork)
    }

    private var progressSummaryLabel: String? {
        guard let prog = savedProgress, !liveWork.tracks.isEmpty else { return nil }
        let safeIdx = min(max(prog.trackIndex, 0), liveWork.tracks.count - 1)
        let trk = liveWork.tracks[safeIdx]
        let timeStr = TimeFormatterHelper.format(prog.positionSeconds)
        if let sec = trk.sectionName, !sec.isEmpty {
            let numInSection = trackSections
                .first(where: { $0.title == sec })?
                .items.first(where: { $0.flatIndex == safeIdx })?.displayNumber ?? (safeIdx + 1)
            return "上次進度：\(sec) 第 \(numInSection) 軌 · \(timeStr)"
        }
        return "上次進度：第 \(safeIdx + 1) 軌 · \(timeStr)"
    }

    var body: some View {
        ZStack(alignment: .top) {
            appleMusicBackdrop
                .ignoresSafeArea()

            ScrollView {
                VStack(spacing: 18) {
                    Spacer().frame(height: 50)

                    // Centered 4:3 (560x420) Cover Art + Add/Change Cover button
                    Button {
                        showCoverSourceDialog = true
                    } label: {
                        ZStack(alignment: .bottomTrailing) {
                            CoverImageView(
                                url: effectiveCoverURL,
                                cornerRadius: 16,
                                aspectRatio: 4.0 / 3.0,
                                maxPixelSize: 960
                            )
                            .shadow(color: .black.opacity(0.38), radius: 24, x: 0, y: 14)

                            if effectiveCoverURL == nil {
                                VStack(spacing: 8) {
                                    Image(systemName: "photo.badge.plus")
                                        .font(.system(size: 30, weight: .medium))
                                    Text("新增封面")
                                        .font(.subheadline.weight(.semibold))
                                }
                                .foregroundStyle(.white.opacity(0.92))
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                            } else {
                                HStack(spacing: 4) {
                                    Image(systemName: "photo.badge.plus")
                                        .font(.caption.weight(.semibold))
                                    Text("封面")
                                        .font(.caption2.weight(.semibold))
                                }
                                .foregroundStyle(.white)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 6)
                                .background(.black.opacity(0.52), in: Capsule())
                                .overlay(
                                    Capsule().strokeBorder(.white.opacity(0.25), lineWidth: 0.6)
                                )
                                .padding(10)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .frame(maxWidth: 280)
                    .padding(.horizontal, 36)

                    // Work Title, Circle Name & Format Metadata
                    VStack(spacing: 6) {
                        Text(liveWork.title)
                            .font(.title3.weight(.bold))
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 24)

                        Text(liveWork.circleName)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.white.opacity(0.84))
                            .lineLimit(1)

                        Text(metadataLine)
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.62))
                            .padding(.top, 2)

                        // Remote work status & 1-tap offline cache control
                        if liveWork.isRemote {
                            remoteOfflineStatusPill
                                .padding(.top, 4)
                        }
                    }

                    // Action Row: ♥ Favorite | ▶ 播放 (strict 1->2->3) | + 播放列表
                    HStack(spacing: 18) {
                        Button {
                            library.toggleFavorite(work.id)
                        } label: {
                            Image(systemName: isFavorited ? "heart.fill" : "heart")
                                .font(.body.weight(.semibold))
                                .foregroundStyle(isFavorited ? Color(red: 1.0, green: 0.36, blue: 0.48) : Color.white)
                                .frame(width: 46, height: 46)
                                .background(.white.opacity(0.14), in: Circle())
                                .overlay(Circle().strokeBorder(.white.opacity(0.18), lineWidth: 0.6))
                        }
                        .buttonStyle(.plain)

                        Button {
                            let latestWork = library.works.first(where: { $0.id == work.id }) ?? work
                            if savedProgress != nil {
                                engine.playOrResume(work: latestWork)
                            } else {
                                engine.play(work: latestWork, startingAt: 0)
                            }
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "play.fill")
                                    .font(.subheadline.weight(.bold))
                                Text(savedProgress != nil ? "繼續播放" : "播放")
                                    .font(.subheadline.weight(.bold))
                            }
                            .frame(minWidth: 164)
                            .padding(.vertical, 13)
                            .padding(.horizontal, 24)
                            .background(Capsule().fill(Color.white))
                            .foregroundStyle(Color.black)
                        }
                        .buttonStyle(.plain)

                        Button {
                            showPlaylistPicker = true
                        } label: {
                            Image(systemName: "text.badge.plus")
                                .font(.body.weight(.semibold))
                                .foregroundStyle(.white)
                                .frame(width: 46, height: 46)
                                .background(.white.opacity(0.14), in: Circle())
                                .overlay(Circle().strokeBorder(.white.opacity(0.18), lineWidth: 0.6))
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.top, 2)

                    if let progressSummary = progressSummaryLabel {
                        Text(progressSummary)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.white.opacity(0.66))
                            .padding(.top, -6)
                    }

                    // Image 3-inspired Tags & Voice Actors chips (styled in our Apple Music dark glass theme!)
                    metadataChipsSection
                        .padding(.horizontal, 18)

                    // Track List (strict 1, 2, 3... order; splits into Apple Music-style 本篇 / 附錄 sections when bonus tracks exist!)
                    LazyVStack(spacing: 0) {
                        ForEach(Array(trackSections.enumerated()), id: \.element.id) { secIdx, section in
                            if let sectionTitle = section.title {
                                Text(sectionTitle)
                                    .font(.headline.weight(.bold))
                                    .foregroundStyle(.white)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 18)
                                    .padding(.top, secIdx == 0 ? 8 : 26)
                                    .padding(.bottom, 6)
                            } else {
                                Divider()
                                    .overlay(Color.white.opacity(0.14))
                            }

                            ForEach(section.items, id: \.track.id) { entry in
                                let index = entry.flatIndex
                                let track = entry.track
                                let isThisTrackPlaying = (engine.currentWork?.id == liveWork.id && engine.currentTrackIndex == index)

                                Button {
                                    engine.play(work: liveWork, startingAt: index)
                                } label: {
                                    HStack(spacing: 14) {
                                        Group {
                                            if isThisTrackPlaying {
                                                Image(systemName: engine.isPlaying ? "waveform" : "pause.fill")
                                                    .font(.caption.weight(.bold))
                                                    .foregroundStyle(.white)
                                            } else {
                                                Text("\(entry.displayNumber)")
                                                    .font(.subheadline.monospacedDigit())
                                                    .foregroundStyle(.white.opacity(0.58))
                                            }
                                        }
                                        .frame(width: 26, alignment: .center)

                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(track.title)
                                                .font(.body.weight(isThisTrackPlaying ? .semibold : .regular))
                                                .foregroundStyle(.white)
                                                .lineLimit(2)
                                                .multilineTextAlignment(.leading)

                                            if track.hasVideo || track.hasSubtitles {
                                                HStack(spacing: 8) {
                                                    if track.hasVideo {
                                                        HStack(spacing: 3) {
                                                            Image(systemName: "play.rectangle")
                                                                .font(.caption2)
                                                            Text(track.videoVariants.count > 1 ? "字幕視頻 (\(track.videoVariants.count))" : "字幕視頻")
                                                                .font(.caption2)
                                                        }
                                                    }
                                                    if track.hasSubtitles {
                                                        HStack(spacing: 3) {
                                                            Image(systemName: "captions.bubble")
                                                                .font(.caption2)
                                                            Text(track.subtitles.count > 1 ? "字幕/台本 (\(track.subtitles.count))" : "字幕/台本")
                                                                .font(.caption2)
                                                        }
                                                    }
                                                }
                                                .foregroundStyle(.white.opacity(0.60))
                                            }
                                        }

                                        Spacer()

                                        if track.duration > 0 {
                                            Text(TimeFormatterHelper.format(track.duration))
                                                .font(.caption.monospacedDigit())
                                                .foregroundStyle(.white.opacity(0.60))
                                        }
                                    }
                                    .padding(.horizontal, 18)
                                    .padding(.vertical, 13)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)

                                Divider()
                                    .overlay(Color.white.opacity(0.14))
                                    .padding(.leading, 56)
                            }
                        }
                    }
                    .padding(.top, 2)

                    Text(liveWork.totalDuration > 0
                         ? "\(liveWork.tracks.count) 個音軌，\(TimeFormatterHelper.formatDurationSummary(liveWork.totalDuration))"
                         : "\(liveWork.tracks.count) 個音軌")
                        .font(.footnote)
                        .foregroundStyle(.white.opacity(0.60))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 18)
                        .padding(.top, 4)
                        .padding(.bottom, engine.currentWork != nil ? 120 : 40)
                }
            }

            // Floating translucent top navigation bar
            HStack {
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 40, height: 40)
                        .background(.white.opacity(0.14), in: Circle())
                        .overlay(Circle().strokeBorder(.white.opacity(0.18), lineWidth: 0.6))
                }

                Spacer()

                Menu {
                    Button {
                        showTagEditor = true
                    } label: {
                        Label("編輯標籤", systemImage: "tag")
                    }

                    Button {
                        showVoiceActorEditor = true
                    } label: {
                        Label("編輯配音員", systemImage: "mic")
                    }

                    Button {
                        showPlaylistPicker = true
                    } label: {
                        Label("加入播放列表", systemImage: "text.badge.plus")
                    }

                    Button {
                        workBrowserSource = library.browserSource(for: liveWork)
                    } label: {
                        Label("瀏覽作品全部檔案與圖片", systemImage: "folder")
                    }

                    if savedProgress != nil {
                        Button {
                            let latestWork = library.works.first(where: { $0.id == work.id }) ?? work
                            engine.play(work: latestWork, startingAt: 0)
                        } label: {
                            Label("從頭開始播放", systemImage: "arrow.counterclockwise")
                        }
                    }

                    Menu {
                        Button {
                            showPhotoLibraryPicker = true
                        } label: {
                            Label("從相簿新增／更換封面", systemImage: "photo.on.rectangle")
                        }

                        Button {
                            showDocumentImagePicker = true
                        } label: {
                            Label("從「檔案」選擇封面圖片", systemImage: "folder")
                        }

                        if library.hasCustomCover(for: work) {
                            Button(role: .destructive) {
                                let restored = library.removeCustomCover(for: work)
                                engine.updateCover(forWorkID: work.id, coverURL: restored)
                                refreshAmbientPalette()
                            } label: {
                                Label("恢復預設封面", systemImage: "arrow.uturn.backward")
                            }
                        }
                    } label: {
                        Label("作品封面", systemImage: "photo")
                    }

                    Divider()

                    Button(role: .destructive) {
                        showDeleteConfirmDialog = true
                    } label: {
                        Label("刪除作品", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 40, height: 40)
                        .background(.white.opacity(0.14), in: Circle())
                        .overlay(Circle().strokeBorder(.white.opacity(0.18), lineWidth: 0.6))
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
        }
        .background(InteractivePopGestureEnabler())
        .navigationBarBackButtonHidden(true)
        .toolbar(.hidden, for: .navigationBar)
        .background(
            Color.clear
                .confirmationDialog("設定作品封面", isPresented: $showCoverSourceDialog, titleVisibility: .visible) {
                    Button("從相簿選擇圖片") {
                        showPhotoLibraryPicker = true
                    }
                    Button("從「檔案」選擇圖片") {
                        showDocumentImagePicker = true
                    }
                    if library.hasCustomCover(for: liveWork) {
                        Button("恢復預設封面", role: .destructive) {
                            let restored = library.removeCustomCover(for: liveWork)
                            engine.updateCover(forWorkID: liveWork.id, coverURL: restored)
                            refreshAmbientPalette()
                        }
                    }
                    Button("取消", role: .cancel) {}
                }
        )
        .background(
            Color.clear
                .confirmationDialog("確定要刪除此作品？", isPresented: $showDeleteConfirmDialog, titleVisibility: .visible) {
                    Button(liveWork.isRemote ? "從 App 列表隱藏（保留伺服器檔案）" : "僅從 App 移除（保留檔案）", role: .destructive) {
                        engine.stopIfPlaying(workID: liveWork.id)
                        library.removeWorkFromLibrary(liveWork)
                        dismiss()
                    }
                    if !liveWork.isRemote {
                        Button("永久刪除整個作品資料夾", role: .destructive) {
                            engine.stopIfPlaying(workID: liveWork.id)
                            library.deleteWorkPermanently(liveWork)
                            dismiss()
                        }
                    }
                    Button("取消", role: .cancel) {}
                } message: {
                    Text("「\(liveWork.title)」")
                }
        )
        .sheet(isPresented: $showOfflineCacheDialog) {
            OfflineCacheOptionsSheet(
                work: liveWork,
                preferredAudio: engine.preferredAudioSource
            )
        }
        .sheet(isPresented: $showPhotoLibraryPicker) {
            PhotoLibraryImagePicker { image in
                applySelectedCoverImage(image)
            }
            .ignoresSafeArea()
        }
        .sheet(isPresented: $showDocumentImagePicker) {
            DocumentImagePicker { image in
                applySelectedCoverImage(image)
            }
            .ignoresSafeArea()
        }
        .sheet(isPresented: $showTagEditor) {
            MetadataChipEditorSheet(
                title: "編輯作品標籤",
                placeholder: "輸入標籤（可用逗號分隔多個）",
                currentItems: workTags,
                suggestions: library.allKnownTags,
                onAdd: { item in library.addTag(item, to: work.id) },
                onRemove: { item in library.removeTag(item, from: work.id) }
            )
        }
        .sheet(isPresented: $showVoiceActorEditor) {
            MetadataChipEditorSheet(
                title: "編輯配音員 / 聲優",
                placeholder: "輸入配音員名稱（可用逗號分隔）",
                currentItems: workVoiceActors,
                suggestions: library.allKnownVoiceActors,
                onAdd: { item in library.addVoiceActor(item, to: work.id) },
                onRemove: { item in library.removeVoiceActor(item, from: work.id) }
            )
        }
        .sheet(isPresented: $showPlaylistPicker) {
            AddWorkToPlaylistSheet(workID: work.id)
                .environmentObject(library)
        }
        .sheet(item: $workBrowserSource) { source in
            FullFileBrowserSheet(
                source: source,
                onSetImageAsCover: { image in
                    applySelectedCoverImage(image)
                }
            )
        }
        .onAppear {
            refreshAmbientPalette()
            cacheObserver.refreshOfflineStatus(for: liveWork, preferredAudio: engine.preferredAudioSource)
        }
        .onChange(of: effectiveCoverURL?.absoluteString) { _ in
            refreshAmbientPalette()
        }
        .onChange(of: cacheObserver.mediaCacheBytes) { _ in
            cacheObserver.refreshOfflineStatus(for: liveWork, preferredAudio: engine.preferredAudioSource)
        }
    }

    @ViewBuilder
    private var remoteOfflineStatusPill: some View {
        let isDownloadingThis = (cacheObserver.downloadingWorkID == liveWork.id)
        let state = cacheObserver.cachedOfflineState(for: liveWork.id)

        if isDownloadingThis {
            HStack(spacing: 8) {
                Button {
                    showOfflineCacheDialog = true
                } label: {
                    HStack(spacing: 8) {
                        ProgressView(value: cacheObserver.downloadingWorkProgress)
                            .tint(.white)
                            .frame(width: 68)
                        Text(cacheObserver.downloadingWorkStatus ?? "快取中…")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.white)
                    }
                }
                .buttonStyle(.plain)

                Button {
                    cacheObserver.cancelOfflineWorkDownload()
                    cacheObserver.refreshOfflineStatus(for: liveWork, preferredAudio: engine.preferredAudioSource)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.85))
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(.black.opacity(0.38), in: Capsule())
        } else {
            Button {
                showOfflineCacheDialog = true
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: state.isCached ? "checkmark.circle.fill" : (state.hasAnyCachedFiles ? "arrow.down.circle" : "wifi"))
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(
                            state.isCached
                            ? Color(red: 0.35, green: 0.90, blue: 0.58)
                            : (state.hasAnyCachedFiles ? Color.orange : .white.opacity(0.85))
                        )
                    Text(state.pillLabel)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.88))
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 5)
                .background(.white.opacity(0.14), in: Capsule())
                .overlay(Capsule().strokeBorder(.white.opacity(0.20), lineWidth: 0.5))
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - Image 3-inspired Tags & Voice Actors Chips (in our Apple Music Glass Aesthetic)

    private var metadataChipsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Tags Row
            FlowLayout(horizontalSpacing: 7, verticalSpacing: 7) {
                ForEach(workTags, id: \.self) { tag in
                    Button {
                        onTapTag?(tag)
                    } label: {
                        Text(tag)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.white.opacity(0.92))
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                            .background(
                                Capsule()
                                    .fill(.white.opacity(0.14))
                                    .overlay(Capsule().strokeBorder(.white.opacity(0.20), lineWidth: 0.6))
                            )
                    }
                    .buttonStyle(.plain)
                }

                // `+` Add Tag chip (like Image 3!)
                Button {
                    showTagEditor = true
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "plus")
                            .font(.caption2.weight(.bold))
                        if workTags.isEmpty {
                            Text("標籤")
                                .font(.caption.weight(.medium))
                        }
                    }
                    .foregroundStyle(.white.opacity(0.9))
                    .padding(.horizontal, workTags.isEmpty ? 11 : 9)
                    .padding(.vertical, 6)
                    .background(
                        Capsule()
                            .fill(Color.accentColor.opacity(0.45))
                            .overlay(Capsule().strokeBorder(.white.opacity(0.24), lineWidth: 0.6))
                    )
                }
                .buttonStyle(.plain)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            // Voice Actors (配音員 / 聲優) Row — softly emerald-tinted glass pills echoing Image 3's green VA badge
            FlowLayout(horizontalSpacing: 7, verticalSpacing: 7) {
                ForEach(workVoiceActors, id: \.self) { va in
                    Button {
                        onTapVoiceActor?(va)
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "mic.fill")
                                .font(.system(size: 10, weight: .semibold))
                            Text(va)
                                .font(.caption.weight(.semibold))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Color(red: 0.14, green: 0.52, blue: 0.36).opacity(0.68))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .strokeBorder(.white.opacity(0.22), lineWidth: 0.6)
                                )
                        )
                    }
                    .buttonStyle(.plain)
                }

                // `+` Add Voice Actor chip
                Button {
                    showVoiceActorEditor = true
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: workVoiceActors.isEmpty ? "mic.badge.plus" : "plus")
                            .font(.caption2.weight(.bold))
                        if workVoiceActors.isEmpty {
                            Text("配音員")
                                .font(.caption.weight(.medium))
                        }
                    }
                    .foregroundStyle(.white.opacity(0.9))
                    .padding(.horizontal, workVoiceActors.isEmpty ? 11 : 9)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color(red: 0.14, green: 0.52, blue: 0.36).opacity(0.35))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(.white.opacity(0.20), lineWidth: 0.6)
                            )
                    )
                }
                .buttonStyle(.plain)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var appleMusicBackdrop: some View {
        LinearGradient(
            stops: [
                .init(color: palette.top, location: 0.0),
                .init(color: palette.middle, location: 0.52),
                .init(color: palette.bottom, location: 1.0)
            ],
            startPoint: .top,
            endPoint: .bottom
        )
        .overlay(
            LinearGradient(
                colors: [
                    Color.black.opacity(0.08),
                    Color.black.opacity(0.20),
                    Color.black.opacity(0.32)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        )
    }

    private func applySelectedCoverImage(_ image: UIImage) {
        if let savedURL = library.setCustomCover(image: image, for: work) {
            engine.updateCover(forWorkID: work.id, coverURL: savedURL)
            refreshAmbientPalette()
        }
    }

    private func refreshAmbientPalette() {
        let targetURL = effectiveCoverURL
        let extracted = ArtworkColorCache.shared.palette(for: targetURL)
        withAnimation(.easeInOut(duration: 0.35)) {
            palette = extracted
        }
        if let targetURL, targetURL.isRemoteASMRURL {
            Task {
                let asyncPalette = await ArtworkColorCache.shared.paletteAsync(for: targetURL)
                await MainActor.run {
                    withAnimation(.easeInOut(duration: 0.35)) {
                        palette = asyncPalette
                    }
                }
            }
        }
    }

    private var metadataLine: String {
        var parts: [String] = []
        let formatBadges = work.availableAudioSources.map(\.shortBadge)
        if !formatBadges.isEmpty {
            parts.append(formatBadges.joined(separator: " / "))
        }
        if work.hasAnyVideo {
            parts.append("字幕視頻")
        }
        if work.hasAnySubtitles {
            parts.append("字幕/台本")
        }
        return parts.joined(separator: " · ")
    }
}

/// Clean reusable editor sheet for adding/removing Tags or Voice Actors on a work.
struct MetadataChipEditorSheet: View {
    let title: String
    let placeholder: String
    let currentItems: [String]
    let suggestions: [String]
    let onAdd: (String) -> Void
    let onRemove: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var inputText: String = ""

    private var unusedSuggestions: [String] {
        suggestions.filter { !currentItems.contains($0) }
    }

    var body: some View {
        NavigationStack {
            List {
                Section("新增項目") {
                    HStack(spacing: 10) {
                        TextField(placeholder, text: $inputText)
                            .submitLabel(.done)
                            .onSubmit {
                                commitInput()
                            }

                        Button("加入") {
                            commitInput()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }

                if !currentItems.isEmpty {
                    Section("目前已加入（點擊移除）") {
                        FlowLayout(horizontalSpacing: 8, verticalSpacing: 8) {
                            ForEach(currentItems, id: \.self) { item in
                                Button {
                                    onRemove(item)
                                } label: {
                                    HStack(spacing: 5) {
                                        Text(item)
                                            .font(.subheadline)
                                        Image(systemName: "xmark.circle.fill")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                                    .background(Capsule().fill(Color.white.opacity(0.12)))
                                    .foregroundStyle(.primary)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }

                if !unusedSuggestions.isEmpty {
                    Section("快速選取已用過的項目") {
                        FlowLayout(horizontalSpacing: 8, verticalSpacing: 8) {
                            ForEach(unusedSuggestions, id: \.self) { item in
                                Button {
                                    onAdd(item)
                                } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: "plus")
                                            .font(.caption2.weight(.bold))
                                        Text(item)
                                            .font(.subheadline)
                                    }
                                    .padding(.horizontal, 11)
                                    .padding(.vertical, 6)
                                    .background(Capsule().fill(Color.accentColor.opacity(0.22)))
                                    .foregroundStyle(.primary)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") {
                        commitInput()
                        dismiss()
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func commitInput() {
        let separators = CharacterSet(charactersIn: ",，、;；")
        let parts = inputText.components(separatedBy: separators)
        for part in parts {
            let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                onAdd(trimmed)
            }
        }
        inputText = ""
    }
}

/// Sheet to add/remove a work from custom playlists or create a new playlist inline.
struct AddWorkToPlaylistSheet: View {
    let workID: String

    @EnvironmentObject private var library: LibraryStore
    @Environment(\.dismiss) private var dismiss

    @State private var newName: String = ""

    var body: some View {
        NavigationStack {
            List {
                Section("建立新播放列表並加入") {
                    HStack(spacing: 10) {
                        TextField("輸入列表名稱…", text: $newName)
                            .submitLabel(.done)
                            .onSubmit { createAndAdd() }

                        Button("建立") {
                            createAndAdd()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }

                if !library.playlists.isEmpty {
                    Section("選擇播放列表") {
                        ForEach(library.playlists) { playlist in
                            let included = library.isWork(workID, inPlaylist: playlist.id)
                            Button {
                                library.toggleWork(workID, inPlaylist: playlist.id)
                            } label: {
                                HStack {
                                    Label(playlist.name, systemImage: "music.note.list")
                                        .foregroundStyle(.primary)
                                    Spacer()
                                    if included {
                                        Image(systemName: "checkmark")
                                            .foregroundStyle(Color.accentColor)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("加入播放列表")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") {
                        dismiss()
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func createAndAdd() {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        library.createPlaylist(name: trimmed, initialWorkID: workID)
        newName = ""
    }
}

/// Interactive Offline Cache Options Sheet:
/// - Toggle whether to include Bonus / 附錄 / 特典 tracks (`includeBonus`) and Subtitle Videos (`includeVideos`)
/// - Stop active download OR clear ALL cached files of this work at any time (even if currently downloading or only partially cached!)
private struct OfflineCacheOptionsSheet: View {
    let work: WorkItem
    let preferredAudio: AudioSourceType

    @ObservedObject private var cacheObserver = RemoteCacheObserver.shared
    @Environment(\.dismiss) private var dismiss

    @State private var includeBonus: Bool = false
    @State private var includeVideos: Bool = false
    @State private var isClearing: Bool = false

    private var state: OfflineWorkCacheState {
        cacheObserver.cachedOfflineState(for: work.id)
    }

    private var isDownloadingThis: Bool {
        cacheObserver.downloadingWorkID == work.id
    }

    private var mainCount: Int {
        work.mainTracks.count
    }

    private var bonusCount: Int {
        work.bonusTracks.count
    }

    private var targetVideoCount: Int {
        let tracks = (includeBonus || work.mainTracks.isEmpty) ? work.tracks : work.mainTracks
        return tracks.reduce(0) { $0 + $1.videoVariants.count }
    }

    private var selectionAlreadyCached: Bool {
        state.isSelectionAlreadyCached(includeBonus: includeBonus, includeVideos: includeVideos)
    }

    var body: some View {
        NavigationStack {
            List {
                if isDownloadingThis {
                    Section("正在快取離線") {
                        VStack(alignment: .leading, spacing: 8) {
                            ProgressView(value: cacheObserver.downloadingWorkProgress)
                            Text(cacheObserver.downloadingWorkStatus ?? "快取中…")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 4)

                        Button {
                            cacheObserver.cancelOfflineWorkDownload()
                            cacheObserver.refreshOfflineStatus(for: work, preferredAudio: preferredAudio)
                        } label: {
                            Label("停止快取（保留已下載部分）", systemImage: "stop.circle")
                                .foregroundStyle(.orange)
                        }
                    }
                } else {
                    Section {
                        if mainCount > 0 {
                            HStack {
                                Label("本篇音軌與字幕（\(mainCount) 軌）", systemImage: "waveform")
                                Spacer()
                                if state.mainAudioCached {
                                    Label("已快取", systemImage: "checkmark.circle.fill")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(Color(red: 0.35, green: 0.90, blue: 0.58))
                                } else {
                                    Text("必選")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }

                        if work.hasBonusTracks {
                            Toggle(isOn: $includeBonus) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("包含「\(work.bonusSectionDisplayName)」（\(bonusCount) 軌）")
                                    if state.bonusAudioCached {
                                        Text("已離線快取")
                                            .font(.caption2)
                                            .foregroundStyle(Color(red: 0.35, green: 0.90, blue: 0.58))
                                    } else {
                                        Text("不勾選可大幅節省手機空間與下載時間")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .disabled(mainCount == 0)
                        }

                        if work.hasAnyVideo {
                            Toggle(isOn: $includeVideos) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("包含字幕影片（\(max(targetVideoCount, work.allVideos.count)) 部）")
                                    if state.mainVideoCached && (!includeBonus || state.bonusVideoCached) {
                                        Text("已離線快取")
                                            .font(.caption2)
                                            .foregroundStyle(Color(red: 0.35, green: 0.90, blue: 0.58))
                                    } else {
                                        Text("檔案較大，僅看字幕影片時才需要開啟")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    } header: {
                        Text("選擇要離線快取的內容")
                    } footer: {
                        Text("快取完成後存於永久離線區，斷 Wi-Fi 或熄電腦均可照常播放，不會被自動清除。")
                    }

                    Section {
                        if selectionAlreadyCached {
                            HStack {
                                Spacer()
                                Label("所選項目均已離線快取", systemImage: "checkmark.circle.fill")
                                    .font(.body.weight(.semibold))
                                    .foregroundStyle(Color(red: 0.35, green: 0.90, blue: 0.58))
                                Spacer()
                            }
                        } else {
                            Button {
                                cacheObserver.startOfflineDownload(
                                    for: work,
                                    preferredAudio: preferredAudio,
                                    includeVideos: includeVideos,
                                    includeBonus: mainCount == 0 ? true : includeBonus
                                )
                                dismiss()
                            } label: {
                                HStack {
                                    Spacer()
                                    Label(
                                        state.hasAnyCachedFiles ? "繼續 / 補快取所選項目" : "開始離線快取",
                                        systemImage: "arrow.down.circle.fill"
                                    )
                                    .font(.body.weight(.semibold))
                                    Spacer()
                                }
                            }
                        }
                    }
                }

                if state.hasAnyCachedFiles || isDownloadingThis {
                    Section {
                        Button(role: .destructive) {
                            isClearing = true
                            Task {
                                await cacheObserver.removeAllCache(for: work, preferredAudio: preferredAudio)
                                isClearing = false
                                dismiss()
                            }
                        } label: {
                            HStack {
                                Label(
                                    isDownloadingThis ? "停止並清除此作品全部快取" : "清除此作品快取",
                                    systemImage: "trash"
                                )
                                Spacer()
                                if isClearing {
                                    ProgressView()
                                        .scaleEffect(0.8)
                                } else if state.cachedBytes > 0 {
                                    Text("釋放 \(RemoteCacheObserver.formatBytes(state.cachedBytes))")
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .disabled(isClearing)
                    } footer: {
                        Text("無論正在快取、快取了一半或已完整快取，都可隨時停止並釋放此作品在手機上的快取空間（不會刪除伺服器原檔）。")
                    }
                }
            }
            .navigationTitle("離線快取管理")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") {
                        dismiss()
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
        .onAppear {
            cacheObserver.refreshOfflineStatus(for: work, preferredAudio: preferredAudio)
            let s = cacheObserver.cachedOfflineState(for: work.id)
            includeBonus = (mainCount == 0) || (work.hasBonusTracks && s.bonusAudioCached)
            includeVideos = work.hasAnyVideo && s.mainVideoCached && (!work.hasBonusTracks || !includeBonus || s.bonusVideoCached)
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}
