import SwiftUI
import UIKit

/// Image 5-inspired Work Detail page:
/// - Full edge-to-edge Apple Music cover-colored ambient backdrop (top to bottom)
/// - Native left-edge swipe-to-go-back gesture enabled
/// - Centered 4:3 (560x420) cover art (tappable to add/change custom cover)
/// - Strict sequential Play button (1 -> 2 -> 3, no in-work shuffle)
struct WorkDetailView: View {
    let work: WorkItem

    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var engine: AudioVideoSyncEngine
    @Environment(\.dismiss) private var dismiss

    @State private var palette: ArtworkPalette = .fallback
    @State private var showCoverSourceDialog: Bool = false
    @State private var showPhotoLibraryPicker: Bool = false
    @State private var showDocumentImagePicker: Bool = false
    @State private var showDeleteConfirmDialog: Bool = false

    private var effectiveCoverURL: URL? {
        library.coverURL(for: work)
    }

    var body: some View {
        ZStack(alignment: .top) {
            // Full-screen Apple Music style cover-colored backdrop (fills entire outer area top to bottom!)
            appleMusicBackdrop
                .ignoresSafeArea()

            ScrollView {
                VStack(spacing: 20) {
                    // Top custom bar spacing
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
                    .frame(maxWidth: 290)
                    .padding(.horizontal, 36)

                    // Work Title, Circle Name & Format Metadata
                    VStack(spacing: 6) {
                        Text(work.title)
                            .font(.title3.weight(.bold))
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 24)

                        Text(work.circleName)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.white.opacity(0.84))
                            .lineLimit(1)

                        Text(metadataLine)
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.62))
                            .padding(.top, 2)
                    }

