//
//  EpisodeRowActions.swift
//  Audara
//
//  Shared swipe actions for Episode rows (rows provide their own long-press menu).
//  Centralizes Mark Played toggle, Add to Playlist,
//  and context-specific Remove across all episode-bearing surfaces.
//

import SwiftUI
import CoreData
import Observation

// MARK: - EpisodeActionProvider Protocol

/// Provides universal episode data-mutating actions for use by `EpisodeRowActions`.
///
/// Each hosting ViewModel conforms to supply the service calls
/// (`PodcastService` for mark played/unplayed) plus any post-action
/// refresh specific to that screen.
@MainActor
protocol EpisodeActionProvider: AnyObject {
    func markPlayed(_ episode: Episode)
    func markUnplayed(_ episode: Episode)
    func addToOnDeck(_ episode: Episode)
}

// MARK: - EpisodeRowActions ViewModifier

/// Shared swipe actions for `Episode` rows. Rows provide their own long-press menu.
///
/// Centralizes:
/// - **Mark Played / Unplayed toggle** — always via `EpisodeActionProvider` → `PodcastService`.
///   Label and icon flip based on `episode.isPlayed`.
/// - **Add to Playlist** — closure-based (view-level concern: triggers the Add to Playlist sheet).
///   Gated by `FeatureFlags.playlistsEnabled`. Pass `nil` to omit.
/// - **Remove** — closure-based, context-specific.
///   `nil` ⇒ no Remove action shown.
///
/// Remove label/symbol/tint are intentionally context-specific (decision 4):
/// - Home On Deck: `rectangle.stack.badge.minus` + `MartianTheme.textSecondary`
/// - Playlist: `minus.circle` + `.red` (defaults)
struct EpisodeRowActions: ViewModifier {
    @Environment(\.appAccent) private var appAccent

    let episode: Episode
    let provider: any EpisodeActionProvider
    var onAddToPlaylist: (() -> Void)? = nil
    var onRemove: (() -> Void)? = nil
    var removeLabel: String = "Remove"
    var removeSystemImage: String = "minus.circle"
    var removeTint: Color = .red

    func body(content: Content) -> some View {
        if FeatureFlags.playlistsEnabled, let onAddToPlaylist {
            // No context menu here: the row supplies its own full long-press menu, and an outer
            // `.contextMenu` would replace it (the row's other actions would disappear).
            content
                .swipeActions(edge: .leading, allowsFullSwipe: false) {
                    Button {
                        onAddToPlaylist()
                    } label: {
                        Label("Add to Playlist", systemImage: "text.badge.plus")
                    }
                    .tint(appAccent)
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    trailingButtons
                }
        } else {
            content
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    trailingButtons
                }
        }
    }

    @ViewBuilder
    private var trailingButtons: some View {
        Button {
            if episode.isPlayed {
                provider.markUnplayed(episode)
            } else {
                provider.markPlayed(episode)
            }
        } label: {
            Label(
                episode.isPlayed ? "Mark Unplayed" : "Mark Played",
                systemImage: episode.isPlayed ? "circle" : "checkmark.circle.fill"
            )
        }
        .tint(MartianTheme.statusSuccess)

        if let onRemove {
            Button {
                onRemove()
            } label: {
                Label(removeLabel, systemImage: removeSystemImage)
            }
            .tint(removeTint)
        }
    }
}

// MARK: - View Extension

extension View {
    /// Apply shared episode row swipe actions.
    ///
    /// - Parameters:
    ///   - episode: The episode to act on.
    ///   - provider: The ViewModel conforming to `EpisodeActionProvider` for mark played.
    ///   - onAddToPlaylist: Closure to trigger the Add to Playlist sheet. `nil` ⇒ no Add to Playlist action.
    ///   - onRemove: Closure for context-specific removal. `nil` ⇒ no Remove action.
    ///   - removeLabel: Label for the Remove button (context-specific).
    ///   - removeSystemImage: SF Symbol for the Remove button (context-specific).
    ///   - removeTint: Tint color for the Remove button.
    func episodeRowActions(
        episode: Episode,
        provider: any EpisodeActionProvider,
        onAddToPlaylist: (() -> Void)? = nil,
        onRemove: (() -> Void)? = nil,
        removeLabel: String = "Remove",
        removeSystemImage: String = "minus.circle",
        removeTint: Color = .red
    ) -> some View {
        modifier(EpisodeRowActions(
            episode: episode,
            provider: provider,
            onAddToPlaylist: onAddToPlaylist,
            onRemove: onRemove,
            removeLabel: removeLabel,
            removeSystemImage: removeSystemImage,
            removeTint: removeTint
        ))
    }
}

