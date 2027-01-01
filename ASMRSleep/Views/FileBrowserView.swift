import SwiftUI
import UIKit
import PDFKit
import AVKit
import ImageIO

// MARK: - Unified Local / Remote File Browser Source

enum FileBrowserSource: Identifiable {
    case remote(config: RemoteServerConfig, password: String, initialPath: String)
    case local(rootURL: URL, initialURL: URL, title: String)

    var id: String {
        switch self {
        case .remote(let cfg, _, let path): return "remote::\(cfg.id.uuidString)::\(path)"
        case .local(_, let initial, _): return "local::\(initial.path)"
        }
    }

    var displayTitle: String {
        switch self {
        case .remote(let cfg, _, _): return cfg.name.isEmpty ? cfg.host : cfg.name
        case .local(_, _, let title): return title
        }
    }
}

struct BrowserFileEntry: Identifiable, Hashable {
    let id: String
    let name: String
    let path: String          // Remote POSIX path OR local file path
    let localURL: URL?        // Non-nil for local files
    let isDirectory: Bool
    let size: Int64

    var fileExtension: String {
        URL(fileURLWithPath: name).pathExtension.lowercased()
    }

    var isImage: Bool {
        let exts: Set<String> = ["jpg", "jpeg", "png", "webp", "heic", "heif", "gif", "bmp", "tif", "tiff"]
        return !isDirectory && exts.contains(fileExtension)
    }

    var isPDF: Bool {
        !isDirectory && fileExtension == "pdf"
    }

    var isTextLike: Bool {
        let exts: Set<String> = ["txt", "vtt", "srt", "lrc", "md", "json", "xml", "csv", "log", "nfo", "ini"]
        return !isDirectory && exts.contains(fileExtension)
    }

    var isMediaPreviewable: Bool {
        !isDirectory && (FilenameParser.allAudioExtensions.contains(fileExtension) || FilenameParser.videoExtensions.contains(fileExtension))
    }

    var iconName: String {
        if isDirectory { return "folder.fill" }
        if isImage { return "photo.fill" }
        if isPDF { return "doc.richtext.fill" }
        if isTextLike { return "doc.text.fill" }
        if FilenameParser.videoExtensions.contains(fileExtension) { return "film.fill" }
        if FilenameParser.allAudioExtensions.contains(fileExtension) { return "waveform" }
        return "doc.fill"
    }

    var iconColor: Color {
        if isDirectory { return .accentColor }
        if isImage { return Color(red: 0.35, green: 0.80, blue: 0.98) }
        if isPDF { return Color(red: 0.96, green: 0.42, blue: 0.42) }
        if isTextLike { return Color(red: 0.95, green: 0.78, blue: 0.35) }
        if isMediaPreviewable { return Color(red: 0.56, green: 0.88, blue: 0.55) }
        return .secondary
    }
}

// MARK: - Full File & Image Browser Sheet (Supports Remote FTP/WebDAV + Local Folders!)

struct FullFileBrowserSheet: View {
    let source: FileBrowserSource
    /// Optional callback when opened from Server Editor to pick the scan root path.
    var onSelectRemoteScanPath: ((String) -> Void)? = nil
    /// Optional callback when opened from a Work Detail page to set any browsed image as cover!
    var onSetImageAsCover: ((UIImage) -> Void)? = nil

    @Environment(\.dismiss) private var dismiss

    @State private var currentPath: String = "/"
    @State private var entries: [BrowserFileEntry] = []
    @State private var isLoading: Bool = false
    @State private var errorMessage: String?

    // Preview states
    @State private var selectedGalleryStartIndex: Int?
    @State private var showImageGallery: Bool = false
    @State private var previewingTextEntry: BrowserFileEntry?
    @State private var previewingPDFEntry: BrowserFileEntry?
    @State private var previewingMediaEntry: BrowserFileEntry?

    private var imageEntriesInCurrentFolder: [BrowserFileEntry] {
        entries.filter { $0.isImage }
    }

