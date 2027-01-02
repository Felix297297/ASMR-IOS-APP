import Foundation
import SwiftUI

enum AppSection: String, CaseIterable, Identifiable {
    case library = "媒體庫"
    case favorites = "我的收藏"
    case playlists = "播放列表"
    case circles = "社團"
    case tags = "標籤"
    case voiceActors = "聲優"

    var id: String { rawValue }

    var iconName: String {
        switch self {
        case .library: return "square.grid.2x2.fill"
        case .favorites: return "heart.fill"
        case .playlists: return "music.note.list"
        case .circles: return "person.2.fill"
        case .tags: return "tag.fill"
        case .voiceActors: return "mic.fill"
        }
    }
}

enum AudioSourceType: String, CaseIterable, Codable, Hashable, Identifiable {
    case flac
    case mp3
    case seCutFlac
    case seCutMp3
    case seCut

    var id: String { rawValue }

    var shortBadge: String {
        switch self {
        case .flac: return "無損"
        case .mp3: return "MP3"
        case .seCutFlac: return "noSE·無損"
        case .seCutMp3: return "noSE·MP3"
        case .seCut: return "noSE"
        }
    }

    var displayName: String {
        switch self {
        case .flac: return "FLAC / WAV 無損音質"
        case .mp3: return "MP3 標準音質"
        case .seCutFlac: return "SEcut / noSE (無損)"
        case .seCutMp3: return "SEcut / noSE (MP3)"
        case .seCut: return "SEcut / noSE (無效果音)"
        }
    }

    var sortOrder: Int {
        switch self {
        case .flac: return 0
        case .mp3: return 1
        case .seCutFlac: return 2
        case .seCutMp3: return 3
        case .seCut: return 4
        }
    }

    var isLossless: Bool {
        self == .flac || self == .seCutFlac
    }
}

enum SubtitleKind: String, Codable, Hashable {
    case timed      // .vtt, .srt, .lrc
    case plainText  // .txt script (台本)
}

struct SubtitleItem: Identifiable, Hashable, Codable {
    let id: String
    let url: URL
    let fileName: String
    let displayLabel: String
    let sourceLabel: String   // e.g. "主資料夾" or "台本"
    let kind: SubtitleKind

    init(url: URL, displayLabel: String, sourceLabel: String, kind: SubtitleKind) {
        self.id = url.isFileURL ? url.standardizedFileURL.path : url.absoluteString
        self.url = url
        self.fileName = url.lastPathComponent
        self.displayLabel = displayLabel
        self.sourceLabel = sourceLabel
        self.kind = kind
    }
}

struct SubtitleCue: Identifiable, Equatable {
    let id: Int
    let startTime: TimeInterval
    let endTime: TimeInterval
    let text: String
}

struct VideoVariant: Identifiable, Hashable, Codable {
    let id: String
    let url: URL
    let fileName: String
    let displayLabel: String
    let variantKey: String
    let duration: TimeInterval

    init(url: URL, displayLabel: String, variantKey: String, duration: TimeInterval) {
        self.id = url.isFileURL ? url.path : url.absoluteString
        self.url = url
        self.fileName = url.lastPathComponent
        self.displayLabel = displayLabel
        self.variantKey = variantKey
        self.duration = duration
    }
}

struct TrackItem: Identifiable, Hashable, Codable {
    let id: String
    let orderIndex: Int          // 1-based display index inside the work
    let parsedNumber: Int?       // Number parsed from filename (e.g., 0 for track00, 1 for track01)
    let title: String            // Clean human-readable title extracted from filename
    let duration: TimeInterval
    let audioURLs: [AudioSourceType: URL]
    let videoVariants: [VideoVariant]
    let subtitles: [SubtitleItem]
    let sectionName: String?     // Optional Apple Music-style section title (e.g. "附錄", "特典", "おまけ"); nil = main story

    init(
        id: String,
        orderIndex: Int,
        parsedNumber: Int?,
        title: String,
        duration: TimeInterval,
        audioURLs: [AudioSourceType: URL],
        videoVariants: [VideoVariant],
        subtitles: [SubtitleItem],
        sectionName: String? = nil
    ) {
        self.id = id
        self.orderIndex = orderIndex
        self.parsedNumber = parsedNumber
        self.title = title
        self.duration = duration
        self.audioURLs = audioURLs
        self.videoVariants = videoVariants
        self.subtitles = subtitles
        self.sectionName = sectionName
    }