// MARK: - Download state (shared by episode rows, menus and Episode Details)

/// What is saved about an episode's download, captured into row snapshots on appearance/change.
/// Live byte progress is deliberately not here: it comes from `EpisodeDownloadProgressStore`,
/// read only by the small child views below, so a row does not re-render on progress ticks.
enum EpisodeDownloadPersistedState: Equatable {
    case none
    /// Queued or started; `lastError` is set while a failed attempt waits for its automatic retry.
    case inProgress(lastError: String?)
    case downloaded
    case failed(reason: String?)

    /// - Parameters mirror the `Download` entity. A deferred automatic download (storage cap)
    ///   is not a failure the user needs to see, so it resolves to `.none`.
    static func resolve(isDownloaded: Bool, status: String?, lastError: String?, downloadSource: String?) -> Self {
        if isDownloaded { return .downloaded }
        let reason = friendlyReason(lastError)
        switch status {
        case "queued", "downloading":
            return .inProgress(lastError: reason)
        case "failed":
            if reason == "Podcast storage cap reached", downloadSource != "manual" { return .none }
            return .failed(reason: reason)
        default:
            return .none
        }
    }

    /// The manager stores the system's own wording; CFNetwork reports a dead background download
    /// service as the bare "unknown error", which tells the listener nothing.
    static func friendlyReason(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        if trimmed.caseInsensitiveCompare("unknown error") == .orderedSame {
            return "Service unavailable"
        }
        return trimmed
    }

    static func capture(_ episode: Episode) -> Self {
        let download = episode.download
        return resolve(isDownloaded: episode.playableFileURL != nil, status: download?.status,
                       lastError: download?.lastError, downloadSource: download?.downloadSource)
    }
}

/// The state a row or sheet shows: saved state combined with live progress and any local rejection.
enum EpisodeDownloadDisplayState: Equatable {
    case none
    /// Queued, connecting, or waiting to retry: no bytes have arrived yet.
    case starting(retryingAfter: String?)
    case downloading(fraction: Double, bytes: Int64)
    case downloaded
    case failed(reason: String?)

    static func resolve(persisted: EpisodeDownloadPersistedState, live: DownloadProgress?, issue: String?) -> Self {
        if case .downloaded = persisted { return .downloaded }
        if let live {
            if live.bytesDownloaded <= 0 { return .starting(retryingAfter: nil) }
            return .downloading(fraction: min(max(live.progress, 0), 1), bytes: live.bytesDownloaded)
        }
        switch persisted {
        case .inProgress(let lastError): return .starting(retryingAfter: lastError)
        case .failed(let reason): return .failed(reason: reason ?? issue)
        default: return issue.map { .failed(reason: $0) } ?? .none
        }
    }

    var isActive: Bool {
        switch self {
        case .starting, .downloading: return true
        default: return false
        }
    }

    /// "Starting…" until bytes arrive, then "Downloading… 42% · 12.3 MB". Never a zero byte count.
    var statusText: String? {
        switch self {
        case .starting(let retryingAfter):
            return retryingAfter == nil ? "Starting…" : "Retrying…"
        case .downloading(let fraction, let bytes):
            let percent = "Downloading… \(Int((fraction * 100).rounded(.down)))%"
            if let size = Self.byteCountText(bytes) { return "\(percent) · \(size)" }
            return percent
        case .failed:
            return "Download failed"
        default:
            return nil
        }
    }

    private static let byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter
    }()

    /// nil for zero or negative sizes, so the UI never shows "Zero KB".
    static func byteCountText(_ bytes: Int64) -> String? {
        bytes > 0 ? byteFormatter.string(fromByteCount: bytes) : nil
    }
}

/// Download problems that never reach the saved `Download` row because the manager refused to start
/// (no download link, not enough space). Kept in memory, per episode, so the row can show them.
@MainActor
final class EpisodeDownloadIssueStore: Observable {
    static let shared = EpisodeDownloadIssueStore()

    private let registrar = ObservationRegistrar()
    private var issues: [UUID: String] = [:]

    subscript(episodeId: UUID) -> String? {
        registrar.access(self, keyPath: \EpisodeDownloadIssueStore.[episodeId])
        return issues[episodeId]
    }

    func set(_ message: String?, for episodeId: UUID) {
        guard issues[episodeId] != message else { return }
        registrar.withMutation(of: self, keyPath: \EpisodeDownloadIssueStore.[episodeId]) {
            issues[episodeId] = message
        }
    }

    /// Episodes whose download the listener asked for from the UI since launch. Only these are
    /// flagged as failed in list rows: the app also downloads on its own (On Deck, Watch
    /// playlists, streaming) and retries by itself, and flagging every such failure would cover
    /// whole lists in warnings when offline. Episode Details always shows the saved failure.
    private var requested: Set<UUID> = []

