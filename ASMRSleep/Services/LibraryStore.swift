import Foundation
import SwiftUI
import UIKit

@MainActor
final class LibraryStore: ObservableObject {
    @Published private(set) var works: [WorkItem] = []
    @Published private(set) var importedFolders: [ImportedFolderBookmark] = []
    @Published private(set) var customCoverURLs: [String: URL] = [:]
    @Published private(set) var hiddenWorkIDs: Set<String> = []
    @Published var isScanning: Bool = false
    @Published var searchText: String = ""
    @Published var lastErrorMessage: String?

    private let bookmarksKey = "asmrsleep.importedBookmarks.v1"
    private let workDatesKey = "asmrsleep.workDateAdded.v1"
    private let customCoversKey = "asmrsleep.customCovers.v1"
    private let hiddenWorksKey = "asmrsleep.hiddenWorks.v1"

    /// Active security-scoped URLs kept open while the app is running
    private var activeScopedURLs: [UUID: URL] = [:]
    private var workDateMap: [String: Date] = [:]
    /// Persisted mapping: workID -> filename inside `Application Support/CustomCovers/`
    private var customCoverFileNames: [String: String] = [:]
    /// Auto-detected folder cover URLs (used when resetting a custom cover back to default)
    private var defaultCoverURLs: [String: URL] = [:]

    init() {
        loadPersistedMetadata()
        ensureLocalWorksDirectoryExists()
    }

    deinit {
        for url in activeScopedURLs.values {
            url.stopAccessingSecurityScopedResource()
        }
    }

    // MARK: - Computed Views

    /// Works sorted by Date Added (newest first) and filtered by search query
    var filteredWorks: [WorkItem] {
        let sorted = works.sorted { $0.dateAdded > $1.dateAdded }
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return sorted }

