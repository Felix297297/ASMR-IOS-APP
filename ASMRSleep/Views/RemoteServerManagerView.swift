import SwiftUI

/// Manages home FTP / WebDAV servers (e.g. ASUS RT-AC87U USB SSD) and bounded rolling local cache.
struct RemoteServerManagerSheet: View {
    @EnvironmentObject private var library: LibraryStore
    @ObservedObject private var cacheObserver = RemoteCacheObserver.shared
    @Environment(\.dismiss) private var dismiss

    @State private var editingServer: RemoteServerConfig?
    @State private var showAddServer: Bool = false
    @State private var scanningServerID: UUID?
    @State private var statusBanner: String?
    @State private var showClearCacheConfirm: Bool = false

    private let cacheCapOptions = [1, 2, 3, 5, 10]

    var body: some View {
        NavigationStack {
            List {
                // Section 1: Home / Remote Servers
                Section {
                    Button {
                        showAddServer = true
                    } label: {
                        Label("新增屋企伺服器 (FTP / WebDAV)", systemImage: "plus.circle.fill")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(Color.accentColor)
                    }

                    if library.remoteServers.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("尚未連接任何伺服器")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.secondary)
                            Text("連接插喺 ASUS 路由器嘅外接 SSD 後，電腦瞓覺關機都可以經屋企 Wi-Fi 暢聽 1TB 無損 ASMR，完全唔塞爆 iPhone 空間。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 4)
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
                    Text("屋企伺服器 / 遠端磁碟")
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
                    Text("本機快取管理（保護手機空間）")
                } footer: {
                    Text("播放屋企伺服器作品時只會暫存當前音軌並預載下一軌，超過上限會自動清除最舊快取（手動「快取離線」嘅作品唔會被自動刪除）。")
                }

                // Section 3: Quick ASUS Router Guide
                Section("ASUS 路由器（RT-AC87U 等）快速設定") {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("1. 登入路由器後台（192.168.1.1）→「USB 相關應用」→「伺服器中心」→「以 FTP 分享磁碟」。")
                        Text("2. 開啟「啟用 FTP」，將「啟用 WAN 連線」保持關閉（只限屋企內網 100% 安全），「字元格式」選 UTF-8。")
                        Text("3. 展開磁碟權限確認 admin 有 R/W 權限並套用，再按上方「新增屋企伺服器」連線即用！")
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 4)
                }
            }
            .navigationTitle("屋企伺服器與快取")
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
            .confirmationDialog("確定要清空所有已快取的媒體與無損檔案？", isPresented: $showClearCacheConfirm, titleVisibility: .visible) {
                Button("立即清空快取", role: .destructive) {
                    Task {
                        await cacheObserver.clearAllMediaAndAlacCache()
                        statusBanner = "已清空全部媒體快取。"
                    }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("只會清除手機內的暫存檔，不會刪除您路由器硬碟上的任何原始作品。")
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

    @State private var name: String = "ASUS 路由器 SSD"
    @State private var protocolType: RemoteServerProtocol = .ftp
    @State private var host: String = "192.168.1.1"
    @State private var portText: String = "21"
    @State private var username: String = "admin"
    @State private var password: String = ""
    @State private var basePath: String = "/"
    @State private var useHTTPS: Bool = true
    @State private var allowInsecureTLS: Bool = true

    @State private var isSavingAndScanning: Bool = false
    @State private var errorMessage: String?
    @State private var showFolderBrowser: Bool = false

    private var parsedPort: Int {
        Int(portText.trimmingCharacters(in: .whitespaces)) ?? protocolType.defaultPort
    }

    private var draftConfig: RemoteServerConfig {
        RemoteServerConfig(
            id: existing?.id ?? UUID(),
            name: name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? host : name.trimmingCharacters(in: .whitespacesAndNewlines),
            protocolType: protocolType,
            host: host.trimmingCharacters(in: .whitespacesAndNewlines),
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
                    TextField("伺服器名稱（例：ASUS 路由器 SSD）", text: $name)

                    Picker("連線協定", selection: $protocolType) {
                        ForEach(RemoteServerProtocol.allCases) { proto in
                            Text(proto.displayName).tag(proto)
                        }
                    }
                    .onChange(of: protocolType) { newProto in
                        if existing == nil {
                            if newProto == .ftp {
                                portText = "21"
                            } else {
                                portText = useHTTPS ? "443" : "80"
                            }
                        }
                    }
                }

                Section("伺服器連線") {
                    HStack {
                        Text("主機 IP")
                            .frame(width: 72, alignment: .leading)
                        TextField("192.168.1.1", text: $host)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .disableAutocorrection(true)
                    }

                    HStack {
                        Text("連接埠")
                            .frame(width: 72, alignment: .leading)
                        TextField("21", text: $portText)
                            .keyboardType(.numberPad)
                    }

                    if protocolType == .webdav {
                        Toggle("使用 HTTPS 加密", isOn: $useHTTPS)
                            .onChange(of: useHTTPS) { newVal in
                                if portText == "443" || portText == "80" {
                                    portText = newVal ? "443" : "80"
                                }
                            }
                        if useHTTPS {
                            Toggle("允許自簽 SSL 憑證（內網路由器／NAS）", isOn: $allowInsecureTLS)
                        }
                    }

                    HStack {
                        Text("帳號")
                            .frame(width: 72, alignment: .leading)
                        TextField("admin（匿名可留空）", text: $username)
                            .textInputAutocapitalization(.never)
                            .disableAutocorrection(true)
                    }

                    HStack {
                        Text("密碼")
                            .frame(width: 72, alignment: .leading)
                        SecureField("輸入路由器登入密碼", text: $password)
                            .textInputAutocapitalization(.never)
                            .disableAutocorrection(true)
                    }
                }

                Section {
                    HStack {
                        Text("掃描路徑")
                            .frame(width: 72, alignment: .leading)
                        TextField("/ 或 /ASMR", text: $basePath)
                            .textInputAutocapitalization(.never)
                            .disableAutocorrection(true)
                    }

                    Button {
                        errorMessage = nil
                        showFolderBrowser = true
                    } label: {
                        Label("連線測試並瀏覽資料夾", systemImage: "folder.badge.questionmark")
                            .font(.subheadline.weight(.semibold))
                    }
                    .disabled(host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                } header: {
                    Text("ASMR 資料夾路徑")
                } footer: {
                    Text("建議先按「連線測試並瀏覽資料夾」，直接點入你隻 400GB SSD 嘅 ASMR 資料夾再選定，唔使自己估路徑名！")
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle(existing == nil ? "新增屋企伺服器" : "編輯伺服器")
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
                RemoteFolderBrowserSheet(
                    config: draftConfig,
                    password: password,
                    initialPath: RemoteURLHelper.normalizeRemotePath(basePath)
                ) { pickedPath in
                    basePath = pickedPath
                }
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