    func wasRequested(_ episodeId: UUID) -> Bool {
        registrar.access(self, keyPath: \EpisodeDownloadIssueStore.[episodeId])
        return requested.contains(episodeId)
    }

    func markRequested(_ episodeId: UUID) {
        guard !requested.contains(episodeId) else { return }
        registrar.withMutation(of: self, keyPath: \EpisodeDownloadIssueStore.[episodeId]) {
            _ = requested.insert(episodeId)
        }
    }
}

/// The three download actions, shared so every surface behaves the same. The manager is only called.
@MainActor
enum EpisodeDownloadControl {
    /// Starts (or retries) a download. A refusal is kept for the row to show instead of vanishing.
    static func start(_ episode: Episode) {
        guard let id = episode.id else { return }
        EpisodeDownloadIssueStore.shared.markRequested(id)
        do {
            try PodcastDownloadManager.shared.downloadEpisode(episode)
            EpisodeDownloadIssueStore.shared.set(nil, for: id)
        } catch DownloadError.alreadyDownloading {
            return
        } catch {
            EpisodeDownloadIssueStore.shared.set(error.localizedDescription, for: id)
        }
    }

    static func cancel(_ episode: Episode) {
        if let id = episode.id { EpisodeDownloadIssueStore.shared.set(nil, for: id) }
        PodcastDownloadManager.shared.cancelDownload(for: episode)
    }

    static func remove(_ episode: Episode) {
        guard let id = episode.id else { return }
        do {
            try PodcastDownloadManager.shared.deleteDownload(for: episode)
            EpisodeDownloadIssueStore.shared.set(nil, for: id)
        } catch {
            EpisodeDownloadIssueStore.shared.set("Couldn't remove the download: \(error.localizedDescription)", for: id)
        }
    }
}

enum EpisodeDownloadAction {
    case start, cancel, remove

    @MainActor
    func perform(on episode: Episode) {
        switch self {
        case .start: EpisodeDownloadControl.start(episode)
        case .cancel: EpisodeDownloadControl.cancel(episode)
        case .remove: EpisodeDownloadControl.remove(episode)
        }
    }
}

/// Tiny observing child: the only part of a row that follows this episode's download.
private struct EpisodeDownloadObserver<Content: View>: View {
    let episodeId: UUID?
    let persisted: EpisodeDownloadPersistedState
    @ViewBuilder let content: (EpisodeDownloadDisplayState) -> Content

    var body: some View {
        let live = EpisodeDownloadProgressStore.shared.progress(for: episodeId)
        let issue = episodeId.flatMap { EpisodeDownloadIssueStore.shared[$0] }
        content(.resolve(persisted: persisted, live: live, issue: issue))
    }
}

/// Compact download glyph for an episode row's metadata line: done or a small progress ring.
/// A failure is shown by `EpisodeDownloadFailureLine` under the metadata.
struct EpisodeDownloadGlyph: View {
    let episodeId: UUID?
    let persisted: EpisodeDownloadPersistedState

    var body: some View {
        EpisodeDownloadObserver(episodeId: episodeId, persisted: persisted) { state in
            switch state {
            case .none:
                EmptyView()
            case .downloaded:
                Image(systemName: "arrow.down.circle.fill")
                    .font(.caption)
                    .foregroundStyle(MartianTheme.textSecondary)
                    .accessibilityLabel("Downloaded")
            case .starting:
                ProgressRing(fraction: nil)
                    .accessibilityLabel("Starting download")
            case .downloading(let fraction, _):
                ProgressRing(fraction: fraction)
                    .accessibilityLabel("Downloading")
                    .accessibilityValue("\(Int(fraction * 100)) percent")
            case .failed:
                // Shown by `EpisodeDownloadFailureLine` (warning icon, text and reason) instead.
                EmptyView()
            }
        }
    }
}

/// Small circular progress; indeterminate (spinning arc) until a fraction is known.
private struct ProgressRing: View {
    let fraction: Double?
    @Environment(\.appAccent) private var appAccent
    @State private var spinning = false

    var body: some View {
        ZStack {
            Circle().stroke(MartianTheme.textSecondary.opacity(0.3), lineWidth: 2)
            Circle()
                .trim(from: 0, to: fraction.map { max($0, 0.04) } ?? 0.25)
                .stroke(appAccent, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .rotationEffect(.degrees(fraction == nil ? (spinning ? 270 : -90) : -90))
        }
        .frame(width: 13, height: 13)
        .onAppear {
            guard fraction == nil else { return }
            withAnimation(.linear(duration: 1).repeatForever(autoreverses: false)) { spinning = true }
        }
    }
}

/// One line under an episode row's metadata when its download failed: "⚠ Download failed · reason".
struct EpisodeDownloadFailureLine: View {
    let episodeId: UUID?
    let persisted: EpisodeDownloadPersistedState