    var availableAudioSources: [AudioSourceType] {
        audioURLs.keys.sorted { $0.sortOrder < $1.sortOrder }
    }

    var hasVideo: Bool {
        !videoVariants.isEmpty
    }

    var hasSubtitles: Bool {
        !subtitles.isEmpty
    }

    var isBonusSection: Bool {
        !(sectionName ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func resolvedAudio(preferred: AudioSourceType) -> (source: AudioSourceType, url: URL)? {
        if let url = audioURLs[preferred] {
            return (preferred, url)
        }
        let fallbackOrder: [AudioSourceType] = [.flac, .mp3, .seCutFlac, .seCutMp3, .seCut]
        for source in fallbackOrder {
            if let url = audioURLs[source] {
                return (source, url)
            }
        }
        return nil
    }
}

struct WorkItem: Identifiable, Hashable, Codable {
    let id: String
    let title: String
    let circleName: String
    let folderURL: URL
    let rootBookmarkID: UUID?
    let coverImageURL: URL?
    let dateAdded: Date
    let tracks: [TrackItem]
    let allVideos: [VideoVariant]
    let allSubtitles: [SubtitleItem]

    var isRemote: Bool {
        folderURL.isRemoteASMRURL
    }

    var remoteServerID: UUID? {
        folderURL.remoteASMRServerID
    }

    /// Stable path-independent identity (`circle::title`) so Tags, Voice Actors, Favorites,
    /// Playlists, and Custom Covers survive re-importing or switching between Local / FTP / WebDAV servers!
    var metadataKey: String {
        let c = circleName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return "meta::\(c)::\(t)"
    }

    var availableAudioSources: [AudioSourceType] {
        var set = Set<AudioSourceType>()
        for track in tracks {
            for key in track.audioURLs.keys {
                set.insert(key)
            }
        }
        return set.sorted { $0.sortOrder < $1.sortOrder }
    }

    var hasAnyVideo: Bool {
        !allVideos.isEmpty || tracks.contains { $0.hasVideo }
    }

    var hasAnySubtitles: Bool {
        !allSubtitles.isEmpty || tracks.contains { $0.hasSubtitles }
    }

    var totalDuration: TimeInterval {
        tracks.reduce(0) { $0 + $1.duration }
    }

    var mainTracks: [TrackItem] {
        tracks.filter { !$0.isBonusSection }
    }

    var bonusTracks: [TrackItem] {
        tracks.filter { $0.isBonusSection }
    }

    var hasBonusTracks: Bool {
        tracks.contains { $0.isBonusSection }
    }

    var bonusSectionDisplayName: String {
        var seen = Set<String>()
        var names: [String] = []
        for trk in tracks where trk.isBonusSection {
            let name = (trk.sectionName ?? "附錄").trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty && seen.insert(name).inserted {
                names.append(name)
            }
        }
        return names.isEmpty ? "附錄" : names.joined(separator: " / ")
    }
}

struct CircleGroup: Identifiable, Hashable {
    let id: String
    let name: String
    let works: [WorkItem]

    var coverImageURL: URL? {
        works.first(where: { $0.coverImageURL != nil })?.coverImageURL
    }

    var latestDateAdded: Date {
        works.map(\.dateAdded).max() ?? .distantPast
    }
}

struct NamedWorkGroup: Identifiable, Hashable {
    let id: String
    let name: String
    let works: [WorkItem]

    var coverImageURL: URL? {
        works.first(where: { $0.coverImageURL != nil })?.coverImageURL
    }
}

struct WorkPlaylist: Identifiable, Codable, Hashable {
    let id: UUID
    var name: String
    var workIDs: [String]
    let dateCreated: Date
}

struct WorkPlaybackProgress: Codable, Equatable, Hashable {
    let workMetaKey: String
    let trackIndex: Int
    let positionSeconds: TimeInterval
    let durationSeconds: TimeInterval
    let audioSourceRaw: String?
    let updatedAt: Date

    var hasResumableProgress: Bool {
        trackIndex > 0 || positionSeconds >= 2.0
    }
}

struct LastPlaybackSession: Codable, Equatable {
    let workID: String
    let workMetaKey: String
    let trackIndex: Int
    let positionSeconds: TimeInterval
    let audioSourceRaw: String?
    let updatedAt: Date
}

struct ImportedFolderBookmark: Identifiable, Codable, Hashable {
    let id: UUID
    let displayName: String
    let bookmarkData: Data
    let dateAdded: Date
}

enum RemoteServerProtocol: String, CaseIterable, Codable, Hashable, Identifiable {
    case ftp
    case webdav

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .ftp: return "FTP"
        case .webdav: return "WebDAV"
        }
    }

