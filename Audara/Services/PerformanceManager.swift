import Foundation
import UIKit

@MainActor
class PerformanceManager: ObservableObject {
    static let shared = PerformanceManager()
    
    // MARK: - Cache Management
    private var chapterCache: [URL: CachedChapterInfo] = [:]
    
    // MARK: - Cache Limits
    private let maxCacheSize = 50
    
    private init() {
        setupMemoryWarningObserver()
    }
    
    // MARK: - Chapter Caching
    
    func cacheChapters(_ chapters: [AudioManager.ChapterInfo], for url: URL) {
        let cachedInfo = CachedChapterInfo(
            chapters: chapters,
            fileSize: getFileSize(url),
            lastModified: getLastModified(url),
            cachedAt: Date()
        )
        chapterCache[url] = cachedInfo
        #if DEBUG
        print("💾 Cached \(chapters.count) chapters for \(url.lastPathComponent)")
        #endif
        enforceMemoryLimits()
    }
    
    // MARK: - Memory Management
    
    private func enforceMemoryLimits() {
        if chapterCache.count > maxCacheSize {
            let urlsToRemove = Array(chapterCache.keys.prefix(chapterCache.count - maxCacheSize))
            for url in urlsToRemove {
                chapterCache.removeValue(forKey: url)
            }
            
            #if DEBUG
            print("🧹 Cleaned \(urlsToRemove.count) old chapter cache entries")
            #endif
        }
    }
    
    private func setupMemoryWarningObserver() {
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.clearCache()
            }
        }
    }
    
    func clearCache() {
        chapterCache.removeAll()
        #if DEBUG
        print("🧹 Cleared all performance caches due to memory pressure")
        #endif
    }
    
    // MARK: - File Utilities
    
    private func getFileSize(_ url: URL) -> Int64? {
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            return attributes[.size] as? Int64
        } catch {
            return nil
        }
    }
    
    private func getLastModified(_ url: URL) -> Date? {
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            return attributes[.modificationDate] as? Date
        } catch {
            return nil
        }
    }
    
}

// MARK: - Supporting Types

struct CachedChapterInfo {
    let chapters: [AudioManager.ChapterInfo]
    let fileSize: Int64?
    let lastModified: Date?
    let cachedAt: Date
}