    var body: some View {
        EpisodeDownloadObserver(episodeId: episodeId, persisted: persisted) { state in
            if case .failed(let reason) = state,
               let episodeId, EpisodeDownloadIssueStore.shared.wasRequested(episodeId) {
                HStack(spacing: 4) {
                    Image(systemName: "exclamationmark.triangle.fill")
                    Text(reason.map { "Download failed · \($0)" } ?? "Download failed")
                        .lineLimit(1)
                }
                .font(.caption)
                .foregroundStyle(MartianTheme.statusWarning)
                .accessibilityLabel("Download failed")
                .accessibilityValue(reason ?? "")
            }
        }
    }
}

/// Download / Cancel / Retry / Remove entries for an episode's long-press menu.
struct EpisodeDownloadMenuItems: View {
    let episodeId: UUID?
    let persisted: EpisodeDownloadPersistedState
    let perform: (EpisodeDownloadAction) -> Void

    init(episodeId: UUID?, persisted: EpisodeDownloadPersistedState, perform: @escaping (EpisodeDownloadAction) -> Void) {
        self.episodeId = episodeId
        self.persisted = persisted
        self.perform = perform
    }

    init(episode: Episode, persisted: EpisodeDownloadPersistedState) {
        self.init(episodeId: episode.id, persisted: persisted) { $0.perform(on: episode) }
    }

    var body: some View {
        EpisodeDownloadObserver(episodeId: episodeId, persisted: persisted) { state in
            switch state {
            case .none:
                Button("Download", systemImage: "arrow.down.circle") { perform(.start) }
            case .starting, .downloading:
                Button("Cancel Download", systemImage: "xmark.circle") { perform(.cancel) }
            case .downloaded:
                Button("Remove Download", systemImage: "trash") { perform(.remove) }
            case .failed:
                Button("Retry Download", systemImage: "arrow.clockwise") { perform(.start) }
            }
        }
    }
}

/// Episode Details download block: status, progress, failure reason and the matching action.
struct EpisodeDownloadSection: View {
    let episode: Episode
    let episodeId: UUID?
    let persisted: EpisodeDownloadPersistedState
    @Environment(\.appAccent) private var appAccent

    var body: some View {
        EpisodeDownloadObserver(episodeId: episodeId, persisted: persisted) { state in
            VStack(alignment: .leading, spacing: 10) {
                statusView(for: state)
                actionButton(for: state)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private func statusView(for state: EpisodeDownloadDisplayState) -> some View {
        switch state {
        case .none:
            Label("Streams on iPhone", systemImage: "antenna.radiowaves.left.and.right")
                .font(.subheadline).foregroundStyle(MartianTheme.textSecondary)
        case .downloaded:
            Label("Downloaded on iPhone", systemImage: "arrow.down.circle.fill")
                .font(.subheadline).foregroundStyle(MartianTheme.textSecondary)
        case .starting:
            VStack(alignment: .leading, spacing: 4) {
                ProgressView().progressViewStyle(.linear)
                Text(state.statusText ?? "Starting…").font(.subheadline).foregroundStyle(MartianTheme.textSecondary)
            }
        case .downloading(let fraction, _):
            VStack(alignment: .leading, spacing: 4) {
                ProgressView(value: fraction)
                Text(state.statusText ?? "").font(.subheadline).foregroundStyle(MartianTheme.textSecondary)
            }
        case .failed(let reason):
            VStack(alignment: .leading, spacing: 2) {
                Label("Download failed", systemImage: "exclamationmark.triangle.fill")
                    .font(.subheadline.weight(.semibold)).foregroundStyle(MartianTheme.statusWarning)
                if let reason {
                    Text(reason).font(.footnote).foregroundStyle(MartianTheme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityElement(children: .combine)
        }
    }

    @ViewBuilder
    private func actionButton(for state: EpisodeDownloadDisplayState) -> some View {
        switch state {
        case .none:
            row("Download on iPhone", "arrow.down.circle", .start)
        case .starting, .downloading:
            row("Cancel Download", "xmark.circle", .cancel)
        case .downloaded:
            row("Remove Download", "trash", .remove)
        case .failed:
            row("Retry Download", "arrow.clockwise", .start)
        }
    }

    private func row(_ title: String, _ systemImage: String, _ action: EpisodeDownloadAction) -> some View {
        Button { action.perform(on: episode) } label: {
            Label(title, systemImage: systemImage)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(appAccent)
    }
}