    var shortLabel: String {
        switch self {
        case .ftp: return "FTP"
        case .webdav: return "WebDAV"
        }
    }

    var defaultPort: Int {
        switch self {
        case .ftp: return 21
        case .webdav: return 443
        }
    }
}

struct RemoteServerConfig: Identifiable, Codable, Hashable {
    let id: UUID
    var name: String
    var protocolType: RemoteServerProtocol
    var host: String
    var port: Int
    var username: String
    var basePath: String
    var useHTTPS: Bool
    var allowInsecureTLS: Bool
    let dateAdded: Date

    var normalizedBasePath: String {
        let trimmed = basePath.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "/" }
        var p = trimmed
        if !p.hasPrefix("/") { p = "/" + p }
        while p.count > 1 && p.hasSuffix("/") {
            p.removeLast()
        }
        return p
    }

    var endpointSummary: String {
        let scheme: String
        switch protocolType {
        case .ftp: scheme = "ftp"
        case .webdav: scheme = useHTTPS ? "https" : "http"
        }
        return "\(scheme)://\(host):\(port)\(normalizedBasePath)"
    }
}

struct RemoteDirectoryEntry: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let path: String
    let isDirectory: Bool
    let size: Int64

    init(name: String, path: String, isDirectory: Bool, size: Int64 = 0) {
        self.id = path
        self.name = name
        self.path = path
        self.isDirectory = isDirectory
        self.size = size
    }
}

enum RemoteClientError: LocalizedError {
    case invalidConfiguration(String)
    case connectionFailed(String)
    case timeout
    case authenticationFailed
    case serverError(String)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .invalidConfiguration(let msg): return "伺服器設定無效：\(msg)"
        case .connectionFailed(let msg): return "無法連線至伺服器：\(msg)"
        case .timeout: return "連線逾時，請檢查網路連線與伺服器設定。"
        case .authenticationFailed: return "帳號或密碼錯誤，請檢查登入資訊。"
        case .serverError(let msg): return "伺服器回應錯誤：\(msg)"
        case .cancelled: return "已取消傳輸。"
        }
    }
}

enum SleepTimerMode: Equatable, Hashable {
    case off
    case countdown(endDate: Date, totalMinutes: Int)
    case scheduledTime(targetDate: Date, hour: Int, minute: Int)
    case endOfTrack
    case endOfWork

    var isActive: Bool {
        self != .off
    }

    var scheduledEndDate: Date? {
        switch self {
        case .countdown(let endDate, _):
            return endDate
        case .scheduledTime(let targetDate, _, _):
            return targetDate
        case .off, .endOfTrack, .endOfWork:
            return nil
        }
    }

    var formattedClockTime: String? {
        switch self {
        case .scheduledTime(_, let hour, let minute):
            return String(format: "%02d:%02d", hour, minute)
        default:
            return nil
        }
    }
}

enum TimeFormatterHelper {
    static func format(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "0:00" }
        let total = Int(seconds.rounded(.down))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        } else {
            return String(format: "%d:%02d", minutes, secs)
        }
    }

    static func formatRemaining(current: TimeInterval, total: TimeInterval) -> String {
        let remaining = max(0, total - current)
        return "-\(format(remaining))"
    }

    static func formatDurationSummary(_ seconds: TimeInterval) -> String {
        let totalMinutes = max(1, Int((seconds / 60.0).rounded()))
        if totalMinutes >= 60 {
            let h = totalMinutes / 60
            let m = totalMinutes % 60
            return m > 0 ? "\(h) 小時 \(m) 分鐘" : "\(h) 小時"
        }
        return "\(totalMinutes) 分鐘"
    }
}
