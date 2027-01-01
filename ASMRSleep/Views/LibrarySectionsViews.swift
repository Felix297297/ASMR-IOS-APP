import SwiftUI

/// Favorites ("我的收藏") grid view.
struct FavoritesGridView: View {
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var engine: AudioVideoSyncEngine

    let onSelectWork: (WorkItem) -> Void

    private let columns: [GridItem] = [
        GridItem(.flexible(), spacing: 14, alignment: .top),
        GridItem(.flexible(), spacing: 14, alignment: .top)
    ]

    var body: some View {
        let works = library.filteredFavoriteWorks

        if works.isEmpty {
            VStack(spacing: 14) {
                Spacer()
                Image(systemName: "heart")
                    .font(.system(size: 44, weight: .light))
                    .foregroundStyle(.secondary)
                Text("尚未收藏任何作品")
                    .font(.headline)
                    .foregroundStyle(.secondary)
                Text("進入作品頁面點按愛心即可加入「我的收藏」")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack {
                        Text("共 \(works.count) 部收藏作品")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button {
                            engine.playRandomWork(from: works)
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "shuffle")
                                    .font(.caption.weight(.bold))
                                Text("隨機播收藏")
                                    .font(.caption.weight(.semibold))
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(Capsule().fill(Color.primary.opacity(0.10)))
                            .foregroundStyle(.primary)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 4)

                    LazyVGrid(columns: columns, spacing: 20) {
                        ForEach(works) { work in
                            WorkCardView(
                                work: work,
                                isCurrentlyPlaying: engine.currentWork?.id == work.id
                            )
                            .contentShape(Rectangle())
                            .onTapGesture { onSelectWork(work) }
                            .contextMenu {
                                Button {
                                    engine.play(work: work, startingAt: 0)
                                } label: {
                                    Label("立即播放", systemImage: "play.fill")
                                }
                                Button(role: .destructive) {
                                    library.toggleFavorite(work.id)
                                } label: {
                                    Label("取消收藏", systemImage: "heart.slash")
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, engine.currentWork != nil ? 110 : 28)
                }
            }
        }
    }
}

/// Playlists ("播放列表") view + create/delete support.
struct PlaylistsView: View {
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var engine: AudioVideoSyncEngine

    let onSelectPlaylist: (WorkPlaylist) -> Void

    @State private var showCreateAlert: Bool = false
    @State private var newPlaylistName: String = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("共 \(library.playlists.count) 個播放列表")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    newPlaylistName = ""
                    showCreateAlert = true
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "plus")
                            .font(.caption.weight(.bold))
                        Text("新增列表")
                            .font(.caption.weight(.semibold))
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(Capsule().fill(Color.accentColor))
                    .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 6)

            if library.playlists.isEmpty {
                VStack(spacing: 14) {
                    Spacer()
                    Image(systemName: "music.note.list")
                        .font(.system(size: 44, weight: .light))
                        .foregroundStyle(.secondary)
                    Text("尚未建立播放列表")
                        .font(.headline)
                        .foregroundStyle(.secondary)
                    Text("點擊右上角「新增列表」或喺作品頁加入播放列表")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(library.playlists) { playlist in
                            let items = library.works(in: playlist)
                            Button {
                                onSelectPlaylist(playlist)
                            } label: {
                                HStack(spacing: 14) {
                                    CoverImageView(
                                        url: items.first?.coverImageURL,
                                        cornerRadius: 10,
                                        aspectRatio: 4.0 / 3.0,
                                        maxPixelSize: 240
                                    )
                                    .frame(width: 72)

                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(playlist.name)
                                            .font(.body.weight(.semibold))
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)

                                        Text("\(items.count) 部作品")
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
                            .contextMenu {
                                Button(role: .destructive) {
                                    library.deletePlaylist(playlist)
                                } label: {
                                    Label("刪除播放列表", systemImage: "trash")
                                }
                            }

                            Divider().padding(.leading, 102)
                        }
                    }
                    .padding(.bottom, engine.currentWork != nil ? 110 : 28)
                }
            }
        }
        .alert("新增播放列表", isPresented: $showCreateAlert) {
            TextField("例如：助眠精選", text: $newPlaylistName)
            Button("建立") {
                library.createPlaylist(name: newPlaylistName)
            }
            Button("取消", role: .cancel) {}
        }
    }
}

struct PlaylistDetailView: View {
    let playlistID: UUID
    let fallbackName: String
    let onSelectWork: (WorkItem) -> Void

    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var engine: AudioVideoSyncEngine

    private let columns: [GridItem] = [
        GridItem(.flexible(), spacing: 14, alignment: .top),
        GridItem(.flexible(), spacing: 14, alignment: .top)
    ]

    private var livePlaylist: WorkPlaylist? {
        library.playlists.first(where: { $0.id == playlistID })
    }

