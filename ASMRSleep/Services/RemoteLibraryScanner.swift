import Foundation

/// Scans DLsite / Kikoeru folder libraries on a remote FTP or WebDAV server using ONE reused session
/// and memoized directory listings (never re-lists the same folder twice, never downloads media during scan!).
enum RemoteLibraryScanner {

    private static let ignoredSystemNames: Set<String> = [
        "__MACOSX",
        "System Volume Information",
        "$RECYCLE.BIN",
        "RECYCLER",
        "found.000",
        "@eaDir",
        "lost+found",
        "Thumbs.db",
        "desktop.ini"
    ]

    /// Lists a single remote directory for the interactive Server Folder Browser UI.
    static func browseDirectory(
        config: RemoteServerConfig,
        password: String,
        path: String
    ) async throws -> [RemoteDirectoryEntry] {
        switch config.protocolType {
        case .ftp:
            let session = FTPSession(
                host: config.host,
                port: config.port,
                username: config.username,
                password: password
            )
            defer { session.disconnect() }
            try await session.connectAndLogin()
            let entries = try await session.listDirectory(path: path)
            return filterAndSort(entries)

        case .webdav:
            let client = WebDAVClient(config: config, password: password)
            defer { client.close() }
            let entries = try await client.listDirectory(path: path)
            return filterAndSort(entries)
        }
    }

    /// Recursively scans `config.normalizedBasePath` on the remote server and returns discovered `WorkItem`s.
    static func scanServer(
        config: RemoteServerConfig,
        password: String,
        existingDateMap: [String: Date],
        existingDurations: [String: TimeInterval]
    ) async throws -> [WorkItem] {
        let scannerSession = try await RemoteScanSession(config: config, password: password)
        defer { scannerSession.close() }

        let rootPath = config.normalizedBasePath
        let workDirs = try await discoverWorkDirectories(
            session: scannerSession,
            directoryPath: rootPath,
            depth: 0,
            maxDepth: 5
        )

        var works: [WorkItem] = []
        for (index, workPath) in workDirs.enumerated() {
            try Task.checkCancellation()
            if let work = try await buildWorkItem(
                session: scannerSession,
                serverID: config.id,
                workPath: workPath,
                rootPath: rootPath,
                existingDateMap: existingDateMap,
                existingDurations: existingDurations,
                batchOffsetIndex: index
            ) {
                works.append(work)
            }
        }
        return works
    }

    // MARK: - Memoized Remote Session

    private final class RemoteScanSession {
        let config: RemoteServerConfig
        private let ftpSession: FTPSession?
        private let webdavClient: WebDAVClient?
        private var listingCache: [String: [RemoteDirectoryEntry]] = [:]

        init(config: RemoteServerConfig, password: String) async throws {
            self.config = config
            switch config.protocolType {
            case .ftp:
                let ftp = FTPSession(
                    host: config.host,
                    port: config.port,
                    username: config.username,
                    password: password
                )
                try await ftp.connectAndLogin()
                self.ftpSession = ftp
                self.webdavClient = nil
            case .webdav:
                self.ftpSession = nil
                self.webdavClient = WebDAVClient(config: config, password: password)
            }
        }

        func close() {
            ftpSession?.disconnect()
            webdavClient?.close()
        }

        func list(_ path: String, isRoot: Bool = false) async throws -> [RemoteDirectoryEntry] {
            let normalized = RemoteURLHelper.normalizeRemotePath(path)
            if let cached = listingCache[normalized] {
                return cached
            }
            try Task.checkCancellation()

            let raw: [RemoteDirectoryEntry]
            do {
                if let ftp = ftpSession {
                    raw = try await ftp.listDirectory(path: normalized)
                } else if let dav = webdavClient {
                    raw = try await dav.listDirectory(path: normalized)
                } else {
                    raw = []
                }
            } catch {
                // CRITICAL: Root directory failures or any network / timeout / auth / cancellation error MUST propagate!
                // Swallowing network errors as `[]` makes WebDAV look like "0 works on server" when Wi-Fi disconnects
                // and wipes the locally cached catalog.
                if isRoot || error is CancellationError {
                    throw error
                }
                if let remoteErr = error as? RemoteClientError {
                    switch remoteErr {
                    case .connectionFailed, .timeout, .authenticationFailed, .cancelled, .invalidConfiguration:
                        throw remoteErr
                    case .serverError:
                        // Single unreadable subfolder (e.g. 403/404): skip just that subfolder
                        raw = []
                    }
                } else {
                    throw error
                }
            }

            let cleaned = RemoteLibraryScanner.filterAndSort(raw)
            listingCache[normalized] = cleaned
            return cleaned
        }
    }

