import SwiftUI
import UIKit
import ImageIO
import CryptoKit

// MARK: - In-memory cache

/// Memory cache for row-sized remote artwork (decoded thumbnails), plus the short-lived
/// list of links that failed permanently. Entries are keyed by link and target pixel size
/// and costed by their real decoded footprint, so the byte limit holds hundreds of
/// thumbnails instead of one or two full-size covers.
@MainActor
final class RemoteImageCache {
    static let shared = RemoteImageCache()
    private let cache = NSCache<NSString, UIImage>()
    private var failedURLs: [URL: Date] = [:]
    private static let failedURLCountLimit = 200
    private static let failedTTL: TimeInterval = 30 * 60

    init() {
        cache.countLimit = 600
        cache.totalCostLimit = 64 * 1024 * 1024
    }

    nonisolated static func key(for url: URL, maxPixel: Int) -> String { "\(maxPixel)|\(url.absoluteString)" }

    func image(for url: URL, maxPixel: Int) -> UIImage? {
        cache.object(forKey: Self.key(for: url, maxPixel: maxPixel) as NSString)
    }

    func setImage(_ image: UIImage, for url: URL, maxPixel: Int) {
        let cost = image.cgImage.map { $0.bytesPerRow * $0.height } ?? 0
        cache.setObject(image, forKey: Self.key(for: url, maxPixel: maxPixel) as NSString, cost: cost)
    }

    func hasFailed(for url: URL) -> Bool {
        guard let failedAt = failedURLs[url] else { return false }
        if Date().timeIntervalSince(failedAt) > Self.failedTTL {
            failedURLs.removeValue(forKey: url)
            return false
        }
        return true
    }

    func markFailed(_ url: URL) {
        if failedURLs.count >= Self.failedURLCountLimit,
           let oldest = failedURLs.min(by: { $0.value < $1.value }) {
            failedURLs.removeValue(forKey: oldest.key)
        }
        failedURLs[url] = Date()
    }
}

// MARK: - Thumbnail decoding

/// Decodes artwork at row size with ImageIO, off the calling thread's UI work: the bitmap is
/// fully decoded when this returns, so showing it never decodes on the main thread, and the
/// full-size original (often 3000 x 3000 pixels) is never held in memory.
enum ArtworkThumbnailer {
    static func thumbnail(from data: Data, maxPixel: Int) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return nil
        }
        var options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        // Never enlarge a small original.
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let width = (properties?[kCGImagePropertyPixelWidth] as? Int) ?? Int.max
        let height = (properties?[kCGImagePropertyPixelHeight] as? Int) ?? Int.max
        if max(width, height) > maxPixel { options[kCGImageSourceThumbnailMaxPixelSize] = maxPixel }
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: image)
    }
}

/// Row-sized artwork kept in the Caches folder, so a thumbnail that left memory is read back
/// from a small local file instead of downloading the full-size original again.
enum ArtworkDiskCache {
    private static let directory: URL = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent("ArtworkThumbnails", isDirectory: true)
    }()
    private static let byteLimit = 120 * 1024 * 1024
    private static let trimTarget = 80 * 1024 * 1024
    private static let writeCountBetweenTrims = 200
    private static let state = NSLock()
    /// Starts at the threshold so the first write of a launch also trims.
    nonisolated(unsafe) private static var writesSinceTrim = writeCountBetweenTrims

    private static func fileURL(for url: URL, maxPixel: Int) -> URL {
        let digest = SHA256.hash(data: Data("\(maxPixel)|\(url.absoluteString)".utf8))
        let name = digest.map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(name)
    }

    static func read(_ url: URL, maxPixel: Int) -> Data? {
        try? Data(contentsOf: fileURL(for: url, maxPixel: maxPixel))
    }

    static func write(_ image: UIImage, for url: URL, maxPixel: Int) {
        guard let cgImage = image.cgImage else { return }
        let opaque: Bool
        switch cgImage.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: opaque = true
        default: opaque = false
        }
        guard let data = opaque ? image.jpegData(compressionQuality: 0.85) : image.pngData() else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: fileURL(for: url, maxPixel: maxPixel), options: .atomic)
        state.lock()
        writesSinceTrim += 1
        let shouldTrim = writesSinceTrim >= writeCountBetweenTrims
        if shouldTrim { writesSinceTrim = 0 }
        state.unlock()
        if shouldTrim { trim() }
    }

    /// Removes the oldest thumbnails once the folder exceeds its limit.
    private static func trim() {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys) else { return }
        var entries = files.compactMap { file -> (URL, Int, Date)? in
            guard let values = try? file.resourceValues(forKeys: Set(keys)) else { return nil }
            return (file, values.fileSize ?? 0, values.contentModificationDate ?? .distantPast)
        }
        var total = entries.reduce(0) { $0 + $1.1 }
        guard total > byteLimit else { return }
        entries.sort { $0.2 < $1.2 }
        for entry in entries where total > trimTarget {
            try? FileManager.default.removeItem(at: entry.0)
            total -= entry.1
        }
    }
}

// MARK: - Loader

enum ArtworkLoadOutcome: @unchecked Sendable {
    case image(UIImage)
    /// The link will not work (client error or not an image); callers remember it for a while.
    case permanentFailure
    case transientFailure
    case cancelled
}

