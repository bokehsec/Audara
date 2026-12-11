import Foundation

class WatchStorageManager {
    static let shared = WatchStorageManager()
    private let ioQueue = DispatchQueue(label: "com.audara.watch.storage", qos: .utility)

    // Queue-specific marker so mutations can serialize on ioQueue without deadlocking when the
    // caller is *already* on ioQueue (e.g. cleanupOldFiles calling removeFile). Off-queue callers
    // hop on synchronously; on-queue callers run inline. (R4/M1 — prevents lost read-modify-write
    // updates to fileInventory/fileIdentity/cachedStorageUsage across the ingest and cleanup threads.)
    private static let ioQueueKey = DispatchSpecificKey<Void>()
    private func onIOQueue<T>(_ work: () -> T) -> T {
        if DispatchQueue.getSpecific(key: Self.ioQueueKey) != nil {
            return work()  // already serialized on ioQueue — run inline to avoid deadlock
        }
        return ioQueue.sync(execute: work)
    }
    
    private let maxSyncSpaceKey = "watch_sync_max_space_mb"
    private let defaultMaxSyncSpaceMB = 4096
    private let minMaxSyncSpaceMB = 512
    private let maxMaxSyncSpaceMB = 65536
    var maxStorageUsage: Int64 { Int64(currentMaxSyncSpaceMB()) * 1024 * 1024 }
    var cleanupThresholdUsage: Int64 { Int64(Double(maxStorageUsage) * 0.9) } // 90% threshold
    private let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    
    // MARK: - Cached Storage Tracking
    private let storageUsageKey = "watch_cached_storage_usage"
    private let fileInventoryKey = "watch_file_inventory"
    private let protectedAudiobookIDsKey = "watch_storage_protected_audiobook_ids"
    
    // Cache the current usage instead of recalculating every time
    private var cachedStorageUsage: Int64 {
        get { UserDefaults.standard.object(forKey: storageUsageKey) as? Int64 ?? 0 }
        set { UserDefaults.standard.set(newValue, forKey: storageUsageKey) }
    }
    