    private var canNavigateUp: Bool {
        switch source {
        case .remote:
            return currentPath != "/"
        case .local(let rootURL, _, _):
            let rootPath = rootURL.standardizedFileURL.path
            let curPath = URL(fileURLWithPath: currentPath).standardizedFileURL.path
            return curPath != rootPath && curPath.hasPrefix(rootPath)
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // Path breadcrumb + Up button
                HStack(spacing: 10) {
                    Image(systemName: "folder.fill")
                        .foregroundStyle(Color.accentColor)
                    Text(displayPathBreadcrumb)
                        .font(.footnote.monospaced())
                        .lineLimit(1)
                        .truncationMode(.head)
                    Spacer()
                    if canNavigateUp {
                        Button {
                            navigateUp()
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

                // Quick banner when current folder contains images
                if !isLoading && errorMessage == nil && !imageEntriesInCurrentFolder.isEmpty {
                    HStack(spacing: 10) {
                        Image(systemName: "photo.on.rectangle.angled")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Color(red: 0.35, green: 0.80, blue: 0.98))
                        Text("此資料夾共有 \(imageEntriesInCurrentFolder.count) 張圖片（點擊任意圖片可放大滑動瀏覽）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("相簿模式") {
                            selectedGalleryStartIndex = 0
                            showImageGallery = true
                        }
                        .font(.caption.weight(.semibold))
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(Color.white.opacity(0.04))
                }

                // Main Content
                if isLoading {
                    Spacer()
                    VStack(spacing: 12) {
                        ProgressView()
                        Text("正在載入資料夾內容…")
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
                        Text("無法載入資料夾")
                            .font(.headline)
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 28)
                        Button("重試") {
                            loadDirectory(path: currentPath)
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
                        Button {
                            handleTap(entry)
                        } label: {
                            HStack(spacing: 12) {
                                entryLeadingThumbnail(entry)

                                VStack(alignment: .leading, spacing: 3) {
                                    Text(entry.name)
                                        .font(.subheadline.weight(entry.isDirectory ? .semibold : .regular))
                                        .foregroundStyle(.primary)
                                        .lineLimit(2)

                                    if !entry.isDirectory {
                                        HStack(spacing: 6) {
                                            Text(entry.fileExtension.uppercased())
                                                .font(.caption2.weight(.semibold))
                                                .foregroundStyle(entry.iconColor)
                                            if entry.size > 0 {
                                                Text("· \(formatFileSize(entry.size))")
                                                    .font(.caption2)
                                                    .foregroundStyle(.secondary)
                                            }
                                        }
                                    }
                                }

                                Spacer()

                                if entry.isDirectory {
                                    Image(systemName: "chevron.right")
                                        .font(.caption)
                                        .foregroundStyle(.tertiary)
                                } else if entry.isImage || entry.isPDF || entry.isTextLike || entry.isMediaPreviewable {
                                    Image(systemName: "eye")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .contentShape(Rectangle())
                            .padding(.vertical, 2)
                        }
                        .buttonStyle(.plain)
                    }
                    .listStyle(.plain)
                }

                // Optional bottom "Use as Scan Path" footer (only when opened from Server Editor)
                if let onSelectRemoteScanPath {
                    VStack(spacing: 0) {
                        Divider()
                        Button {
                            onSelectRemoteScanPath(currentPath)
                            dismiss()
                        } label: {
                            Text("設為掃描路徑：\(currentPath)")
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
            }
            .navigationTitle(source.displayTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") {
                        dismiss()
                    }
                }
            }
            .fullScreenCover(isPresented: $showImageGallery) {
                BrowserImageGallerySheet(
                    source: source,
                    images: imageEntriesInCurrentFolder,
                    initialIndex: selectedGalleryStartIndex ?? 0,
                    onSetAsCover: onSetImageAsCover
                )
            }
            .sheet(item: $previewingTextEntry) { entry in
                BrowserTextPreviewSheet(source: source, entry: entry)
            }
            .sheet(item: $previewingPDFEntry) { entry in
                BrowserPDFPreviewSheet(source: source, entry: entry)
            }
            .sheet(item: $previewingMediaEntry) { entry in
                BrowserMediaPreviewSheet(source: source, entry: entry)
            }
            .onAppear {
                switch source {
                case .remote(_, _, let initialPath):
                    loadDirectory(path: RemoteURLHelper.normalizeRemotePath(initialPath))
                case .local(_, let initialURL, _):
                    loadDirectory(path: initialURL.standardizedFileURL.path)
                }
            }
        }
    }

    @ViewBuilder
    private func entryLeadingThumbnail(_ entry: BrowserFileEntry) -> some View {
        if entry.isImage {
            BrowserThumbnailView(source: source, entry: entry)
                .frame(width: 44, height: 44)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        } else {
            Image(systemName: entry.iconName)
                .font(.title3)
                .foregroundStyle(entry.iconColor)
                .frame(width: 44, height: 34)
        }
    }

    private var displayPathBreadcrumb: String {
        switch source {
        case .remote:
            return currentPath
        case .local(let rootURL, _, _):
            let rootPath = rootURL.standardizedFileURL.path
            let curPath = URL(fileURLWithPath: currentPath).standardizedFileURL.path
            if curPath == rootPath {
                return "/" + rootURL.lastPathComponent
            }
            if curPath.hasPrefix(rootPath) {
                let rel = String(curPath.dropFirst(rootPath.count))
                return "/" + rootURL.lastPathComponent + rel
            }
            return URL(fileURLWithPath: currentPath).lastPathComponent
        }
    }

    private func handleTap(_ entry: BrowserFileEntry) {
        if entry.isDirectory {
            loadDirectory(path: entry.path)
        } else if entry.isImage {
            if let idx = imageEntriesInCurrentFolder.firstIndex(where: { $0.id == entry.id }) {
                selectedGalleryStartIndex = idx
                showImageGallery = true
            }
        } else if entry.isPDF {
            previewingPDFEntry = entry
        } else if entry.isTextLike {
            previewingTextEntry = entry
        } else if entry.isMediaPreviewable {
            previewingMediaEntry = entry
        }
    }

    private func navigateUp() {
        switch source {
        case .remote:
            let parent = RemoteURLHelper.parentDirectory(of: currentPath)
            loadDirectory(path: parent)
        case .local(let rootURL, _, _):
            let cur = URL(fileURLWithPath: currentPath).standardizedFileURL
            let parent = cur.deletingLastPathComponent()
            if parent.path.hasPrefix(rootURL.standardizedFileURL.path) {
                loadDirectory(path: parent.path)
            }
        }
    }

    private func loadDirectory(path: String) {
        currentPath = path
        isLoading = true
        errorMessage = nil

        Task {
            switch source {
            case .remote(let config, let password, _):
                let normalized = RemoteURLHelper.normalizeRemotePath(path)
                do {
                    let remoteEntries = try await RemoteLibraryScanner.browseDirectory(
                        config: config,
                        password: password,
                        path: normalized
                    )
                    let mapped = remoteEntries.map { e in
                        BrowserFileEntry(
                            id: e.path,
                            name: e.name,
                            path: e.path,
                            localURL: nil,
                            isDirectory: e.isDirectory,
                            size: e.size
                        )
                    }
                    await MainActor.run {
                        self.currentPath = normalized
                        self.entries = mapped
                        self.isLoading = false
                    }
                } catch {
                    if normalized != "/" {
                        if let rootEntries = try? await RemoteLibraryScanner.browseDirectory(
                            config: config,
                            password: password,
                            path: "/"
                        ) {
                            let mapped = rootEntries.map { e in
                                BrowserFileEntry(
                                    id: e.path,
                                    name: e.name,
                                    path: e.path,
                                    localURL: nil,
                                    isDirectory: e.isDirectory,
                                    size: e.size
                                )
                            }
                            await MainActor.run {
                                self.currentPath = "/"
                                self.entries = mapped
                                self.isLoading = false
                            }
                            return
                        }
                    }
                    await MainActor.run {
                        self.errorMessage = error.localizedDescription
                        self.isLoading = false
                    }
                }

            case .local(_, _, _):
                let dirURL = URL(fileURLWithPath: path)
                let result: Result<[BrowserFileEntry], Error> = await Task.detached(priority: .userInitiated) {
                    do {
                        let fm = FileManager.default
                        let urls = try fm.contentsOfDirectory(
                            at: dirURL,
                            includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey],
                            options: [.skipsHiddenFiles]
                        )
                        let items: [BrowserFileEntry] = urls
                            .filter { $0.lastPathComponent != "__MACOSX" && !$0.lastPathComponent.hasPrefix(".") }
                            .map { url in
                                let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
                                let isDir = vals?.isDirectory ?? false
                                let size = Int64(vals?.fileSize ?? 0)
                                return BrowserFileEntry(
                                    id: url.standardizedFileURL.path,
                                    name: url.lastPathComponent,
                                    path: url.standardizedFileURL.path,
                                    localURL: url,
                                    isDirectory: isDir,
                                    size: size
                                )
                            }
                            .sorted { a, b in
                                if a.isDirectory != b.isDirectory { return a.isDirectory }
                                return a.name.localizedStandardCompare(b.name) == .orderedAscending
                            }
                        return .success(items)
                    } catch {
                        return .failure(error)
                    }
                }.value

                await MainActor.run {
                    switch result {
                    case .success(let list):
                        self.entries = list
                        self.isLoading = false
                    case .failure(let err):
                        self.errorMessage = err.localizedDescription
                        self.isLoading = false
                    }
                }
            }
        }
    }

    private func formatFileSize(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }
}

// MARK: - Helper to Materialize Local/Remote File URL

private enum BrowserFileResolver {
    static func resolveLocalURL(
        source: FileBrowserSource,
        entry: BrowserFileEntry
    ) async throws -> URL {
        switch source {
        case .local:
            if let local = entry.localURL {
                return local
            }
            return URL(fileURLWithPath: entry.path)

        case .remote(let config, let password, _):
            return try await RemoteMediaCache.shared.resolveAdHocFileURL(
                config: config,
                password: password,
                remotePath: entry.path,
                isImage: entry.isImage
            )
        }
    }
}

// MARK: - Small Lazy Thumbnail Row View

private struct BrowserThumbnailView: View {
    let source: FileBrowserSource
    let entry: BrowserFileEntry

    @State private var image: UIImage?

    var body: some View {
        ZStack {
            Color.white.opacity(0.08)
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: "photo")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .clipped()
        .task(id: entry.id) {
            await loadThumb()
        }
    }

    private func loadThumb() async {
        let cacheKey = "browserThumb::\(source.id)::\(entry.id)"
        if let cached = CoverThumbnailCache.shared.image(for: cacheKey) {
            image = cached
            return
        }
        guard let fileURL = try? await BrowserFileResolver.resolveLocalURL(source: source, entry: entry) else {
            return
        }
        let decoded: UIImage? = await Task.detached(priority: .utility) {
            let sourceOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
            guard let imgSrc = CGImageSourceCreateWithURL(fileURL as CFURL, sourceOpts as CFDictionary) else {
                return UIImage(contentsOfFile: fileURL.path)
            }
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 160
            ]
            guard let cg = CGImageSourceCreateThumbnailAtIndex(imgSrc, 0, opts as CFDictionary) else {
                return UIImage(contentsOfFile: fileURL.path)
            }
            return UIImage(cgImage: cg)
        }.value

        if let decoded {
            CoverThumbnailCache.shared.store(decoded, for: cacheKey)
            image = decoded
        }
    }
}

// MARK: - Full-Screen Swipeable & Pinch-to-Zoom Image Gallery Viewer

struct BrowserImageGallerySheet: View {
    let source: FileBrowserSource
    let images: [BrowserFileEntry]
    let initialIndex: Int
    var onSetAsCover: ((UIImage) -> Void)? = nil

    @Environment(\.dismiss) private var dismiss

    @State private var currentIndex: Int = 0
    @State private var loadedImagesByID: [String: UIImage] = [:]
    @State private var toastMessage: String?

    private var currentEntry: BrowserFileEntry? {
        guard currentIndex >= 0 && currentIndex < images.count else { return nil }
        return images[currentIndex]
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if !images.isEmpty {
                TabView(selection: $currentIndex) {
                    ForEach(Array(images.enumerated()), id: \.element.id) { idx, entry in
                        ZoomableGalleryImagePage(
                            source: source,
                            entry: entry,
                            onImageLoaded: { uiImg in
                                loadedImagesByID[entry.id] = uiImg
                            }
                        )
                        .tag(idx)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                .ignoresSafeArea()
            }

            // Top translucent overlay bar
            VStack {
                HStack(spacing: 12) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(width: 38, height: 38)
                            .background(.black.opacity(0.6), in: Circle())
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        Text(currentEntry?.name ?? "")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Text("\(min(currentIndex + 1, images.count)) / \(images.count)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.white.opacity(0.75))
                    }

                    Spacer()

                    if let entry = currentEntry, let uiImg = loadedImagesByID[entry.id] {
                        Menu {
                            Button {
                                UIImageWriteToSavedPhotosAlbum(uiImg, nil, nil, nil)
                                showToast("已儲存圖片至相簿")
                            } label: {
                                Label("儲存圖片到相簿", systemImage: "square.and.arrow.down")
                            }

                            if let onSetAsCover {
                                Button {
                                    onSetAsCover(uiImg)
                                    showToast("已設為作品封面")
                                } label: {
                                    Label("設為作品封面", systemImage: "photo.badge.plus")
                                }
                            }
                        } label: {
                            Image(systemName: "ellipsis")
                                .font(.body.weight(.semibold))
                                .foregroundStyle(.white)
                                .frame(width: 38, height: 38)
                                .background(.black.opacity(0.6), in: Circle())
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)

                Spacer()

                if let toastMessage {
                    Text(toastMessage)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(.black.opacity(0.75), in: Capsule())
                        .padding(.bottom, 32)
                        .transition(.opacity)
                }
            }
        }
        .preferredColorScheme(.dark)
        .onAppear {
            currentIndex = min(max(initialIndex, 0), max(images.count - 1, 0))
        }
    }

    private func showToast(_ text: String) {
        withAnimation { toastMessage = text }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
            withAnimation { toastMessage = nil }
        }
    }
}

private struct ZoomableGalleryImagePage: View {
    let source: FileBrowserSource
    let entry: BrowserFileEntry
    let onImageLoaded: (UIImage) -> Void

    @State private var uiImage: UIImage?
    @State private var errorText: String?

    var body: some View {
        ZStack {
            if let uiImage {
                NativeZoomableImageView(image: uiImage)
                    .ignoresSafeArea()
            } else if let errorText {
                VStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.largeTitle)
                        .foregroundStyle(.orange)
                    Text(errorText)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 28)
                }
            } else {
                ProgressView()
                    .tint(.white)
            }
        }
        .task(id: entry.id) {
            await loadFullImage()
        }
    }

    private func loadFullImage() async {
        do {
            let fileURL = try await BrowserFileResolver.resolveLocalURL(source: source, entry: entry)
            let loaded: UIImage? = await Task.detached(priority: .userInitiated) {
                let sourceOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
                guard let src = CGImageSourceCreateWithURL(fileURL as CFURL, sourceOpts as CFDictionary) else {
                    return UIImage(contentsOfFile: fileURL.path)
                }
                // Cap decode at 2400px so massive 8K PNG artworks look razor-sharp without ever spiking iOS RAM!
                let opts: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceShouldCacheImmediately: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 2400
                ]
                if let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) {
                    return UIImage(cgImage: cg)
                }
                return UIImage(contentsOfFile: fileURL.path)
            }.value

            if let loaded {
                uiImage = loaded
                onImageLoaded(loaded)
            } else {
                errorText = "無法解碼此圖片檔案。"
            }
        } catch {
            errorText = "載入失敗：\(error.localizedDescription)"
        }
    }
}

