import SwiftUI
import UIKit

final class ArtworkColorCache {
    static let shared = ArtworkColorCache()
    private var cache: [String: Color] = [:]
    private let lock = NSLock()

    func dominantColor(for url: URL?) -> Color {
        guard let url else {
            return Color(red: 0.16, green: 0.15, blue: 0.22)
        }
        lock.lock()
        if let existing = cache[url.path] {
            lock.unlock()
            return existing
        }
        lock.unlock()

        let extracted = Self.extractColor(from: url) ?? Color(red: 0.16, green: 0.15, blue: 0.22)
        lock.lock()
        cache[url.path] = extracted
        lock.unlock()
        return extracted
    }

    private static func extractColor(from url: URL) -> Color? {
        guard let image = UIImage(contentsOfFile: url.path),
              let cgImage = image.cgImage else {
            return nil
        }

        // Downsample to 16x16 to compute a pleasant ambient average color quickly
        let width = 16
        let height = 16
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

        context.interpolationQuality = .low
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        var rSum: Double = 0
        var gSum: Double = 0
        var bSum: Double = 0
        var weightSum: Double = 0

        for i in stride(from: 0, to: rawData.count, by: 4) {
            let r = Double(rawData[i]) / 255.0
            let g = Double(rawData[i + 1]) / 255.0
            let b = Double(rawData[i + 2]) / 255.0

            let maxC = max(r, max(g, b))
            let minC = min(r, min(g, b))
            let saturation = maxC > 0 ? (maxC - minC) / maxC : 0
            // Weight more vibrant colors slightly higher for nicer Apple Music-like tinting
            let weight = 0.4 + saturation * 1.4

            rSum += r * weight
            gSum += g * weight
            bSum += b * weight
            weightSum += weight
        }

        guard weightSum > 0 else { return nil }
        let avgR = rSum / weightSum
        let avgG = gSum / weightSum
        let avgB = bSum / weightSum

        // Tone down extreme brightness so white text stays crisp and sleep-friendly
        var h: CGFloat = 0
        var s: CGFloat = 0
        var v: CGFloat = 0
        var a: CGFloat = 1
        UIColor(red: avgR, green: avgG, blue: avgB, alpha: 1.0)
            .getHue(&h, saturation: &s, brightness: &v, alpha: &a)

        let tunedS = min(max(s * 0.85, 0.18), 0.65)
        let tunedV = min(max(v * 0.52, 0.16), 0.42)
        return Color(hue: Double(h), saturation: Double(tunedS), brightness: Double(tunedV))
    }
}
