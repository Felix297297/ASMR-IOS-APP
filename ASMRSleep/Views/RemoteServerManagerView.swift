import SwiftUI

/// Manages remote FTP / WebDAV servers and bounded rolling local cache.
struct RemoteServerManagerSheet: View {
    @EnvironmentObject private var library: LibraryStore
    @ObservedObject private var cacheObserver = RemoteCacheObserver.shared
    @Environment(\.dismiss) private var dismiss

    @State private var editingServer: RemoteServerConfig?
    @State private var browsingSource: FileBrowserSource?
    @State private var showAddServer: Bool = false
    @State private var scanningServerID: UUID?
    @State private var statusBanner: String?
    @State private var showClearCacheConfirm: Bool = false

    private let cacheCapOptions = [1, 2, 3, 5, 10]

    var body: some View {
        NavigationStack {
            List {
                // Section 1: Remote Servers
                Section {
                    Button {
                        showAddServer = true
                    } label: {
                        Label("新增遠端伺服器 (FTP / WebDAV)", systemImage: "plus.circle.fill")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(Color.accentColor)
                    }

                    if library.remoteServers.isEmpty {
                        Text("尚未連接任何伺服器")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(library.remoteServers) { server in
                            HStack(spacing: 12) {
                                Button {
                                    editingServer = server
                                } label: {
                                    HStack(spacing: 12) {
                                        Image(systemName: "externaldrive.connected.to.line.below")
                                            .font(.title3)
                                            .foregroundStyle(Color.accentColor)
                                            .frame(width: 28)

                                        VStack(alignment: .leading, spacing: 3) {
                                            HStack(spacing: 6) {
                                                Text(server.name)
                                                    .font(.body.weight(.semibold))
                                                    .foregroundStyle(.primary)
                                                Text(server.protocolType.shortLabel)
                                                    .font(.caption2.weight(.bold))
                                                    .foregroundStyle(.white)
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 2)
                                                    .background(Color.accentColor.opacity(0.65), in: Capsule())
                                            }
                                            Text(server.endpointSummary)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)

                                Spacer()

                                Button {
                                    let pw = RemotePasswordStore.loadPassword(for: server.id)
                                    browsingSource = .remote(
                                        config: server,
                                        password: pw,
                                        initialPath: server.normalizedBasePath
                                    )
                                } label: {
                                    Image(systemName: "folder")
                                        .font(.body.weight(.medium))
                                        .foregroundStyle(Color.accentColor)
                                        .padding(.horizontal, 4)
                                }
                                .buttonStyle(.plain)

                                Button {
                                    rescan(server)
                                } label: {
                                    if scanningServerID == server.id {
                                        ProgressView()
                                            .scaleEffect(0.8)
                                    } else {
                                        Image(systemName: "arrow.clockwise")
                                            .font(.body.weight(.medium))
                                            .foregroundStyle(Color.accentColor)
                                    }
                                }
                                .buttonStyle(.plain)
                                .disabled(scanningServerID != nil)
                            }
                            .padding(.vertical, 2)
                        }
                        .onDelete { offsets in
                            for index in offsets {
                                library.removeRemoteServer(library.remoteServers[index])
                            }
                        }
                    }
                } header: {
                    Text("遠端伺服器")
                } footer: {
                    if let statusBanner {
                        Text(statusBanner)
                            .foregroundStyle(Color.accentColor)
                    }
                }

                // Section 2: Rolling Cache Management (Protects iPhone Storage!)
                Section {
                    HStack {
                        Label("音訊與影片快取", systemImage: "internaldrive")
                        Spacer()
                        Text(RemoteCacheObserver.formatBytes(cacheObserver.mediaCacheBytes + cacheObserver.alacCacheBytes))
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }

                    HStack {
                        Label("封面縮圖快取", systemImage: "photo")
                        Spacer()
                        Text(RemoteCacheObserver.formatBytes(cacheObserver.coverCacheBytes))
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }

                    Picker(selection: $cacheObserver.maxCacheGB) {
                        ForEach(cacheCapOptions, id: \.self) { gb in
                            Text(gb == 3 ? "\(gb) GB（推薦）" : "\(gb) GB").tag(gb)
                        }
                    } label: {
                        Label("自動滾動快取上限", systemImage: "gauge.medium")
                    }

                    Button(role: .destructive) {
                        showClearCacheConfirm = true
                    } label: {
                        Label("一鍵清空媒體快取", systemImage: "trash")
                    }
                    .disabled((cacheObserver.mediaCacheBytes + cacheObserver.alacCacheBytes) == 0)
                } header: {
                    Text("本機快取管理")
                } footer: {
                    Text("超過上限會自動清除最舊快取，已離線快取的作品不會被自動刪除。")
                }
            }
            .navigationTitle("遠端伺服器與快取")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") {
                        dismiss()
                    }
                }
            }
            .sheet(isPresented: $showAddServer) {
                RemoteServerEditorSheet(existing: nil) { count in
                    statusBanner = "已成功連線並掃描到 \(count) 部作品！"
                }
                .environmentObject(library)
            }
            .sheet(item: $editingServer) { server in
                RemoteServerEditorSheet(existing: server) { count in
                    statusBanner = "已更新「\(server.name)」，掃描到 \(count) 部作品。"
                }
                .environmentObject(library)
            }
            .sheet(item: $browsingSource) { source in
                FullFileBrowserSheet(source: source)
            }
            .confirmationDialog("確定要清空所有已快取的媒體與無損檔案？", isPresented: $showClearCacheConfirm, titleVisibility: .visible) {
                Button("立即清空快取", role: .destructive) {
                    Task {
                        await cacheObserver.clearAllMediaAndAlacCache()
                        statusBanner = "已清空全部媒體快取。"
                    }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("只會清除手機內的暫存檔，不會刪除您伺服器上的任何原始作品。")
            }
            .task {
                await cacheObserver.refreshStats()
            }
        }
    }

    private func rescan(_ server: RemoteServerConfig) {
        scanningServerID = server.id
        statusBanner = nil
        Task {
            do {
                let count = try await library.rescanSingleRemoteServer(server)
                statusBanner = "「\(server.name)」同步完成：共 \(count) 部作品。"
            } catch {
                statusBanner = "「\(server.name)」同步失敗：\(error.localizedDescription)"
            }
            scanningServerID = nil
        }
    }
}

