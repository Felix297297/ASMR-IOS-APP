import SwiftUI
import UIKit

struct ArtworkPalette: Equatable {
    let top: Color
    let middle: Color
    let bottom: Color

    static let fallback = ArtworkPalette(
        top: Color(red: 0.22, green: 0.20, blue: 0.28),
        middle: Color(red: 0.16, green: 0.15, blue: 0.22),
        bottom: Color(red: 0.11, green: 0.10, blue: 0.16)
    )
}

final class ArtworkColorCache {
    static let shared = ArtworkColorCache()
    private var cache: [String: ArtworkPalette] = [:]
    private let lock = NSLock()

    func palette(for url: URL?) -> ArtworkPalette {
        guard let url else {
            return .fallback
        }

        // For remote cover URLs, only read if already cached locally; never cache `.fallback` permanently!
        let localURL: URL
        if url.isRemoteASMRURL {
            guard let cached = RemoteMediaCache.cachedCoverFileURLSync(for: url) else {
                return .fallback
            }
            localURL = cached
        } else {
            localURL = url
        }

        let cacheKey = localURL.path
        lock.lock()
        if let existing = cache[cacheKey] {
            lock.unlock()
            return existing
        }
        lock.unlock()

        let extracted = Self.extractPalette(from: localURL) ?? .fallback
        lock.lock()
        cache[cacheKey] = extracted
        lock.unlock()
        return extracted
    }

    /// Asynchronously fetches a remote cover image if needed and extracts its Apple Music palette.
    func paletteAsync(for url: URL?) async -> ArtworkPalette {
        guard let url else { return .fallback }
        if !url.isRemoteASMRURL {
            return palette(for: url)
        }
        if let cached = RemoteMediaCache.cachedCoverFileURLSync(for: url) {
            return palette(for: cached)
        }
        guard let localURL = await RemoteMediaCache.shared.resolveCoverFileURL(for: url) else {
            return .fallback
        }
        return palette(for: localURL)
    }

    func dominantColor(for url: URL?) -> Color {
        palette(for: url).top
    }

    /// Extracts an Apple Music-style cohesive ambient color palette by bucketing hues
    /// so colorful covers produce rich, true-to-cover backgrounds (never muddy gray).
    private static func extractPalette(from url: URL) -> ArtworkPalette? {
        guard let image = UIImage(contentsOfFile: url.path),
              let cgImage = image.cgImage else {
            return nil
        }

        let width = 32
        let height = 24
        let bytesPerPixel = 4
        let bytesPerRow = bytesPerPixel * width
        var rawData = [UInt8](repeating: 0, count: width * height * bytesPerPixel)

        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: &rawData,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return nil
        }

        context.interpolationQuality = .medium
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        // 12 hue buckets (30 degrees each) + 1 neutral bucket
        struct Bucket {
            var rSum: Double = 0
            var gSum: Double = 0
            var bSum: Double = 0
            var weight: Double = 0
        }

        var buckets = [Bucket](repeating: Bucket(), count: 13)
        var overallR: Double = 0
        var overallG: Double = 0
        var overallB: Double = 0
        var overallW: Double = 0

        for i in stride(from: 0, to: rawData.count, by: 4) {
            let r = Double(rawData[i]) / 255.0
            let g = Double(rawData[i + 1]) / 255.0
            let b = Double(rawData[i + 2]) / 255.0

            var h: CGFloat = 0
            var s: CGFloat = 0
            var v: CGFloat = 0
            var a: CGFloat = 1
            UIColor(red: r, green: g, blue: b, alpha: 1.0)
                .getHue(&h, saturation: &s, brightness: &v, alpha: &a)

            let sat = Double(s)
            let val = Double(v)

            // Skip near-pure white text backgrounds and pure black letterboxing
            if (val > 0.94 && sat < 0.12) || val < 0.06 {
                continue
            }

            // Favor mid-tone chromatic regions (like Apple Music album backdrop sampling)
            let brightnessScore = 1.0 - abs(val - 0.55) * 0.7
            let chromaScore = 0.25 + sat * 2.2
            let w = max(0.05, brightnessScore * chromaScore)

            let bucketIndex: Int
            if sat < 0.14 {
                bucketIndex = 12
            } else {
                bucketIndex = min(11, max(0, Int(Double(h) * 12.0)))
            }

            buckets[bucketIndex].rSum += r * w
            buckets[bucketIndex].gSum += g * w
            buckets[bucketIndex].bSum += b * w
            buckets[bucketIndex].weight += w

            overallR += r * w
            overallG += g * w
            overallB += b * w
            overallW += w
        }

        // Pick strongest chromatic bucket if available, else overall average
        let chromaticBuckets = buckets[0..<12]
        let bestBucket: Bucket
        if let strongest = chromaticBuckets.max(by: { $0.weight < $1.weight }), strongest.weight > 1.5 {
            bestBucket = strongest
        } else if overallW > 0 {
            bestBucket = Bucket(rSum: overallR, gSum: overallG, bSum: overallB, weight: overallW)
        } else {
            return nil
        }

        let baseR = bestBucket.rSum / bestBucket.weight
        let baseG = bestBucket.gSum / bestBucket.weight
        let baseB = bestBucket.bSum / bestBucket.weight

        var h: CGFloat = 0
        var s: CGFloat = 0
        var v: CGFloat = 0
        var a: CGFloat = 1
        UIColor(red: baseR, green: baseG, blue: baseB, alpha: 1.0)
            .getHue(&h, saturation: &s, brightness: &v, alpha: &a)

        // Apple Music-style rich dark backdrop tuning: vivid enough to clearly match the cover,
        // yet comfortably dark so white typography and buttons pop crisply.
        let hue = Double(h)
        let satTop = min(max(Double(s) * 0.88, 0.22), 0.68)
        let briTop = min(max(Double(v) * 0.62, 0.26), 0.44)

        let satMid = min(max(satTop * 0.95, 0.20), 0.64)
        let briMid = max(briTop * 0.78, 0.19)

        let satBot = min(max(satTop * 0.90, 0.18), 0.58)
        let briBot = max(briTop * 0.56, 0.13)

        return ArtworkPalette(
            top: Color(hue: hue, saturation: satTop, brightness: briTop),
            middle: Color(hue: hue, saturation: satMid, brightness: briMid),
            bottom: Color(hue: hue, saturation: satBot, brightness: briBot)
        )
    }
}
