import Foundation
import SwiftUI
import UIKit

@MainActor
final class LibraryStore: ObservableObject {
    @Published private(set) var works: [WorkItem] = []
    @Published private(set) var importedFolders: [ImportedFolderBookmark] = []
    @Published private(set) var remoteServers: [RemoteServerConfig] = []
    @Published private(set) var customCoverURLs: [String: URL] = [:]
    @Published private(set) var hiddenWorkIDs: Set<String> = []
    @Published private(set) var favoriteWorkIDs: Set<String> = []
    @Published private(set) var workTags: [String: [String]] = [:]
    @Published private(set) var workVoiceActors: [String: [String]] = [:]
    @Published private(set) var playlists: [WorkPlaylist] = []
    @Published var isScanning: Bool = false
    @Published var scanStatusText: String?
    @Published var searchText: String = ""
    @Published var lastErrorMessage: String?

    private let bookmarksKey = "asmrsleep.importedBookmarks.v1"
    private let remoteServersKey = "asmrsleep.remoteServers.v1"
    private let remoteDurationsKey = "asmrsleep.remoteTrackDurations.v1"
    private let workDatesKey = "asmrsleep.workDateAdded.v1"
    private let customCoversKey = "asmrsleep.customCovers.v1"
    private let hiddenWorksKey = "asmrsleep.hiddenWorks.v1"
    private let favoritesKey = "asmrsleep.favorites.v1"
    private let tagsKey = "asmrsleep.workTags.v1"
    private let voiceActorsKey = "asmrsleep.workVoiceActors.v1"
    private let playlistsKey = "asmrsleep.playlists.v1"

    /// Active security-scoped URLs kept open while the app is running
    private var activeScopedURLs: [UUID: URL] = [:]
    private var workDateMap: [String: Date] = [:]
    private var remoteTrackDurations: [String: TimeInterval] = [:]
    /// Maps active `work.id` -> path-independent `work.metadataKey` (`meta::circle::title`)
    private var workIDToMetaKey: [String: String] = [:]
    /// Cached remote catalogs keyed by `serverID.uuidString` so remote works show up instantly on app launch!
    private var remoteCatalogByServerID: [String: [WorkItem]] = [:]
    private var lastLocalDiscoveredWorks: [WorkItem] = []
    /// Persisted mapping: metadataKey -> filename inside `Application Support/CustomCovers/`
    private var customCoverFileNames: [String: String] = [:]
    /// Auto-detected folder cover URLs (used when resetting a custom cover back to default)
    private var defaultCoverURLs: [String: URL] = [:]
    private let persistenceQueue = DispatchQueue(label: "com.asmrsleep.libraryPersistence", qos: .utility)

    private struct MetadataBackupPayload: Codable {
        let favoriteWorkIDs: Set<String>
        let workTags: [String: [String]]
        let workVoiceActors: [String: [String]]
        let playlists: [WorkPlaylist]
    }

    init() {
        loadPersistedMetadata()
        ensureLocalWorksDirectoryExists()
        let serversSnapshot = remoteServers
        Task {
            await RemoteMediaCache.shared.updateServers(serversSnapshot)
        }
        rebuildWorksListFromCurrentSources()
    }

    deinit {
        for url in activeScopedURLs.values {
            url.stopAccessingSecurityScopedResource()
        }
    }

    // MARK: - Computed Views

    /// Works sorted by Date Added (newest first) and filtered by search query (title, circle, tracks, tags, voice actors)
    var filteredWorks: [WorkItem] {
        let sorted = works.sorted { $0.dateAdded > $1.dateAdded }
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return sorted }