// MARK: - Add / Edit Remote Server Sheet (With Live Folder Browser!)

struct RemoteServerEditorSheet: View {
    let existing: RemoteServerConfig?
    let onSaved: (Int) -> Void

    @EnvironmentObject private var library: LibraryStore
    @Environment(\.dismiss) private var dismiss

    @State private var name: String = ""
    @State private var protocolType: RemoteServerProtocol = .ftp
    @State private var host: String = ""
    @State private var portText: String = ""
    @State private var username: String = ""
    @State private var password: String = ""
    @State private var basePath: String = ""
    @State private var useHTTPS: Bool = true
    @State private var allowInsecureTLS: Bool = true

    @State private var isSavingAndScanning: Bool = false
    @State private var errorMessage: String?
    @State private var showFolderBrowser: Bool = false

    private var defaultPortForCurrentProtocol: Int {
        switch protocolType {
        case .ftp: return 21
        case .webdav: return useHTTPS ? 443 : 80
        }
    }

    private var parsedPort: Int {
        Int(portText.trimmingCharacters(in: .whitespaces)) ?? defaultPortForCurrentProtocol
    }

    private var draftConfig: RemoteServerConfig {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return RemoteServerConfig(
            id: existing?.id ?? UUID(),
            name: trimmedName.isEmpty ? trimmedHost : trimmedName,
            protocolType: protocolType,
            host: trimmedHost,
            port: parsedPort,
            username: username.trimmingCharacters(in: .whitespacesAndNewlines),
            basePath: RemoteURLHelper.normalizeRemotePath(basePath),
            useHTTPS: useHTTPS,
            allowInsecureTLS: allowInsecureTLS,
            dateAdded: existing?.dateAdded ?? Date()
        )
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("基本資訊") {
                    TextField("伺服器名稱（選填）", text: $name)

                    Picker("連線協定", selection: $protocolType) {
                        ForEach(RemoteServerProtocol.allCases) { proto in
                            Text(proto.displayName).tag(proto)
                        }
                    }
                }

                Section("伺服器連線") {
                    HStack {
                        Text("主機位址")
                            .frame(width: 72, alignment: .leading)
                        TextField("IP 或網域", text: $host)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .disableAutocorrection(true)
                    }

                    HStack {
                        Text("連接埠")
                            .frame(width: 72, alignment: .leading)
                        TextField("\(defaultPortForCurrentProtocol)", text: $portText)
                            .keyboardType(.numberPad)
                    }

                    if protocolType == .webdav {
                        Toggle("使用 HTTPS 加密", isOn: $useHTTPS)
                        if useHTTPS {
                            Toggle("允許自簽 SSL 憑證", isOn: $allowInsecureTLS)
                        }
                    }

                    HStack {
                        Text("帳號")
                            .frame(width: 72, alignment: .leading)
                        TextField("選填", text: $username)
                            .textInputAutocapitalization(.never)
                            .disableAutocorrection(true)
                    }

                    HStack {
                        Text("密碼")
                            .frame(width: 72, alignment: .leading)
                        SecureField("選填", text: $password)
                            .textInputAutocapitalization(.never)
                            .disableAutocorrection(true)
                    }
                }

                Section("資料夾路徑") {
                    HStack {
                        Text("掃描路徑")
                            .frame(width: 72, alignment: .leading)
                        TextField("/", text: $basePath)
                            .textInputAutocapitalization(.never)
                            .disableAutocorrection(true)
                    }

                    Button {
                        errorMessage = nil
                        showFolderBrowser = true
                    } label: {
                        Label("瀏覽資料夾全部檔案與圖片", systemImage: "folder.fill")
                            .font(.subheadline.weight(.semibold))
                    }
                    .disabled(host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle(existing == nil ? "新增伺服器" : "編輯伺服器")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        dismiss()
                    }
                    .disabled(isSavingAndScanning)
                }

                ToolbarItem(placement: .confirmationAction) {
                    if isSavingAndScanning {
                        ProgressView()
                    } else {
                        Button("儲存並掃描") {
                            saveAndScan()
                        }
                        .fontWeight(.semibold)
                        .disabled(host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
            .sheet(isPresented: $showFolderBrowser) {
                FullFileBrowserSheet(
                    source: .remote(
                        config: draftConfig,
                        password: password,
                        initialPath: RemoteURLHelper.normalizeRemotePath(basePath)
                    ),
                    onSelectRemoteScanPath: { pickedPath in
                        basePath = pickedPath
                    }
                )
            }
            .onAppear {
                if let existing {
                    name = existing.name
                    protocolType = existing.protocolType
                    host = existing.host
                    portText = String(existing.port)
                    username = existing.username
                    password = RemotePasswordStore.loadPassword(for: existing.id)
                    basePath = existing.basePath
                    useHTTPS = existing.useHTTPS
                    allowInsecureTLS = existing.allowInsecureTLS
                }
            }
        }
    }

    private func saveAndScan() {
        errorMessage = nil
        isSavingAndScanning = true
        let configToSave = draftConfig
        let pw = password

        Task {
            do {
                let count = try await library.saveAndScanRemoteServer(configToSave, password: pw)
                isSavingAndScanning = false
                onSaved(count)
                dismiss()
            } catch {
                isSavingAndScanning = false
                errorMessage = error.localizedDescription
            }
        }
    }
}

// MARK: - Live Interactive Remote Folder Browser Sheet

struct RemoteFolderBrowserSheet: View {
    let config: RemoteServerConfig
    let password: String
    let initialPath: String
    let onSelectPath: (String) -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var currentPath: String = "/"
    @State private var entries: [RemoteDirectoryEntry] = []
    @State private var isLoading: Bool = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // Current path bar + Select button
                HStack(spacing: 10) {
                    Image(systemName: "folder.fill")
                        .foregroundStyle(Color.accentColor)
                    Text(currentPath)
                        .font(.footnote.monospaced())
                        .lineLimit(1)
                        .truncationMode(.head)
                    Spacer()
                    if currentPath != "/" {
                        Button {
                            let parent = RemoteURLHelper.parentDirectory(of: currentPath)
                            loadPath(parent)
                        } label: {
                            Label("上一層", systemImage: "arrow.up.left")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(Color(uiColor: .secondarySystemBackground))

                if isLoading {
                    Spacer()
                    VStack(spacing: 12) {
                        ProgressView()
                        Text("正在連線至 \(config.host)…")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                } else if let errorMessage {
                    Spacer()
                    VStack(spacing: 12) {
                        Image(systemName: "wifi.exclamationmark")
                            .font(.system(size: 38))
                            .foregroundStyle(.orange)
                        Text("連線失敗")
                            .font(.headline)
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 28)
                        Button("重試") {
                            loadPath(currentPath)
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    Spacer()
                } else if entries.isEmpty {
                    Spacer()
                    Text("此資料夾內沒有項目")
                        .foregroundStyle(.secondary)
                    Spacer()
                } else {
                    List(entries) { entry in
                        if entry.isDirectory {
                            Button {
                                loadPath(entry.path)
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: "folder.fill")
                                        .foregroundStyle(Color.accentColor)
                                    Text(entry.name)
                                        .foregroundStyle(.primary)
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.caption)
                                        .foregroundStyle(.tertiary)
                                }
                            }
                        } else {
                            HStack(spacing: 12) {
                                Image(systemName: "doc")
                                    .foregroundStyle(.secondary)
                                Text(entry.name)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                    }
                    .listStyle(.plain)
                }

                // Bottom confirm button
                VStack(spacing: 0) {
                    Divider()
                    Button {
                        onSelectPath(currentPath)
                        dismiss()
                    } label: {
                        Text("選擇此資料夾：\(currentPath)")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 13)
                    }
                    .buttonStyle(.borderedProminent)
                    .padding(16)
                    .disabled(errorMessage != nil)
                }
                .background(Color(uiColor: .systemBackground))
            }
            .navigationTitle("瀏覽伺服器資料夾")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("關閉") {
                        dismiss()
                    }
                }
            }
            .onAppear {
                loadPath(initialPath)
            }
        }
    }

    private func loadPath(_ path: String) {
        let normalized = RemoteURLHelper.normalizeRemotePath(path)
        currentPath = normalized
        isLoading = true
        errorMessage = nil

        Task {
            do {
                let list = try await RemoteLibraryScanner.browseDirectory(
                    config: config,
                    password: password,
                    path: normalized
                )
                entries = list
                isLoading = false
            } catch {
                // If user entered a custom initial path that doesn't exist yet, retry `/` cleanly
                if normalized != "/" && entries.isEmpty {
                    do {
                        let rootList = try await RemoteLibraryScanner.browseDirectory(
                            config: config,
                            password: password,
                            path: "/"
                        )
                        currentPath = "/"
                        entries = rootList
                        isLoading = false
                        return
                    } catch {
                        // Surface original error below
                    }
                }
                errorMessage = error.localizedDescription
                isLoading = false
            }
        }
    }
}
