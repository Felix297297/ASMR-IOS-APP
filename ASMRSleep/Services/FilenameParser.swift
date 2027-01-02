import Foundation

struct ParsedTrackName {
    let number: Int?
    let title: String
    let normalizedKey: String
}

enum FilenameParser {
    // Supported media extensions
    static let losslessExtensions: Set<String> = ["flac", "wav", "aiff", "aif", "alac"]
    static let lossyAudioExtensions: Set<String> = ["mp3", "m4a", "aac", "ogg", "opus"]
    static let allAudioExtensions: Set<String> = losslessExtensions.union(lossyAudioExtensions)
    static let videoExtensions: Set<String> = ["mp4", "mov", "m4v"]
    static let timedSubtitleExtensions: Set<String> = ["vtt", "srt", "lrc"]
    static let plainScriptExtensions: Set<String> = ["txt"]
    static let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "webp", "heic"]

    /// Extract circle name from bracketed folder name such as `[社團名]`, `［社團名］`, `【社團名】`.
    static func extractBracketedCircle(from folderName: String) -> String? {
        let trimmed = folderName.trimmingCharacters(in: .whitespacesAndNewlines)
        let patterns = [
            #"^\s*[\[［【]([^\]］】]+)[\]］】]\s*$"#,
            #"^\s*[\[［【]([^\]］】]+)[\]］】]"#
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern),
               let match = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
               let range = Range(match.range(at: 1), in: trimmed) {
                let candidate = String(trimmed[range]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !candidate.isEmpty {
                    return candidate
                }
            }
        }
        return nil
    }

    /// If a work folder is named `[Circle] Work Title`, splits into `(circle, title)`.
    static func splitCircleAndWorkTitle(from folderName: String) -> (circle: String?, workTitle: String) {
        let trimmed = folderName.trimmingCharacters(in: .whitespacesAndNewlines)
        let pattern = #"^\s*[\[［【]([^\]］】]+)[\]］】]\s*(.+)$"#
        if let regex = try? NSRegularExpression(pattern: pattern),
           let match = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
           let circleRange = Range(match.range(at: 1), in: trimmed),
           let titleRange = Range(match.range(at: 2), in: trimmed) {
            let circle = String(trimmed[circleRange]).trimmingCharacters(in: .whitespacesAndNewlines)
            let title = String(trimmed[titleRange]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !circle.isEmpty && !title.isEmpty {
                return (circle, title)
            }
        }
        return (nil, trimmed)
    }

    /// Strips outer subtitle extension AND optional inner audio extension (e.g. `01-標題.wav.vtt` -> `01-標題`).
    static func stripMediaAndSubtitleExtensions(from fileName: String) -> String {
        var url = URL(fileURLWithPath: fileName)
        let ext1 = url.pathExtension.lowercased()
        if timedSubtitleExtensions.contains(ext1) || plainScriptExtensions.contains(ext1) || allAudioExtensions.contains(ext1) || videoExtensions.contains(ext1) {
            url = url.deletingPathExtension()
        }
        let ext2 = url.pathExtension.lowercased()
        if allAudioExtensions.contains(ext2) || videoExtensions.contains(ext2) {
            url = url.deletingPathExtension()
        }
        return url.lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Automatically extracts a clean human-readable title and track number from DLsite audio filenames.
    /// Iteratively strips repeated prefixes like `01_Tr 01 プロローグ...`, `Tr 02「...」`, `Track 03 - ...`, `[04] ...`.
    static func parseTrackFilename(_ fileName: String) -> ParsedTrackName {
        let stem = stripMediaAndSubtitleExtensions(from: fileName)

        // Strip optional leading RJ code like `RJ123456_` or `[RJ123456] `
        var working = stem.trimmingCharacters(in: .whitespacesAndNewlines)
        if let rjRegex = try? NSRegularExpression(pattern: #"^(?:[\[［【]?RJ\d+[\]］】]?[\s　_\-\.]+)"#, options: [.caseInsensitive]) {
            let fullRange = NSRange(working.startIndex..., in: working)
            working = rjRegex.stringByReplacingMatches(in: working, range: fullRange, withTemplate: "")
        }

        let explicitPrefixPatterns: [String] = [
            // track01_Title, Track 01 - Title, Tr_01_Title, Tr 01 プロローグ, Tr ex01 超スロー..., Tr_EX01_...,
            // EX01 ..., Bonus01 ..., Omake01 ..., SP01 ..., ch01..., #01...
            #"^(?:(?:track|tr|chapter|chap|ch|part|disc|ep|no|#|ｔｒａｃｋ|ｔｒ|ｃｈ)[\s　._\-]*(?:(?:ex|extra|bonus|omake|sp|special|ｅｘ|ｓｐ)[\s　._\-]*)?|(?:ex|extra|bonus|omake|sp|special|ｅｘ|ｓｐ)[\s　._\-]*)([0-9０-９]{1,3})\s*(?:[_\-\.\s　：:、]+|(?=[「『【［\[（\(]|[^\x00-\x7F]))(.+)$"#,
            // [01] Title, 【01】Title, (01) Title, [Tr 01] Title, 【Tr_ex01】Title, [EX01] Title
            #"^[\[［【\(（]\s*(?:(?:track|tr|ch|ｔｒ)[\s　._\-]*)?(?:(?:ex|extra|bonus|omake|sp|ｅｘ)[\s　._\-]*)?([0-9０-９]{1,3})\s*[\]］】\)）]\s*[_\-\.\s　：:、]*(.+)$"#
        ]
        let bareNumberPatterns: [String] = [
            // 01_Title, 01. Title, 01-Title, 01 Title
            #"^([0-9０-９]{1,3})\s*[_\-\.\s　：:、]+(.+)$"#,
            // 01Title (when digits immediately precede CJK or bracket characters)
            #"^([0-9０-９]{1,3})([^\d０-９\s_\-\.].+)$"#
        ]

        var detectedNumber: Int? = nil
        var strippedAny = false

        // Pass 0 allows bare leading numbers (`01_...`) or explicit labels (`Tr_01_...`, `Tr 01 ...`).
        // Subsequent passes ONLY peel explicit labels (`Tr_01`, `Tr 01`, `[01]`) so real titles like `2人きりの...` are never mangled!
        for pass in 0..<3 {
            let activePatterns = (pass == 0) ? (explicitPrefixPatterns + bareNumberPatterns) : explicitPrefixPatterns
            var matchedThisPass = false
            for pattern in activePatterns {
                if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
                   let match = regex.firstMatch(in: working, range: NSRange(working.startIndex..., in: working)),
                   let numRange = Range(match.range(at: 1), in: working),
                   let titleRange = Range(match.range(at: 2), in: working) {
                    let candidateTitle = cleanTitleText(String(working[titleRange]))
                    if !candidateTitle.isEmpty {
                        if detectedNumber == nil {
                            let asciiDigits = String(working[numRange]).applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? String(working[numRange])
                            detectedNumber = Int(asciiDigits)
                        }
                        working = candidateTitle
                        strippedAny = true
                        matchedThisPass = true
                        break
                    }
                }
            }
            if !matchedThisPass {
                break
            }
        }

        if strippedAny {
            return ParsedTrackName(
                number: detectedNumber,
                title: working,
                normalizedKey: normalizeForMatching(working)
            )
        }

        // Handle bare numbered files like `track01.mp3`, `Tr ex01.mp3`, or `chapter01.mp4`
        if let bareRegex = try? NSRegularExpression(pattern: #"^(?:(?:track|tr|chapter|chap|ch|part)[\s._\-]*)?(?:(?:ex|extra|bonus|omake|sp)[\s._\-]*)?\.?\s*(\d{1,3})$"#, options: [.caseInsensitive]),
           let match = bareRegex.firstMatch(in: working, range: NSRange(working.startIndex..., in: working)),
           let numRange = Range(match.range(at: 1), in: working),
           let num = Int(working[numRange]) {
            let fallbackTitle = String(format: "Track %02d", num)
            return ParsedTrackName(number: num, title: fallbackTitle, normalizedKey: normalizeForMatching(working))
        }

        let cleaned = cleanTitleText(working)
        let finalTitle = cleaned.isEmpty ? stem : cleaned
        return ParsedTrackName(
            number: extractLeadingOrEmbeddedNumber(from: working),
            title: finalTitle,
            normalizedKey: normalizeForMatching(finalTitle)
        )
    }

    static func cleanTitleText(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "_-.")))
        if text.contains("_") && !text.contains(" ") {
            text = text.replacingOccurrences(of: "_", with: " ")
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func extractLeadingOrEmbeddedNumber(from text: String) -> Int? {
        let pattern = #"(?:track|tr|chapter|chap|ch|part|ep|no)?\s*(\d{1,3})"#
        if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
           let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
           let numRange = Range(match.range(at: 1), in: text) {
            return Int(text[numRange])
        }
        return nil
    }

    /// Parses subtitle video filenames like `chapter01.mp4`, `chapter01_Japanese.mp4`, `預告下期節目雙重日文.mp4`.
    static func parseVideoInfo(fileName: String) -> (number: Int?, displayLabel: String, variantKey: String, normalizedStem: String) {
        let stem = URL(fileURLWithPath: fileName).deletingPathExtension().lastPathComponent
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = stem.lowercased()

        var parsedNum: Int? = nil
        let numPattern = #"(?:chapter|chap|ch|track|tr|ep|part)?\s*0*(\d{1,3})(?!\d)"#
        if let regex = try? NSRegularExpression(pattern: numPattern, options: [.caseInsensitive]),
           let match = regex.firstMatch(in: stem, range: NSRange(stem.startIndex..., in: stem)),
           let r = Range(match.range(at: 1), in: stem) {
            parsedNum = Int(stem[r])
        }

        let variantKey: String
        let tagSuffix: String?
        if lower.contains("雙重") || lower.contains("双重") || lower.contains("dual") || lower.contains("bilingual") || lower.contains("中日") {
            variantKey = "dual"
            tagSuffix = "雙語字幕"
        } else if lower.contains("japanese") || lower.contains("_jp") || lower.contains("jpn") || lower.contains("日文") || lower.contains("日本語") {
            variantKey = "japanese"
            tagSuffix = "日文字幕"
        } else if lower.contains("chinese") || lower.contains("cht") || lower.contains("chs") || lower.contains("_cn") || lower.contains("_tw") || lower.contains("中文") || lower.contains("繁體") || lower.contains("簡體") {
            variantKey = "chinese"
            tagSuffix = "中文字幕"
        } else if lower.contains("english") || lower.contains("_en") || lower.contains("英文") {
            variantKey = "english"
            tagSuffix = "英文字幕"
        } else {
            variantKey = "default"
            tagSuffix = nil
        }

        let displayLabel: String
        if let tag = tagSuffix {
            displayLabel = "\(stem) (\(tag))"
        } else {
            displayLabel = stem
        }

        return (parsedNum, displayLabel, variantKey, normalizeForMatching(stem))
    }

    static func normalizeForMatching(_ text: String) -> String {
        var s = text.lowercased()
        let stripTokens = [
            "雙重日文", "双重日文", "雙語", "双语", "日文", "日本語", "中文", "繁體", "簡體",
            "japanese", "chinese", "english", "bilingual", "dual", "sub", "subtitle",
            "_jp", "_cn", "_tw", "_en", "jpn", "cht", "chs", "nose", "no_se", "secut"
        ]
        for token in stripTokens {
            s = s.replacingOccurrences(of: token, with: "")
        }
        let allowed = CharacterSet.alphanumerics
        return s.unicodeScalars.filter { allowed.contains($0) }.map(String.init).joined()
    }

    static func isIgnoredInfoTextFile(_ fileName: String) -> Bool {
        let lower = fileName.lowercased()
        let ignored = [
            "readme", "read_me", "credit", "license",
            "お読みください", "はじめにお読みください", "はじめに",
            "おまけについて", "について", "クレジット", "プロフィール",
            "關於附錄", "关于附录", "說明", "说明", "注意事項", "注意事项"
        ]
        return ignored.contains(where: { lower.contains($0) })
    }

    /// Classifies a Level-3 or nested folder inside a DLsite/Kikoeru work folder.
    enum SubfolderCategory {
        case mp3
        case flac
        case seCut
        case video
        case script
        case bonus
        case image
        case other
    }

    static func classifySubfolder(name: String) -> SubfolderCategory {
        let lower = name.lowercased()

        // Video / Subtitle video folders
        let videoKeywords = ["字幕視頻", "字幕视频", "視頻", "视频", "動画", "video", "movie", "mp4", "映像"]
        if videoKeywords.contains(where: { lower.contains($0) }) {
            return .video
        }

        // Script / 台本 / Translation subtitle folders (e.g. `大家一起來翻譯_台本`, `台本`, `脚本`, `字幕`)
        let scriptKeywords = ["台本", "脚本", "翻譯", "翻译", "script", "subtitle", "lrc", "vtt", "srt", "字幕"]
        if scriptKeywords.contains(where: { lower.contains($0) }) {
            return .script
        }

        // SEcut / noSE folders (e.g. `03_SEcut`, `noSE`, `SEなし`, `効果音なし`, `SEカット`)
        let seCutKeywords = [
            "secut", "se_cut", "se-cut", "se cut", "seカット",
            "nose", "no_se", "no-se", "no se", "seなし", "se無し", "無se", "无se",
            "効果音なし", "效果音なし", "効果音カット", "效果音cut", "無效果音", "无效果音"
        ]
        if seCutKeywords.contains(where: { lower.contains($0) }) || (lower.contains("cut") && (lower.contains("se") || lower.contains("効果") || lower.contains("效果"))) {
            return .seCut
        }

        // FLAC / WAV / Lossless folders
        let flacKeywords = ["flac", "wav", "alac", "lossless", "無損", "无损", "ロスレス", "ハイレゾ", "高音質"]
        if flacKeywords.contains(where: { lower.contains($0) }) {
            return .flac
        }

        // MP3 folders
        let mp3Keywords = ["mp3", "m4a", "aac", "ogg"]
        if mp3Keywords.contains(where: { lower.contains($0) }) {
            return .mp3
        }

        // Bonus / Appendix folders (e.g. `特典`, `おまけ`, `附錄`, `附录`, `bonus`, `extra`)
        let bonusKeywords = ["特典", "おまけ", "附錄", "附录", "bonus", "extra"]
        if bonusKeywords.contains(where: { lower.contains($0) }) {
            return .bonus
        }

        // Image / cover folders
        let imageKeywords = ["cover", "image", "img", "画像", "圖片", "图片", "イラスト", "ジャケット", "jacket"]
        if imageKeywords.contains(where: { lower.contains($0) }) {
            return .image
        }

        return .other
    }

    /// Formats a bonus/appendix folder name into a clean Apple Music section header (e.g. "05_特典" -> "特典", "附錄" -> "附錄").
    static func cleanBonusSectionTitle(from folderName: String) -> String {
        let trimmed = folderName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "附錄" }
        if let range = trimmed.range(of: #"^\d+[\s._\-]+"#, options: .regularExpression) {
            let rest = String(trimmed[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !rest.isEmpty {
                return rest
            }
        }
        return trimmed
    }
}
