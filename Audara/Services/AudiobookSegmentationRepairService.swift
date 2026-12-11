import Foundation
import CoreData
import AVFoundation
import os

/// Repairs/creates physical audiobook segments for Watch sync using a background Core Data context.
final class AudiobookSegmentationRepairService {
    static let shared = AudiobookSegmentationRepairService()

    private struct SegmentPlan {
        let index: Int
        let startTime: Double
        let endTime: Double
        let sourceURL: URL
        let sourceStartTime: Double
        let title: String
        let chapterBased: Bool
        let chapterTitle: String?
    }

    private struct SourcePartMetadata {
        let index: Int
        let title: String
        let startTime: Double
        let duration: Double
        let sourceURL: URL
    }

    private struct SourceMetadata {
        let audiobookId: UUID
        let title: String
        let duration: Double
        let sourceURL: URL?
        let sourceParts: [SourcePartMetadata]
    }

    private struct ExportedSegment {
        let index: Int
        let title: String
        let chapterBased: Bool
        let chapterTitle: String?
        let startTime: Double
        let duration: Double
        let fileURL: URL
        let fileSize: Int64
    }

    enum RepairError: LocalizedError {
        case audiobookNotFound
        case missingAudiobookId
        case sourceFileMissing
        case invalidDuration
        case exporterUnavailable
        case noSegmentsCreated

        /// Stable error codes for sync-state persistence and UI routing.
        /// 7014 = local source file missing (not retryable — user must re-import).
        var errorCode: Int {
            switch self {
            case .audiobookNotFound: return 7010
            case .missingAudiobookId: return 7011
            case .sourceFileMissing: return 7014
            case .invalidDuration: return 7012
            case .exporterUnavailable: return 7013
            case .noSegmentsCreated: return 7015
            }
        }

        var errorDescription: String? {
            switch self {
            case .audiobookNotFound:
                return "Audiobook not found for segment repair."
            case .missingAudiobookId:
                return "Audiobook is missing an identifier."
            case .sourceFileMissing:
                return "Could not find a local source file for segmentation."
            case .invalidDuration:
                return "Audiobook duration is invalid for segmentation."
            case .exporterUnavailable:
                return "Audio exporter is unavailable for segment creation."
            case .noSegmentsCreated:
                return "No segments were created during repair."
            }
        }
    }

    struct SegmentPlanSummaryForTesting: Equatable {
        let index: Int
        let startTime: Double
        let duration: Double
        let sourcePartIndex: Int
    }

    private let log = Logger(subsystem: "com.audara.app", category: "segment_repair")
    private let repairStateLock = NSLock()
    private var activeExportSessions: [UUID: AVAssetExportSession] = [:]
    private var cancelledAudiobookIDs: Set<UUID> = []

    private init() {}

    func cancelRepair(for audiobookId: UUID) {
        repairStateLock.lock()
        cancelledAudiobookIDs.insert(audiobookId)
        let activeSession = activeExportSessions[audiobookId]
        repairStateLock.unlock()

        activeSession?.cancelExport()
        log.info("📦 Segment repair cancellation requested for \(audiobookId.uuidString, privacy: .public)")
    }

