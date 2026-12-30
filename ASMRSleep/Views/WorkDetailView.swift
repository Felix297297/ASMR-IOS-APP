import SwiftUI
import UIKit

/// Image 5-inspired Work Detail page with dynamic cover-tinted ambient background,
/// centered 4:3 (560x420) cover art (tappable to add/change custom cover),
/// strict sequential Play button (no in-work shuffle), and auto-extracted clean track titles (Image 6).
struct WorkDetailView: View {
    let work: WorkItem

    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var engine: AudioVideoSyncEngine
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    @State private var ambientColor: Color = Color(red: 0.16, green: 0.15, blue: 0.22)
    @State private var showCoverSourceDialog: Bool = false
    @State private var showPhotoLibraryPicker: Bool = false
    @State private var showDocumentImagePicker: Bool = false

    private var effectiveCoverURL: URL? {
        library.coverURL(for: work)
    }

    var body: some View {
        ZStack(alignment: .top) {
            backgroundGradient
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
                            .shadow(color: .black.opacity(0.35), radius: 22, x: 0, y: 12)

                            if effectiveCoverURL == nil {
                                // Clear prompt when work has no cover yet
                                VStack(spacing: 8) {
                                    Image(systemName: "photo.badge.plus")
                                        .font(.system(size: 30, weight: .medium))
                                    Text("新增封面")
                                        .font(.subheadline.weight(.semibold))
                                }
                                .foregroundStyle(.white.opacity(0.9))
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                            } else {
                                // Subtle translucent badge on bottom-right to replace/add cover anytime
                                HStack(spacing: 4) {
                                    Image(systemName: "photo.badge.plus")
                                        .font(.caption.weight(.semibold))
                                    Text("封面")
                                        .font(.caption2.weight(.semibold))
                                }
                                .foregroundStyle(.white)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 6)
                                .background(.black.opacity(0.55), in: Capsule())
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
                            .foregroundStyle(primaryTextColor)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 24)

                        Text(work.circleName)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(secondaryTextColor)
                            .lineLimit(1)

                        Text(metadataLine)
                            .font(.caption)
                            .foregroundStyle(tertiaryTextColor)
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
                            .background(
                                Capsule()
                                    .fill(colorScheme == .dark ? Color.white : Color.primary)
                            )
                            .foregroundStyle(colorScheme == .dark ? Color.black : Color(uiColor: .systemBackground))
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.top, 2)

                    // Track List (strict 1, 2, 3... order with auto-extracted titles)
                    LazyVStack(spacing: 0) {
                        Divider()
                            .overlay(dividerColor)

                        ForEach(Array(work.tracks.enumerated()), id: \.element.id) { index, track in
                            let isThisTrackPlaying = (engine.currentWork?.id == work.id && engine.currentTrackIndex == index)

                            Button {
                                let latestWork = library.works.first(where: { $0.id == work.id }) ?? work
                                engine.play(work: latestWork, startingAt: index)
                            } label: {
                                HStack(spacing: 14) {
                                    // Track number or active waveform
                                    Group {
                                        if isThisTrackPlaying {
                                            Image(systemName: engine.isPlaying ? "waveform" : "pause.fill")
                                                .font(.caption.weight(.bold))
                                                .foregroundStyle(Color.accentColor)
                                        } else {
                                            Text("\(track.orderIndex)")
                                                .font(.subheadline.monospacedDigit())
                                                .foregroundStyle(tertiaryTextColor)
                                        }
                                    }
                                    .frame(width: 26, alignment: .center)

                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(track.title)
                                            .font(.body.weight(isThisTrackPlaying ? .semibold : .regular))
                                            .foregroundStyle(isThisTrackPlaying ? Color.accentColor : primaryTextColor)
                                            .lineLimit(2)
                                            .multilineTextAlignment(.leading)

                                        if track.hasVideo {
                                            HStack(spacing: 4) {
                                                Image(systemName: "captions.bubble")
                                                    .font(.caption2)
                                                Text(track.videoVariants.count > 1 ? "字幕視頻 (\(track.videoVariants.count) 種)" : "字幕視頻")
                                                    .font(.caption2)
                                            }
                                            .foregroundStyle(tertiaryTextColor)
                                        }
                                    }

                                    Spacer()

                                    if track.duration > 0 {
                                        Text(TimeFormatterHelper.format(track.duration))
                                            .font(.caption.monospacedDigit())
                                            .foregroundStyle(tertiaryTextColor)
                                    }
                                }
                                .padding(.horizontal, 18)
                                .padding(.vertical, 13)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            Divider()
                                .overlay(dividerColor)
                                .padding(.leading, 56)
                        }
                    }
                    .padding(.top, 6)

                    // Footer summary (matching Image 5 bottom)
                    Text("\(work.tracks.count) 個音軌，\(TimeFormatterHelper.formatDurationSummary(work.totalDuration))")
                        .font(.footnote)
                        .foregroundStyle(tertiaryTextColor)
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
                        .foregroundStyle(primaryTextColor)
                        .frame(width: 40, height: 40)
                        .background(.ultraThinMaterial, in: Circle())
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
                                refreshAmbientColor()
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
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(primaryTextColor)
                        .frame(width: 40, height: 40)
                        .background(.ultraThinMaterial, in: Circle())
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
        }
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
                    refreshAmbientColor()
                }
            }
            Button("取消", role: .cancel) {}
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
            refreshAmbientColor()
        }
        .onChange(of: effectiveCoverURL?.path) { _ in
            refreshAmbientColor()
        }
    }

    private func applySelectedCoverImage(_ image: UIImage) {
        if let savedURL = library.setCustomCover(image: image, for: work) {
            engine.updateCover(forWorkID: work.id, coverURL: savedURL)
            refreshAmbientColor()
        }
    }

    private func refreshAmbientColor() {
        let color = ArtworkColorCache.shared.dominantColor(for: effectiveCoverURL)
        withAnimation(.easeInOut(duration: 0.3)) {
            ambientColor = color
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

    private var backgroundGradient: some View {
        Group {
            if colorScheme == .dark {
                LinearGradient(
                    colors: [
                        ambientColor.opacity(0.95),
                        ambientColor.opacity(0.55),
                        Color(red: 0.06, green: 0.06, blue: 0.08)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            } else {
                LinearGradient(
                    colors: [
                        ambientColor.opacity(0.28),
                        Color(uiColor: .systemBackground)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
        }
    }

    private var primaryTextColor: Color {
        colorScheme == .dark ? .white : .primary
    }

    private var secondaryTextColor: Color {
        colorScheme == .dark ? .white.opacity(0.8) : .secondary
    }

    private var tertiaryTextColor: Color {
        colorScheme == .dark ? .white.opacity(0.55) : .secondary.opacity(0.8)
    }

    private var dividerColor: Color {
        colorScheme == .dark ? .white.opacity(0.12) : .primary.opacity(0.08)
    }
}