/// Native UIKit UIScrollView pinch-to-zoom + double-tap zoom image view (identical feel to iOS Photos).
private struct NativeZoomableImageView: UIViewRepresentable {
    let image: UIImage

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> UIScrollView {
        let scroll = UIScrollView()
        scroll.backgroundColor = .black
        scroll.minimumZoomScale = 1.0
        scroll.maximumZoomScale = 5.0
        scroll.showsVerticalScrollIndicator = false
        scroll.showsHorizontalScrollIndicator = false
        scroll.bouncesZoom = true
        scroll.delegate = context.coordinator

        let imageView = UIImageView(image: image)
        imageView.contentMode = .scaleAspectFit
        imageView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        imageView.frame = scroll.bounds
        scroll.addSubview(imageView)
        context.coordinator.imageView = imageView
        context.coordinator.scrollView = scroll

        let doubleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        scroll.addGestureRecognizer(doubleTap)

        return scroll
    }

    func updateUIView(_ uiView: UIScrollView, context: Context) {
        if context.coordinator.imageView?.image !== image {
            context.coordinator.imageView?.image = image
            uiView.setZoomScale(1.0, animated: false)
        }
    }

    final class Coordinator: NSObject, UIScrollViewDelegate {
        weak var imageView: UIImageView?
        weak var scrollView: UIScrollView?

