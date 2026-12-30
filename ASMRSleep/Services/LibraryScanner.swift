import Foundation
import AVFoundation
import UIKit

enum LibraryScanner {

    struct ScanResult {
        let works: [WorkItem]
    }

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

    // MARK: - Work Directory Discovery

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

        // Check if this directory itself is a Work directory
        if isWorkDirectory(directory: directory, subdirs: subdirs, files: files) {
            return [directory]
        }

        // Otherwise recurse into subdirectories (e.g., Library -> [Circle] -> Work)
        var found: [URL] = []
        for sub in subdirs {
            found.append(contentsOf: discoverWorkDirectories(in: sub, depth: depth + 1, maxDepth: maxDepth))
        }
        return found
    }

    private static func isWorkDirectory(directory: URL, subdirs: [URL], files: [URL]) -> Bool {
        // Direct audio files inside this folder -> it's a work folder
        let hasDirectAudio = files.contains {
            FilenameParser.allAudioExtensions.contains($0.pathExtension.lowercased())
        }
        if hasDirectAudio {
            return true
        }

        // Check if immediate subfolders look like Level-3 DLsite media folders (mp3, flac, SEcut, 字幕視頻)
        var recognizedMediaSubfolders = 0
        for sub in subdirs {
            let category = FilenameParser.classifySubfolder(name: sub.lastPathComponent)
            if category == .mp3 || category == .flac || category == .seCut || category == .video {
                if folderContainsMediaFiles(sub, maxDepth: 2) {
                    recognizedMediaSubfolders += 1
                }
            }
        }
        return recognizedMediaSubfolders > 0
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

    // MARK: - Build WorkItem

    private static func buildWorkItem(
        workDir: URL,
        rootURL: URL,
        rootBookmarkID: UUID?,
        existingDateMap: [String: Date],
        batchOffsetIndex: Int
    ) async -> WorkItem? {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: workDir,
            includingPropertiesForKeys: [.isDirectoryKey, .creationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }

        let validEntries = entries.filter { !isIgnoredEntry($0) }
        let subdirs = validEntries.filter { isDirectory($0) }
        let directFiles = validEntries.filter { !isDirectory($0) }

        // Resolve Work Title and Circle Name
        let (inlineCircle, parsedWorkTitle) = FilenameParser.splitCircleAndWorkTitle(from: workDir.lastPathComponent)
        let circleName = resolveCircleName(
            workDir: workDir,
            rootURL: rootURL,
            inlineCircle: inlineCircle
        )

        // Collect audio files by source type and subtitle videos
        var audioBuckets: [AudioSourceType: [URL]] = [:]
        var videoFiles: [URL] = []
        var imageSearchFolders: [URL] = []

        // 1. Direct files in work root
        for file in directFiles {
            let ext = file.pathExtension.lowercased()
            if FilenameParser.losslessExtensions.contains(ext) {
                audioBuckets[.flac, default: []].append(file)
            } else if FilenameParser.lossyAudioExtensions.contains(ext) {
                audioBuckets[.mp3, default: []].append(file)
            } else if FilenameParser.videoExtensions.contains(ext) {
                videoFiles.append(file)
            }
        }

        // 2. Level-3 subfolders (mp3, flac, SEcut, 字幕視頻, etc.)
        for sub in subdirs {
            let category = FilenameParser.classifySubfolder(name: sub.lastPathComponent)
            switch category {
            case .flac:
                let files = collectFiles(in: sub, extensions: FilenameParser.allAudioExtensions, maxDepth: 2)
                if !files.isEmpty {
                    audioBuckets[.flac, default: []].append(contentsOf: files)
                }
            case .mp3:
                let files = collectFiles(in: sub, extensions: FilenameParser.allAudioExtensions, maxDepth: 2)
                if !files.isEmpty {
                    audioBuckets[.mp3, default: []].append(contentsOf: files)
                }
            case .seCut:
                collectSECutFiles(in: sub, into: &audioBuckets)
            case .video:
                let files = collectFiles(in: sub, extensions: FilenameParser.videoExtensions, maxDepth: 2)
                videoFiles.append(contentsOf: files)
            case .image:
                imageSearchFolders.append(sub)
            case .other:
                // Some DLsite works have non-standard folder names; inspect contents only if needed
                let vids = collectFiles(in: sub, extensions: FilenameParser.videoExtensions, maxDepth: 1)
                if !vids.isEmpty {
                    videoFiles.append(contentsOf: vids)
                } else {
                    imageSearchFolders.append(sub)
                }
            }
        }

        // Sort each audio bucket naturally
        for (source, urls) in audioBuckets {
            audioBuckets[source] = sortMediaURLs(urls)
        }
        videoFiles = sortMediaURLs(videoFiles)

        // Must have at least one audio track
        let preferredBackboneOrder: [AudioSourceType] = [.flac, .mp3, .seCutFlac, .seCutMp3, .seCut]
        guard let backboneSource = preferredBackboneOrder.first(where: { !(audioBuckets[$0]?.isEmpty ?? true) }),
              let backboneURLs = audioBuckets[backboneSource],
              !backboneURLs.isEmpty else {
            return nil
        }

        // Parse backbone track names and load durations
        struct DraftTrack {
            let orderIndex: Int
            let parsed: ParsedTrackName
            var duration: TimeInterval
            var audioURLs: [AudioSourceType: URL]
            var videos: [VideoVariant]
        }

        var drafts: [DraftTrack] = []
        for (idx, url) in backboneURLs.enumerated() {
            let parsed = FilenameParser.parseTrackFilename(url.lastPathComponent)
            let duration = await loadMediaDuration(url: url)
            drafts.append(DraftTrack(
                orderIndex: idx + 1,
                parsed: parsed,
                duration: duration,
                audioURLs: [backboneSource: url],
                videos: []
            ))
        }

        // Align other audio formats (e.g. MP3, SEcut) to backbone tracks
        for (source, urls) in audioBuckets where source != backboneSource && !urls.isEmpty {
            let parsedOthers = urls.map { ($0, FilenameParser.parseTrackFilename($0.lastPathComponent)) }
            var usedIndices = Set<Int>()

            for i in drafts.indices {
                let target = drafts[i]
                var matchedIdx: Int?

                // 1. Match by exact parsed track number
                if let targetNum = target.parsed.number {
                    matchedIdx = parsedOthers.indices.first { idx in
                        !usedIndices.contains(idx) && parsedOthers[idx].1.number == targetNum
                    }
                }

                // 2. Match by normalized title
                if matchedIdx == nil && !target.parsed.normalizedKey.isEmpty {
                    matchedIdx = parsedOthers.indices.first { idx in
                        !usedIndices.contains(idx) && parsedOthers[idx].1.normalizedKey == target.parsed.normalizedKey
                    }
                }

                // 3. Match by positional index when counts match
                if matchedIdx == nil && urls.count == drafts.count && !usedIndices.contains(i) {
                    matchedIdx = i
                }

                if let idx = matchedIdx {
                    usedIndices.insert(idx)
                    drafts[i].audioURLs[source] = parsedOthers[idx].0
                }
            }
        }

        // Build all VideoVariants with durations and match them to tracks!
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

            // Score against every track to find best match (handles chapter01/chapter01_Japanese + 預告下期節目!)
            var bestTrackIndex: Int?
            var bestScore = 0

            for i in drafts.indices {
                let track = drafts[i]
                var score = 0

                // Signal 1: Title keyword overlap (e.g., `預告下期節目` in both audio and video!)
                let trackKey = track.parsed.normalizedKey
                if trackKey.count >= 2 && info.normalizedStem.count >= 2 {
                    if info.normalizedStem.contains(trackKey) || trackKey.contains(info.normalizedStem) {
                        score += 120
                    }
                }

                // Signal 2: Exact duration match (user noted audio & video lengths are identical!)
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

                // Signal 3: Track / chapter number match (e.g., track01 <-> chapter01)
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

        // Sort each track's matched video variants (default first, then natural order)
        let workID = workDir.standardizedFileURL.path
        let tracks: [TrackItem] = drafts.map { draft in
            let sortedVideos = draft.videos.sorted { a, b in
                if a.variantKey == "default" && b.variantKey != "default" { return true }
                if a.variantKey != "default" && b.variantKey == "default" { return false }
                return a.fileName.localizedStandardCompare(b.fileName) == .orderedAscending
            }
            return TrackItem(
                id: "\(workID)#\(draft.orderIndex)",
                orderIndex: draft.orderIndex,
                parsedNumber: draft.parsed.number,
                title: draft.parsed.title,
                duration: draft.duration,
                audioURLs: draft.audioURLs,
                videoVariants: sortedVideos
            )
        }

        // Detect Cover Image (560x420 DLsite cover art)
        let coverURL = findCoverImage(directFiles: directFiles, fallbackFolders: imageSearchFolders)

        // Preserve stable Date Added (newest added appears first on Home)
        let dateAdded: Date
        if let savedDate = existingDateMap[workID] {
            dateAdded = savedDate
        } else {
            // Slightly stagger batch-imported items so their ordering is deterministic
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
            allVideos: allVideos
        )
    }

    private static func resolveCircleName(workDir: URL, rootURL: URL, inlineCircle: String?) -> String {
        if let inlineCircle, !inlineCircle.isEmpty {
            return inlineCircle
        }

        let parentDir = workDir.deletingLastPathComponent()
        let parentName = parentDir.lastPathComponent

        // First priority: parent folder matches `[社團名]` or `［社團名］` or `【社團名】`
        if let bracketed = FilenameParser.extractBracketedCircle(from: parentName) {
            return bracketed
        }

        // If user directly imported a `[社團名]` folder as the root
        if parentDir.standardizedFileURL.path == rootURL.standardizedFileURL.path {
            if let rootBracketed = FilenameParser.extractBracketedCircle(from: rootURL.lastPathComponent) {
                return rootBracketed
            }
        }

        // If parent folder is inside rootURL (i.e. Level 1 = Circle, Level 2 = Work) even without brackets
        let ignoredRootNames: Set<String> = ["Documents", "Works", "ASMR", "ASMRSleep", "Downloads", "iCloud Drive"]
        if parentDir.standardizedFileURL.path != rootURL.standardizedFileURL.path,
           !ignoredRootNames.contains(parentName),
           !parentName.isEmpty {
            return parentName
        }

        return "未分類社團"
    }

    private static func collectSECutFiles(in seFolder: URL, into buckets: inout [AudioSourceType: [URL]]) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: seFolder,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }

        let valid = entries.filter { !isIgnoredEntry($0) }
        let subdirs = valid.filter { isDirectory($0) }
        let files = valid.filter { !isDirectory($0) }

        var losslessFiles: [URL] = []
        var lossyFiles: [URL] = []

        for file in files {
            let ext = file.pathExtension.lowercased()
            if FilenameParser.losslessExtensions.contains(ext) {
                losslessFiles.append(file)
            } else if FilenameParser.lossyAudioExtensions.contains(ext) {
                lossyFiles.append(file)
            }
        }

        for sub in subdirs {
            let cat = FilenameParser.classifySubfolder(name: sub.lastPathComponent)
            let subAudio = collectFiles(in: sub, extensions: FilenameParser.allAudioExtensions, maxDepth: 1)
            if cat == .flac {
                losslessFiles.append(contentsOf: subAudio)
            } else if cat == .mp3 {
                lossyFiles.append(contentsOf: subAudio)
            } else {
                for f in subAudio {
                    let ext = f.pathExtension.lowercased()
                    if FilenameParser.losslessExtensions.contains(ext) {
                        losslessFiles.append(f)
                    } else {
                        lossyFiles.append(f)
                    }
                }
            }
        }

        if !losslessFiles.isEmpty && !lossyFiles.isEmpty {
            buckets[.seCutFlac, default: []].append(contentsOf: losslessFiles)
            buckets[.seCutMp3, default: []].append(contentsOf: lossyFiles)
        } else if !losslessFiles.isEmpty {
            buckets[.seCutFlac, default: []].append(contentsOf: losslessFiles)
        } else if !lossyFiles.isEmpty {
            buckets[.seCutMp3, default: []].append(contentsOf: lossyFiles)
        }
    }

    private static func collectFiles(in folder: URL, extensions: Set<String>, maxDepth: Int) -> [URL] {
        guard maxDepth >= 0 else { return [] }
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var collected: [URL] = []
        for entry in entries where !isIgnoredEntry(entry) {
            if isDirectory(entry) {
                if maxDepth > 0 {
                    collected.append(contentsOf: collectFiles(in: entry, extensions: extensions, maxDepth: maxDepth - 1))
                }
            } else {
                if extensions.contains(entry.pathExtension.lowercased()) {
                    collected.append(entry)
                }
            }
        }
        return collected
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

    private static func findCoverImage(directFiles: [URL], fallbackFolders: [URL]) -> URL? {
        let rootImages = directFiles.filter {
            FilenameParser.imageExtensions.contains($0.pathExtension.lowercased())
        }
        if let best = pickBestCover(from: rootImages) {
            return best
        }

        var subImages: [URL] = []
        for folder in fallbackFolders {
            subImages.append(contentsOf: collectFiles(in: folder, extensions: FilenameParser.imageExtensions, maxDepth: 1))
        }
        return pickBestCover(from: subImages)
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
        // Favor 4:3 images (DLsite 560x420)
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