    var body: some View {
        let works = livePlaylist.map { library.works(in: $0) } ?? []

        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text("共 \(works.count) 部作品")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if !works.isEmpty {
                        Button {
                            engine.playRandomWork(from: works)
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "shuffle")
                                    .font(.caption.weight(.bold))
                                Text("隨機播列表作品")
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

                if works.isEmpty {
                    Text("此播放列表暫時未有作品，可喺作品頁面點按加入。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 16)
                        .padding(.top, 24)
                } else {
                    LazyVGrid(columns: columns, spacing: 20) {
                        ForEach(works) { work in
                            WorkCardView(
                                work: work,
                                isCurrentlyPlaying: engine.currentWork?.id == work.id
                            )
                            .contentShape(Rectangle())
                            .onTapGesture { onSelectWork(work) }
                            .contextMenu {
                                Button {
                                    engine.play(work: work, startingAt: 0)
                                } label: {
                                    Label("立即播放", systemImage: "play.fill")
                                }
                                Button(role: .destructive) {
                                    library.toggleWork(work.id, inPlaylist: playlistID)
                                } label: {
                                    Label("從此列表移除", systemImage: "minus.circle")
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, engine.currentWork != nil ? 110 : 28)
                }
            }
        }
        .background(InteractivePopGestureEnabler())
        .navigationTitle(livePlaylist?.name ?? fallbackName)
        .navigationBarTitleDisplayMode(.large)
    }
}

/// Shared list view for Tags ("標籤") and Voice Actors ("聲優").
struct NamedGroupListView: View {
    enum GroupKind {
        case tag
        case voiceActor

        var iconName: String {
            switch self {
            case .tag: return "tag.fill"
            case .voiceActor: return "mic.fill"
            }
        }

        var emptyTitle: String {
            switch self {
            case .tag: return "尚未新增任何標籤"
            case .voiceActor: return "尚未新增任何配音員"
            }
        }

        var emptyHint: String {
            switch self {
            case .tag: return "進入作品詳情頁，點按「+」即可為作品加上標籤"
            case .voiceActor: return "進入作品詳情頁，點按「+」即可為作品加上配音員"
            }
        }

        var accentTint: Color {
            switch self {
            case .tag: return Color.white.opacity(0.14)
            case .voiceActor: return Color(red: 0.16, green: 0.56, blue: 0.38).opacity(0.35)
            }
        }
    }

    let kind: GroupKind
    let groups: [NamedWorkGroup]
    let onSelectGroup: (NamedWorkGroup) -> Void

    @EnvironmentObject private var engine: AudioVideoSyncEngine

    var body: some View {
        if groups.isEmpty {
            VStack(spacing: 14) {
                Spacer()
                Image(systemName: kind.iconName)
                    .font(.system(size: 44, weight: .light))
                    .foregroundStyle(.secondary)
                Text(kind.emptyTitle)
                    .font(.headline)
                    .foregroundStyle(.secondary)
                Text(kind.emptyHint)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(groups) { group in
                        Button {
                            onSelectGroup(group)
                        } label: {
                            HStack(spacing: 14) {
                                CoverImageView(
                                    url: group.coverImageURL,
                                    cornerRadius: 10,
                                    aspectRatio: 4.0 / 3.0,
                                    maxPixelSize: 220
                                )
                                .frame(width: 68)

                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 6) {
                                        Image(systemName: kind.iconName)
                                            .font(.caption)
                                            .foregroundStyle(kind == .voiceActor ? Color(red: 0.35, green: 0.85, blue: 0.60) : Color.secondary)
                                        Text(group.name)
                                            .font(.body.weight(.semibold))
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                    }
                                    Text("\(group.works.count) 部作品")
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

                        Divider().padding(.leading, 98)
                    }
                }
                .padding(.bottom, engine.currentWork != nil ? 110 : 28)
            }
        }
    }
}

struct NamedGroupDetailView: View {
    let kind: NamedGroupListView.GroupKind
    let groupName: String
    let onSelectWork: (WorkItem) -> Void

    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var engine: AudioVideoSyncEngine

    private let columns: [GridItem] = [
        GridItem(.flexible(), spacing: 14, alignment: .top),
        GridItem(.flexible(), spacing: 14, alignment: .top)
    ]

    private var liveWorks: [WorkItem] {
        let matching = library.works.filter { work in
            switch kind {
            case .tag:
                return library.tags(for: work.id).contains(groupName)
            case .voiceActor:
                return library.voiceActors(for: work.id).contains(groupName)
            }
        }
        return matching.sorted { $0.dateAdded > $1.dateAdded }
    }

    var body: some View {
        let works = liveWorks
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text("共 \(works.count) 部作品")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if works.count > 1 {
                        Button {
                            engine.playRandomWork(from: works)
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "shuffle")
                                    .font(.caption.weight(.bold))
                                Text("隨機播放")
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
                    ForEach(works) { work in
                        WorkCardView(
                            work: work,
                            isCurrentlyPlaying: engine.currentWork?.id == work.id
                        )
                        .contentShape(Rectangle())
                        .onTapGesture { onSelectWork(work) }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, engine.currentWork != nil ? 110 : 28)
            }
        }
        .background(InteractivePopGestureEnabler())
        .navigationTitle(groupName)
        .navigationBarTitleDisplayMode(.large)
    }
}
