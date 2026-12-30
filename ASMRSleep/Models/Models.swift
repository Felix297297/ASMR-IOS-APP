import Foundation
import SwiftUI

enum AppThemeMode: String, CaseIterable, Codable {
    case dark
    case light

    var colorScheme: ColorScheme {
        switch self {
        case .dark: return .dark
        case .light: return .light
        }
    }

    var iconName: String {
        switch self {
        case .dark: return "moon.fill"
        case .light: return "sun.max.fill"
        }
    }

    var label: String {
        switch self {
        case .dark: return "黑夜"
        case .light: return "白天"
        }
    }
}

enum HomeTab: String, CaseIterable, Identifiable {
    case works = "作品"
    case circles = "社團"

    var id: String { rawValue }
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
        case .flac: return "FLAC"
        case .mp3: return "MP3"
        case .seCutFlac: return "SE·FLAC"
        case .seCutMp3: return "SE·MP3"
        case .seCut: return "SEcut"
        }
    }

    var displayName: String {
        switch self {
        case .flac: return "FLAC 無損音質"
        case .mp3: return "MP3 標準音質"
        case .seCutFlac: return "SEcut (FLAC 無損)"
        case .seCutMp3: return "SEcut (MP3)"
        case .seCut: return "SEcut (無效果音)"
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

struct VideoVariant: Identifiable, Hashable, Codable {
    let id: String
    let url: URL
    let fileName: String
    let displayLabel: String
    let variantKey: String
    let duration: TimeInterval

    init(url: URL, displayLabel: String, variantKey: String, duration: TimeInterval) {
        self.id = url.path
        self.url = url
        self.fileName = url.lastPathComponent
        self.displayLabel = displayLabel
        self.variantKey = variantKey
        self.duration = duration
    }
}

struct TrackItem: Identifiable, Hashable {
    let id: String
    let orderIndex: Int          // 1-based display index inside the work
    let parsedNumber: Int?       // Number parsed from filename (e.g., 0 for track00, 1 for track01)
    let title: String            // Clean human-readable title extracted from filename
    let duration: TimeInterval
    let audioURLs: [AudioSourceType: URL]
    let videoVariants: [VideoVariant]

    var availableAudioSources: [AudioSourceType] {
        audioURLs.keys.sorted { $0.sortOrder < $1.sortOrder }
    }

    var hasVideo: Bool {
        !videoVariants.isEmpty
    }

    func resolvedAudio(preferred: AudioSourceType) -> (source: AudioSourceType, url: URL)? {
        if let url = audioURLs[preferred] {
            return (preferred, url)
        }
        // Fallback priority: FLAC -> MP3 -> SEcut variants
        let fallbackOrder: [AudioSourceType] = [.flac, .mp3, .seCutFlac, .seCutMp3, .seCut]
        for source in fallbackOrder {
            if let url = audioURLs[source] {
                return (source, url)
            }
        }
        return nil
    }
}

struct WorkItem: Identifiable, Hashable {
    let id: String
    let title: String
    let circleName: String
    let folderURL: URL
    let rootBookmarkID: UUID?
    let coverImageURL: URL?
    let dateAdded: Date
    let tracks: [TrackItem]
    let allVideos: [VideoVariant]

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

    var totalDuration: TimeInterval {
        tracks.reduce(0) { $0 + $1.duration }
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

struct ImportedFolderBookmark: Identifiable, Codable, Hashable {
    let id: UUID
    let displayName: String
    let bookmarkData: Data
    let dateAdded: Date
}

enum SleepTimerMode: Equatable, Hashable {
    case off
    case countdown(endDate: Date, totalMinutes: Int)
    case endOfTrack
    case endOfWork

    var isActive: Bool {
        self != .off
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
