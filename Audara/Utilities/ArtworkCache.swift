//
//  ArtworkCache.swift
//  Audara
//
//  NSCache-backed image + accent color cache for scroll performance.
//  Prevents repeated UIImage(data:) decoding and CIFilter computation
//  on every SwiftUI render pass.
//
//  Threading model:
//  - NSCache is thread-safe for concurrent reads/writes.
//  - Synchronous accessors (image/accentColor) are safe to call from any thread.
//  - imageAndAccentColor(for:data:) runs decode + CIFilter on a background thread
//    so the main thread is never blocked during first-play startup.
//

import UIKit
import SwiftUI
import CoreImage

final class ArtworkCache {
    static let shared = ArtworkCache()

    private let imageCache = NSCache<NSString, UIImage>()
    private let colorCache = NSCache<NSString, ColorWrapper>()
    private let uiColorCache = NSCache<NSString, UIColorWrapper>()

    init() {
        imageCache.countLimit = 100
        imageCache.totalCostLimit = 50 * 1024 * 1024 // 50 MB
        colorCache.countLimit = 200
        uiColorCache.countLimit = 200
    }

    // MARK: - Async (preferred for first-play path)

    @MainActor
    func cachedImageAndAccentColor(for key: String, fallbackAccent: Color = Color(red: 1.0, green: 69 / 255, blue: 0)) -> (UIImage?, Color)? {
        let image = imageCache.object(forKey: key as NSString)
        let color = colorCache.object(forKey: "accent_\(key)" as NSString)

        guard let resolvedColor = color?.color else {
            return nil
        }

        return (image, resolvedColor)
    }

    /// Decodes artwork and computes accent color off-main, then stores the result on the main actor.
    func prepareImageAndAccentColor(for key: String, data: Data?, fallbackAccent: Color = Color(red: 1.0, green: 69 / 255, blue: 0)) async -> (UIImage?, Color) {
        if let cached = await MainActor.run(body: { self.cachedImageAndAccentColor(for: key, fallbackAccent: fallbackAccent) }) {
            if UITimings.isActive { RemoteTelemetry.record("artwork.cache", seconds: 0, work: ["cacheHits": 1]) }
            return cached
        }

        if UITimings.isActive { RemoteTelemetry.record("artwork.cache", seconds: 0, work: ["cacheMisses": 1]) }
        let started = UITimings.now()
        let prepared = await Task.detached(priority: .userInitiated) { () -> PreparedArtwork in
            defer {
                if data != nil, UITimings.isActive {
                    UITimings.record(PerformanceOperationName.artworkDecode, since: started, budgetMs: UITimings.Budget.artworkDecode)
                }
            }
            guard let data, let image = Self.decode(data) else {
                return PreparedArtwork(image: nil, averageColor: nil, dataSize: 0)
            }
            return PreparedArtwork(
                image: image,
                averageColor: image.averageColor,
                dataSize: image.cgImage.map { $0.bytesPerRow * $0.height } ?? data.count
            )
        }.value

        return await MainActor.run {
            self.storePreparedArtwork(prepared, for: key, fallbackAccent: fallbackAccent)
        }
    }

    // MARK: - Synchronous (list scroll, Already-cached reads)

    /// Returns the cached image without decoding. Use in view bodies; pair with .task(id:) for async decode on miss.
    func cachedImageOnly(for key: String) -> UIImage? {
        imageCache.object(forKey: key as NSString)
    }

    func image(for key: String, data: Data?) -> UIImage? {
        if let cached = imageCache.object(forKey: key as NSString) {
            return cached
        }
        guard let data else { return nil }
        // A miss decodes on the caller's thread; from a view body that is the main thread.
        let started = UITimings.now()
        defer {
            if UITimings.isActive {
                UITimings.record(
                    Thread.isMainThread ? PerformanceOperationName.artworkDecodeMain : PerformanceOperationName.artworkDecode,
                    since: started,
                    budgetMs: Thread.isMainThread ? UITimings.Budget.artworkDecodeMain : UITimings.Budget.artworkDecode
                )
            }
        }
        guard let image = Self.decode(data) else { return nil }
        imageCache.setObject(image, forKey: key as NSString, cost: image.cgImage.map { $0.bytesPerRow * $0.height } ?? data.count)
        return image
    }

    /// Longest side kept for cached artwork. Larger than any place the artwork is shown (the full
    /// player is under 1,100 pixels), so nothing looks different, but a 3,000-pixel embedded
    /// cover no longer costs 36 MB of cache and a main-thread decode when it first appears.
    static let maxPixelSize = 1600

    /// Decodes to at most `maxPixelSize`, fully, on the calling thread (see `ArtworkThumbnailer`).
    nonisolated static func decode(_ data: Data) -> UIImage? {
        ArtworkThumbnailer.thumbnail(from: data, maxPixel: maxPixelSize) ?? UIImage(data: data)
    }

    func cachedAccentColor(for key: String) -> Color? {
        colorCache.object(forKey: "accent_\(key)" as NSString)?.color
    }

