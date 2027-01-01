import SwiftUI

/// Second tab ("社團"): hierarchical list of Circles; tapping a Circle shows all works from that Circle.
struct CirclesView: View {
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var engine: AudioVideoSyncEngine

    let onSelectCircle: (CircleGroup) -> Void
    let onAddFolderTap: () -> Void

    var body: some View {
        let circles = library.filteredCircles

        if circles.isEmpty {
            VStack(spacing: 16) {
                Spacer()
                Image(systemName: "folder")
                    .font(.system(size: 44, weight: .light))
                    .foregroundStyle(.secondary)
                Text(library.searchText.isEmpty ? "尚未偵測到社團資料夾" : "找不到相關社團")
                    .font(.headline)
                    .foregroundStyle(.secondary)
                if library.searchText.isEmpty {
                    Button {
                        onAddFolderTap()
                    } label: {
                        Label("新增資料夾", systemImage: "folder.badge.plus")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 20)
                            .padding(.vertical, 10)
                            .background(Capsule().fill(Color.accentColor))
                            .foregroundStyle(.white)
                    }
                }
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(circles) { circle in
                        Button {
                            onSelectCircle(circle)
                        } label: {
                            HStack(spacing: 14) {
                                CoverImageView(
                                    url: circle.coverImageURL,
                                    cornerRadius: 10,
                                    aspectRatio: 4.0 / 3.0,
                                    maxPixelSize: 280
                                )
                                .frame(width: 72)

                                VStack(alignment: .leading, spacing: 4) {
                                    Text(circle.name)
                                        .font(.body.weight(.semibold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)

                                    Text("\(circle.works.count) 部作品")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }

                                Spacer()

                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 11)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        Divider()
                            .padding(.leading, 102)
                    }
                }
                .padding(.bottom, engine.currentWork != nil ? 110 : 28)
            }
            .refreshable {
                await library.rescanLibrary()
            }
        }
    }
}

/// Drills down from a Circle row into that Circle's works in the same Image 1 4:3 grid.
struct CircleDetailView: View {
    let circle: CircleGroup
    let onSelectWork: (WorkItem) -> Void

    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var engine: AudioVideoSyncEngine
    @State private var workPendingDeletion: WorkItem?

    private var liveCircleWorks: [WorkItem] {
        library.works
            .filter { $0.circleName == circle.name }
            .sorted { $0.dateAdded > $1.dateAdded }
    }

    private let columns: [GridItem] = [
        GridItem(.flexible(), spacing: 14, alignment: .top),
        GridItem(.flexible(), spacing: 14, alignment: .top)
    ]

    var body: some View {
        ScrollView {
            let currentWorks = liveCircleWorks
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text("共 \(currentWorks.count) 部作品")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Spacer()

                    if currentWorks.count > 1 {
                        Button {
                            engine.playRandomWork(from: currentWorks)
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "shuffle")
                                    .font(.caption.weight(.bold))
                                Text("隨機播此社團作品")
                                    .font(.caption.weight(.semibold))
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(Capsule().fill(Color.primary.opacity(0.10)))
                            .foregroundStyle(.primary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)

                LazyVGrid(columns: columns, spacing: 20) {
                    ForEach(currentWorks) { work in
                        WorkCardView(
                            work: work,
                            isCurrentlyPlaying: engine.currentWork?.id == work.id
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
        .background(InteractivePopGestureEnabler())
        .navigationTitle(circle.name)
        .navigationBarTitleDisplayMode(.large)
        .confirmationDialog(
            "確定要刪除此作品？",
            isPresented: Binding(
                get: { workPendingDeletion != nil },
                set: { if !$0 { workPendingDeletion = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let target = workPendingDeletion {
                Button("僅從 App 移除（保留檔案）", role: .destructive) {
                    engine.stopIfPlaying(workID: target.id)
                    library.removeWorkFromLibrary(target)
                    workPendingDeletion = nil
                }
                Button("永久刪除整個作品資料夾", role: .destructive) {
                    engine.stopIfPlaying(workID: target.id)
                    library.deleteWorkPermanently(target)
                    workPendingDeletion = nil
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