        func viewForZooming(in scrollView: UIScrollView) -> UIView? {
            imageView
        }

        @objc func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
            guard let scrollView else { return }
            if scrollView.zoomScale > 1.05 {
                scrollView.setZoomScale(1.0, animated: true)
            } else {
                let point = gesture.location(in: imageView)
                let size = CGSize(
                    width: scrollView.bounds.width / 2.5,
                    height: scrollView.bounds.height / 2.5
                )
                let rect = CGRect(
                    x: point.x - size.width / 2,
                    y: point.y - size.height / 2,
                    width: size.width,
                    height: size.height
                )
                scrollView.zoom(to: rect, animated: true)
            }
        }
    }
}

// MARK: - Text / Script Reader Sheet

private struct BrowserTextPreviewSheet: View {
    let source: FileBrowserSource
    let entry: BrowserFileEntry

    @Environment(\.dismiss) private var dismiss
    @State private var textContent: String?
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Group {
                if let textContent {
                    ScrollView {
                        Text(textContent)
                            .font(.body)
                            .lineSpacing(6)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(16)
                    }
                } else if let errorMessage {
                    VStack(spacing: 10) {
                        Image(systemName: "doc.badge.exclamationmark")
                            .font(.largeTitle)
                            .foregroundStyle(.orange)
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    ProgressView("正在讀取文字檔…")
                }
            }
            .navigationTitle(entry.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .task {
                do {
                    let fileURL = try await BrowserFileResolver.resolveLocalURL(source: source, entry: entry)
                    let content = await Task.detached(priority: .userInitiated) {
                        let parsed = SubtitleParser.load(fromURL: fileURL)
                        switch parsed {
                        case .timed(let cues):
                            return cues.map { "[\(TimeFormatterHelper.format($0.startTime))] \($0.text)" }.joined(separator: "\n\n")
                        case .plainText(let raw):
                            return raw
                        }
                    }.value
                    textContent = content
                } catch {
                    errorMessage = error.localizedDescription
                }
            }
        }
    }
}