    private static func filterAndSort(_ entries: [RemoteDirectoryEntry]) -> [RemoteDirectoryEntry] {
        entries
            .filter { entry in
                !entry.name.hasPrefix(".") && !ignoredSystemNames.contains(entry.name)
            }
            .sorted { a, b in
                if a.isDirectory != b.isDirectory {
                    return a.isDirectory
                }
                return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
    }

    // MARK: - Work Directory Discovery (Mirrors Local LibraryScanner)

    private static func discoverWorkDirectories(
        session: RemoteScanSession,
        directoryPath: String,
        depth: Int,
        maxDepth: Int
    ) async throws -> [String] {
        guard depth <= maxDepth else { return [] }
        let entries = try await session.list(directoryPath, isRoot: depth == 0)
        let subdirs = entries.filter { $0.isDirectory }
        let files = entries.filter { !$0.isDirectory }

        if try await isWorkDirectory(session: session, subdirs: subdirs, files: files) {
            return [directoryPath]
        }

        let dirName = RemoteURLHelper.lastPathComponent(of: directoryPath)
        if !dirName.isEmpty, FilenameParser.extractBracketedCircle(from: dirName) != nil {
            var worksInCircle: [String] = []
            for child in subdirs {
                if try await folderContainsAudioFiles(session: session, path: child.path, maxDepth: 4) {
                    worksInCircle.append(child.path)
                }
            }
            if !worksInCircle.isEmpty {
                return worksInCircle
            }
        }

        var found: [String] = []
        for sub in subdirs {
            let nested = try await discoverWorkDirectories(
                session: session,
                directoryPath: sub.path,
                depth: depth + 1,
                maxDepth: maxDepth
            )
            found.append(contentsOf: nested)
        }
        return found
    }

    private static func isWorkDirectory(
        session: RemoteScanSession,
        subdirs: [RemoteDirectoryEntry],
        files: [RemoteDirectoryEntry]
    ) async throws -> Bool {
        let hasDirectAudio = files.contains {
            FilenameParser.allAudioExtensions.contains(fileExtension(of: $0.name))
        }
        if hasDirectAudio {
            return true
        }

        var recognizedMediaSubfolders = 0
        var hasScriptSubfolder = false
        var audioContainingOtherSubfolders = 0

        for sub in subdirs {
            let category = FilenameParser.classifySubfolder(name: sub.name)
            switch category {
            case .mp3, .flac, .seCut, .video:
                if try await folderContainsMediaFiles(session: session, path: sub.path, maxDepth: 2) {
                    recognizedMediaSubfolders += 1
                }
            case .script:
                hasScriptSubfolder = true
            case .bonus, .image:
                break
            case .other:
                if FilenameParser.extractBracketedCircle(from: sub.name) == nil,
                   try await folderContainsAudioFiles(session: session, path: sub.path, maxDepth: 2) {
                    audioContainingOtherSubfolders += 1
                }
            }
        }

        if recognizedMediaSubfolders > 0 {
            return true
        }
        if hasScriptSubfolder && audioContainingOtherSubfolders == 1 {
            return true
        }
        return false
    }

    private static func folderContainsAudioFiles(
        session: RemoteScanSession,
        path: String,
        maxDepth: Int
    ) async throws -> Bool {
        guard maxDepth >= 0 else { return false }
        let entries = try await session.list(path)
        for entry in entries {
            if !entry.isDirectory {
                if FilenameParser.allAudioExtensions.contains(fileExtension(of: entry.name)) {
                    return true
                }
            }
        }
        guard maxDepth > 0 else { return false }
        for entry in entries where entry.isDirectory {
            if try await folderContainsAudioFiles(session: session, path: entry.path, maxDepth: maxDepth - 1) {
                return true
            }
        }
        return false
    }

    private static func folderContainsMediaFiles(
        session: RemoteScanSession,
        path: String,
        maxDepth: Int
    ) async throws -> Bool {
        guard maxDepth >= 0 else { return false }
        let entries = try await session.list(path)
        for entry in entries where !entry.isDirectory {
            let ext = fileExtension(of: entry.name)
            if FilenameParser.allAudioExtensions.contains(ext) || FilenameParser.videoExtensions.contains(ext) {
                return true
            }
        }
        guard maxDepth > 0 else { return false }
        for entry in entries where entry.isDirectory {
            if try await folderContainsMediaFiles(session: session, path: entry.path, maxDepth: maxDepth - 1) {
                return true
            }
        }
        return false
    }

    // MARK: - Media Harvesting

    private struct HarvestedRemoteContent {
        var audioBuckets: [AudioSourceType: [URL]] = [:]
        var bonusAudioEntries: [(sectionName: String, source: AudioSourceType, url: URL)] = []
        var videoFiles: [URL] = []
        var subtitleItems: [SubtitleItem] = []
        var rootImageFiles: [URL] = []
        var fallbackImageFiles: [URL] = []
        var bonusImageFiles: [URL] = []
    }

    private static func harvestWorkFolder(
        session: RemoteScanSession,
        serverID: UUID,
        folderPath: String,
        depth: Int,
        inSECut: Bool,
        inFlac: Bool,
        inMp3: Bool,
        inScript: Bool,
        inBonus: Bool,
        bonusSectionName: String?,
        sourceLabel: String,
        into content: inout HarvestedRemoteContent
    ) async throws {
        guard depth <= 4 else { return }
        let entries = try await session.list(folderPath)
        let subdirs = entries.filter { $0.isDirectory }
        let files = entries.filter { !$0.isDirectory }

        for file in files {
            let ext = fileExtension(of: file.name)
            let remoteURL = RemoteURLHelper.makeURL(serverID: serverID, remotePath: file.path)

            if FilenameParser.allAudioExtensions.contains(ext) {
                let isLossless = FilenameParser.losslessExtensions.contains(ext)
                let sourceType: AudioSourceType
                if inSECut {
                    sourceType = isLossless ? .seCutFlac : .seCutMp3
                } else if inFlac {
                    sourceType = .flac
                } else if inMp3 {
                    sourceType = .mp3
                } else {
                    sourceType = isLossless ? .flac : .mp3
                }
                if inBonus {
                    content.bonusAudioEntries.append((
                        sectionName: bonusSectionName ?? "附錄",
                        source: sourceType,
                        url: remoteURL
                    ))
                } else {
                    content.audioBuckets[sourceType, default: []].append(remoteURL)
                }
            } else if FilenameParser.videoExtensions.contains(ext) {
                content.videoFiles.append(remoteURL)
            } else if FilenameParser.timedSubtitleExtensions.contains(ext) {
                let cleanStem = FilenameParser.stripMediaAndSubtitleExtensions(from: file.name)
                let item = SubtitleItem(
                    url: remoteURL,
                    displayLabel: cleanStem.isEmpty ? file.name : cleanStem,
                    sourceLabel: sourceLabel,
                    kind: .timed
                )
                content.subtitleItems.append(item)
            } else if FilenameParser.plainScriptExtensions.contains(ext) {
                if inScript || !FilenameParser.isIgnoredInfoTextFile(file.name) {
                    let cleanStem = FilenameParser.stripMediaAndSubtitleExtensions(from: file.name)
                    let item = SubtitleItem(
                        url: remoteURL,
                        displayLabel: cleanStem.isEmpty ? file.name : cleanStem,
                        sourceLabel: inScript ? sourceLabel : "台本",
                        kind: .plainText
                    )
                    content.subtitleItems.append(item)
                }
            } else if FilenameParser.imageExtensions.contains(ext) {
                if depth == 0 {
                    content.rootImageFiles.append(remoteURL)
                } else if inBonus {
                    content.bonusImageFiles.append(remoteURL)
                } else {
                    content.fallbackImageFiles.append(remoteURL)
                }
            }
        }

        for sub in subdirs {
            let category = FilenameParser.classifySubfolder(name: sub.name)
            let nextSECut = inSECut || (category == .seCut)
            let nextFlac = inFlac || (category == .flac)
            let nextMp3 = inMp3 || (category == .mp3)
            let nextScript = inScript || (category == .script)
            let nextBonus = inBonus || (category == .bonus)
            let nextBonusSection = bonusSectionName ?? (category == .bonus ? FilenameParser.cleanBonusSectionTitle(from: sub.name) : nil)

            let nextSourceLabel: String
            if category == .seCut {
                nextSourceLabel = "noSE"
            } else if category == .script {
                nextSourceLabel = sub.name.count > 16 ? "台本" : sub.name
            } else if category == .bonus {
                nextSourceLabel = FilenameParser.cleanBonusSectionTitle(from: sub.name)
            } else if depth == 0 && category == .other {
                nextSourceLabel = "主資料夾"
            } else {
                nextSourceLabel = sourceLabel
            }

            try await harvestWorkFolder(
                session: session,
                serverID: serverID,
                folderPath: sub.path,
                depth: depth + 1,
                inSECut: nextSECut,
                inFlac: nextFlac,
                inMp3: nextMp3,
                inScript: nextScript,
                inBonus: nextBonus,
                bonusSectionName: nextBonusSection,
                sourceLabel: nextSourceLabel,
                into: &content
            )
        }
    }

    // MARK: - Build WorkItem (Zero Media Downloads During Scan!)

    private static func buildWorkItem(
        session: RemoteScanSession,
        serverID: UUID,
        workPath: String,
        rootPath: String,
        existingDateMap: [String: Date],
        existingDurations: [String: TimeInterval],
        batchOffsetIndex: Int
    ) async throws -> WorkItem? {
        let folderName = RemoteURLHelper.lastPathComponent(of: workPath)
        let (circleName, parsedWorkTitle) = resolveCircleAndTitle(
            workPath: workPath,
            rootPath: rootPath,
            folderName: folderName
        )

        var harvested = HarvestedRemoteContent()
        try await harvestWorkFolder(
            session: session,
            serverID: serverID,
            folderPath: workPath,
            depth: 0,
            inSECut: false,
            inFlac: false,
            inMp3: false,
            inScript: false,
            inBonus: false,
            bonusSectionName: nil,
            sourceLabel: "主資料夾",
            into: &harvested
        )

        for (source, urls) in harvested.audioBuckets {
            harvested.audioBuckets[source] = sortMediaURLs(urls)
        }
        let videoFiles = sortMediaURLs(harvested.videoFiles)

        let preferredBackboneOrder: [AudioSourceType] = [.flac, .mp3, .seCutFlac, .seCutMp3, .seCut]
        let mainBackboneSource = preferredBackboneOrder.first(where: { !(harvested.audioBuckets[$0]?.isEmpty ?? true) })
        let hasAnyBonusAudio = !harvested.bonusAudioEntries.isEmpty
        guard mainBackboneSource != nil || hasAnyBonusAudio else {
            return nil
        }

        let workFolderURL = RemoteURLHelper.makeURL(serverID: serverID, remotePath: workPath)
        let workID = workFolderURL.absoluteString

        struct DraftTrack {
            let orderIndex: Int
            let parsed: ParsedTrackName
            let rawStem: String
            var duration: TimeInterval
            var audioURLs: [AudioSourceType: URL]
            var videos: [VideoVariant]
            var subtitles: [SubtitleItem]
            var sectionName: String?
        }

        var drafts: [DraftTrack] = []
        if let backboneSource = mainBackboneSource, let backboneURLs = harvested.audioBuckets[backboneSource] {
            for (idx, url) in backboneURLs.enumerated() {
                let parsed = FilenameParser.parseTrackFilename(url.lastPathComponent)
                let rawStem = FilenameParser.stripMediaAndSubtitleExtensions(from: url.lastPathComponent).lowercased()
                let trackID = "\(workID)#\(idx + 1)"
                let savedDur = existingDurations[trackID] ?? 0
                drafts.append(DraftTrack(
                    orderIndex: idx + 1,
                    parsed: parsed,
                    rawStem: rawStem,
                    duration: savedDur,
                    audioURLs: [backboneSource: url],
                    videos: [],
                    subtitles: [],
                    sectionName: nil
                ))
            }

            // Align alternate audio formats (MP3, FLAC, noSE / SEcut) to backbone tracks,
            // and append any extra single-format tracks (e.g. MP3-only tracks) instead of dropping them!
            for source in preferredBackboneOrder where source != backboneSource {
                guard let urls = harvested.audioBuckets[source], !urls.isEmpty else { continue }
                let parsedOthers = urls.map { ($0, FilenameParser.parseTrackFilename($0.lastPathComponent)) }
                var usedIndices = Set<Int>()
                let backboneCount = drafts.count

                for i in 0..<backboneCount {
                    let target = drafts[i]
                    var matchedIdx: Int?

                    if let targetNum = target.parsed.number {
                        matchedIdx = parsedOthers.indices.first { idx in
                            !usedIndices.contains(idx) && parsedOthers[idx].1.number == targetNum
                        }
                    }
                    if matchedIdx == nil && !target.parsed.normalizedKey.isEmpty {
                        matchedIdx = parsedOthers.indices.first { idx in
                            !usedIndices.contains(idx) && parsedOthers[idx].1.normalizedKey == target.parsed.normalizedKey
                        }
                    }
                    if matchedIdx == nil && urls.count == backboneCount && !usedIndices.contains(i) {
                        matchedIdx = i
                    }

                    if let idx = matchedIdx {
                        usedIndices.insert(idx)
                        drafts[i].audioURLs[source] = parsedOthers[idx].0
                    }
                }

                // Append unmatched extra tracks from main buckets (e.g. MP3-only bonus tracks outside an appendix folder)
                if source == .flac || source == .mp3 {
                    for idx in parsedOthers.indices where !usedIndices.contains(idx) {
                        let (url, parsed) = parsedOthers[idx]
                        if !parsed.normalizedKey.isEmpty,
                           let existingExtra = drafts.indices.first(where: { $0 >= backboneCount && drafts[$0].parsed.normalizedKey == parsed.normalizedKey }) {
                            drafts[existingExtra].audioURLs[source] = url
                        } else {
                            let newOrder = drafts.count + 1
                            let rawStem = FilenameParser.stripMediaAndSubtitleExtensions(from: url.lastPathComponent).lowercased()
                            let trackID = "\(workID)#\(newOrder)"
                            drafts.append(DraftTrack(
                                orderIndex: newOrder,
                                parsed: parsed,
                                rawStem: rawStem,
                                duration: existingDurations[trackID] ?? 0,
                                audioURLs: [source: url],
                                videos: [],
                                subtitles: [],
                                sectionName: nil
                            ))
                        }
                    }
                }
            }
        }

        // Append bonus / appendix sections (`附錄`, `おまけ`, `特典`) cleanly after main tracks!
        var bonusSectionOrder: [String] = []
        var bonusBySection: [String: [AudioSourceType: [URL]]] = [:]
        for entry in harvested.bonusAudioEntries {
            if bonusBySection[entry.sectionName] == nil {
                bonusSectionOrder.append(entry.sectionName)
            }
            bonusBySection[entry.sectionName, default: [:]][entry.source, default: []].append(entry.url)
        }

        for sectionTitle in bonusSectionOrder {
            guard var sectionBuckets = bonusBySection[sectionTitle] else { continue }
            for (src, urls) in sectionBuckets {
                sectionBuckets[src] = sortMediaURLs(urls)
            }
            let sectionStartIndex = drafts.count
            for source in preferredBackboneOrder {
                guard let urls = sectionBuckets[source], !urls.isEmpty else { continue }
                for url in urls {
                    let parsed = FilenameParser.parseTrackFilename(url.lastPathComponent)
                    if !parsed.normalizedKey.isEmpty,
                       let matchIdx = drafts.indices.first(where: { $0 >= sectionStartIndex && drafts[$0].parsed.normalizedKey == parsed.normalizedKey && drafts[$0].audioURLs[source] == nil }) {
                        drafts[matchIdx].audioURLs[source] = url
                    } else {
                        let newOrder = drafts.count + 1
                        let rawStem = FilenameParser.stripMediaAndSubtitleExtensions(from: url.lastPathComponent).lowercased()
                        let trackID = "\(workID)#\(newOrder)"
                        drafts.append(DraftTrack(
                            orderIndex: newOrder,
                            parsed: parsed,
                            rawStem: rawStem,
                            duration: existingDurations[trackID] ?? 0,
                            audioURLs: [source: url],
                            videos: [],
                            subtitles: [],
                            sectionName: sectionTitle
                        ))
                    }
                }
            }
        }

        // Match Subtitle Videos (.mp4) to tracks using title stems + chapter/track numbers
        var allVideos: [VideoVariant] = []
        for videoURL in videoFiles {
            let info = FilenameParser.parseVideoInfo(fileName: videoURL.lastPathComponent)
            let variant = VideoVariant(
                url: videoURL,
                displayLabel: info.displayLabel,
                variantKey: info.variantKey,
                duration: 0
            )
            allVideos.append(variant)

            var bestTrackIndex: Int?
            var bestScore = 0

            for i in drafts.indices {
                let track = drafts[i]
                var score = 0

                let trackKey = track.parsed.normalizedKey
                if trackKey.count >= 2 && info.normalizedStem.count >= 2 {
                    if info.normalizedStem == trackKey {
                        score += 150
                    } else if info.normalizedStem.contains(trackKey) || trackKey.contains(info.normalizedStem) {
                        score += 120
                    }
                }

                if let vidNum = info.number {
                    if let trkNum = track.parsed.number, trkNum == vidNum {
                        score += 90
                    } else if track.orderIndex == vidNum {
                        score += 55
                    }
                }

                if score > bestScore {
                    bestScore = score
                    bestTrackIndex = i
                }
            }

            if let targetIdx = bestTrackIndex, bestScore >= 55 {
                drafts[targetIdx].videos.append(variant)
            }
        }

        // Match Subtitles & Scripts (.vtt / .srt / .lrc / .txt)
        let allSubtitles = harvested.subtitleItems.sorted { a, b in
            if a.kind != b.kind { return a.kind == .timed }
            if a.sourceLabel != b.sourceLabel {
                if a.sourceLabel == "主資料夾" { return true }
                if b.sourceLabel == "主資料夾" { return false }
            }
            return a.fileName.localizedStandardCompare(b.fileName) == .orderedAscending
        }

        for sub in allSubtitles {
            let subStem = FilenameParser.stripMediaAndSubtitleExtensions(from: sub.fileName).lowercased()
            let subParsed = FilenameParser.parseTrackFilename(sub.fileName)

            var bestTrackIndex: Int?
            var bestScore = 0

            for i in drafts.indices {
                let track = drafts[i]
                var score = 0

                if !subStem.isEmpty && subStem == track.rawStem {
                    score += 200
                }
                let trackKey = track.parsed.normalizedKey
                if trackKey.count >= 2 && subParsed.normalizedKey.count >= 2 {
                    if subParsed.normalizedKey == trackKey {
                        score += 140
                    } else if subParsed.normalizedKey.contains(trackKey) || trackKey.contains(subParsed.normalizedKey) {
                        score += 95
                    }
                }
                if let subNum = subParsed.number {
                    if let trkNum = track.parsed.number, trkNum == subNum {
                        score += 75
                    } else if track.orderIndex == subNum {
                        score += 35
                    }
                }
                if score > bestScore {
                    bestScore = score
                    bestTrackIndex = i
                }
            }

            if let targetIdx = bestTrackIndex, bestScore >= 70 {
                drafts[targetIdx].subtitles.append(sub)
            }
        }

        let tracks: [TrackItem] = drafts.map { draft in
            let sortedVideos = draft.videos.sorted { a, b in
                if a.variantKey == "default" && b.variantKey != "default" { return true }
                if a.variantKey != "default" && b.variantKey == "default" { return false }
                return a.fileName.localizedStandardCompare(b.fileName) == .orderedAscending
            }
            let sortedSubs = draft.subtitles.sorted { a, b in
                if a.kind != b.kind { return a.kind == .timed }
                if a.sourceLabel == "主資料夾" && b.sourceLabel != "主資料夾" { return true }
                if a.sourceLabel != "主資料夾" && b.sourceLabel == "主資料夾" { return false }
                return a.fileName.localizedStandardCompare(b.fileName) == .orderedAscending
            }
            return TrackItem(
                id: "\(workID)#\(draft.orderIndex)",
                orderIndex: draft.orderIndex,
                parsedNumber: draft.parsed.number,
                title: draft.parsed.title,
                duration: draft.duration,
                audioURLs: draft.audioURLs,
                videoVariants: sortedVideos,
                subtitles: sortedSubs,
                sectionName: draft.sectionName
            )
        }

        let coverURL = pickBestCover(from: harvested.rootImageFiles)
            ?? pickBestCover(from: harvested.fallbackImageFiles)
            ?? pickBestCover(from: harvested.bonusImageFiles)

        let dateAdded: Date
        if let savedDate = existingDateMap[workID] {
            dateAdded = savedDate
        } else {
            dateAdded = Date().addingTimeInterval(-Double(batchOffsetIndex) * 0.01)
        }

        return WorkItem(
            id: workID,
            title: parsedWorkTitle.isEmpty ? folderName : parsedWorkTitle,
            circleName: circleName,
            folderURL: workFolderURL,
            rootBookmarkID: nil,
            coverImageURL: coverURL,
            dateAdded: dateAdded,
            tracks: tracks,
            allVideos: allVideos,
            allSubtitles: allSubtitles
        )
    }

    /// Always prefers the Level-1 parent bracketed folder (e.g. `【オトヨメ】`) as Circle Name so
    /// marketing brackets at the start of Level-2 work names (e.g. `【たっぷり無声音×耳奥舐め】...`) stay in the Work Title!
    private static func resolveCircleAndTitle(workPath: String, rootPath: String, folderName: String) -> (circle: String, title: String) {
        let parentPath = RemoteURLHelper.parentDirectory(of: workPath)
        let parentName = RemoteURLHelper.lastPathComponent(of: parentPath)

        // 1. Level-1 bracketed Circle folder ALWAYS wins (e.g. `【オトヨメ】/【たっぷり無声音×耳奥舐め】お耳焦らし...`)
        if let parentBracketed = FilenameParser.extractBracketedCircle(from: parentName) {
            return (parentBracketed, folderName)
        }

        // 2. If root itself is a bracketed Circle folder
        if parentPath == rootPath {
            let rootName = RemoteURLHelper.lastPathComponent(of: rootPath)
            if let rootBracketed = FilenameParser.extractBracketedCircle(from: rootName) {
                return (rootBracketed, folderName)
            }
        }

        // 3. Only when there is NO Level-1 circle folder, check if the work folder itself is `[Circle] WorkTitle`
        let (inlineCircle, splitTitle) = FilenameParser.splitCircleAndWorkTitle(from: folderName)
        if let inlineCircle, !inlineCircle.isEmpty {
            return (inlineCircle, splitTitle)
        }

        let ignoredRoots: Set<String> = ["", "ASMR", "Works", "Downloads", "sda1", "sda2", "sdb1", "sdb2", "NVME USB 3.2"]
        if parentPath != rootPath, !ignoredRoots.contains(parentName) {
            return (parentName, folderName)
        }
        return ("未分類社團", folderName)
    }

    private static func sortMediaURLs(_ urls: [URL]) -> [URL] {
        urls.sorted { a, b in
            let pa = FilenameParser.parseTrackFilename(a.lastPathComponent)
            let pb = FilenameParser.parseTrackFilename(b.lastPathComponent)
            if let na = pa.number, let nb = pb.number, na != nb {
                return na < nb
            }
            return a.lastPathComponent.localizedStandardCompare(b.lastPathComponent) == .orderedAscending
        }
    }

    private static func pickBestCover(from urls: [URL]) -> URL? {
        guard !urls.isEmpty else { return nil }
        let preferredKeywords = [
            "img_main", "main", "cover", "封面", "表紙", "ジャケット", "jacket",
            "front", "folder", "パッケージ", "package", "thumb", "560", "rj"
        ]
        return urls.max { a, b in
            scoreCoverName(a.lastPathComponent, keywords: preferredKeywords) < scoreCoverName(b.lastPathComponent, keywords: preferredKeywords)
        }
    }

    private static func scoreCoverName(_ name: String, keywords: [String]) -> Int {
        let lower = name.lowercased()
        var score = 0
        for (idx, key) in keywords.enumerated() {
            if lower.contains(key) {
                score += (keywords.count - idx) * 20
            }
        }
        let penalizedKeywords = [
            "スマホ", "phone", "mobile", "iphone", "android",
            "壁紙", "wallpaper", "待ち受け", "portrait", "vertical", "縦", "豎",
            "icon", "アイコン", "banner", "logo", "smp", "sample", "特典", "omake"
        ]
        for bad in penalizedKeywords {
            if lower.contains(bad) {
                score -= 60
            }
        }
        return score
    }

    private static func fileExtension(of name: String) -> String {
        URL(fileURLWithPath: name).pathExtension.lowercased()
    }
}