    func repairSegments(
        for audiobookObjectID: NSManagedObjectID,
        replaceExistingSegments: Bool = true,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> [NSManagedObjectID] {
        let container = PersistenceController.shared.container
        let backgroundContext = container.newBackgroundContext()
        backgroundContext.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy

        let sourceMetadata = try await loadSourceMetadata(
            audiobookObjectID: audiobookObjectID,
            context: backgroundContext
        )
        let segmentPlan = await buildPlan(for: sourceMetadata)

        guard !segmentPlan.isEmpty else {
            throw RepairError.noSegmentsCreated
        }

        let segmentsDirectory = StorageService.shared.segmentsDir(for: sourceMetadata.audiobookId)
        defer { clearCancellationState(for: sourceMetadata.audiobookId) }
        let exportedSegments = try await exportSegments(
            plan: segmentPlan,
            segmentsDirectory: segmentsDirectory,
            replaceExistingSegments: replaceExistingSegments,
            audiobookId: sourceMetadata.audiobookId,
            progress: progress
        )

        guard !exportedSegments.isEmpty else {
            throw RepairError.noSegmentsCreated
        }

        let segmentObjectIDs = try await persistSegments(
            exportedSegments: exportedSegments,
            audiobookObjectID: audiobookObjectID,
            context: backgroundContext,
            replaceExistingSegments: replaceExistingSegments
        )

        guard !segmentObjectIDs.isEmpty else {
            throw RepairError.noSegmentsCreated
        }

        log.info("📦 Segment repair created \(segmentObjectIDs.count) segment(s)")
        return segmentObjectIDs
    }

    private func loadSourceMetadata(
        audiobookObjectID: NSManagedObjectID,
        context: NSManagedObjectContext
    ) async throws -> SourceMetadata {
        try await context.perform {
            guard let audiobook = try context.existingObject(with: audiobookObjectID) as? Audiobook else {
                throw RepairError.audiobookNotFound
            }

            guard let audiobookId = audiobook.id else {
                throw RepairError.missingAudiobookId
            }

            guard audiobook.duration.isFinite, audiobook.duration > 0 else {
                throw RepairError.invalidDuration
            }

            let fm = FileManager.default
            var sourceURL: URL?
            let sourceParts: [SourcePartMetadata] = {
                guard let parts = audiobook.value(forKey: "sourceParts") as? NSSet else { return [] }
                return parts.compactMap { object -> SourcePartMetadata? in
                    guard let part = object as? AudiobookSourcePart else { return nil }

                    let resolvedURL: URL?
                    if let relative = part.fileRelativePath, !relative.isEmpty {
                        let candidate = StorageService.shared.resolve(relativePath: relative)
                        resolvedURL = fm.fileExists(atPath: candidate.path) ? candidate : part.fileURL
                    } else {
                        resolvedURL = part.fileURL
                    }

                    guard let finalURL = resolvedURL,
                          fm.fileExists(atPath: finalURL.path),
                          part.duration.isFinite,
                          part.duration > 0 else {
                        return nil
                    }

                    return SourcePartMetadata(
                        index: Int(part.partIndex),
                        title: part.title ?? "Part \(Int(part.partIndex) + 1)",
                        startTime: part.startTime,
                        duration: part.duration,
                        sourceURL: finalURL
                    )
                }
                .sorted { lhs, rhs in
                    if lhs.index == rhs.index {
                        return lhs.startTime < rhs.startTime
                    }
                    return lhs.index < rhs.index
                }
            }()

            if let rel = audiobook.value(forKey: "localMirrorRelativePath") as? String,
               !rel.isEmpty {
                let mirrorURL = StorageService.shared.appSupportURL.appendingPathComponent(rel)
                if fm.fileExists(atPath: mirrorURL.path) {
                    sourceURL = mirrorURL
                }
            }

            if sourceURL == nil,
               let fileURL = audiobook.fileURL,
               fm.fileExists(atPath: fileURL.path) {
                sourceURL = fileURL
            }

            guard sourceURL != nil || !sourceParts.isEmpty else {
                throw RepairError.sourceFileMissing
            }

            return SourceMetadata(
                audiobookId: audiobookId,
                title: audiobook.title ?? "Audiobook",
                duration: audiobook.duration,
                sourceURL: sourceURL,
                sourceParts: sourceParts
            )
        }
    }

    private func buildPlan(for sourceMetadata: SourceMetadata) async -> [SegmentPlan] {
        if !sourceMetadata.sourceParts.isEmpty {
            return buildPlanForSourceParts(sourceMetadata.sourceParts, title: sourceMetadata.title)
        }

        guard let sourceURL = sourceMetadata.sourceURL else { return [] }
        let chapters = await AudioManager.shared.loadChapters(for: sourceURL)
        let validChapters = validateChapters(chapters, totalDuration: sourceMetadata.duration)

        if validChapters.count >= 2 {
            return validChapters.enumerated().map { (index, chapter) in
                let nextStart = index + 1 < validChapters.count ? validChapters[index + 1].time : sourceMetadata.duration
                let chapterTitle = normalizedTitle(chapter.title) ?? "Chapter \(index + 1)"
                return SegmentPlan(
                    index: index,
                    startTime: chapter.time,
                    endTime: nextStart,
                    sourceURL: sourceURL,
                    sourceStartTime: chapter.time,
                    title: chapterTitle,
                    chapterBased: true,
                    chapterTitle: chapterTitle
                )
            }
        }

        // Match import segmentation defaults: single segment for shorter files, 30-minute chunks for longer files.
        let segmentDuration = sourceMetadata.duration < 5400 ? sourceMetadata.duration : 1800
        let segmentCount = max(1, Int(ceil(sourceMetadata.duration / segmentDuration)))
        var plans: [SegmentPlan] = []
        plans.reserveCapacity(segmentCount)

        for index in 0..<segmentCount {
            let startTime = Double(index) * segmentDuration
            let endTime = min(startTime + segmentDuration, sourceMetadata.duration)
            let title = segmentCount > 1
                ? "\(sourceMetadata.title) - Segment \(index + 1)"
                : sourceMetadata.title

            plans.append(
                SegmentPlan(
                    index: index,
                    startTime: startTime,
                    endTime: endTime,
                    sourceURL: sourceURL,
                    sourceStartTime: startTime,
                    title: title,
                    chapterBased: false,
                    chapterTitle: nil
                )
            )
        }

        return plans
    }

    private func buildPlanForSourceParts(_ sourceParts: [SourcePartMetadata], title: String) -> [SegmentPlan] {
        var plans: [SegmentPlan] = []
        var nextIndex = 0

        for part in sourceParts {
            let segmentDuration = min(part.duration, 1800)
            let segmentCount = max(1, Int(ceil(part.duration / segmentDuration)))

            for localIndex in 0..<segmentCount {
                let localStart = Double(localIndex) * segmentDuration
                let localEnd = min(localStart + segmentDuration, part.duration)
                let globalStart = part.startTime + localStart
                let globalEnd = part.startTime + localEnd
                let segmentTitle: String
                if segmentCount == 1 {
                    segmentTitle = part.title
                } else {
                    segmentTitle = "\(title) - Part \(part.index + 1), Segment \(localIndex + 1)"
                }

                plans.append(
                    SegmentPlan(
                        index: nextIndex,
                        startTime: globalStart,
                        endTime: globalEnd,
                        sourceURL: part.sourceURL,
                        sourceStartTime: localStart,
                        title: segmentTitle,
                        chapterBased: false,
                        chapterTitle: nil
                    )
                )
                nextIndex += 1
            }
        }

        return plans
    }

    private func exportSegments(
        plan: [SegmentPlan],
        segmentsDirectory: URL,
        replaceExistingSegments: Bool,
        audiobookId: UUID,
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> [ExportedSegment] {
        let fm = FileManager.default
        if replaceExistingSegments {
            if fm.fileExists(atPath: segmentsDirectory.path) {
                try? fm.removeItem(at: segmentsDirectory)
            }
            try fm.createDirectory(at: segmentsDirectory, withIntermediateDirectories: true)
        }

        var exportedSegments: [ExportedSegment] = []
        exportedSegments.reserveCapacity(plan.count)

        for item in plan {
            try throwIfRepairCancelled(for: audiobookId)
            let asset = AVURLAsset(url: item.sourceURL)
            let outputURL = segmentsDirectory.appendingPathComponent("seg_\(item.index).m4a")
            if fm.fileExists(atPath: outputURL.path) {
                try? fm.removeItem(at: outputURL)
            }

            guard let exporter = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
                throw RepairError.exporterUnavailable
            }

            let segmentDuration = max(0, item.endTime - item.startTime)
            exporter.outputFileType = .m4a
            exporter.outputURL = outputURL
            exporter.metadataItemFilter = .forSharing()
            exporter.timeRange = CMTimeRange(
                start: CMTime(seconds: item.sourceStartTime, preferredTimescale: 600),
                duration: CMTime(seconds: segmentDuration, preferredTimescale: 600)
            )

            trackActiveExportSession(exporter, for: audiobookId)
            do {
                try await exporter.export(to: outputURL, as: .m4a)
            } catch {
                clearActiveExportSession(for: audiobookId)
                if isRepairCancelled(for: audiobookId) {
                    try? fm.removeItem(at: outputURL)
                    throw CancellationError()
                }
                throw error
            }
            clearActiveExportSession(for: audiobookId)
            try throwIfRepairCancelled(for: audiobookId)

            let fileSize: Int64 = (try? fm.attributesOfItem(atPath: outputURL.path)[.size] as? Int64) ?? 0
            exportedSegments.append(
                ExportedSegment(
                    index: item.index,
                    title: item.title,
                    chapterBased: item.chapterBased,
                    chapterTitle: item.chapterTitle,
                    startTime: item.startTime,
                    duration: segmentDuration,
                    fileURL: outputURL,
                    fileSize: fileSize
                )
            )

            progress?(Double(item.index + 1) / Double(max(plan.count, 1)))
        }

        return exportedSegments
    }

    private func trackActiveExportSession(_ exporter: AVAssetExportSession, for audiobookId: UUID) {
        repairStateLock.lock()
        activeExportSessions[audiobookId] = exporter
        repairStateLock.unlock()
    }

    private func clearActiveExportSession(for audiobookId: UUID) {
        repairStateLock.lock()
        activeExportSessions.removeValue(forKey: audiobookId)
        repairStateLock.unlock()
    }

    private func clearCancellationState(for audiobookId: UUID) {
        repairStateLock.lock()
        activeExportSessions.removeValue(forKey: audiobookId)
        cancelledAudiobookIDs.remove(audiobookId)
        repairStateLock.unlock()
    }

    private func isRepairCancelled(for audiobookId: UUID) -> Bool {
        repairStateLock.lock()
        let isCancelled = cancelledAudiobookIDs.contains(audiobookId)
        repairStateLock.unlock()
        return isCancelled
    }

    private func throwIfRepairCancelled(for audiobookId: UUID) throws {
        if isRepairCancelled(for: audiobookId) {
            throw CancellationError()
        }
    }

    private func persistSegments(
        exportedSegments: [ExportedSegment],
        audiobookObjectID: NSManagedObjectID,
        context: NSManagedObjectContext,
        replaceExistingSegments: Bool
    ) async throws -> [NSManagedObjectID] {
        try await context.perform {
            guard let audiobook = try context.existingObject(with: audiobookObjectID) as? Audiobook else {
                throw RepairError.audiobookNotFound
            }

            if replaceExistingSegments {
                let existingRequest = NSFetchRequest<NSManagedObject>(entityName: "AudiobookSegment")
                existingRequest.predicate = NSPredicate(format: "audiobook == %@", audiobook)
                let existing = try context.fetch(existingRequest)
                for segment in existing {
                    context.delete(segment)
                }
            }

            guard let segmentEntity = NSEntityDescription.entity(forEntityName: "AudiobookSegment", in: context),
                  let syncStateEntity = NSEntityDescription.entity(forEntityName: "SegmentSyncState", in: context) else {
                throw RepairError.noSegmentsCreated
            }

            var createdObjectIDs: [NSManagedObjectID] = []
            createdObjectIDs.reserveCapacity(exportedSegments.count)

            for exported in exportedSegments {
                let segment = AudiobookSegment(entity: segmentEntity, insertInto: context)
                segment.id = UUID()
                segment.segmentIndex = Int32(exported.index)
                segment.title = exported.title
                segment.fileURL = exported.fileURL
                segment.fileRelativePath = StorageService.shared.makeRelative(exported.fileURL)
                segment.startTime = exported.startTime
                segment.duration = exported.duration
                segment.fileSize = exported.fileSize
                segment.isChapterBased = exported.chapterBased
                segment.chapterTitle = exported.chapterTitle
                segment.audiobook = audiobook

                let syncState = SegmentSyncState(entity: syncStateEntity, insertInto: context)
                syncState.shouldSync = false
                syncState.onWatch = false
                syncState.state = "idle"
                syncState.progress = 0.0
                syncState.lastError = nil
                syncState.lastErrorCode = 0
                syncState.updatedAt = Date()
                syncState.segment = segment
                segment.watchSyncState = syncState

                createdObjectIDs.append(segment.objectID)
            }

            try context.save()
            return createdObjectIDs
        }
    }

    private func normalizedTitle(_ title: String?) -> String? {
        let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let trimmed, !trimmed.isEmpty else { return nil }
        return trimmed
    }

    private func validateChapters(
        _ chapters: [AudioManager.ChapterInfo],
        totalDuration: Double
    ) -> [AudioManager.ChapterInfo] {
        let valid = chapters
            .filter { chapter in
                guard chapter.time >= 0, chapter.time < totalDuration else { return false }
                let title = normalizedTitle(chapter.title) ?? ""
                guard !title.isEmpty, title != "Chapter", title != "Track" else { return false }
                return true
            }
            .sorted { $0.time < $1.time }

        let minimumSpacing: Double = 2.0
        var deduplicated: [AudioManager.ChapterInfo] = []
        deduplicated.reserveCapacity(valid.count)

        for chapter in valid {
            if let last = deduplicated.last, chapter.time - last.time < minimumSpacing {
                continue
            }
            deduplicated.append(chapter)
        }

        return deduplicated
    }
}

extension AudiobookSegmentationRepairService {
    func isRepairCancelledForTesting(_ audiobookId: UUID) -> Bool {
        isRepairCancelled(for: audiobookId)
    }

    func clearRepairCancellationForTesting(_ audiobookId: UUID) {
        clearCancellationState(for: audiobookId)
    }

    func multipartSegmentPlanForTesting(
        title: String,
        sourceParts: [(index: Int, title: String, startTime: Double, duration: Double, sourceURL: URL)]
    ) -> [SegmentPlanSummaryForTesting] {
        let metadata = sourceParts.map {
            SourcePartMetadata(
                index: $0.index,
                title: $0.title,
                startTime: $0.startTime,
                duration: $0.duration,
                sourceURL: $0.sourceURL
            )
        }
        return buildPlanForSourceParts(metadata, title: title).map { plan in
            let matchingPart = metadata.last { $0.startTime <= plan.startTime }?.index ?? 0
            return SegmentPlanSummaryForTesting(
                index: plan.index,
                startTime: plan.startTime,
                duration: plan.endTime - plan.startTime,
                sourcePartIndex: matchingPart
            )
        }
    }
}
