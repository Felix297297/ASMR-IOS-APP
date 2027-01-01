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

    // MARK: - Encoding Detection (UTF-8 / UTF-16 / Shift-JIS / Big5 / GB18030)

    private static func readTextAutoEncoding(url: URL) -> String? {
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }

        // 1. UTF-8 (most common for .vtt and modern DLsite scripts)
        if let utf8 = String(data: data, encoding: .utf8) {
            return utf8.replacingOccurrences(of: "\u{FEFF}", with: "")
        }

        // 2. UTF-16
        if let utf16 = String(data: data, encoding: .utf16) {
            return utf16.replacingOccurrences(of: "\u{FEFF}", with: "")
        }

        // 3. Shift-JIS (classic Japanese DLsite .txt scripts)
        if let sjis = String(data: data, encoding: .shiftJIS) {
            return sjis
        }

        // 4. Big5 (Traditional Chinese)
        let big5Enc = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.big5.rawValue))
        if let big5 = String(data: data, encoding: String.Encoding(rawValue: big5Enc)) {
            return big5
        }

        // 5. GB18030 (Simplified Chinese)
        let gbEnc = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
        if let gb = String(data: data, encoding: String.Encoding(rawValue: gbEnc)) {
            return gb
        }

        return String(decoding: data, as: UTF8.self)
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
