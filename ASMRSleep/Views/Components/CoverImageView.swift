import SwiftUI
import UIKit
import ImageIO

final class CoverThumbnailCache {
    static let shared = CoverThumbnailCache()
    private let cache = NSCache<NSString, UIImage>()

    private init() {
        cache.countLimit = 180
    }

    func image(for key: String) -> UIImage? {
        cache.object(forKey: key as NSString)
    }

    func store(_ image: UIImage, for key: String) {
        cache.setObject(image, forKey: key as NSString)
    }
}

struct CoverImageView: View {
    let url: URL?
    var cornerRadius: CGFloat = 12
    var aspectRatio: CGFloat = 4.0 / 3.0
    var maxPixelSize: CGFloat = 720

    @State private var loadedImage: UIImage?

    var body: some View {
        Color.clear
            .aspectRatio(aspectRatio, contentMode: .fit)
            .overlay {
                if let uiImage = loadedImage {
                    Image(uiImage: uiImage)
                        .resizable()
                        .scaledToFill()
                } else {
                    LinearGradient(
                        colors: [
                            Color(red: 0.20, green: 0.21, blue: 0.28),
                            Color(red: 0.12, green: 0.13, blue: 0.18)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                    .overlay {
                        Image(systemName: "headphones")
                            .font(.system(size: 28, weight: .light))
                            .foregroundStyle(.white.opacity(0.45))
                    }
                }
            }
            .clipped()
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .task(id: url?.absoluteString ?? "none") {
                await loadImage()
            }
    }

    private func loadImage() async {
        guard let url else {
            loadedImage = nil
            return
        }

        let cacheKey = "\(url.absoluteString)#\(Int(maxPixelSize))"
        if let cached = CoverThumbnailCache.shared.image(for: cacheKey) {
            loadedImage = cached
            return
        }

        let localURL: URL
        if url.isRemoteASMRURL {
            if let syncCached = RemoteMediaCache.cachedCoverFileURLSync(for: url) {
                localURL = syncCached
            } else if let fetched = await RemoteMediaCache.shared.resolveCoverFileURL(for: url) {
                localURL = fetched
            } else {
                return
            }
        } else {
            localURL = url
        }

        let targetPixels = maxPixelSize
        let decoded: UIImage? = await Task.detached(priority: .userInitiated) {
            Self.downsample(url: localURL, maxDimension: targetPixels)
        }.value

        if let decoded {
            CoverThumbnailCache.shared.store(decoded, for: cacheKey)
            loadedImage = decoded
        }
    }

    private static func downsample(url: URL, maxDimension: CGFloat) -> UIImage? {
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions as CFDictionary) else {
            return UIImage(contentsOfFile: url.path)
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxDimension
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return UIImage(contentsOfFile: url.path)
        }
        return UIImage(cgImage: cgImage)
    }
}