        return sorted.filter { work in
            work.title.lowercased().contains(query) ||
            work.circleName.lowercased().contains(query) ||
            work.tracks.contains { $0.title.lowercased().contains(query) }
        }
    }

    /// Circles grouped hierarchically, filtered by search query
    var filteredCircles: [CircleGroup] {
        let grouped = Dictionary(grouping: works, by: { $0.circleName })
        var groups: [CircleGroup] = grouped.map { name, circleWorks in
            let sortedWorks = circleWorks.sorted { $0.dateAdded > $1.dateAdded }
            return CircleGroup(id: name, name: name, works: sortedWorks)
        }

        groups.sort { a, b in
            if a.latestDateAdded != b.latestDateAdded {
                return a.latestDateAdded > b.latestDateAdded
            }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }

        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return groups }

        return groups.filter { group in
            group.name.lowercased().contains(query) ||
            group.works.contains { $0.title.lowercased().contains(query) }
        }
    }

    /// Local app Documents folder (accessible via iOS Files app -> On My iPhone -> ASMR Sleep)
    var localDocumentsURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    private func ensureLocalWorksDirectoryExists() {
        let worksDir = localDocumentsURL.appendingPathComponent("Works", isDirectory: true)
        if !FileManager.default.fileExists(atPath: worksDir.path) {
            try? FileManager.default.createDirectory(at: worksDir, withIntermediateDirectories: true)
        }
        let coversDir = customCoversDirectoryURL
        if !FileManager.default.fileExists(atPath: coversDir.path) {
            try? FileManager.default.createDirectory(at: coversDir, withIntermediateDirectories: true)
        }
    }

    private var customCoversDirectoryURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return appSupport.appendingPathComponent("CustomCovers", isDirectory: true)
    }

    // MARK: - Custom Cover Management

    func coverURL(for work: WorkItem) -> URL? {
        if let custom = customCoverURLs[work.id] {
            return custom
        }
        return works.first(where: { $0.id == work.id })?.coverImageURL ?? work.coverImageURL
    }

    func hasCustomCover(for work: WorkItem) -> Bool {
        customCoverURLs[work.id] != nil
    }

    @discardableResult
    func setCustomCover(image: UIImage, for work: WorkItem) -> URL? {
        ensureLocalWorksDirectoryExists()
        guard let jpegData = image.jpegData(compressionQuality: 0.90) else {
            lastErrorMessage = "無法處理所選圖片。"
            return nil
        }

        let newFileName = "\(UUID().uuidString).jpg"
        let destinationURL = customCoversDirectoryURL.appendingPathComponent(newFileName)

        do {
            try jpegData.write(to: destinationURL, options: .atomic)

            // Remove previous custom cover file if one existed
            if let oldFileName = customCoverFileNames[work.id] {
                let oldURL = customCoversDirectoryURL.appendingPathComponent(oldFileName)
                try? FileManager.default.removeItem(at: oldURL)
            }

            customCoverFileNames[work.id] = newFileName
            customCoverURLs[work.id] = destinationURL
            saveCustomCovers()
            applyCoverUpdateInWorks(workID: work.id, newCoverURL: destinationURL)
            return destinationURL
        } catch {
            lastErrorMessage = "儲存封面失敗：\(error.localizedDescription)"
            return nil
        }
    }

    @discardableResult
    func removeCustomCover(for work: WorkItem) -> URL? {
        if let oldFileName = customCoverFileNames.removeValue(forKey: work.id) {
            let oldURL = customCoversDirectoryURL.appendingPathComponent(oldFileName)
            try? FileManager.default.removeItem(at: oldURL)
        }
        customCoverURLs.removeValue(forKey: work.id)
        saveCustomCovers()

        let fallbackURL = defaultCoverURLs[work.id]
        applyCoverUpdateInWorks(workID: work.id, newCoverURL: fallbackURL)
        return fallbackURL
    }

    // MARK: - Delete / Remove Work

    /// Removes a work from the App library without deleting the user's original files on disk.
    func removeWorkFromLibrary(_ work: WorkItem) {
        hiddenWorkIDs.insert(work.id)
        saveHiddenWorks()
        _ = removeCustomCover(for: work)
        works.removeAll { $0.id == work.id }
    }

    /// Permanently deletes the work's folder from disk (when writable) and removes it from the library.
    func deleteWorkPermanently(_ work: WorkItem) {
        do {
            if FileManager.default.fileExists(atPath: work.folderURL.path) {
                try FileManager.default.removeItem(at: work.folderURL)
            }
            _ = removeCustomCover(for: work)
            workDateMap.removeValue(forKey: work.id)
            saveWorkDates()
            hiddenWorkIDs.remove(work.id)
            saveHiddenWorks()
            works.removeAll { $0.id == work.id }
        } catch {
            // If disk deletion is denied by iOS sandbox, inform user and remove from library view
            lastErrorMessage = "無法刪除原始資料夾（可能為唯讀權限），已改為從 App 列表移除：\(error.localizedDescription)"
            removeWorkFromLibrary(work)
        }
    }

    /// Restores any previously removed (hidden) works on next scan.
    func restoreHiddenWorks() {
        hiddenWorkIDs.removeAll()
        saveHiddenWorks()
        Task {
            await rescanLibrary()
        }
    }

    private func applyCoverUpdateInWorks(workID: String, newCoverURL: URL?) {
        guard let index = works.firstIndex(where: { $0.id == workID }) else { return }
        let old = works[index]
        works[index] = WorkItem(
            id: old.id,
            title: old.title,
            circleName: old.circleName,
            folderURL: old.folderURL,
            rootBookmarkID: old.rootBookmarkID,
            coverImageURL: newCoverURL,
            dateAdded: old.dateAdded,
            tracks: old.tracks,
            allVideos: old.allVideos
        )
    }

    // MARK: - Folder Import (Add Folder Button)

    func importFolder(url: URL) {
        let didAccess = url.startAccessingSecurityScopedResource()
        defer {
            if didAccess {
                url.stopAccessingSecurityScopedResource()
            }
        }

        do {
            let bookmarkData = try url.bookmarkData(
                options: .minimalBookmark,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )

            // Avoid duplicate folder imports pointing to the exact same path
            let normalizedPath = url.standardizedFileURL.path
            let alreadyExists = importedFolders.contains { existing in
                var stale = false
                if let resolved = try? URL(
                    resolvingBookmarkData: existing.bookmarkData,
                    options: [],
                    relativeTo: nil,
                    bookmarkDataIsStale: &stale
                ) {
                    return resolved.standardizedFileURL.path == normalizedPath
                }
                return false
            }

            if !alreadyExists {
                let entry = ImportedFolderBookmark(
                    id: UUID(),
                    displayName: url.lastPathComponent,
                    bookmarkData: bookmarkData,
                    dateAdded: Date()
                )
                importedFolders.insert(entry, at: 0)
                saveBookmarks()
            }

            Task {
                await rescanLibrary()
            }
        } catch {
            lastErrorMessage = "無法匯入資料夾：\(error.localizedDescription)"
        }
    }

    func removeImportedFolder(_ folder: ImportedFolderBookmark) {
        if let activeURL = activeScopedURLs.removeValue(forKey: folder.id) {
            activeURL.stopAccessingSecurityScopedResource()
        }
        importedFolders.removeAll { $0.id == folder.id }
        saveBookmarks()

        Task {
            await rescanLibrary()
        }
    }

    // MARK: - Scanning

    func rescanLibrary() async {
        guard !isScanning else { return }
        isScanning = true
        defer { isScanning = false }

        var allDiscoveredWorks: [WorkItem] = []
        var seenWorkIDs = Set<String>()

        // 1. Scan local Documents directory (for folders copied via iOS Files app / Finder / iTunes)
        let localWorks = await LibraryScanner.scanRoot(
            rootURL: localDocumentsURL,
            rootBookmarkID: nil,
            existingDateMap: workDateMap
        )
        for work in localWorks where !seenWorkIDs.contains(work.id) {
            seenWorkIDs.insert(work.id)
            allDiscoveredWorks.append(work)
        }

        // 2. Scan all user-imported folders via security-scoped bookmarks
        for bookmark in importedFolders {
            guard let resolvedURL = resolveAndActivateBookmark(bookmark) else {
                continue
            }
            let found = await LibraryScanner.scanRoot(
                rootURL: resolvedURL,
                rootBookmarkID: bookmark.id,
                existingDateMap: workDateMap
            )
            for work in found where !seenWorkIDs.contains(work.id) {
                seenWorkIDs.insert(work.id)
                allDiscoveredWorks.append(work)
            }
        }

        // Persist newly assigned Date Added timestamps and apply any user-set custom covers
        var updatedMap = workDateMap
        var newDefaultCovers: [String: URL] = [:]
        var finalWorks: [WorkItem] = []

        for work in allDiscoveredWorks {
            guard !hiddenWorkIDs.contains(work.id) else { continue }
            if updatedMap[work.id] == nil {
                updatedMap[work.id] = work.dateAdded
            }
            if let detectedCover = work.coverImageURL {
                newDefaultCovers[work.id] = detectedCover
            }
            if let customURL = customCoverURLs[work.id] {
                finalWorks.append(WorkItem(
                    id: work.id,
                    title: work.title,
                    circleName: work.circleName,
                    folderURL: work.folderURL,
                    rootBookmarkID: work.rootBookmarkID,
                    coverImageURL: customURL,
                    dateAdded: work.dateAdded,
                    tracks: work.tracks,
                    allVideos: work.allVideos
                ))
            } else {
                finalWorks.append(work)
            }
        }
        defaultCoverURLs = newDefaultCovers
        workDateMap = updatedMap
        saveWorkDates()

        works = finalWorks.sorted { $0.dateAdded > $1.dateAdded }
    }

    private func resolveAndActivateBookmark(_ bookmark: ImportedFolderBookmark) -> URL? {
        if let existing = activeScopedURLs[bookmark.id] {
            return existing
        }

        var isStale = false
        guard let url = try? URL(
            resolvingBookmarkData: bookmark.bookmarkData,
            options: [],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) else {
            return nil
        }

        _ = url.startAccessingSecurityScopedResource()
        activeScopedURLs[bookmark.id] = url
        return url
    }

    // MARK: - Persistence

    private func loadPersistedMetadata() {
        if let data = UserDefaults.standard.data(forKey: bookmarksKey),
           let decoded = try? JSONDecoder().decode([ImportedFolderBookmark].self, from: data) {
            importedFolders = decoded
        }

        if let data = UserDefaults.standard.data(forKey: workDatesKey),
           let decoded = try? JSONDecoder().decode([String: Date].self, from: data) {
            workDateMap = decoded
        }

        if let data = UserDefaults.standard.data(forKey: customCoversKey),
           let decoded = try? JSONDecoder().decode([String: String].self, from: data) {
            customCoverFileNames = decoded
            var resolvedURLs: [String: URL] = [:]
            for (workID, fileName) in decoded {
                let fileURL = customCoversDirectoryURL.appendingPathComponent(fileName)
                if FileManager.default.fileExists(atPath: fileURL.path) {
                    resolvedURLs[workID] = fileURL
                }
            }
            customCoverURLs = resolvedURLs
        }

        if let data = UserDefaults.standard.data(forKey: hiddenWorksKey),
           let decoded = try? JSONDecoder().decode(Set<String>.self, from: data) {
            hiddenWorkIDs = decoded
        }
    }

    private func saveHiddenWorks() {
        if let data = try? JSONEncoder().encode(hiddenWorkIDs) {
            UserDefaults.standard.set(data, forKey: hiddenWorksKey)
        }
    }

    private func saveCustomCovers() {
        if let data = try? JSONEncoder().encode(customCoverFileNames) {
            UserDefaults.standard.set(data, forKey: customCoversKey)
        }
    }

    private func saveBookmarks() {
        if let data = try? JSONEncoder().encode(importedFolders) {
            UserDefaults.standard.set(data, forKey: bookmarksKey)
        }
    }

    private func saveWorkDates() {
        if let data = try? JSONEncoder().encode(workDateMap) {
            UserDefaults.standard.set(data, forKey: workDatesKey)
        }
    }
}
