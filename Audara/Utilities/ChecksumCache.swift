import Foundation

/// Caches SHA256 hashes for local files keyed by (path, size, mtime), so a segment/episode
/// file is only ever hashed once per generation instead of on every enqueue, manifest send, and
/// inventory reconciliation pass. Hashing runs off the calling actor via a background queue.
///
/// Fixes the main-thread hitches from repeatedly hashing hundreds of MB of segment data
/// synchronously on the main actor (see audit H2).
actor ChecksumCache {
    static let shared = ChecksumCache()

    private struct CacheKey: Hashable {
        let path: String
        let size: Int64
        let modifiedAt: Date
    }

    private var cache: [CacheKey: String] = [:]

    private init() {}

    /// Returns the SHA256 hex digest of `url`'s contents, using a cached value when the file's
    /// size and modification date haven't changed since it was last hashed.
    func sha256Hex(of url: URL) async -> String? {
        guard let key = Self.cacheKey(for: url) else {
            return await Self.computeOffMain(url)
        }

        if let cached = cache[key] {
            return cached
        }

        guard let hash = await Self.computeOffMain(url) else { return nil }
        cache[key] = hash
        return hash
    }

    private static func cacheKey(for url: URL) -> CacheKey? {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
              let size = values.fileSize,
              let modifiedAt = values.contentModificationDate else {
            return nil
        }
        return CacheKey(path: url.path, size: Int64(size), modifiedAt: modifiedAt)
    }

    private static func computeOffMain(_ url: URL) async -> String? {
        await Task.detached(priority: .utility) {
            ChecksumHelper.sha256Hex(of: url)
        }.value
    }
}
