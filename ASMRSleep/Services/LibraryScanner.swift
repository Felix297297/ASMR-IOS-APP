import Foundation
import AVFoundation
import UIKit

enum LibraryScanner {

    static func scanRoot(
        rootURL: URL,
        rootBookmarkID: UUID?,
        existingDateMap: [String: Date]
    ) async -> [WorkItem] {
        let workDirectories = discoverWorkDirectories(in: rootURL, depth: 0, maxDepth: 4)
        var results: [WorkItem] = []

        for (index, workDir) in workDirectories.enumerated() {
            if let work = await buildWorkItem(
                workDir: workDir,
                rootURL: rootURL,
                rootBookmarkID: rootBookmarkID,
                existingDateMap: existingDateMap,
                batchOffsetIndex: index
            ) {
                results.append(work)
            }
        }
        return results
    }

    // MARK: - Work Directory Discovery (Supports Both Standard DLsite & Image 4/5 Nested Main+台本 Structures!)

    private static func discoverWorkDirectories(in directory: URL, depth: Int, maxDepth: Int) -> [URL] {
        guard depth <= maxDepth else { return [] }
        let fm = FileManager.default

        guard let entries = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey, .isHiddenKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        let validEntries = entries.filter { !isIgnoredEntry($0) }
        let subdirs = validEntries.filter { isDirectory($0) }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        let files = validEntries.filter { !isDirectory($0) }

        // If THIS directory itself is a Work directory, stop descending here
        if isWorkDirectory(directory: directory, subdirs: subdirs, files: files) {
            return [directory]
        }

        // If THIS directory is a bracketed Circle folder like `[社團名]` or `［社團名］`,
        // every immediate child subdirectory that contains audio anywhere inside IS a Level-2 Work directory!
        // This guarantees Image 4's structure (`[Circle] / WorkName / { MainFolder, 台本Folder }`) stays ONE unified Work!
        if FilenameParser.extractBracketedCircle(from: directory.lastPathComponent) != nil {
            var worksInCircle: [URL] = []
            for child in subdirs {
                if folderContainsAudioFiles(child, maxDepth: 4) {
                    worksInCircle.append(child)
                }
            }
            if !worksInCircle.isEmpty {
                return worksInCircle
            }
        }

        // Otherwise recurse into subdirectories (e.g., Root -> [Circle] -> Work)
        var found: [URL] = []
        for sub in subdirs {
            found.append(contentsOf: discoverWorkDirectories(in: sub, depth: depth + 1, maxDepth: maxDepth))
        }
        return found
    }

    private static func isWorkDirectory(directory: URL, subdirs: [URL], files: [URL]) -> Bool {
        // 1. Direct audio files inside this folder -> it's a work folder
        let hasDirectAudio = files.contains {
            FilenameParser.allAudioExtensions.contains($0.pathExtension.lowercased())
        }
        if hasDirectAudio {
            return true
        }

        // 2. Standard DLsite Level-3 media subfolders (`mp3`, `flac`, `SEcut`, `noSE`, `字幕視頻`)
        var recognizedMediaSubfolders = 0
        var hasScriptSubfolder = false
        var audioContainingOtherSubfolders = 0

        for sub in subdirs {
            let category = FilenameParser.classifySubfolder(name: sub.lastPathComponent)
            switch category {
            case .mp3, .flac, .seCut, .video:
                if folderContainsMediaFiles(sub, maxDepth: 2) {
                    recognizedMediaSubfolders += 1
                }
            case .script:
                hasScriptSubfolder = true
            case .bonus, .image:
                break
            case .other:
                // Only count non-bracketed subfolders as potential nested main folders
                if FilenameParser.extractBracketedCircle(from: sub.lastPathComponent) == nil,
                   folderContainsAudioFiles(sub, maxDepth: 2) {
                    audioContainingOtherSubfolders += 1
                }
            }
        }

        if recognizedMediaSubfolders > 0 {
            return true
        }

        // 3. Image 4 / Kikoeru structure: sibling `主文件夾` (audio) + `大家一起來翻譯_台本` (script)
        if hasScriptSubfolder && audioContainingOtherSubfolders == 1 {
            return true
        }

        return false
    }