/// Loads row-sized artwork: disk thumbnail first, otherwise download, downsample off the main
/// thread, and store. Concurrent requests for the same artwork share one download, and a
/// download stops when every view that wanted it has scrolled away.
actor ArtworkThumbnailLoader {
    static let shared = ArtworkThumbnailLoader()

    private struct InFlight {
        let task: Task<ArtworkLoadOutcome, Never>
        var waiters: Int
    }
    private var inFlight: [String: InFlight] = [:]

    func load(url: URL, maxPixel: Int) async -> ArtworkLoadOutcome {
        for _ in 0..<2 {
            let outcome = await loadOnce(url: url, maxPixel: maxPixel)
            // Another view's cancellation can stop a shared download this caller still needs.
            if case .cancelled = outcome, !Task.isCancelled { continue }
            return outcome
        }
        return .cancelled
    }

    private func loadOnce(url: URL, maxPixel: Int) async -> ArtworkLoadOutcome {
        let key = RemoteImageCache.key(for: url, maxPixel: maxPixel)
        let task: Task<ArtworkLoadOutcome, Never>
        if var existing = inFlight[key] {
            existing.waiters += 1
            inFlight[key] = existing
            task = existing.task
        } else {
            task = Task.detached(priority: .userInitiated) { [weak self] in
                let outcome = await Self.fetch(url: url, maxPixel: maxPixel)
                await self?.finish(key)
                return outcome
            }
            inFlight[key] = InFlight(task: task, waiters: 1)
        }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            Task { await self.release(key) }
        }
    }

    private func release(_ key: String) {
        guard var entry = inFlight[key] else { return }
        entry.waiters -= 1
        if entry.waiters <= 0 {
            entry.task.cancel()
            inFlight[key] = nil
        } else {
            inFlight[key] = entry
        }
    }

    private func finish(_ key: String) { inFlight[key] = nil }

    private static func fetch(url: URL, maxPixel: Int) async -> ArtworkLoadOutcome {
        if let stored = ArtworkDiskCache.read(url, maxPixel: maxPixel),
           let image = ArtworkThumbnailer.thumbnail(from: stored, maxPixel: maxPixel) {
            return .image(image)
        }
        do {
            let (data, response) = try await URLSession.shared.data(from: url)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                if let http = response as? HTTPURLResponse, (400...499).contains(http.statusCode) {
                    return .permanentFailure
                }
                return .transientFailure
            }
            if Task.isCancelled { return .cancelled }
            guard let image = ArtworkThumbnailer.thumbnail(from: data, maxPixel: maxPixel) else {
                return .permanentFailure
            }
            ArtworkDiskCache.write(image, for: url, maxPixel: maxPixel)
            return .image(image)
        } catch {
            return Task.isCancelled || (error as? URLError)?.code == .cancelled ? .cancelled : .transientFailure
        }
    }
}

// MARK: - View

/// Async image view backed by `RemoteImageCache` and `ArtworkThumbnailLoader`.
///
/// `maxPixelSize` is the largest side, in pixels, the image is shown at; the picture is
/// decoded at that size, never larger.
///
/// The `placeholder` closure receives a `Bool` indicating whether the load
/// failed (`true`) or is still in progress (`false`). Callers can use this to
/// suppress a progress indicator after a permanent failure.
struct CachedAsyncImage<Content: View, Placeholder: View>: View {
    let url: URL?
    let maxPixelSize: Int
    @ViewBuilder let content: (Image) -> Content
    @ViewBuilder let placeholder: (_ failed: Bool) -> Placeholder

    @State private var loadedImage: UIImage?
    @State private var loadFailed = false

    init(
        url: URL?,
        maxPixelSize: Int = 480,
        @ViewBuilder content: @escaping (Image) -> Content,
        @ViewBuilder placeholder: @escaping (_ failed: Bool) -> Placeholder
    ) {
        self.url = url
        self.maxPixelSize = maxPixelSize
        self.content = content
        self.placeholder = placeholder
        // A row scrolling back into view shows its picture on the first frame.
        _loadedImage = State(initialValue: url.flatMap { RemoteImageCache.shared.image(for: $0, maxPixel: maxPixelSize) })
    }

    var body: some View {
        Group {
            if let uiImage = loadedImage {
                content(Image(uiImage: uiImage))
            } else {
                placeholder(loadFailed)
            }
        }
        .task(id: url) {
            await loadImage()
        }
    }

    @MainActor
    private func loadImage() async {
        guard let url else {
            loadedImage = nil
            return
        }

        if RemoteImageCache.shared.hasFailed(for: url) {
            loadFailed = true
            return
        }

        loadFailed = false

        if let cached = RemoteImageCache.shared.image(for: url, maxPixel: maxPixelSize) {
            loadedImage = cached
            return
        }

        let started = UITimings.now()
        var outcome = PerformanceOutcome.failure
        defer {
            if UITimings.isActive {
                if Task.isCancelled { outcome = .cancelled }
                UITimings.record(PerformanceOperationName.artworkRemote, since: started, outcome: outcome,
                                 budgetMs: UITimings.Budget.artworkRemote)
            }
        }
        switch await ArtworkThumbnailLoader.shared.load(url: url, maxPixel: maxPixelSize) {
        case .image(let uiImage):
            RemoteImageCache.shared.setImage(uiImage, for: url, maxPixel: maxPixelSize)
            loadedImage = uiImage
            outcome = .success
        case .permanentFailure:
            RemoteImageCache.shared.markFailed(url)
            loadFailed = true
        case .transientFailure:
            loadFailed = true
        case .cancelled:
            outcome = .cancelled
        }
    }
}
