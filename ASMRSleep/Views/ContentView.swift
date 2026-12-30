import SwiftUI

enum AppRoute: Hashable {
    case work(WorkItem)
    case circle(CircleGroup)
}

struct ContentView: View {
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var engine: AudioVideoSyncEngine

    @AppStorage("asmrsleep.themeMode") private var themeModeRaw: String = AppThemeMode.dark.rawValue

    @State private var selectedTab: HomeTab = .works
    @State private var navigationPath: [AppRoute] = []
    @State private var showFolderPicker: Bool = false
    @State private var showFolderManager: Bool = false
    @State private var showFullPlayer: Bool = false

    private var themeMode: AppThemeMode {
        AppThemeMode(rawValue: themeModeRaw) ?? .dark
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            NavigationStack(path: $navigationPath) {
                VStack(spacing: 0) {
                    // Top Bar: Search + Day/Night Mode Toggle + Add Folder Button
                    topSearchAndControlsBar

                    // Page Selector directly below Search ("選頁面喺搜尋下方")
                    pageSelectorBar

                    // Main Content (Works Grid OR Circles Hierarchy)
                    Group {
                        switch selectedTab {
                        case .works:
                            WorksGridView(
                                onSelectWork: { work in
                                    navigationPath.append(.work(work))
                                },
                                onAddFolderTap: {
                                    showFolderPicker = true
                                }
                            )

                        case .circles:
                            CirclesView(
                                onSelectCircle: { circle in
                                    navigationPath.append(.circle(circle))
                                },
                                onAddFolderTap: {
                                    showFolderPicker = true
                                }
                            )
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .background(Color(uiColor: .systemBackground))
                .toolbar(.hidden, for: .navigationBar)
                .navigationDestination(for: AppRoute.self) { route in
                    switch route {
                    case .work(let work):
                        WorkDetailView(work: work)

                    case .circle(let circle):
                        CircleDetailView(circle: circle) { selectedWork in
                            navigationPath.append(.work(selectedWork))
                        }
                    }
                }
            }

            // Floating Liquid-Glass Mini-Player Bar (Image 2 style)
            if engine.currentWork != nil {
                MiniPlayerBar {
                    showFullPlayer = true
                }
                .padding(.bottom, 8)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .preferredColorScheme(themeMode.colorScheme)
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
                }
            )
            .environmentObject(library)
        }
        .sheet(isPresented: $showFullPlayer) {
            FullPlayerView()
                .environmentObject(engine)
                .environmentObject(library)
                .presentationDragIndicator(.hidden)
        }
        .alert("提示", isPresented: Binding(
            get: { library.lastErrorMessage != nil },
            set: { if !$0 { library.lastErrorMessage = nil } }
        )) {
            Button("確定", role: .cancel) {
                library.lastErrorMessage = nil
            }
        } message: {
            Text(library.lastErrorMessage ?? "")
        }
        .task {
            engine.libraryWorksProvider = { [weak library] in
                library?.works ?? []
            }
            await library.rescanLibrary()
        }
    }

    // MARK: - Top Search Bar + Theme Toggle + Add Folder Button

    private var topSearchAndControlsBar: some View {
        HStack(spacing: 10) {
            // Search Field (very top)
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)

                TextField("搜尋作品、社團或音軌…", text: $library.searchText)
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

            // Day / Night Mode Toggle ("有白天同黑夜mod")
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    themeModeRaw = (themeMode == .dark ? AppThemeMode.light : AppThemeMode.dark).rawValue
                }
            } label: {
                Image(systemName: themeMode.iconName)
                    .font(.body.weight(.medium))
                    .foregroundStyle(themeMode == .dark ? Color.yellow : Color.orange)
                    .frame(width: 38, height: 38)
                    .background(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .fill(Color(uiColor: .secondarySystemBackground))
                    )
            }
            .buttonStyle(.plain)
            .accessibilityLabel("切換白天/黑夜模式")

            // Add Folder Button ("新增資料夾嘅掣") with menu for managing folders & rescanning
            Menu {
                Button {
                    showFolderPicker = true
                } label: {
                    Label("新增資料夾", systemImage: "folder.badge.plus")
                }

                Button {
                    showFolderManager = true
                } label: {
                    Label("管理已加入資料夾 (\(library.importedFolders.count))", systemImage: "folder.fill.badge.gearshape")
                }

                Button {
                    Task {
                        await library.rescanLibrary()
                    }
                } label: {
                    Label("重新掃描媒體庫", systemImage: "arrow.clockwise")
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
            } primaryAction: {
                showFolderPicker = true
            }
            .accessibilityLabel("新增資料夾")
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 10)
    }

    // MARK: - Page Selector directly below Search ("選頁面喺搜尋下方")

    private var pageSelectorBar: some View {
        Picker("頁面", selection: $selectedTab) {
            ForEach(HomeTab.allCases) { tab in
                Text(tab.rawValue).tag(tab)
            }
        }
        .pickerStyle(.segmented)
        .padding(.horizontal, 16)
        .padding(.bottom, 10)
    }
}

/// Sheet to view/remove imported folders and explain Files-app local import.
struct FolderManagerSheet: View {
    @EnvironmentObject private var library: LibraryStore
    @Environment(\.dismiss) private var dismiss

    let onAddFolder: () -> Void

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        onAddFolder()
                    } label: {
                        Label("新增資料夾", systemImage: "folder.badge.plus")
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