    // Track individual files to detect external changes
    private var fileInventory: [String: Int64] {
        get { (UserDefaults.standard.dictionary(forKey: fileInventoryKey) as? [String: Int64]) ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: fileInventoryKey) }
    }

    private let fileIdentityKey = "watch_file_identity"
    private var fileIdentity: [String: [String: String]] {
        get { UserDefaults.standard.dictionary(forKey: fileIdentityKey) as? [String: [String: String]] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: fileIdentityKey) }
    }

    private var protectedAudiobookIDs: Set<String> {
        get {
            let raw = UserDefaults.standard.array(forKey: protectedAudiobookIDsKey) as? [String] ?? []
            return Set(raw)
        }
        set {
            UserDefaults.standard.set(Array(newValue), forKey: protectedAudiobookIDsKey)
        }
    }
    
    // Flag to indicate if we need to rescan (set to true on first launch or detected changes)
    private let needsRescanKey = "watch_storage_needs_rescan"
    private var needsRescan: Bool {
        get { UserDefaults.standard.bool(forKey: needsRescanKey) }
        set { UserDefaults.standard.set(newValue, forKey: needsRescanKey) }
    }
    
    private init() {
        ioQueue.setSpecific(key: Self.ioQueueKey, value: ())
        // Check if this is first launch or cache is invalid
        if cachedStorageUsage == 0 || needsRescan {
            needsRescan = true
        }
    }

    private func sanitizeMaxSyncSpaceMB(_ mb: Int) -> Int {
        if mb <= 0 { return defaultMaxSyncSpaceMB }
        return min(max(mb, minMaxSyncSpaceMB), maxMaxSyncSpaceMB)
    }

    func currentMaxSyncSpaceMB() -> Int {
        if let raw = UserDefaults.standard.object(forKey: maxSyncSpaceKey) as? Int {
            let sanitized = sanitizeMaxSyncSpaceMB(raw)
            if sanitized != raw {
                UserDefaults.standard.set(sanitized, forKey: maxSyncSpaceKey)
            }
            return sanitized
        }
        UserDefaults.standard.set(defaultMaxSyncSpaceMB, forKey: maxSyncSpaceKey)
        return defaultMaxSyncSpaceMB
    }

    @discardableResult
    func updateMaxSyncSpaceMB(_ mb: Int) -> Bool {
        let sanitized = sanitizeMaxSyncSpaceMB(mb)
        let previous = currentMaxSyncSpaceMB()
        guard previous != sanitized else { return false }
        UserDefaults.standard.set(sanitized, forKey: maxSyncSpaceKey)
        #if DEBUG
        print("💾 Updated watch max sync space: \(sanitized)MB")
        #endif
        return true
    }

    // MARK: - Fast Storage Info (uses cache)

    func getStorageInfoAsync(completion: @escaping ((used: Int64, available: Int64, total: Int64)) -> Void) {
        ioQueue.async { [weak self] in
            guard let self = self else { return }
            
            let info = self.getStorageInfoFast()
            DispatchQueue.main.async {
                completion(info)
            }
        }
    }
    
    private func getStorageInfoFast() -> (used: Int64, available: Int64, total: Int64) {
        // If we need a rescan, do it once and cache the result
        if needsRescan {
            rescanAndUpdateCache()
        }
        
        let used = cachedStorageUsage
        let available = getAvailableSpaceFast()
        let total = maxStorageUsage
        
        return (used, available, total)
    }
    
    private func getAvailableSpaceFast() -> Int64 {
        do {
            let resourceValues = try documentsURL.resourceValues(forKeys: [.volumeAvailableCapacityKey])
            return Int64(resourceValues.volumeAvailableCapacity ?? 0)
        } catch {
            #if DEBUG
            print("❌ Failed to get available space: \(error.localizedDescription)")
            #endif
            return 0
        }
    }

    func cleanupOldFilesAsync(completion: (() -> Void)? = nil) {
        ioQueue.async { [weak self] in
            _ = self?.cleanupOldFiles()
            if let completion = completion {
                DispatchQueue.main.async { completion() }
            }
        }
    }

    /// Like `cleanupOldFilesAsync`, but also reports which synced audiobooks/episodes were
    /// evicted so the caller can notify the phone (see `WatchViewModel.runStorageCleanupAndNotifyPhone`).
    func cleanupOldFilesAsync(onEvicted: @escaping ([EvictedFile]) -> Void) {
        ioQueue.async { [weak self] in
            let evicted = self?.cleanupOldFiles() ?? []
            if !evicted.isEmpty {
                DispatchQueue.main.async { onEvicted(evicted) }
            }
        }
    }

    func removeFileForAudiobookAsync(id: UUID, completion: (() -> Void)? = nil) {
        ioQueue.async { [weak self] in
            self?.removeFileForAudiobook(id: id)
            if let completion = completion {
                DispatchQueue.main.async { completion() }
            }
        }
    }

    func setProtectedAudiobookIDs(_ ids: Set<UUID>) {
        ioQueue.async { [weak self] in
            self?.protectedAudiobookIDs = Set(ids.map { $0.uuidString })
        }
    }
    
    // MARK: - File Operations with Cache Updates
    
    func addFile(at url: URL, size: Int64) {
        let filename = url.lastPathComponent
        onIOQueue {
            // Serialized read-modify-write: fileInventory/cachedStorageUsage are UserDefaults-backed
            // and mutated from both the ingest path and the cleanup queue. (R4/M1)
            var inventory = fileInventory
            let oldSize = inventory[filename] ?? 0
            inventory[filename] = size
            fileInventory = inventory

            // Update total usage
            cachedStorageUsage = cachedStorageUsage - oldSize + size

            #if DEBUG
            print("📁 Added file \(filename): \(size) bytes (total: \(cachedStorageUsage) bytes)")
            #endif
        }
    }

    func removeFile(filename: String) {
        onIOQueue {
            // Serialized read-modify-write of inventory/identity/usage. Clearing identity here
            // must not race an add on another thread, or a synced file's identity can be lost
            // and needlessly re-transferred. (R4/M1)
            var inventory = fileInventory
            let removedSize = inventory[filename] ?? 0
            inventory.removeValue(forKey: filename)
            fileInventory = inventory

            var identities = fileIdentity
            identities.removeValue(forKey: filename)
            fileIdentity = identities

            // Update total usage
            cachedStorageUsage = max(0, cachedStorageUsage - removedSize)

            #if DEBUG
            print("🗑️ Removed file \(filename): \(removedSize) bytes (total: \(cachedStorageUsage) bytes)")
            #endif
        }
    }

    // MARK: - File Listing for Diagnostics

    struct WatchFileInfo: Identifiable, Hashable {
        let id: String // filename
        let name: String
        let size: Int64
        let segmentId: String?
        let checksum: String?
    }

    func getStoredAudioFiles() -> [WatchFileInfo] {
        if needsRescan {
            // This is synchronous, but acceptable for a user-initiated refresh
            // in a diagnostics context.
            rescanAndUpdateCache()
        }

        let inventory = self.fileInventory
        let identities = self.fileIdentity
        let sortedFiles = inventory.keys.sorted() // Simple alphabetical sort

        return sortedFiles.map { filename in
            let identity = identities[filename] ?? [:]
            return WatchFileInfo(
                id: filename,
                name: filename,
                size: inventory[filename] ?? 0,
                segmentId: identity["segmentId"],
                checksum: identity["checksum"]
            )
        }
    }

    func getStoredAudioFilesFresh() -> [WatchFileInfo] {
        rescanAndUpdateCache()
        return getStoredAudioFiles()
    }
    
    func getAvailableSpace() -> Int64 {
        do {
            let resourceValues = try documentsURL.resourceValues(forKeys: [.volumeAvailableCapacityKey])
            return Int64(resourceValues.volumeAvailableCapacity ?? 0)
        } catch {
            #if DEBUG
            print("❌ Failed to get available space: \(error.localizedDescription)")
            #endif
            return 0
        }
    }
    
    func getCurrentStorageUsage() -> Int64 {
        // If cache is stale, update it
        if needsRescan {
            ioQueue.sync { rescanAndUpdateCache() }
        }
        return cachedStorageUsage
    }
    
    func canStoreFile(size: Int64) -> Bool {
        // Use cached value instead of scanning
        let currentUsage = cachedStorageUsage
        return (currentUsage + size) <= maxStorageUsage && getAvailableSpaceFast() > size
    }
    
    // MARK: - Cache Management
    
    private func rescanAndUpdateCache() {
        #if DEBUG
        print("📊 Performing one-time storage rescan...")
        #endif
        let startTime = CFAbsoluteTimeGetCurrent()
        
        do {
            let fileURLs = try FileManager.default.contentsOfDirectory(
                at: documentsURL,
                includingPropertiesForKeys: [.fileSizeKey],
                options: .skipsHiddenFiles
            )
            
            var totalSize: Int64 = 0
            var newInventory: [String: Int64] = [:]
            
            let audioExtensions: Set<String> = ["m4a", "mp3", "m4b", "aac", "wav"]
            for fileURL in fileURLs where audioExtensions.contains(fileURL.pathExtension.lowercased()) {
                let resourceValues = try fileURL.resourceValues(forKeys: [.fileSizeKey])
                let fileSize = Int64(resourceValues.fileSize ?? 0)
                let filename = fileURL.lastPathComponent
                
                newInventory[filename] = fileSize
                totalSize += fileSize
            }
            
            // Update cache
            fileInventory = newInventory
            var identities = fileIdentity
            identities = identities.filter { newInventory.keys.contains($0.key) }
            fileIdentity = identities
            cachedStorageUsage = totalSize
            needsRescan = false
            
            let elapsed = CFAbsoluteTimeGetCurrent() - startTime
            #if DEBUG
            print("📊 Storage rescan complete: \(totalSize / (1024*1024))MB in \(String(format: "%.3f", elapsed))s")
            #endif
            
        } catch {
            #if DEBUG
            print("❌ Failed to rescan storage: \(error.localizedDescription)")
            #endif
        }
    }
    
    // Call this if you suspect external changes to files
    func invalidateCache() {
        needsRescan = true
    }

    /// Records the identity of the file now at `filename`, replacing any previously recorded
    /// identity for that name.
    ///
    /// This must not merge into the existing entry. Segment files are written at a stable
    /// path (`<book>_segment_<index>.m4a`), so a re-split overwrites the file in place. Merging
    /// would let the previous generation's checksum survive alongside the new segmentId, and
    /// the freshly-arrived, correct file would then fail its identity check against the new
    /// manifest. Whatever identity the caller establishes at write time is the whole truth
    /// about the bytes now on disk.
    func recordFileIdentity(filename: String, segmentId: String?, checksum: String?) {
        var identity: [String: String] = [:]

        if let segmentId, !segmentId.isEmpty {
            identity["segmentId"] = segmentId
        }
        if let checksum, !checksum.isEmpty {
            identity["checksum"] = checksum
        }

        var identities = fileIdentity
        if identity.isEmpty {
            identities.removeValue(forKey: filename)
        } else {
            identities[filename] = identity
        }
        fileIdentity = identities
    }

    func segmentFilename(audiobookId: UUID, segmentIndex: Int) -> String {
        "\(audiobookId.uuidString)_segment_\(segmentIndex).m4a"
    }

    func segmentFileInfo(audiobookId: UUID, segmentIndex: Int) -> WatchFileInfo? {
        let filename = segmentFilename(audiobookId: audiobookId, segmentIndex: segmentIndex)
        if needsRescan {
            rescanAndUpdateCache()
        }

        guard let size = fileInventory[filename] else {
            return nil
        }

        let identity = fileIdentity[filename] ?? [:]
        return WatchFileInfo(
            id: filename,
            name: filename,
            size: size,
            segmentId: identity["segmentId"],
            checksum: identity["checksum"]
        )
    }
    
    /// A file removed by `cleanupOldFiles()` that belonged to synced content (i.e. it was
    /// tracked as an audiobook or episode, protected or not) — used to tell the phone.
    struct EvictedFile {
        enum Kind { case audiobook(segmentIndex: Int?), episode }
        let id: UUID
        let kind: Kind
    }

    private func segmentIndex(fromFilename filename: String) -> Int? {
        let base = (filename as NSString).deletingPathExtension
        guard let range = base.range(of: "_segment_") else { return nil }
        return Int(base[range.upperBound...])
    }

    @discardableResult
    func cleanupOldFiles() -> [EvictedFile] {
        // Use cached storage to determine if cleanup is needed
        guard cachedStorageUsage > cleanupThresholdUsage else {
            #if DEBUG
            print("🧹 No cleanup needed (under threshold)")
            #endif
            return []
        }

        let protectedIDs = protectedAudiobookIDs
        var evicted: [EvictedFile] = []

        do {
            let fileURLs = try FileManager.default.contentsOfDirectory(
                at: documentsURL,
                includingPropertiesForKeys: [.creationDateKey, .fileSizeKey],
                options: .skipsHiddenFiles
            )

            let cleanupExtensions: Set<String> = ["m4a", "mp3", "m4b", "aac", "wav"]
            let audioFiles = fileURLs.filter { cleanupExtensions.contains($0.pathExtension.lowercased()) }
            let sortedFiles = audioFiles.sorted { url1, url2 in
                let played1 = isPlayedEpisodeFile(url1.lastPathComponent)
                let played2 = isPlayedEpisodeFile(url2.lastPathComponent)

                // Prefer evicting played podcast episodes first.
                if played1 != played2 {
                    return played1 && !played2
                }

                do {
                    let date1 = try url1.resourceValues(forKeys: [.creationDateKey]).creationDate ?? Date.distantPast
                    let date2 = try url2.resourceValues(forKeys: [.creationDateKey]).creationDate ?? Date.distantPast
                    return date1 < date2
                } catch {
                    return false
                }
            }

            let targetUsage = cleanupThresholdUsage

            for fileURL in sortedFiles {
                guard cachedStorageUsage > targetUsage else { break }

                do {
                    let filename = fileURL.lastPathComponent

                    if let audiobookID = audiobookIDString(fromFilename: filename),
                       protectedIDs.contains(audiobookID) {
                        #if DEBUG
                        print("🛡️ Skipping protected audiobook file during cleanup: \(filename)")
                        #endif
                        continue
                    }

                    if let episodeID = episodeIDString(fromFilename: filename),
                       protectedIDs.contains(episodeID) {
                        #if DEBUG
                        print("🛡️ Skipping protected episode file during cleanup: \(filename)")
                        #endif
                        continue
                    }

                    let resourceValues = try fileURL.resourceValues(forKeys: [.fileSizeKey])
                    let fileSize = Int64(resourceValues.fileSize ?? 0)

                    try FileManager.default.removeItem(at: fileURL)

                    // Update cache
                    removeFile(filename: filename)

                    // Any tracked audiobook/episode file removal is worth telling the phone about —
                    // protected content is skipped above, so anything reaching here is either
                    // unprotected (normal, no notification needed) or was evicted despite being
                    // synced content that fell through a protection gap. Report audiobook/episode
                    // removals unconditionally and let the phone's handler decide relevance from
                    // its own sync state (matches the existing fileReceiveError/episodeReceiveError
                    // pattern, which is also unconditional from the watch's point of view).
                    if let audiobookIDStr = audiobookIDString(fromFilename: filename),
                       let audiobookID = UUID(uuidString: audiobookIDStr) {
                        evicted.append(EvictedFile(id: audiobookID, kind: .audiobook(segmentIndex: segmentIndex(fromFilename: filename))))
                    } else if let episodeIDStr = episodeIDString(fromFilename: filename),
                              let episodeID = UUID(uuidString: episodeIDStr) {
                        evicted.append(EvictedFile(id: episodeID, kind: .episode))
                    }

                    #if DEBUG
                    print("🧹 Removed old audio file: \(filename) (\(fileSize) bytes)")
                    #endif
                } catch {
                    #if DEBUG
                    print("❌ Failed to remove file \(fileURL.lastPathComponent): \(error.localizedDescription)")
                    #endif
                }
            }

        } catch {
            #if DEBUG
            print("❌ Failed to cleanup old files: \(error.localizedDescription)")
            #endif
        }

        return evicted
    }
    
    func getStorageInfo() -> (used: Int64, available: Int64, total: Int64) {
        return getStorageInfoFast()
    }

    func getActualDeviceStorageInfo() -> (used: Int64, available: Int64, total: Int64) {
        let used = getCurrentStorageUsage()
        let available = getAvailableSpace()

        let total: Int64
        do {
            let resourceValues = try documentsURL.resourceValues(forKeys: [.volumeTotalCapacityKey])
            total = Int64(resourceValues.volumeTotalCapacity ?? 0)
        } catch {
            total = 0
        }

        return (used, available, total)
    }
    
    func removeFileForAudiobook(id: UUID) {
        onIOQueue {
            // Whole removal is one serialized critical section. The inner removeFile call runs
            // inline (already on ioQueue) via the reentrancy guard, so the mono + segment removals
            // and their inventory/identity/usage writes can't interleave with a concurrent add. (R4/M1)
            let monoFilename = "\(id.uuidString).m4a"
            let monoURL = documentsURL.appendingPathComponent(monoFilename)

            // Remove monolithic file
            if FileManager.default.fileExists(atPath: monoURL.path) {
                try? FileManager.default.removeItem(at: monoURL)
                removeFile(filename: monoFilename)
            }

            // Remove segmented files
            var inventory = fileInventory
            var identities = fileIdentity
            let segmentPrefix = "\(id.uuidString)_segment_"
            let segmentsToRemove = inventory.keys.filter { $0.hasPrefix(segmentPrefix) }

            var totalRemovedSize: Int64 = 0
            for segmentFilename in segmentsToRemove {
                let segmentURL = documentsURL.appendingPathComponent(segmentFilename)
                try? FileManager.default.removeItem(at: segmentURL)

                totalRemovedSize += inventory[segmentFilename] ?? 0
                inventory.removeValue(forKey: segmentFilename)
                identities.removeValue(forKey: segmentFilename)
            }

            fileInventory = inventory
            fileIdentity = identities
            cachedStorageUsage = max(0, cachedStorageUsage - totalRemovedSize)

            #if DEBUG
            print("🗑️ Removed audiobook \(id.uuidString): \(totalRemovedSize) bytes (total: \(cachedStorageUsage) bytes)")
            #endif
        }
    }

    // Remove only the monolithic file for an audiobook (leave segments intact)
    func removeMonolithicFileForAudiobook(id: UUID) {
        let filename = "\(id.uuidString).m4a"
        let url = documentsURL.appendingPathComponent(filename)
        if FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.removeItem(at: url)
            removeFile(filename: filename)
            #if DEBUG
            print("🗑️ Removed monolithic file for audiobook: \(id.uuidString)")
            #endif
        }
    }

    func removeMonolithicFileForAudiobookAsync(id: UUID, completion: (() -> Void)? = nil) {
        ioQueue.async { [weak self] in
            self?.removeMonolithicFileForAudiobook(id: id)
            if let completion = completion {
                DispatchQueue.main.async { completion() }
            }
        }
    }

    /// Counts on-disk segment files for `id` whose recorded segmentId/checksum no longer
    /// matches the segment expected at that index in `expectedSegments`. Called whenever a
    /// fresh manifest arrives, so the UI can tell how much of the book the current manifest
    /// actually describes.
    ///
    /// This deliberately does **not** delete mismatched files. A mismatch means the file and
    /// the manifest disagree — it does not establish which of the two is wrong, and the
    /// manifest is the far likelier culprit (it can be stale, or spliced across generations).
    /// Deleting audio on that evidence destroyed fully-synced books. Mismatched files are
    /// already excluded from playback by `WatchAudioManager.getLocalSegmentURL`, so
    /// correctness holds without touching the data; superseded files are reclaimed by
    /// overwrite when their replacement actually lands.
    func reconcileSegmentFiles(
        for id: UUID,
        expectedSegments: [WatchAudioSegment],
        completion: ((_ matching: Int, _ mismatched: Int) -> Void)? = nil
    ) {
        ioQueue.async { [weak self] in
            guard let self else { return }
            let expectedByIndex = Dictionary(
                expectedSegments.map { ($0.segmentIndex, $0) },
                uniquingKeysWith: { first, _ in first }
            )
            let segmentPrefix = "\(id.uuidString)_segment_"
            let candidateFilenames = self.fileInventory.keys.filter { $0.hasPrefix(segmentPrefix) }

            var matching = 0
            var mismatched = 0

            for filename in candidateFilenames {
                let indexString = filename
                    .dropFirst(segmentPrefix.count)
                    .replacingOccurrences(of: ".m4a", with: "")
                guard let index = Int(indexString), let expected = expectedByIndex[index] else { continue }

                let identity = self.fileIdentity[filename] ?? [:]
                let check = WatchAudioManager.segmentIdentityCheck(
                    expected: expected,
                    actualSegmentId: identity["segmentId"],
                    actualChecksum: identity["checksum"],
                    actualFileSize: self.fileInventory[filename]
                )
                if case .mismatch = check { mismatched += 1 } else { matching += 1 }
            }

            if mismatched > 0 {
                Log.audio(
                    "⌚ Segment reconcile for \(id.uuidString.prefix(8)): " +
                    "\(matching) match, \(mismatched) mismatch (files retained)"
                )
            }

            if let completion {
                DispatchQueue.main.async { completion(matching, mismatched) }
            }
        }
    }

    private func audiobookIDString(fromFilename filename: String) -> String? {
        let base = (filename as NSString).deletingPathExtension
        if let range = base.range(of: "_segment_") {
            let prefix = String(base[..<range.lowerBound])
            return UUID(uuidString: prefix) != nil ? prefix : nil
        }
        return UUID(uuidString: base) != nil ? base : nil
    }

    private func isPlayedEpisodeFile(_ filename: String) -> Bool {
        guard let episodeId = episodeIDString(fromFilename: filename) else { return false }
        return UserDefaults.standard.bool(forKey: "episode_played_\(episodeId)")
    }

    // MARK: - Episode File Management

    func episodeIDString(fromFilename filename: String) -> String? {
        // Pattern: episode_{UUID}.ext
        guard filename.hasPrefix("episode_") else { return nil }
        let base = (filename as NSString).deletingPathExtension
        let idPart = String(base.dropFirst("episode_".count))
        guard UUID(uuidString: idPart) != nil else { return nil }
        return idPart
    }

    func removeFileForEpisode(id: UUID) {
        let prefix = "episode_\(id.uuidString)"
        do {
            let files = try FileManager.default.contentsOfDirectory(at: documentsURL, includingPropertiesForKeys: nil)
            let matchingFiles = files
                .filter { $0.lastPathComponent.hasPrefix(prefix) }
                .map(\.lastPathComponent)
                .sorted()
            Log.info("🗑️ STORAGE REMOVE EPISODE: episodeId=\(id.uuidString) matchingFilesBefore=\(matchingFiles)")

            for file in files where file.lastPathComponent.hasPrefix(prefix) {
                try FileManager.default.removeItem(at: file)
                // Update cached storage
                removeFile(filename: file.lastPathComponent)
                Log.info("🗑️ STORAGE REMOVE EPISODE: removed \(file.lastPathComponent)")
            }

            let remainingFiles = ((try? FileManager.default.contentsOfDirectory(at: documentsURL, includingPropertiesForKeys: nil)) ?? [])
                .filter { $0.lastPathComponent.hasPrefix(prefix) }
                .map(\.lastPathComponent)
                .sorted()
            Log.info("🗑️ STORAGE REMOVE EPISODE: episodeId=\(id.uuidString) remainingFilesAfter=\(remainingFiles)")
        } catch {
            #if DEBUG
            print("⚠️ Failed to remove episode files for \(id): \(error)")
            #endif
        }
    }

    func removeFileForEpisodeAsync(id: UUID, completion: (() -> Void)? = nil) {
        ioQueue.async { [weak self] in
            self?.removeFileForEpisode(id: id)
            if let completion = completion {
                DispatchQueue.main.async { completion() }
            }
        }
    }
}

// MARK: - Integration with WatchFileIngestor

extension WatchStorageManager {
    func notifyFileReceived(at url: URL, size: Int64) {
        addFile(at: url, size: size)
    }
}
