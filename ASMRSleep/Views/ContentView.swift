import SwiftUI
import UIKit

enum AppRoute: Hashable {
    case work(WorkItem)
    case circle(CircleGroup)
    case tag(String)
    case voiceActor(String)
    case playlist(UUID, String)
}

struct ContentView: View {
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var engine: AudioVideoSyncEngine

    @State private var selectedSection: AppSection = .library
    @State private var navigationPath: [AppRoute] = []
    @State private var showSideDrawer: Bool = false
    @State private var showSleepTimerSheet: Bool = false
    @State private var showFolderPicker: Bool = false
    @State private var showFolderManager: Bool = false
    @State private var showServerManager: Bool = false
    @State private var activeFileBrowserSource: FileBrowserSource?
    @State private var showBrowserSourcePicker: Bool = false
    @State private var showFullPlayer: Bool = false

    var body: some View {
        ZStack(alignment: .bottom) {
            NavigationStack(path: $navigationPath) {
                VStack(spacing: 0) {
                    // Top Bar: Search Field + Add Folder/Server + Top-Right Hamburger Menu (`≡`)
                    topSearchAndControlsBar

                    // Subtle live sync banner when scanning a remote home server
                    if let scanStatus = library.scanStatusText {
                        HStack(spacing: 8) {
                            ProgressView()
                                .scaleEffect(0.75)
                            Text(scanStatus)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                        }
                        .padding(.horizontal, 16)
                        .padding(.bottom, 6)
                    }

                    // Subtle section heading when browsing a non-default section from the drawer
                    if selectedSection != .library {
                        HStack(spacing: 8) {
                            Image(systemName: selectedSection.iconName)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Color.accentColor)
                            Text(selectedSection.rawValue)
                                .font(.headline.weight(.bold))
                            Spacer()
                            Button("返回媒體庫") {
                                selectedSection = .library
                            }
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 16)
                        .padding(.bottom, 8)
                    }

                    // Active Section Content
                    Group {
                        switch selectedSection {
                        case .library:
                            WorksGridView(
                                onSelectWork: { work in
                                    navigationPath.append(.work(work))
                                },
                                onAddFolderTap: {
                                    showFolderPicker = true
                                },
                                onAddServerTap: {
                                    showServerManager = true
                                }
                            )

                        case .favorites:
                            FavoritesGridView { work in
                                navigationPath.append(.work(work))
                            }

                        case .playlists:
                            PlaylistsView { playlist in
                                navigationPath.append(.playlist(playlist.id, playlist.name))
                            }

                        case .circles:
                            CirclesView(
                                onSelectCircle: { circle in
                                    navigationPath.append(.circle(circle))
                                },
                                onAddFolderTap: {
                                    showFolderPicker = true
                                }
                            )

                        case .tags:
                            NamedGroupListView(
                                kind: .tag,
                                groups: library.filteredTagGroups
                            ) { group in
                                navigationPath.append(.tag(group.name))
                            }

                        case .voiceActors:
                            NamedGroupListView(
                                kind: .voiceActor,
                                groups: library.filteredVoiceActorGroups
                            ) { group in
                                navigationPath.append(.voiceActor(group.name))
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .background(Color(uiColor: .systemBackground))
                .toolbar(.hidden, for: .navigationBar)
                .navigationDestination(for: AppRoute.self) { route in
                    switch route {
                    case .work(let work):
                        WorkDetailView(
                            work: work,
                            onTapTag: { tag in
                                navigationPath.append(.tag(tag))
                            },
                            onTapVoiceActor: { va in
                                navigationPath.append(.voiceActor(va))
                            }
                        )

                    case .circle(let circle):
                        CircleDetailView(circle: circle) { selectedWork in
                            navigationPath.append(.work(selectedWork))
                        }

                    case .tag(let tagName):
                        NamedGroupDetailView(kind: .tag, groupName: tagName) { selectedWork in
                            navigationPath.append(.work(selectedWork))
                        }

                    case .voiceActor(let vaName):
                        NamedGroupDetailView(kind: .voiceActor, groupName: vaName) { selectedWork in
                            navigationPath.append(.work(selectedWork))
                        }

                    case .playlist(let id, let name):
                        PlaylistDetailView(playlistID: id, fallbackName: name) { selectedWork in
                            navigationPath.append(.work(selectedWork))
                        }
                    }
                }
            }

            // Floating Liquid-Glass Mini-Player Bar (Image 2 style)
            if engine.currentWork != nil && !showSideDrawer {
                MiniPlayerBar {
                    showFullPlayer = true
                }
                .padding(.bottom, 8)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            // Top-Right Slide-Over Side Drawer (Image 2 style!)
            if showSideDrawer {
                SideDrawerView(
                    selectedSection: $selectedSection,
                    isPresented: $showSideDrawer,
                    onOpenSleepTimer: {
                        showSleepTimerSheet = true
                    },
                    onAddFolder: {
                        showFolderPicker = true
                    },
                    onOpenFolderManager: {
                        showFolderManager = true
                    },
                    onOpenServerManager: {
                        showServerManager = true
                    },
                    onOpenFileBrowser: {
                        openActiveFolderBrowser()
                    }
                )
                .zIndex(10)
            }
        }
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showFolderPicker) {
            DocumentFolderPicker { url in
                library.importFolder(url: url)
            }
            .ignoresSafeArea()
        }
        .sheet(isPresented: $showFolderManager) {
            FolderManagerSheet(
                onAddFolder: {
                    showFolderManager = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        showFolderPicker = true
                    }
                },
                onOpenServerManager: {
                    showFolderManager = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        showServerManager = true
                    }
                }
            )
            .environmentObject(library)
        }
        .sheet(isPresented: $showServerManager) {
            RemoteServerManagerSheet()
                .environmentObject(library)
        }
        .sheet(item: $activeFileBrowserSource) { source in
            FullFileBrowserSheet(source: source)
        }
        .confirmationDialog("選擇要瀏覽的資料夾", isPresented: $showBrowserSourcePicker, titleVisibility: .visible) {
            ForEach(library.availableBrowserSources()) { src in
                Button(src.displayTitle) {
                    activeFileBrowserSource = src
                }
            }
            Button("取消", role: .cancel) {}
        }
        .sheet(isPresented: $showSleepTimerSheet) {
            SleepTimerSheetView()
                .environmentObject(engine)
        }
        .sheet(isPresented: $showFullPlayer) {
            FullPlayerView()
                .environmentObject(engine)
                .environmentObject(library)
                .presentationDragIndicator(.hidden)
        }
        .alert("提示", isPresented: Binding(
            get: { library.lastErrorMessage != nil || engine.lastPlaybackError != nil },
            set: {
                if !$0 {
                    library.lastErrorMessage = nil
                    engine.lastPlaybackError = nil
                }
            }
        )) {
            Button("確定", role: .cancel) {
                library.lastErrorMessage = nil
                engine.lastPlaybackError = nil
            }
        } message: {
            Text(engine.lastPlaybackError ?? library.lastErrorMessage ?? "")
        }
        .task {
            engine.libraryWorksProvider = { [weak library] in
                library?.works ?? []
            }
            engine.trackDurationObserver = { [weak library] trackID, workID, duration in
                library?.recordTrackDuration(duration, trackID: trackID, workID: workID)
            }
            // Restore last playing work & position immediately from cached catalog (0ms launch restore!)
            engine.restoreLastSessionIfNeeded(from: library.works)
            await library.rescanLibrary()
            // Second pass in case the last played work came from a local folder bookmark discovered during rescan
            engine.restoreLastSessionIfNeeded(from: library.works)
        }
    }

    private func openActiveFolderBrowser() {
        let sources = library.availableBrowserSources()
        if sources.count == 1, let only = sources.first {
            activeFileBrowserSource = only
        } else if !sources.isEmpty {
            // If user only has 1 remote server and no imported folders (only default local Works), open the remote server directly!
            if library.remoteServers.count == 1 && library.importedFolders.isEmpty, let first = sources.first {
                activeFileBrowserSource = first
            } else {
                showBrowserSourcePicker = true
            }
        }
    }

    // MARK: - Top Search Bar + Add Folder + Top-Right Three-Line Menu (`≡`)

    private var topSearchAndControlsBar: some View {
        HStack(spacing: 10) {
            // Search Field (searches works, circles, tracks, tags, and voice actors!)
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)

                TextField("搜尋作品、社團、標籤、聲優…", text: $library.searchText)
                    .font(.subheadline)
                    .textInputAutocapitalization(.never)
                    .disableAutocorrection(true)

                if !library.searchText.isEmpty {
                    Button {
                        library.searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color(uiColor: .secondarySystemBackground))
            )

            // Quick Add Folder / Home Server Menu button
            Menu {
                Button {
                    showServerManager = true
                } label: {
                    Label("連接遠端伺服器 (FTP / WebDAV)", systemImage: "externaldrive.connected.to.line.below")
                }

                Button {
                    showFolderPicker = true
                } label: {
                    Label("新增本機／檔案資料夾", systemImage: "folder.badge.plus")
                }

                Divider()

                Button {
                    showFolderManager = true
                } label: {
                    Label("管理資料夾", systemImage: "folder.fill.badge.gearshape")
                }
            } label: {
                ZStack {
                    if library.isScanning {
                        ProgressView()
                            .scaleEffect(0.8)
                    } else {
                        Image(systemName: "folder.badge.plus")
                            .font(.body.weight(.medium))
                            .foregroundStyle(Color.accentColor)
                    }
                }
                .frame(width: 38, height: 38)
                .background(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(Color(uiColor: .secondarySystemBackground))
                )
            }
            .accessibilityLabel("新增資料夾或遠端伺服器")

            // Top-Right Three-Lines Hamburger Menu Button (`≡`) -> opens Image 2 Side Drawer!
            Button {
                withAnimation(.easeInOut(duration: 0.24)) {
                    showSideDrawer = true
                }
            } label: {
                Image(systemName: "line.3.horizontal")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 38, height: 38)
                    .background(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .fill(Color(uiColor: .secondarySystemBackground))
                    )
            }
            .buttonStyle(.plain)
            .accessibilityLabel("選單")
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 10)
    }
}