    private static func folderContainsAudioFiles(_ folder: URL, maxDepth: Int) -> Bool {
        guard maxDepth >= 0 else { return false }
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return false
        }
        for entry in entries where !isIgnoredEntry(entry) {
            if isDirectory(entry) {
                if maxDepth > 0 && folderContainsAudioFiles(entry, maxDepth: maxDepth - 1) {
                    return true
                }
            } else {
                if FilenameParser.allAudioExtensions.contains(entry.pathExtension.lowercased()) {
                    return true
                }
            }
        }
        return false
    }

    private static func folderContainsMediaFiles(_ folder: URL, maxDepth: Int) -> Bool {
        guard maxDepth >= 0 else { return false }
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return false
        }
        for entry in entries where !isIgnoredEntry(entry) {
            if isDirectory(entry) {
                if maxDepth > 0 && folderContainsMediaFiles(entry, maxDepth: maxDepth - 1) {
                    return true
                }
            } else {
                let ext = entry.pathExtension.lowercased()
                if FilenameParser.allAudioExtensions.contains(ext) || FilenameParser.videoExtensions.contains(ext) {
                    return true
                }
            }
        }
        return false
    }

    // MARK: - Recursive Work Media Harvester (Handles Both Classic DLsite & Image 4/5 Nested Main + 台本)

    private struct HarvestedWorkContent {
        var audioBuckets: [AudioSourceType: [URL]] = [:]
        var bonusAudioEntries: [(sectionName: String, source: AudioSourceType, url: URL)] = []
        var videoFiles: [URL] = []
        var subtitleItems: [SubtitleItem] = []
        var rootImageFiles: [URL] = []
        var fallbackImageFiles: [URL] = []
        var bonusImageFiles: [URL] = []
    }

    private static func harvestWorkFolder(
        folder: URL,
        depth: Int,
        inSECut: Bool,
        inFlac: Bool,
        inMp3: Bool,
        inScript: Bool,
        inBonus: Bool,
        bonusSectionName: String?,
        sourceLabel: String,
        into content: inout HarvestedWorkContent
    ) {
        guard depth <= 4 else { return }
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }

        let valid = entries.filter { !isIgnoredEntry($0) }
        let subdirs = valid.filter { isDirectory($0) }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        let files = valid.filter { !isDirectory($0) }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }

        for file in files {
            let ext = file.pathExtension.lowercased()
            let fileName = file.lastPathComponent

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
                        url: file
                    ))
                } else {
                    content.audioBuckets[sourceType, default: []].append(file)
                }
            } else if FilenameParser.videoExtensions.contains(ext) {
                content.videoFiles.append(file)
            } else if FilenameParser.timedSubtitleExtensions.contains(ext) {
                let cleanStem = FilenameParser.stripMediaAndSubtitleExtensions(from: fileName)
                let item = SubtitleItem(
                    url: file,
                    displayLabel: cleanStem.isEmpty ? fileName : cleanStem,
                    sourceLabel: sourceLabel,
                    kind: .timed
                )
                content.subtitleItems.append(item)
            } else if FilenameParser.plainScriptExtensions.contains(ext) {
                // Include .txt scripts (skip generic readme/license unless inside a dedicated script folder)
                if inScript || !FilenameParser.isIgnoredInfoTextFile(fileName) {
                    let cleanStem = FilenameParser.stripMediaAndSubtitleExtensions(from: fileName)
                    let item = SubtitleItem(
                        url: file,
                        displayLabel: cleanStem.isEmpty ? fileName : cleanStem,
                        sourceLabel: inScript ? sourceLabel : "台本",
                        kind: .plainText
                    )
                    content.subtitleItems.append(item)
                }
            } else if FilenameParser.imageExtensions.contains(ext) {
                if depth == 0 {
                    content.rootImageFiles.append(file)
                } else if inBonus {
                    content.bonusImageFiles.append(file)
                } else {
                    content.fallbackImageFiles.append(file)
                }
            }
        }

        for sub in subdirs {
            let subName = sub.lastPathComponent
            let category = FilenameParser.classifySubfolder(name: subName)

            let nextSECut = inSECut || (category == .seCut)
            let nextFlac = inFlac || (category == .flac)
            let nextMp3 = inMp3 || (category == .mp3)
            let nextScript = inScript || (category == .script)
            let nextBonus = inBonus || (category == .bonus)
            let nextBonusSection = bonusSectionName ?? (category == .bonus ? FilenameParser.cleanBonusSectionTitle(from: subName) : nil)

            let nextSourceLabel: String
            if category == .seCut {
                nextSourceLabel = "noSE"
            } else if category == .script {
                nextSourceLabel = subName.count > 16 ? "台本" : subName
            } else if category == .bonus {
                nextSourceLabel = FilenameParser.cleanBonusSectionTitle(from: subName)
            } else if depth == 0 && category == .other {
                nextSourceLabel = "主資料夾"
            } else {
                nextSourceLabel = sourceLabel
            }

            harvestWorkFolder(
                folder: sub,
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

    // MARK: - Build WorkItem

    private static func buildWorkItem(
        workDir: URL,
        rootURL: URL,
        rootBookmarkID: UUID?,
        existingDateMap: [String: Date],
        batchOffsetIndex: Int
    ) async -> WorkItem? {
        let (circleName, parsedWorkTitle) = resolveCircleAndTitle(
            workDir: workDir,
            rootURL: rootURL
        )

        var harvested = HarvestedWorkContent()
        harvestWorkFolder(
            folder: workDir,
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

        // Sort each audio bucket naturally
        for (source, urls) in harvested.audioBuckets {
            harvested.audioBuckets[source] = sortMediaURLs(urls)
        }
        let videoFiles = sortMediaURLs(harvested.videoFiles)

        // Must have at least one audio track (main or bonus)
        let preferredBackboneOrder: [AudioSourceType] = [.flac, .mp3, .seCutFlac, .seCutMp3, .seCut]
        let mainBackboneSource = preferredBackboneOrder.first(where: { !(harvested.audioBuckets[$0]?.isEmpty ?? true) })
        let hasAnyBonusAudio = !harvested.bonusAudioEntries.isEmpty
        guard mainBackboneSource != nil || hasAnyBonusAudio else {
            return nil
        }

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
                let duration = await loadMediaDuration(url: url)
                drafts.append(DraftTrack(
                    orderIndex: idx + 1,
                    parsed: parsed,
                    rawStem: rawStem,
                    duration: duration,
                    audioURLs: [backboneSource: url],
                    videos: [],
                    subtitles: [],
                    sectionName: nil
                ))
            }

            // Align other audio formats (MP3, FLAC, noSE / SEcut) to backbone tracks,
            // and append any unmatched single-format tracks instead of dropping them!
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

                if source == .flac || source == .mp3 {
                    for idx in parsedOthers.indices where !usedIndices.contains(idx) {
                        let (url, parsed) = parsedOthers[idx]
                        if !parsed.normalizedKey.isEmpty,
                           let existingExtra = drafts.indices.first(where: { $0 >= backboneCount && drafts[$0].parsed.normalizedKey == parsed.normalizedKey }) {
                            drafts[existingExtra].audioURLs[source] = url
                        } else {
                            let newOrder = drafts.count + 1
                            let rawStem = FilenameParser.stripMediaAndSubtitleExtensions(from: url.lastPathComponent).lowercased()
                            let duration = await loadMediaDuration(url: url)
                            drafts.append(DraftTrack(
                                orderIndex: newOrder,
                                parsed: parsed,
                                rawStem: rawStem,
                                duration: duration,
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
                        let duration = await loadMediaDuration(url: url)
                        drafts.append(DraftTrack(
                            orderIndex: newOrder,
                            parsed: parsed,
                            rawStem: rawStem,
                            duration: duration,
                            audioURLs: [source: url],
                            videos: [],
                            subtitles: [],
                            sectionName: sectionTitle
                        ))
                    }
                }
            }
        }

        // Match Subtitle Videos (.mp4) to tracks
        var allVideos: [VideoVariant] = []
        for videoURL in videoFiles {
            let info = FilenameParser.parseVideoInfo(fileName: videoURL.lastPathComponent)
            let dur = await loadMediaDuration(url: videoURL)
            let variant = VideoVariant(
                url: videoURL,
                displayLabel: info.displayLabel,
                variantKey: info.variantKey,
                duration: dur
            )
            allVideos.append(variant)

            var bestTrackIndex: Int?
            var bestScore = 0

            for i in drafts.indices {
                let track = drafts[i]
                var score = 0

                let trackKey = track.parsed.normalizedKey
                if trackKey.count >= 2 && info.normalizedStem.count >= 2 {
                    if info.normalizedStem.contains(trackKey) || trackKey.contains(info.normalizedStem) {
                        score += 120
                    }
                }

                if track.duration > 1 && dur > 1 {
                    let diff = abs(track.duration - dur)
                    if diff <= 1.2 {
                        score += 100
                    } else if diff <= 3.0 {
                        score += 55
                    } else if diff <= 6.0 {
                        score += 20
                    }
                }

                if let vidNum = info.number {
                    if let trkNum = track.parsed.number, trkNum == vidNum {
                        score += 75
                    } else if track.orderIndex == vidNum {
                        score += 35
                    }
                }

                if score > bestScore {
                    bestScore = score
                    bestTrackIndex = i
                }
            }

            if let targetIdx = bestTrackIndex, bestScore >= 60 {
                drafts[targetIdx].videos.append(variant)
            }
        }

        // Match Timed Subtitles (.vtt / .srt / .lrc) & Track Scripts (.txt) to tracks!
        let allSubtitles = harvested.subtitleItems.sorted { a, b in
            if a.kind != b.kind {
                return a.kind == .timed
            }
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

                // Signal 1: Exact filename stem match (e.g. `01-與APP上的「詩織小姐」碰面.wav.vtt` == `01-與APP上的「詩織小姐」碰面.wav`!)
                if !subStem.isEmpty && subStem == track.rawStem {
                    score += 200
                }

                // Signal 2: Normalized title match
                let trackKey = track.parsed.normalizedKey
                if trackKey.count >= 2 && subParsed.normalizedKey.count >= 2 {
                    if subParsed.normalizedKey == trackKey {
                        score += 140
                    } else if subParsed.normalizedKey.contains(trackKey) || trackKey.contains(subParsed.normalizedKey) {
                        score += 95
                    }
                }

                // Signal 3: Track number match (e.g., `01-...` <-> `01-...`)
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

        let workID = workDir.standardizedFileURL.path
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
            title: parsedWorkTitle,
            circleName: circleName,
            folderURL: workDir,
            rootBookmarkID: rootBookmarkID,
            coverImageURL: coverURL,
            dateAdded: dateAdded,
            tracks: tracks,
            allVideos: allVideos,
            allSubtitles: allSubtitles
        )
    }

    /// Always prefers Level-1 bracketed parent folder (`【オトヨメ】`) over catchphrase brackets inside Level-2 work titles.
    private static func resolveCircleAndTitle(workDir: URL, rootURL: URL) -> (circle: String, title: String) {
        let folderName = workDir.lastPathComponent
        let parentDir = workDir.deletingLastPathComponent()
        let parentName = parentDir.lastPathComponent

        if let parentBracketed = FilenameParser.extractBracketedCircle(from: parentName) {
            return (parentBracketed, folderName)
        }

        if parentDir.standardizedFileURL.path == rootURL.standardizedFileURL.path {
            if let rootBracketed = FilenameParser.extractBracketedCircle(from: rootURL.lastPathComponent) {
                return (rootBracketed, folderName)
            }
        }

        let (inlineCircle, splitTitle) = FilenameParser.splitCircleAndWorkTitle(from: folderName)
        if let inlineCircle, !inlineCircle.isEmpty {
            return (inlineCircle, splitTitle)
        }

        let ignoredRootNames: Set<String> = ["Documents", "Works", "ASMR", "ASMRSleep", "Downloads", "iCloud Drive"]
        if parentDir.standardizedFileURL.path != rootURL.standardizedFileURL.path,
           !ignoredRootNames.contains(parentName),
           !parentName.isEmpty {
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
        let preferredKeywords = ["img_main", "cover", "main", "folder", "front", "jacket", "thumb", "rj"]

        return urls.max { a, b in
            scoreCover(a, keywords: preferredKeywords) < scoreCover(b, keywords: preferredKeywords)
        }
    }

    private static func scoreCover(_ url: URL, keywords: [String]) -> Int {
        let lower = url.lastPathComponent.lowercased()
        var score = 0
        for (idx, key) in keywords.enumerated() {
            if lower.contains(key) {
                score += (keywords.count - idx) * 20
            }
        }
        if lower.contains("smp") || lower.contains("sample") {
            score -= 10
        }
        if let img = UIImage(contentsOfFile: url.path) {
            let ratio = img.size.width / max(img.size.height, 1)
            if abs(ratio - (4.0 / 3.0)) < 0.08 {
                score += 45
            }
        }
        return score
    }

    private static func loadMediaDuration(url: URL) async -> TimeInterval {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: false])
        do {
            let cmDuration = try await asset.load(.duration)
            let secs = CMTimeGetSeconds(cmDuration)
            return (secs.isFinite && secs > 0) ? secs : 0
        } catch {
            return 0
        }
    }

    private static func isDirectory(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
    }

    private static func isIgnoredEntry(_ url: URL) -> Bool {
        let name = url.lastPathComponent
        return name.hasPrefix(".") || name == "__MACOSX"
    }
}
