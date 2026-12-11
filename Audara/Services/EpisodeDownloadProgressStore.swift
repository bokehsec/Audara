//
//  EpisodeDownloadProgressStore.swift
//  Audara
//
//  Per-episode download progress for SwiftUI rows.
//
//  `PodcastDownloadManager.activeDownloads` is one `@Published` dictionary, so a view
//  that observes the manager re-renders on every progress tick of every download. This
//  store mirrors that dictionary but tracks reads per episode id: a row that reads
//  `store[episodeId]` is invalidated only when that episode's entry changes.
//

import Foundation
import Observation

@MainActor
final class EpisodeDownloadProgressStore: Observable {

    static let shared = EpisodeDownloadProgressStore()

    private let registrar = ObservationRegistrar()
    private var entries: [UUID: DownloadProgress] = [:]

    /// Progress of an active download, or nil when the episode isn't downloading.
    /// Registers an observation on this episode's entry only.
    subscript(episodeId: UUID) -> DownloadProgress? {
        registrar.access(self, keyPath: \EpisodeDownloadProgressStore.[episodeId])
        return entries[episodeId]
    }

    /// Convenience for views holding an optional episode id.
    func progress(for episodeId: UUID?) -> DownloadProgress? {
        guard let episodeId else { return nil }
        return self[episodeId]
    }

    /// Called by `PodcastDownloadManager` whenever `activeDownloads` changes.
    func apply(old: [UUID: DownloadProgress], new: [UUID: DownloadProgress]) {
        for (id, progress) in new where old[id] != progress {
            set(progress, for: id)
        }
        for id in old.keys where new[id] == nil {
            set(nil, for: id)
        }
    }

    private func set(_ progress: DownloadProgress?, for episodeId: UUID) {
        registrar.withMutation(of: self, keyPath: \EpisodeDownloadProgressStore.[episodeId]) {
            entries[episodeId] = progress
        }
    }
}
