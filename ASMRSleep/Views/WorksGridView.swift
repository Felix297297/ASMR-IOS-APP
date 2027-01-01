import SwiftUI

/// Home tab displaying works sorted by Date Added (newest first) in an Image 1-inspired 4:3 card grid,
/// plus a Whole-Work Random Play ("隨機播放作品") action button.
struct WorksGridView: View {
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var engine: AudioVideoSyncEngine
    @ObservedObject private var cacheObserver = RemoteCacheObserver.shared

    let onSelectWork: (WorkItem) -> Void
    let onAddFolderTap: () -> Void
    var onAddServerTap: (() -> Void)? = nil

    @State private var workPendingDeletion: WorkItem?

    private let columns: [GridItem] = [
        GridItem(.flexible(), spacing: 14),
        GridItem(.flexible(), spacing: 14)
    ]

    var body: some View {
        let works = library.filteredWorks

        if works.isEmpty {
            emptyStateView
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    // Header bar: count + Whole-Work Random Play button
                    HStack(alignment: .center) {
                        Text("按加入時間排序 · 共 \(works.count) 部作品")
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        Spacer()

                        Button {
                            engine.playRandomWork(from: works)
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "shuffle")
                                    .font(.caption.weight(.bold))
                                Text("隨機播放作品")
                                    .font(.caption.weight(.semibold))
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(
                                Capsule()
                                    .fill(engine.wholeWorkShuffleEnabled ? Color.accentColor : Color.primary.opacity(0.10))
                            )
                            .foregroundStyle(engine.wholeWorkShuffleEnabled ? Color.white : Color.primary)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 4)

                    // Image 1 style 2-column grid with native 4:3 (560x420) DLsite covers
                    LazyVGrid(columns: columns, spacing: 20) {
                        ForEach(works) { work in
                            WorkCardView(
                                work: work,
                                isCurrentlyPlaying: engine.currentWork?.id == work.id,
                                isPinnedOffline: cacheObserver.isWorkPinnedOffline(work.id)
                            )
                            .contentShape(Rectangle())
                            .onTapGesture {
                                onSelectWork(work)
                            }
                            .contextMenu {
                                Button {
                                    engine.play(work: work, startingAt: 0)
                                } label: {
                                    Label("立即播放", systemImage: "play.fill")
                                }

                                Button(role: .destructive) {
                                    workPendingDeletion = work
                                } label: {
                                    Label("刪除作品", systemImage: "trash")
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, engine.currentWork != nil ? 110 : 28)
                }
            }
            .refreshable {
                await library.rescanLibrary()
            }
            .confirmationDialog(
                "確定要刪除此作品？",
                isPresented: Binding(
                    get: { workPendingDeletion != nil },
                    set: { if !$0 { workPendingDeletion = nil } }
                ),
                titleVisibility: .visible
            ) {
                if let target = workPendingDeletion {
                    Button(target.isRemote ? "從 App 列表隱藏（保留伺服器檔案）" : "僅從 App 移除（保留檔案）", role: .destructive) {
                        engine.stopIfPlaying(workID: target.id)
                        library.removeWorkFromLibrary(target)
                        workPendingDeletion = nil
                    }
                    if !target.isRemote {
                        Button("永久刪除整個作品資料夾", role: .destructive) {
                            engine.stopIfPlaying(workID: target.id)
                            library.deleteWorkPermanently(target)
                            workPendingDeletion = nil
                        }
                    }
                }
                Button("取消", role: .cancel) {
                    workPendingDeletion = nil
                }
            } message: {
                Text("「\(workPendingDeletion?.title ?? "")」")
            }
        }
    }

    private var emptyStateView: some View {
        VStack(spacing: 18) {
            Spacer()

            Image(systemName: library.searchText.isEmpty ? "folder.badge.plus" : "magnifyingglass")
                .font(.system(size: 48, weight: .light))
                .foregroundStyle(.secondary)

            if library.searchText.isEmpty {
                Text("尚未加入任何 ASMR 作品")
                    .font(.headline)

                Text("點擊右上角或下方按鈕加入資料夾\n支援 DLsite 結構：[社團名] / 作品名 / mp3 · flac · SEcut · 字幕視頻")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)

                VStack(spacing: 10) {
                    if let onAddServerTap {
                        Button {
                            onAddServerTap()
                        } label: {
                            Label("連接屋企伺服器 (FTP / WebDAV)", systemImage: "externaldrive.connected.to.line.below")
                                .font(.subheadline.weight(.semibold))
                                .padding(.horizontal, 22)
                                .padding(.vertical, 12)
                                .background(Capsule().fill(Color.accentColor))
                                .foregroundStyle(.white)
                        }
                    }

                    Button {
                        onAddFolderTap()
                    } label: {
                        Label("新增本機資料夾", systemImage: "folder.badge.plus")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 22)
                            .padding(.vertical, 11)
                            .background(Capsule().fill(Color.white.opacity(0.12)))
                            .foregroundStyle(.white)
                    }
                }
                .padding(.top, 6)
            } else {
                Text("找不到符合「\(library.searchText)」的作品")
                    .font(.headline)
                    .foregroundStyle(.secondary)
            }

            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct WorkCardView: View {
    let work: WorkItem
    let isCurrentlyPlaying: Bool
    var isPinnedOffline: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .bottomTrailing) {
                CoverImageView(
                    url: work.coverImageURL,
                    cornerRadius: 12,
                    aspectRatio: 4.0 / 3.0,
                    maxPixelSize: 600
                )
                .shadow(color: .black.opacity(0.22), radius: 6, x: 0, y: 3)

                if work.isRemote {
                    VStack {
                        HStack {
                            Spacer()
                            Image(systemName: isPinnedOffline ? "arrow.down.circle.fill" : "wifi")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(isPinnedOffline ? Color(red: 0.30, green: 0.85, blue: 0.55) : Color.white.opacity(0.88))
                                .padding(5)
                                .background(.black.opacity(0.55), in: Circle())
                        }
                        Spacer()
                    }
                    .padding(6)
                }

                if isCurrentlyPlaying {
                    Image(systemName: "waveform")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.white)
                        .padding(6)
                        .background(.ultraThinMaterial, in: Circle())
                        .padding(7)
                }
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(work.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)

                Text(work.circleName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }
}