    func accentColor(for key: String, data: Data?, fallbackAccent: Color = Color(red: 1.0, green: 69 / 255, blue: 0)) -> Color {
        let cacheKey = "accent_\(key)" as NSString
        if let cached = cachedAccentColor(for: key) {
            return cached
        }

        guard let average = averageUIColor(for: key, data: data) else {
            return fallbackAccent
        }

        let blended = average.blended(with: UIColor(fallbackAccent), amount: 0.35)
        let color = Color(blended)
        colorCache.setObject(ColorWrapper(color), forKey: cacheKey)
        return color
    }

    func averageUIColor(for key: String, data: Data?) -> UIColor? {
        let cacheKey = "average_\(key)" as NSString
        if let cached = uiColorCache.object(forKey: cacheKey) {
            return cached.color
        }

        guard let data,
              let uiImage = image(for: key, data: data),
              let average = uiImage.averageColor else {
            return nil
        }

        uiColorCache.setObject(UIColorWrapper(average), forKey: cacheKey)
        return average
    }

    func reset() {
        imageCache.removeAllObjects()
        colorCache.removeAllObjects()
        uiColorCache.removeAllObjects()
    }

    func flushAccentDependentEntries() {
        colorCache.removeAllObjects()
    }

    @MainActor
    private func storePreparedArtwork(_ prepared: PreparedArtwork, for key: String, fallbackAccent: Color = Color(red: 1.0, green: 69 / 255, blue: 0)) -> (UIImage?, Color) {
        if let image = prepared.image {
            if UITimings.isActive {
                RemoteTelemetry.record("artwork.decodedSize", seconds: 0,
                                       work: ["decodedBytes": Int64(prepared.dataSize),
                                              "pixelWidth": Int64(image.cgImage?.width ?? 0),
                                              "pixelHeight": Int64(image.cgImage?.height ?? 0)])
            }
            imageCache.setObject(image, forKey: key as NSString, cost: prepared.dataSize)
        }

        if let averageColor = prepared.averageColor {
            uiColorCache.setObject(UIColorWrapper(averageColor), forKey: "average_\(key)" as NSString)
            let blended = averageColor.blended(with: UIColor(fallbackAccent), amount: 0.10)
            let color = Color(blended)
            colorCache.setObject(ColorWrapper(color), forKey: "accent_\(key)" as NSString)
            return (prepared.image, color)
        }

        return (prepared.image, fallbackAccent)
    }
}

private struct PreparedArtwork: @unchecked Sendable {
    let image: UIImage?
    let averageColor: UIColor?
    let dataSize: Int
}

// Wrapper to store SwiftUI Color in NSCache
final class ColorWrapper: NSObject {
    let color: Color
    init(_ color: Color) {
        self.color = color
    }
}

final class UIColorWrapper: NSObject {
    let color: UIColor
    init(_ color: UIColor) {
        self.color = color
    }
}

// MARK: - UIImage average color (moved from MartianTheme for reuse)

extension UIImage {
    /// Shared CIContext for color extraction -- CIContext is thread-safe and expensive to allocate.
    private static let sharedCIContext = CIContext(options: [.workingColorSpace: NSNull()])

    var averageColor: UIColor? {
        guard let inputImage = CIImage(image: self) else { return nil }
        let extent = inputImage.extent
        let context = Self.sharedCIContext
        let parameters: [String: Any] = [
            kCIInputImageKey: inputImage,
            kCIInputExtentKey: CIVector(
                x: extent.origin.x,
                y: extent.origin.y,
                z: extent.size.width,
                w: extent.size.height
            )
        ]
        guard
            let filter = CIFilter(name: "CIAreaAverage", parameters: parameters),
            let output = filter.outputImage
        else { return nil }

        var bitmap = [UInt8](repeating: 0, count: 4)
        context.render(
            output,
            toBitmap: &bitmap,
            rowBytes: 4,
            bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
            format: .RGBA8,
            colorSpace: nil
        )

        return UIColor(
            red: CGFloat(bitmap[0]) / 255,
            green: CGFloat(bitmap[1]) / 255,
            blue: CGFloat(bitmap[2]) / 255,
            alpha: 1
        )
    }
}

extension UIColor {
    func blended(with color: UIColor, amount: CGFloat) -> UIColor {
        let clampedAmount = min(max(amount, 0), 1)

        let c1 = rgbaComponents
        let c2 = color.rgbaComponents

        return UIColor(
            red: c1.red * (1 - clampedAmount) + c2.red * clampedAmount,
            green: c1.green * (1 - clampedAmount) + c2.green * clampedAmount,
            blue: c1.blue * (1 - clampedAmount) + c2.blue * clampedAmount,
            alpha: c1.alpha * (1 - clampedAmount) + c2.alpha * clampedAmount
        )
    }

    private var rgbaComponents: (red: CGFloat, green: CGFloat, blue: CGFloat, alpha: CGFloat) {
        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        var alpha: CGFloat = 1

        if getRed(&red, green: &green, blue: &blue, alpha: &alpha) {
            return (red, green, blue, alpha)
        }

        guard let sRGB = CGColorSpace(name: CGColorSpace.sRGB),
              let converted = cgColor.converted(to: sRGB, intent: .defaultIntent, options: nil),
              let components = converted.components else {
            return (0, 0, 0, 1)
        }

        if components.count >= 4 {
            return (components[0], components[1], components[2], components[3])
        }
        if components.count == 2 {
            return (components[0], components[0], components[0], components[1])
        }
        return (0, 0, 0, 1)
    }
}