        return sorted.filter { work in
            work.title.lowercased().contains(query) ||
            work.circleName.lowercased().contains(query) ||
            work.tracks.contains { $0.title.lowercased().contains(query) } ||
            tags(for: work.id).contains { $0.lowercased().contains(query) } ||
            voiceActors(for: work.id).contains { $0.lowercased().contains(query) }
        }
    }

    private func stableKey(for workIDOrKey: String) -> String {
        if workIDOrKey.hasPrefix("meta::") {
            return workIDOrKey
        }
        return workIDToMetaKey[workIDOrKey] ?? workIDOrKey
    }

    var filteredFavoriteWorks: [WorkItem] {
        filteredWorks.filter { isFavorite($0.id) }
    }

    var allKnownTags: [String] {
        let all = Set(workTags.values.flatMap { $0 })
        return all.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    var allKnownVoiceActors: [String] {
        let all = Set(workVoiceActors.values.flatMap { $0 })
        return all.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    var filteredTagGroups: [NamedWorkGroup] {
        var tagToWorks: [String: [WorkItem]] = [:]
        for work in works {
            for tag in tags(for: work.id) {
                tagToWorks[tag, default: []].append(work)
            }
        }
        var groups = tagToWorks.map { name, list in
            NamedWorkGroup(id: name, name: name, works: list.sorted { $0.dateAdded > $1.dateAdded })
        }.sorted {
            if $0.works.count != $1.works.count { return $0.works.count > $1.works.count }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }

        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !query.isEmpty {
            groups = groups.filter {
                $0.name.lowercased().contains(query) ||
                $0.works.contains { $0.title.lowercased().contains(query) }
            }
        }
        return groups
    }

    var filteredVoiceActorGroups: [NamedWorkGroup] {
        var vaToWorks: [String: [WorkItem]] = [:]
        for work in works {
            for va in voiceActors(for: work.id) {
                vaToWorks[va, default: []].append(work)
            }
        }
        var groups = vaToWorks.map { name, list in
            NamedWorkGroup(id: name, name: name, works: list.sorted { $0.dateAdded > $1.dateAdded })
        }.sorted {
            if $0.works.count != $1.works.count { return $0.works.count > $1.works.count }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }

        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !query.isEmpty {
            groups = groups.filter {
                $0.name.lowercased().contains(query) ||
                $0.works.contains { $0.title.lowercased().contains(query) }
            }
        }
        return groups
    }

    func works(in playlist: WorkPlaylist) -> [WorkItem] {
        let byID = Dictionary(works.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var byMetaKey: [String: WorkItem] = [:]
        for w in works where byMetaKey[w.metadataKey] == nil {
            byMetaKey[w.metadataKey] = w
        }
        var seen = Set<String>()
        var result: [WorkItem] = []
        for token in playlist.workIDs {
            if let w = byMetaKey[token] ?? byID[token], !seen.contains(w.id) {
                seen.insert(w.id)
                result.append(w)
            }
        }
        return result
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

    private var remoteCatalogCacheFileURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        if !FileManager.default.fileExists(atPath: appSupport.path) {
            try? FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)
        }
        return appSupport.appendingPathComponent("RemoteCatalogCache.json")
    }

    private var metadataBackupFileURL: URL {
        localDocumentsURL.appendingPathComponent("ASMRSleep_MetadataBackup.json")
    }

    // MARK: - Custom Cover Management

    func coverURL(for work: WorkItem) -> URL? {
        if let custom = customCoverURLs[work.metadataKey] ?? customCoverURLs[work.id] {
            return custom
        }
        return works.first(where: { $0.id == work.id })?.coverImageURL ?? work.coverImageURL
    }

    func hasCustomCover(for work: WorkItem) -> Bool {
        customCoverURLs[work.metadataKey] != nil || customCoverURLs[work.id] != nil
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
        let key = work.metadataKey

        do {
            try jpegData.write(to: destinationURL, options: .atomic)

            // Remove previous custom cover file if one existed
            if let oldFileName = customCoverFileNames[key] ?? customCoverFileNames.removeValue(forKey: work.id) {
                let oldURL = customCoversDirectoryURL.appendingPathComponent(oldFileName)
                try? FileManager.default.removeItem(at: oldURL)
            }
            customCoverURLs.removeValue(forKey: work.id)

            customCoverFileNames[key] = newFileName
            customCoverURLs[key] = destinationURL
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
        let key = work.metadataKey
        if let oldFileName = customCoverFileNames.removeValue(forKey: key) ?? customCoverFileNames.removeValue(forKey: work.id) {
            let oldURL = customCoversDirectoryURL.appendingPathComponent(oldFileName)
            try? FileManager.default.removeItem(at: oldURL)
        }
        customCoverURLs.removeValue(forKey: key)
        customCoverURLs.removeValue(forKey: work.id)
        saveCustomCovers()

        let fallbackURL = defaultCoverURLs[work.id]
        applyCoverUpdateInWorks(workID: work.id, newCoverURL: fallbackURL)
        return fallbackURL
    }

    // MARK: - Delete / Remove Work

    /// Removes a work from the App library without deleting original files or losing its saved Tags / Voice Actors.
    func removeWorkFromLibrary(_ work: WorkItem) {
        hiddenWorkIDs.insert(work.id)
        saveHiddenWorks()
        works.removeAll { $0.id == work.id }
        PlaybackProgressStore.shared.clearProgress(for: work)
    }

    /// Permanently deletes the work's folder from disk (when writable) and removes it from the library.
    func deleteWorkPermanently(_ work: WorkItem) {
        PlaybackProgressStore.shared.clearProgress(for: work)
        if work.isRemote {
            Task {
                await RemoteCacheObserver.shared.removeOfflinePin(for: work.id)
            }
            removeWorkFromLibrary(work)
            return
        }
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
            lastLocalDiscoveredWorks.removeAll { $0.id == work.id }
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
            allVideos: old.allVideos,
            allSubtitles: old.allSubtitles
        )
    }

    // MARK: - Favorites, Tags, Voice Actors, Playlists (Keyed by Stable Cross-Server `metadataKey`!)

    func isFavorite(_ workID: String) -> Bool {
        let key = stableKey(for: workID)
        return favoriteWorkIDs.contains(key) || favoriteWorkIDs.contains(workID)
    }

    func toggleFavorite(_ workID: String) {
        let key = stableKey(for: workID)
        if favoriteWorkIDs.contains(key) || favoriteWorkIDs.contains(workID) {
            favoriteWorkIDs.remove(key)
            favoriteWorkIDs.remove(workID)
        } else {
            favoriteWorkIDs.insert(key)
        }
        saveFavorites()
    }

    func tags(for workID: String) -> [String] {
        let key = stableKey(for: workID)
        if let list = workTags[key], !list.isEmpty {
            return list
        }
        return workTags[workID] ?? []
    }

    func addTag(_ rawTag: String, to workID: String) {
        let cleaned = rawTag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        let key = stableKey(for: workID)
        var list = workTags[key] ?? workTags.removeValue(forKey: workID) ?? []
        if !list.contains(cleaned) {
            list.append(cleaned)
            workTags[key] = list
            saveTags()
        }
    }

    func removeTag(_ tag: String, from workID: String) {
        let key = stableKey(for: workID)
        var list = workTags[key] ?? workTags.removeValue(forKey: workID) ?? []
        list.removeAll { $0 == tag }
        if list.isEmpty {
            workTags.removeValue(forKey: key)
            workTags.removeValue(forKey: workID)
        } else {
            workTags[key] = list
        }
        saveTags()
    }

    func voiceActors(for workID: String) -> [String] {
        let key = stableKey(for: workID)
        if let list = workVoiceActors[key], !list.isEmpty {
            return list
        }
        return workVoiceActors[workID] ?? []
    }

    func addVoiceActor(_ rawVA: String, to workID: String) {
        let cleaned = rawVA.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        let key = stableKey(for: workID)
        var list = workVoiceActors[key] ?? workVoiceActors.removeValue(forKey: workID) ?? []
        if !list.contains(cleaned) {
            list.append(cleaned)
            workVoiceActors[key] = list
            saveVoiceActors()
        }
    }

    func removeVoiceActor(_ va: String, from workID: String) {
        let key = stableKey(for: workID)
        var list = workVoiceActors[key] ?? workVoiceActors.removeValue(forKey: workID) ?? []
        list.removeAll { $0 == va }
        if list.isEmpty {
            workVoiceActors.removeValue(forKey: key)
            workVoiceActors.removeValue(forKey: workID)
        } else {
            workVoiceActors[key] = list
        }
        saveVoiceActors()
    }

    func createPlaylist(name: String, initialWorkID: String? = nil) {
        let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        let ids = initialWorkID.map { [stableKey(for: $0)] } ?? []
        let newPlaylist = WorkPlaylist(id: UUID(), name: cleaned, workIDs: ids, dateCreated: Date())
        playlists.insert(newPlaylist, at: 0)
        savePlaylists()
    }

    func deletePlaylist(_ playlist: WorkPlaylist) {
        playlists.removeAll { $0.id == playlist.id }
        savePlaylists()
    }

    func isWork(_ workID: String, inPlaylist playlistID: UUID) -> Bool {
        let key = stableKey(for: workID)
        guard let pl = playlists.first(where: { $0.id == playlistID }) else { return false }
        return pl.workIDs.contains(key) || pl.workIDs.contains(workID)
    }

    func toggleWork(_ workID: String, inPlaylist playlistID: UUID) {
        guard let idx = playlists.firstIndex(where: { $0.id == playlistID }) else { return }
        let key = stableKey(for: workID)
        if playlists[idx].workIDs.contains(key) || playlists[idx].workIDs.contains(workID) {
            playlists[idx].workIDs.removeAll { $0 == key || $0 == workID }
        } else {
            playlists[idx].workIDs.append(key)
        }
        savePlaylists()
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

    // MARK: - Remote Servers (FTP / WebDAV)

    @discardableResult
    func saveAndScanRemoteServer(_ config: RemoteServerConfig, password: String) async throws -> Int {
        if let idx = remoteServers.firstIndex(where: { $0.id == config.id }) {
            remoteServers[idx] = config
        } else {
            remoteServers.insert(config, at: 0)
        }
        RemotePasswordStore.savePassword(password, for: config.id)
        saveRemoteServers()
        await RemoteMediaCache.shared.updateServers(remoteServers)

        return try await rescanSingleRemoteServer(config)
    }

    @discardableResult
    func rescanSingleRemoteServer(_ config: RemoteServerConfig) async throws -> Int {
        scanStatusText = "正在掃描「\(config.name)」…"
        defer { scanStatusText = nil }

        let password = RemotePasswordStore.loadPassword(for: config.id)
        let discovered = try await RemoteLibraryScanner.scanServer(
            config: config,
            password: password,
            existingDateMap: workDateMap,
            existingDurations: remoteTrackDurations
        )
        remoteCatalogByServerID[config.id.uuidString] = discovered
        saveRemoteCatalogCache()
        rebuildWorksListFromCurrentSources()
        return discovered.count
    }

    func removeRemoteServer(_ server: RemoteServerConfig) {
        remoteServers.removeAll { $0.id == server.id }
        remoteCatalogByServerID.removeValue(forKey: server.id.uuidString)
        RemotePasswordStore.deletePassword(for: server.id)
        saveRemoteServers()
        saveRemoteCatalogCache()
        let snapshot = remoteServers
        Task {
            await RemoteMediaCache.shared.updateServers(snapshot)
        }
        rebuildWorksListFromCurrentSources()
    }

    /// Returns all currently active browsable root sources (remote servers + imported folders + local Works).
    func availableBrowserSources() -> [FileBrowserSource] {
        var result: [FileBrowserSource] = []
        for server in remoteServers {
            let pw = RemotePasswordStore.loadPassword(for: server.id)
            result.append(.remote(config: server, password: pw, initialPath: server.normalizedBasePath))
        }
        for folder in importedFolders {
            if let url = resolveAndActivateBookmark(folder) {
                result.append(.local(rootURL: url, initialURL: url, title: folder.displayName))
            }
        }
        let worksDir = localDocumentsURL.appendingPathComponent("Works", isDirectory: true)
        result.append(.local(rootURL: worksDir, initialURL: worksDir, title: "本機 Works 資料夾"))
        return result
    }

    func browserSource(for work: WorkItem) -> FileBrowserSource? {
        if work.isRemote {
            guard let serverID = work.remoteServerID,
                  let server = remoteServers.first(where: { $0.id == serverID }),
                  let remotePath = work.folderURL.remoteASMRPath else {
                return nil
            }
            let pw = RemotePasswordStore.loadPassword(for: serverID)
            return .remote(config: server, password: pw, initialPath: remotePath)
        } else {
            return .local(rootURL: work.folderURL, initialURL: work.folderURL, title: work.title)
        }
    }

    /// Updates and persists a remote track's discovered duration once loaded/played.
    func recordTrackDuration(_ duration: TimeInterval, trackID: String, workID: String) {
        guard duration.isFinite && duration > 0.5 else { return }
        if let existing = remoteTrackDurations[trackID], abs(existing - duration) < 1.0 {
            return
        }
        remoteTrackDurations[trackID] = duration
        saveRemoteTrackDurations()

        // Update in-memory catalog & works list smoothly
        var didUpdateCatalog = false
        for (serverKey, list) in remoteCatalogByServerID {
            if let wIdx = list.firstIndex(where: { $0.id == workID }) {
                var updatedList = list
                let oldWork = updatedList[wIdx]
                let updatedTracks = oldWork.tracks.map { trk -> TrackItem in
                    guard trk.id == trackID else { return trk }
                    return TrackItem(
                        id: trk.id,
                        orderIndex: trk.orderIndex,
                        parsedNumber: trk.parsedNumber,
                        title: trk.title,
                        duration: duration,
                        audioURLs: trk.audioURLs,
                        videoVariants: trk.videoVariants,
                        subtitles: trk.subtitles,
                        sectionName: trk.sectionName
                    )
                }
                updatedList[wIdx] = WorkItem(
                    id: oldWork.id,
                    title: oldWork.title,
                    circleName: oldWork.circleName,
                    folderURL: oldWork.folderURL,
                    rootBookmarkID: oldWork.rootBookmarkID,
                    coverImageURL: oldWork.coverImageURL,
                    dateAdded: oldWork.dateAdded,
                    tracks: updatedTracks,
                    allVideos: oldWork.allVideos,
                    allSubtitles: oldWork.allSubtitles
                )
                remoteCatalogByServerID[serverKey] = updatedList
                didUpdateCatalog = true
                break
            }
        }
        if didUpdateCatalog {
            saveRemoteCatalogCache()
            // Update only the single work in-place without triggering a full library rebuild during playback!
            if let idx = works.firstIndex(where: { $0.id == workID }) {
                let old = works[idx]
                let updatedTracks = old.tracks.map { trk -> TrackItem in
                    guard trk.id == trackID else { return trk }
                    return TrackItem(
                        id: trk.id,
                        orderIndex: trk.orderIndex,
                        parsedNumber: trk.parsedNumber,
                        title: trk.title,
                        duration: duration,
                        audioURLs: trk.audioURLs,
                        videoVariants: trk.videoVariants,
                        subtitles: trk.subtitles,
                        sectionName: trk.sectionName
                    )
                }
                works[idx] = WorkItem(
                    id: old.id,
                    title: old.title,
                    circleName: old.circleName,
                    folderURL: old.folderURL,
                    rootBookmarkID: old.rootBookmarkID,
                    coverImageURL: old.coverImageURL,
                    dateAdded: old.dateAdded,
                    tracks: updatedTracks,
                    allVideos: old.allVideos,
                    allSubtitles: old.allSubtitles
                )
            }
        }
    }

    // MARK: - Scanning

    func rescanLibrary(includeRemote: Bool = true) async {
        guard !isScanning else { return }
        isScanning = true
        defer {
            isScanning = false
            scanStatusText = nil
        }

        var localDiscovered: [WorkItem] = []
        var seenLocalIDs = Set<String>()

        // 1. Scan local Documents directory (for folders copied via iOS Files app / Finder / iTunes)
        let localWorks = await LibraryScanner.scanRoot(
            rootURL: localDocumentsURL,
            rootBookmarkID: nil,
            existingDateMap: workDateMap
        )
        for work in localWorks where !seenLocalIDs.contains(work.id) {
            seenLocalIDs.insert(work.id)
            localDiscovered.append(work)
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
            for work in found where !seenLocalIDs.contains(work.id) {
                seenLocalIDs.insert(work.id)
                localDiscovered.append(work)
            }
        }

        lastLocalDiscoveredWorks = localDiscovered
        rebuildWorksListFromCurrentSources()

        // 3. Scan configured remote FTP / WebDAV servers (falls back cleanly to cached catalog if away from home Wi-Fi!)
        if includeRemote && !remoteServers.isEmpty {
            for server in remoteServers {
                scanStatusText = "正在同步「\(server.name)」…"
                let password = RemotePasswordStore.loadPassword(for: server.id)
                if let found = try? await RemoteLibraryScanner.scanServer(
                    config: server,
                    password: password,
                    existingDateMap: workDateMap,
                    existingDurations: remoteTrackDurations
                ) {
                    let serverKey = server.id.uuidString
                    let hadPrevious = !(remoteCatalogByServerID[serverKey]?.isEmpty ?? true)
                    // Belt-and-suspenders guard: during automatic background rescan, never silently wipe
                    // a previously populated catalog with an empty scan (e.g. temporarily unmounted drive).
                    if !found.isEmpty || !hadPrevious {
                        remoteCatalogByServerID[serverKey] = found
                        saveRemoteCatalogCache()
                        rebuildWorksListFromCurrentSources()
                    }
                }
            }
        }
    }

    private func rebuildWorksListFromCurrentSources() {
        var allDiscoveredWorks: [WorkItem] = []
        var seenWorkIDs = Set<String>()

        for work in lastLocalDiscoveredWorks where !seenWorkIDs.contains(work.id) {
            seenWorkIDs.insert(work.id)
            allDiscoveredWorks.append(work)
        }

        for server in remoteServers {
            let remoteWorks = remoteCatalogByServerID[server.id.uuidString] ?? []
            for work in remoteWorks where !seenWorkIDs.contains(work.id) {
                seenWorkIDs.insert(work.id)
                allDiscoveredWorks.append(work)
            }
        }

        // Unbreakable offline guarantee: any work explicitly pinned offline in Application Support
        // always stays available in the library even if Wi-Fi is off or the server catalog was temporarily cleared.
        let offlinePinnedSnapshot = OfflinePinnedCatalogStore.loadAll()
        let pinnedIDs = RemoteCacheObserver.shared.pinnedWorkIDs
        let worksToMirror = allDiscoveredWorks.filter { work in
            work.isRemote && (pinnedIDs.contains(work.id) || offlinePinnedSnapshot[work.id] != nil)
        }
        if !worksToMirror.isEmpty {
            OfflinePinnedCatalogStore.saveWorks(worksToMirror)
        }
        for work in offlinePinnedSnapshot.values where !seenWorkIDs.contains(work.id) {
            seenWorkIDs.insert(work.id)
            allDiscoveredWorks.append(work)
        }

        var updatedMap = workDateMap
        var newDefaultCovers: [String: URL] = [:]
        var newIDToMeta: [String: String] = [:]
        var finalWorks: [WorkItem] = []

        for work in allDiscoveredWorks {
            newIDToMeta[work.id] = work.metadataKey
        }
        workIDToMetaKey = newIDToMeta
        migrateLegacyMetadataKeysIfNeeded(for: allDiscoveredWorks)

        for work in allDiscoveredWorks {
            guard !hiddenWorkIDs.contains(work.id) else { continue }
            let stableDateKey = work.metadataKey
            let resolvedDate = updatedMap[stableDateKey] ?? updatedMap[work.id] ?? work.dateAdded
            updatedMap[stableDateKey] = resolvedDate
            updatedMap[work.id] = resolvedDate

            if let detectedCover = work.coverImageURL {
                newDefaultCovers[work.id] = detectedCover
            }
            if let customURL = customCoverURLs[work.metadataKey] ?? customCoverURLs[work.id] {
                finalWorks.append(WorkItem(
                    id: work.id,
                    title: work.title,
                    circleName: work.circleName,
                    folderURL: work.folderURL,
                    rootBookmarkID: work.rootBookmarkID,
                    coverImageURL: customURL,
                    dateAdded: resolvedDate,
                    tracks: work.tracks,
                    allVideos: work.allVideos,
                    allSubtitles: work.allSubtitles
                ))
            } else {
                finalWorks.append(WorkItem(
                    id: work.id,
                    title: work.title,
                    circleName: work.circleName,
                    folderURL: work.folderURL,
                    rootBookmarkID: work.rootBookmarkID,
                    coverImageURL: work.coverImageURL,
                    dateAdded: resolvedDate,
                    tracks: work.tracks,
                    allVideos: work.allVideos,
                    allSubtitles: work.allSubtitles
                ))
            }
        }
        defaultCoverURLs = newDefaultCovers
        workDateMap = updatedMap
        saveWorkDates()

        works = finalWorks.sorted { $0.dateAdded > $1.dateAdded }
    }

    /// Seamlessly migrates any legacy path-based metadata (`work.id`) into stable cross-server `work.metadataKey`.
    private func migrateLegacyMetadataKeysIfNeeded(for discovered: [WorkItem]) {
        var tagsChanged = false
        var vasChanged = false
        var favsChanged = false
        var coversChanged = false
        var playlistsChanged = false

        for work in discovered {
            let oldKey = work.id
            let newKey = work.metadataKey
            guard oldKey != newKey else { continue }

            if let oldTags = workTags.removeValue(forKey: oldKey) {
                var merged = workTags[newKey] ?? []
                for t in oldTags where !merged.contains(t) { merged.append(t) }
                workTags[newKey] = merged
                tagsChanged = true
            }
            if let oldVAs = workVoiceActors.removeValue(forKey: oldKey) {
                var merged = workVoiceActors[newKey] ?? []
                for v in oldVAs where !merged.contains(v) { merged.append(v) }
                workVoiceActors[newKey] = merged
                vasChanged = true
            }
            if favoriteWorkIDs.remove(oldKey) != nil {
                favoriteWorkIDs.insert(newKey)
                favsChanged = true
            }
            if let oldCoverFile = customCoverFileNames.removeValue(forKey: oldKey) {
                if customCoverFileNames[newKey] == nil {
                    customCoverFileNames[newKey] = oldCoverFile
                    customCoverURLs[newKey] = customCoverURLs.removeValue(forKey: oldKey)
                } else {
                    customCoverURLs.removeValue(forKey: oldKey)
                }
                coversChanged = true
            }
            for i in playlists.indices {
                if playlists[i].workIDs.contains(oldKey) {
                    playlists[i].workIDs = playlists[i].workIDs.map { $0 == oldKey ? newKey : $0 }
                    playlistsChanged = true
                }
            }
        }

        if tagsChanged { saveTags() }
        if vasChanged { saveVoiceActors() }
        if favsChanged { saveFavorites() }
        if coversChanged { saveCustomCovers() }
        if playlistsChanged { savePlaylists() }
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

        if let data = UserDefaults.standard.data(forKey: remoteServersKey),
           let decoded = try? JSONDecoder().decode([RemoteServerConfig].self, from: data) {
            remoteServers = decoded
        }

        if let data = UserDefaults.standard.data(forKey: remoteDurationsKey),
           let decoded = try? JSONDecoder().decode([String: TimeInterval].self, from: data) {
            remoteTrackDurations = decoded
        }

        if let data = try? Data(contentsOf: remoteCatalogCacheFileURL),
           let decoded = try? JSONDecoder().decode([String: [WorkItem]].self, from: data) {
            // Re-clean cached track titles AND fix Level-1 circle names immediately on upgrade without needing rescan!
            var refreshed: [String: [WorkItem]] = [:]
            for (serverKey, workList) in decoded {
                refreshed[serverKey] = workList.map { work in
                    let cleanedTracks = work.tracks.map { trk -> TrackItem in
                        let sampleURL = trk.audioURLs[.flac] ?? trk.audioURLs[.mp3] ?? trk.audioURLs.values.first
                        guard let fileName = sampleURL?.lastPathComponent, !fileName.isEmpty else { return trk }
                        let reparsed = FilenameParser.parseTrackFilename(fileName)
                        return TrackItem(
                            id: trk.id,
                            orderIndex: trk.orderIndex,
                            parsedNumber: reparsed.number ?? trk.parsedNumber,
                            title: reparsed.title,
                            duration: trk.duration,
                            audioURLs: trk.audioURLs,
                            videoVariants: trk.videoVariants,
                            subtitles: trk.subtitles,
                            sectionName: trk.sectionName
                        )
                    }

                    // Re-verify Level-1 parent folder bracketed circle name (e.g. `【オトヨメ】`)
                    var resolvedCircle = work.circleName
                    var resolvedTitle = work.title
                    if let remotePath = work.folderURL.remoteASMRPath {
                        let parentPath = RemoteURLHelper.parentDirectory(of: remotePath)
                        let parentName = RemoteURLHelper.lastPathComponent(of: parentPath)
                        if let parentBracketed = FilenameParser.extractBracketedCircle(from: parentName) {
                            resolvedCircle = parentBracketed
                            let rawFolderName = RemoteURLHelper.lastPathComponent(of: remotePath)
                            if !rawFolderName.isEmpty {
                                resolvedTitle = rawFolderName
                            }
                        }
                    }

                    return WorkItem(
                        id: work.id,
                        title: resolvedTitle,
                        circleName: resolvedCircle,
                        folderURL: work.folderURL,
                        rootBookmarkID: work.rootBookmarkID,
                        coverImageURL: work.coverImageURL,
                        dateAdded: work.dateAdded,
                        tracks: cleanedTracks,
                        allVideos: work.allVideos,
                        allSubtitles: work.allSubtitles
                    )
                }
            }
            remoteCatalogByServerID = refreshed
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

        if let data = UserDefaults.standard.data(forKey: favoritesKey),
           let decoded = try? JSONDecoder().decode(Set<String>.self, from: data) {
            favoriteWorkIDs = decoded
        }

        if let data = UserDefaults.standard.data(forKey: tagsKey),
           let decoded = try? JSONDecoder().decode([String: [String]].self, from: data) {
            workTags = decoded
        }

        if let data = UserDefaults.standard.data(forKey: voiceActorsKey),
           let decoded = try? JSONDecoder().decode([String: [String]].self, from: data) {
            workVoiceActors = decoded
        }

        if let data = UserDefaults.standard.data(forKey: playlistsKey),
           let decoded = try? JSONDecoder().decode([WorkPlaylist].self, from: data) {
            playlists = decoded
        }

        // Auto-restore Tags / Voice Actors / Favorites / Playlists from Documents backup if UserDefaults was cleared
        if workTags.isEmpty && workVoiceActors.isEmpty && favoriteWorkIDs.isEmpty && playlists.isEmpty,
           let backupData = try? Data(contentsOf: metadataBackupFileURL),
           let backup = try? JSONDecoder().decode(MetadataBackupPayload.self, from: backupData) {
            favoriteWorkIDs = backup.favoriteWorkIDs
            workTags = backup.workTags
            workVoiceActors = backup.workVoiceActors
            playlists = backup.playlists
            saveFavorites()
            saveTags()
            saveVoiceActors()
            savePlaylists()
        }
    }

    private func writeMetadataBackupFile() {
        let payload = MetadataBackupPayload(
            favoriteWorkIDs: favoriteWorkIDs,
            workTags: workTags,
            workVoiceActors: workVoiceActors,
            playlists: playlists
        )
        let destURL = metadataBackupFileURL
        persistenceQueue.async {
            if let data = try? JSONEncoder().encode(payload) {
                try? data.write(to: destURL, options: .atomic)
            }
        }
    }

    private func saveHiddenWorks() {
        if let data = try? JSONEncoder().encode(hiddenWorkIDs) {
            UserDefaults.standard.set(data, forKey: hiddenWorksKey)
        }
    }

    private func saveFavorites() {
        if let data = try? JSONEncoder().encode(favoriteWorkIDs) {
            UserDefaults.standard.set(data, forKey: favoritesKey)
        }
        writeMetadataBackupFile()
    }

    private func saveTags() {
        if let data = try? JSONEncoder().encode(workTags) {
            UserDefaults.standard.set(data, forKey: tagsKey)
        }
        writeMetadataBackupFile()
    }

    private func saveVoiceActors() {
        if let data = try? JSONEncoder().encode(workVoiceActors) {
            UserDefaults.standard.set(data, forKey: voiceActorsKey)
        }
        writeMetadataBackupFile()
    }

    private func savePlaylists() {
        if let data = try? JSONEncoder().encode(playlists) {
            UserDefaults.standard.set(data, forKey: playlistsKey)
        }
        writeMetadataBackupFile()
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

    private func saveRemoteServers() {
        if let data = try? JSONEncoder().encode(remoteServers) {
            UserDefaults.standard.set(data, forKey: remoteServersKey)
        }
    }

    private func saveRemoteTrackDurations() {
        if let data = try? JSONEncoder().encode(remoteTrackDurations) {
            UserDefaults.standard.set(data, forKey: remoteDurationsKey)
        }
    }

    private func saveRemoteCatalogCache() {
        let snapshot = remoteCatalogByServerID
        let destURL = remoteCatalogCacheFileURL
        persistenceQueue.async {
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: destURL, options: .atomic)
            }
        }
    }

    private func saveWorkDates() {
        if let data = try? JSONEncoder().encode(workDateMap) {
            UserDefaults.standard.set(data, forKey: workDatesKey)
        }
    }
}