                    // Action Row: Primary Play button only (strict 1 -> 2 -> 3 order, no in-work shuffle!)
                    HStack(spacing: 16) {
                        Button {
                            let latestWork = library.works.first(where: { $0.id == work.id }) ?? work
                            engine.play(work: latestWork, startingAt: 0)
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "play.fill")
                                    .font(.subheadline.weight(.bold))
                                Text("播放")
                                    .font(.subheadline.weight(.bold))
                            }
                            .frame(minWidth: 168)
                            .padding(.vertical, 13)
                            .padding(.horizontal, 24)
                            .background(Capsule().fill(Color.white))
                            .foregroundStyle(Color.black)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.top, 2)

                    // Track List (strict 1, 2, 3... order with auto-extracted titles)
                    LazyVStack(spacing: 0) {
                        Divider()
                            .overlay(Color.white.opacity(0.14))

                        ForEach(Array(work.tracks.enumerated()), id: \.element.id) { index, track in
                            let isThisTrackPlaying = (engine.currentWork?.id == work.id && engine.currentTrackIndex == index)

                            Button {
                                let latestWork = library.works.first(where: { $0.id == work.id }) ?? work
                                engine.play(work: latestWork, startingAt: index)
                            } label: {
                                HStack(spacing: 14) {
                                    Group {
                                        if isThisTrackPlaying {
                                            Image(systemName: engine.isPlaying ? "waveform" : "pause.fill")
                                                .font(.caption.weight(.bold))
                                                .foregroundStyle(.white)
                                        } else {
                                            Text("\(track.orderIndex)")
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

                                        if track.hasVideo {
                                            HStack(spacing: 4) {
                                                Image(systemName: "captions.bubble")
                                                    .font(.caption2)
                                                Text(track.videoVariants.count > 1 ? "字幕視頻 (\(track.videoVariants.count) 種)" : "字幕視頻")
                                                    .font(.caption2)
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
                    .padding(.top, 6)

                    // Footer summary (matching Image 5 bottom)
                    Text("\(work.tracks.count) 個音軌，\(TimeFormatterHelper.formatDurationSummary(work.totalDuration))")
                        .font(.footnote)
                        .foregroundStyle(.white.opacity(0.60))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 18)
                        .padding(.top, 4)
                        .padding(.bottom, engine.currentWork != nil ? 120 : 40)
                }
            }

            // Floating translucent top navigation bar (Image 5 style: Back `<` on left, `...` menu on right)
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
                    Section("作品封面") {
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
                    }

                    Section("預設音質 / 音軌來源") {
                        ForEach(work.availableAudioSources) { source in
                            Button {
                                engine.preferredAudioSource = source
                                if engine.currentWork?.id == work.id {
                                    engine.selectAudioSource(source)
                                }
                            } label: {
                                if engine.preferredAudioSource == source {
                                    Label(source.displayName, systemImage: "checkmark")
                                } else {
                                    Text(source.displayName)
                                }
                            }
                        }
                    }

                    Section {
                        Button(role: .destructive) {
                            showDeleteConfirmDialog = true
                        } label: {
                            Label("刪除作品", systemImage: "trash")
                        }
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
        .confirmationDialog("設定作品封面", isPresented: $showCoverSourceDialog, titleVisibility: .visible) {
            Button("從相簿選擇圖片") {
                showPhotoLibraryPicker = true
            }
            Button("從「檔案」選擇圖片") {
                showDocumentImagePicker = true
            }
            if library.hasCustomCover(for: work) {
                Button("恢復預設封面", role: .destructive) {
                    let restored = library.removeCustomCover(for: work)
                    engine.updateCover(forWorkID: work.id, coverURL: restored)
                    refreshAmbientPalette()
                }
            }
            Button("取消", role: .cancel) {}
        }
        .confirmationDialog("確定要刪除此作品？", isPresented: $showDeleteConfirmDialog, titleVisibility: .visible) {
            Button("僅從 App 移除（保留檔案）", role: .destructive) {
                engine.stopIfPlaying(workID: work.id)
                library.removeWorkFromLibrary(work)
                dismiss()
            }
            Button("永久刪除整個作品資料夾", role: .destructive) {
                engine.stopIfPlaying(workID: work.id)
                library.deleteWorkPermanently(work)
                dismiss()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("「\(work.title)」")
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
        .onAppear {
            refreshAmbientPalette()
        }
        .onChange(of: effectiveCoverURL?.path) { _ in
            refreshAmbientPalette()
        }
    }

    private var appleMusicBackdrop: some View {
        GeometryReader { geo in
            ZStack {
                // Base rich cover-derived gradient spanning the ENTIRE screen (top -> middle -> bottom)
                LinearGradient(
                    stops: [
                        .init(color: palette.top, location: 0.0),
                        .init(color: palette.middle, location: 0.52),
                        .init(color: palette.bottom, location: 1.0)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )

                // Soft Apple Music blurred artwork aura constrained strictly to viewport bounds
                if let coverURL = effectiveCoverURL {
                    CoverImageView(
                        url: coverURL,
                        cornerRadius: 0,
                        aspectRatio: 4.0 / 3.0,
                        maxPixelSize: 160
                    )
                    .scaledToFill()
                    .frame(width: geo.size.width, height: geo.size.height)
                    .blur(radius: 72)
                    .opacity(0.28)
                    .clipped()
                }

                // Gentle readability veil so white text stays crisp regardless of cover brightness
                LinearGradient(
                    colors: [
                        Color.black.opacity(0.10),
                        Color.black.opacity(0.22),
                        Color.black.opacity(0.34)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .clipped()
        }
    }

    private func applySelectedCoverImage(_ image: UIImage) {
        if let savedURL = library.setCustomCover(image: image, for: work) {
            engine.updateCover(forWorkID: work.id, coverURL: savedURL)
            refreshAmbientPalette()
        }
    }

    private func refreshAmbientPalette() {
        let extracted = ArtworkColorCache.shared.palette(for: effectiveCoverURL)
        withAnimation(.easeInOut(duration: 0.35)) {
            palette = extracted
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
        return parts.joined(separator: " · ")
    }
}