/// Sheet to view/remove imported folders and explain Files-app local import.
struct FolderManagerSheet: View {
    @EnvironmentObject private var library: LibraryStore
    @Environment(\.dismiss) private var dismiss

    let onAddFolder: () -> Void
    let onOpenServerManager: () -> Void

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        onAddFolder()
                    } label: {
                        Label("新增本機／檔案資料夾", systemImage: "folder.badge.plus")
                            .font(.body.weight(.semibold))
                    }

                    Button {
                        onOpenServerManager()
                    } label: {
                        Label("遠端伺服器與快取管理 (FTP / WebDAV)", systemImage: "externaldrive.connected.to.line.below")
                            .font(.body.weight(.semibold))
                    }
                }

                Section("已加入的資料夾") {
                    if library.importedFolders.isEmpty {
                        Text("尚未透過「檔案」選取外部資料夾")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(library.importedFolders) { folder in
                            HStack {
                                Image(systemName: "folder.fill")
                                    .foregroundStyle(Color.accentColor)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(folder.displayName)
                                        .font(.body)
                                    Text(folder.dateAdded.formatted(date: .abbreviated, time: .shortened))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .onDelete { offsets in
                            for index in offsets {
                                library.removeImportedFolder(library.importedFolders[index])
                            }
                        }
                    }
                }

                if !library.hiddenWorkIDs.isEmpty {
                    Section("已從列表移除的作品") {
                        Button {
                            library.restoreHiddenWorks()
                        } label: {
                            Label("恢復顯示已移除的 \(library.hiddenWorkIDs.count) 部作品", systemImage: "arrow.uturn.backward")
                        }
                    }
                }

                Section("本機自動掃描資料夾") {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("「我的 iPhone」→「ASMR Sleep」→「Works」")
                            .font(.subheadline.weight(.medium))
                        Text("你亦可以直接經由 iOS「檔案」App 或電腦 iTunes / Finder，將 DLsite 資料夾直接拖入本 App 資料夾，然後下拉重新整理即可掃描。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                }

                if let crashLog = CrashLogger.readLog() {
                    Section("異常診斷日誌") {
                        Button {
                            UIPasteboard.general.string = crashLog
                        } label: {
                            Label("複製診斷日誌", systemImage: "doc.on.doc")
                        }
                        Button(role: .destructive) {
                            CrashLogger.clearLog()
                        } label: {
                            Label("清除診斷日誌", systemImage: "trash")
                        }
                    }
                }
            }
            .navigationTitle("資料夾管理")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") {
                        dismiss()
                    }
                }
            }
        }
    }
}
