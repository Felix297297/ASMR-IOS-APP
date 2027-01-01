import Foundation

enum SubtitleContent {
    case timed([SubtitleCue])
    case plainText(String)
}

enum SubtitleParser {
    static func load(from item: SubtitleItem) -> SubtitleContent {
        load(fromURL: item.url)
    }

    static func load(fromURL url: URL) -> SubtitleContent {
        guard let rawText = readTextAutoEncoding(url: url) else {
            return .plainText("無法讀取字幕／台本檔案。")
        }

        let ext = url.pathExtension.lowercased()
        switch ext {
        case "vtt", "srt":
            let cues = parseVTTorSRT(rawText)
            if !cues.isEmpty {
                return .timed(cues)
            }
            return .plainText(rawText)

        case "lrc":
            let cues = parseLRC(rawText)
            if !cues.isEmpty {
                return .timed(cues)
            }
            return .plainText(rawText)

        default:
            // Try timed parse if someone saved LRC/VTT content in a .txt file
            if rawText.contains("-->") {
                let cues = parseVTTorSRT(rawText)
                if !cues.isEmpty {
                    return .timed(cues)
                }
            }
            return .plainText(rawText)
        }
    }

    /// Finds the active cue index at `time` using fast binary search.
    static func activeCueIndex(in cues: [SubtitleCue], at time: TimeInterval) -> Int? {
        guard !cues.isEmpty else { return nil }
        var low = 0
        var high = cues.count - 1
        var candidate: Int?

        while low <= high {
            let mid = (low + high) / 2
            if cues[mid].startTime <= time {
                candidate = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }

        guard let idx = candidate else { return nil }
        // Keep showing the cue if within its endTime, or keep showing briefly until next cue
        if cues[idx].endTime <= cues[idx].startTime || time <= cues[idx].endTime + 0.5 {
            return idx
        }
        return idx
    }

    // MARK: - Encoding Detection (BOM -> UTF-8 -> NUL-verified UTF-16 -> CP932/Shift-JIS -> Big5 -> GB18030 -> EUC-JP)

    private static func readTextAutoEncoding(url: URL) -> String? {
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
        return decodeTextData(data)
    }

    static func decodeTextData(_ data: Data) -> String {
        let bytes = [UInt8](data)

        // 1. Explicit BOM checks first (unambiguous)
        if bytes.count >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF {
            if let s = String(data: data.dropFirst(3), encoding: .utf8) {
                return s
            }
        }
        if bytes.count >= 2 && bytes[0] == 0xFF && bytes[1] == 0xFE {
            if let s = String(data: data.dropFirst(2), encoding: .utf16LittleEndian) {
                return s
            }
        }
        if bytes.count >= 2 && bytes[0] == 0xFE && bytes[1] == 0xFF {
            if let s = String(data: data.dropFirst(2), encoding: .utf16BigEndian) {
                return s
            }
        }

        // 2. Strict UTF-8 (handles modern scripts & .vtt cleanly; rejects Shift-JIS / Big5 / GBK)
        if let utf8 = String(data: data, encoding: .utf8) {
            return utf8.replacingOccurrences(of: "\u{FEFF}", with: "")
        }

        // 3. BOM-less UTF-16 ONLY when significant NUL (0x00) bytes appear in even or odd lanes!
        //    Prevents String(data:encoding:.utf16) from mis-decoding even-length Shift-JIS Japanese files as UTF-16BE mojibake!
        if bytes.count >= 4 && bytes.count % 2 == 0 {
            let samplePairs = min(bytes.count / 2, 512)
            var evenNuls = 0
            var oddNuls = 0
            for i in 0..<samplePairs {
                if bytes[i * 2] == 0 { evenNuls += 1 }
                if bytes[i * 2 + 1] == 0 { oddNuls += 1 }
            }
            if oddNuls > samplePairs / 8 && oddNuls > evenNuls * 3 {
                if let le = String(data: data, encoding: .utf16LittleEndian) {
                    return le.replacingOccurrences(of: "\u{FEFF}", with: "")
                }
            }
            if evenNuls > samplePairs / 8 && evenNuls > oddNuls * 3 {
                if let be = String(data: data, encoding: .utf16BigEndian) {
                    return be.replacingOccurrences(of: "\u{FEFF}", with: "")
                }
            }
        }

        // 4. Score legacy CJK encodings (Windows Japanese CP932 / Shift-JIS, Big5, GB18030, EUC-JP)
        //    kCFStringEncodingDOSJapanese (0x0420) = Windows CP932 (superset of Shift-JIS used by DLsite .txt files)
        let cp932Enc = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(0x0420)))
        let big5Enc = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.big5.rawValue)))
        let gbEnc = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))

        let candidates: [(encoding: String.Encoding, priorityBonus: Int)] = [
            (cp932Enc, 4),
            (.shiftJIS, 3),
            (big5Enc, 1),
            (gbEnc, 1),
            (.japaneseEUC, 0)
        ]

        var bestString: String?
        var bestScore = Int.min

        for candidate in candidates {
            guard let decoded = String(data: data, encoding: candidate.encoding) else { continue }
            let score = naturalCJKScore(decoded) + candidate.priorityBonus
            if score > bestScore {
                bestScore = score
                bestString = decoded
            }
        }

        if let bestString {
            return bestString
        }

        return String(decoding: data, as: UTF8.self)
    }

    private static func naturalCJKScore(_ text: String) -> Int {
        var score = 0
        var kanaCount = 0
        var sampleCount = 0
        for scalar in text.unicodeScalars {
            sampleCount += 1
            if sampleCount > 2000 { break }
            let v = scalar.value
            if v == 0xFFFD {
                score -= 20
            } else if v < 0x20 && v != 0x09 && v != 0x0A && v != 0x0D {
                score -= 10
            } else if (0x3040...0x309F).contains(v) || (0x30A0...0x30FF).contains(v) {
                kanaCount += 1
                score += 6
            } else if (0xFF61...0xFF9F).contains(v) {
                score -= 3
            } else if (0x3000...0x303F).contains(v) || (0xFF01...0xFF60).contains(v) {
                score += 3
            } else if (0x4E00...0x9FFF).contains(v) {
                score += 2
            } else if (0x20...0x7E).contains(v) || v == 0x0A || v == 0x0D || v == 0x09 {
                score += 1
            } else if (0xE000...0xF8FF).contains(v) {
                score -= 8
            }
        }
        if kanaCount >= 3 {
            score += 40
        }
        return score
    }

    // MARK: - WebVTT & SRT Parser

    private static func parseVTTorSRT(_ raw: String) -> [SubtitleCue] {
        let normalized = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        let blocks = normalized.components(separatedBy: "\n\n")
        var cues: [SubtitleCue] = []
        var nextID = 0

        for block in blocks {
            let lines = block
                .components(separatedBy: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }

            guard !lines.isEmpty else { continue }
            if lines[0].uppercased().hasPrefix("WEBVTT") || lines[0].uppercased().hasPrefix("NOTE") {
                continue
            }

            guard let timeLineIndex = lines.firstIndex(where: { $0.contains("-->") }) else {
                continue
            }

            let timeLine = lines[timeLineIndex]
            let parts = timeLine.components(separatedBy: "-->")
            guard parts.count >= 2 else { continue }

            let startRaw = parts[0].trimmingCharacters(in: .whitespaces)
            // Strip optional WebVTT positioning settings after the end timestamp (e.g. `align:start`)
            let endRaw = parts[1]
                .trimmingCharacters(in: .whitespaces)
                .components(separatedBy: .whitespaces)
                .first ?? ""

            guard let start = parseTimestamp(startRaw),
                  let end = parseTimestamp(endRaw) else {
                continue
            }

            let textLines = lines[(timeLineIndex + 1)...]
            let rawBody = textLines.joined(separator: "\n")
            let cleaned = stripSubtitleMarkup(rawBody)
            guard !cleaned.isEmpty else { continue }

            cues.append(SubtitleCue(id: nextID, startTime: start, endTime: max(end, start), text: cleaned))
            nextID += 1
        }

        return cues.sorted { $0.startTime < $1.startTime }
    }

    private static func parseTimestamp(_ text: String) -> TimeInterval? {
        let cleaned = text.replacingOccurrences(of: ",", with: ".")
        let comps = cleaned.components(separatedBy: ":")
        if comps.count == 3 {
            guard let h = Double(comps[0]),
                  let m = Double(comps[1]),
                  let s = Double(comps[2]) else { return nil }
            return h * 3600 + m * 60 + s
        } else if comps.count == 2 {
            guard let m = Double(comps[0]),
                  let s = Double(comps[1]) else { return nil }
            return m * 60 + s
        }
        return nil
    }

    private static func stripSubtitleMarkup(_ text: String) -> String {
        // Strip basic VTT/SRT HTML tags like <i>, <b>, <c.color>, {\an8}
        var result = text
        if let htmlRegex = try? NSRegularExpression(pattern: #"<[^>]+>"#) {
            let range = NSRange(result.startIndex..., in: result)
            result = htmlRegex.stringByReplacingMatches(in: result, range: range, withTemplate: "")
        }
        if let assRegex = try? NSRegularExpression(pattern: #"\{\\[^}]+\}"#) {
            let range = NSRange(result.startIndex..., in: result)
            result = assRegex.stringByReplacingMatches(in: result, range: range, withTemplate: "")
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - LRC Parser

    private static func parseLRC(_ raw: String) -> [SubtitleCue] {
        let lines = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")

        guard let tagRegex = try? NSRegularExpression(pattern: #"\[(\d{1,3}):(\d{2}(?:[.,]\d{1,3})?)\]"#) else {
            return []
        }

        var entries: [(TimeInterval, String)] = []

        for line in lines {
            let nsLine = line as NSString
            let matches = tagRegex.matches(in: line, range: NSRange(location: 0, length: nsLine.length))
            guard !matches.isEmpty else { continue }

            let textOnly = tagRegex.stringByReplacingMatches(
                in: line,
                range: NSRange(location: 0, length: nsLine.length),
                withTemplate: ""
            ).trimmingCharacters(in: .whitespacesAndNewlines)

            guard !textOnly.isEmpty else { continue }

            for match in matches {
                let minStr = nsLine.substring(with: match.range(at: 1))
                let secStr = nsLine.substring(with: match.range(at: 2)).replacingOccurrences(of: ",", with: ".")
                if let m = Double(minStr), let s = Double(secStr) {
                    entries.append((m * 60.0 + s, textOnly))
                }
            }
        }

        entries.sort { $0.0 < $1.0 }
        var cues: [SubtitleCue] = []
        for i in 0..<entries.count {
            let start = entries[i].0
            let end = (i + 1 < entries.count) ? entries[i + 1].0 : (start + 8.0)
            cues.append(SubtitleCue(id: i, startTime: start, endTime: max(end, start + 0.5), text: entries[i].1))
        }
        return cues
    }
}