// MARK: - Native PDF Reader Sheet (DLsite Booklets / Comic Extras)

private struct BrowserPDFPreviewSheet: View {
    let source: FileBrowserSource
    let entry: BrowserFileEntry

    @Environment(\.dismiss) private var dismiss
    @State private var localPDFURL: URL?
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Group {
                if let localPDFURL {
                    PDFKitViewRepresentable(url: localPDFURL)
                        .ignoresSafeArea(edges: .bottom)
                } else if let errorMessage {
                    VStack(spacing: 10) {
                        Image(systemName: "doc.richtext")
                            .font(.largeTitle)
                            .foregroundStyle(.orange)
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    ProgressView("正在載入 PDF…")
                }
            }
            .navigationTitle(entry.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .task {
                do {
                    localPDFURL = try await BrowserFileResolver.resolveLocalURL(source: source, entry: entry)
                } catch {
                    errorMessage = error.localizedDescription
                }
            }
        }
    }
}

private struct PDFKitViewRepresentable: UIViewRepresentable {
    let url: URL

    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.backgroundColor = .black
        view.document = PDFDocument(url: url)
        return view
    }

    func updateUIView(_ uiView: PDFView, context: Context) {}
}

// MARK: - Quick Media Preview Sheet (Bonus Audio / Video)

private struct BrowserMediaPreviewSheet: View {
    let source: FileBrowserSource
    let entry: BrowserFileEntry

    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer?
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Group {
                if let player {
                    VideoPlayer(player: player)
                        .ignoresSafeArea(edges: .bottom)
                        .onAppear { player.play() }
                        .onDisappear { player.pause() }
                } else if let errorMessage {
                    VStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.largeTitle)
                            .foregroundStyle(.orange)
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    ProgressView("正在準備預覽媒體…")
                }
            }
            .navigationTitle(entry.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .task {
                do {
                    let localURL = try await BrowserFileResolver.resolveLocalURL(source: source, entry: entry)
                    player = AVPlayer(url: localURL)
                } catch {
                    errorMessage = error.localizedDescription
                }
            }
        }
    }
}
