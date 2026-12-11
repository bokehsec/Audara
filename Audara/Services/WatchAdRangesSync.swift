//
//  WatchAdRangesSync.swift
//  Audara
//
//  Sends ad ranges (PP-3) to the Watch: with each episode transfer, and afterwards as one
//  small replace-undelivered userInfo message (model: `PlaybackSpeedSync`). Wire format and
//  Watch-side rules are in `AdRangeWire.swift`.
//
//  The message carries EVERY episode that is on the Watch (or on its way) and has usable
//  ranges. An episode that lost its ranges (switch off, account disconnected, file replaced
//  or removed) is simply missing from the newest message, and the Watch clears it.
//

import CoreData
import Foundation
import os
import WatchConnectivity

private let logAdRanges = Logger(subsystem: "com.audara.app", category: "watch-ad-ranges")

@MainActor
enum WatchAdRangesSync {
    /// True once a non-empty map was sent: after that an empty map must be sent too, so the
    /// Watch clears what it was given. Never sent anything -> never sends anything (no traffic
    /// for people without PinePods).
    static let sentNonEmptyDefaultsKey = "watch_ad_ranges_sent_nonempty_v1"
    static let debounce: TimeInterval = 1.5
    /// Episodes whose copy ON THE WATCH is known to be the server's analysed copy (confirmed by
    /// the Watch). Ranges only ever go out for these: a phone file that was replaced after an
    /// older (publisher) copy reached the Watch would otherwise get marks that do not fit.
    static let confirmedDefaultsKey = "watch_ad_server_copy_confirmed_v1"
    /// Episodes whose file is on its way to the Watch and is the server's copy.
    static let inFlightDefaultsKey = "watch_ad_server_copy_inflight_v1"

    // Seams for tests.
    static var rangesProvider: (Episode) -> [AdRange] = { episode in
        PinePodsAdSkipCoordinator.shared.usableRanges(for: episode, assetDuration: nil)
    }
    static var now: () -> Date = Date.init
    /// Delivers the message; returns false when it could not be queued.
    static var deliver: ([String: Any]) -> Bool = { message in
        guard WCSession.isSupported() else { return false }
        let session = WCSession.default
        guard session.activationState == .activated, session.isPaired, session.isWatchAppInstalled else { return false }
        for transfer in session.outstandingUserInfoTransfers where transfer.userInfo["action"] as? String == AdRangeWire.updateAction {
            transfer.cancel()
        }
        session.transferUserInfo(message)
        return true
    }

    /// Whether there is a paired Watch with the app to send to at all.
    static var isWatchAvailable: () -> Bool = {
        WCSession.isSupported() && WCSession.default.isPaired && WCSession.default.isWatchAppInstalled
    }

    private static var pendingSend: Task<Void, Never>?

    // MARK: With a transfer

    /// Metadata entries for an episode file transfer.
    static func transferMetadata(for episode: Episode) -> [String: Any] {
        AdRangeWire.transferMetadata(ranges: rangesProvider(episode), stamp: now().timeIntervalSince1970)
    }

    // MARK: After a transfer

    // MARK: Which copy the Watch holds

    private static func idSet(_ key: String, _ defaults: UserDefaults) -> Set<String> {
        Set(defaults.stringArray(forKey: key) ?? [])
    }

    private static func store(_ ids: Set<String>, _ key: String, _ defaults: UserDefaults) {
        defaults.set(ids.sorted(), forKey: key)
    }

    /// True when the Watch is known to hold the server's copy of this episode.
    static func watchHoldsServerCopy(_ id: UUID, defaults: UserDefaults = .standard) -> Bool {
        idSet(confirmedDefaultsKey, defaults).contains(id.uuidString)
    }

    /// A file transfer for this episode starts now: remember whether the file it carries is the
    /// server's copy. (Nothing is promised to the Watch until it confirms receipt.)
    static func noteTransferStarted(_ episode: Episode, defaults: UserDefaults = .standard) {
        guard let id = episode.id?.uuidString else { return }
        var inFlight = idSet(inFlightDefaultsKey, defaults)
        if episode.localFileURL != nil, episode.pinepodsLink?.localFileIsServerCopy == true {
            inFlight.insert(id)
        } else {
            inFlight.remove(id)
        }
        store(inFlight, inFlightDefaultsKey, defaults)
    }

    /// The Watch confirmed it received the episode file: it now holds whatever was sent last.
    /// It counts as the server's copy only when the Watch's reported size equals the phone's
    /// current file size (when both are known); otherwise the Watch may hold a different copy.
    static func noteWatchConfirmed(
        episodeID: UUID,
        reportedSize: Int64? = nil,
        phoneFileSize: Int64? = nil,
        defaults: UserDefaults = .standard
    ) {
        let id = episodeID.uuidString
        var confirmed = idSet(confirmedDefaultsKey, defaults)
        var inFlight = idSet(inFlightDefaultsKey, defaults)
        let wasServerCopy = inFlight.remove(id) != nil
        var sizesAgree = true
        if let reportedSize, let phoneFileSize, reportedSize > 0, phoneFileSize > 0 {
            sizesAgree = reportedSize == phoneFileSize
        }
        let changed: Bool
        if wasServerCopy && sizesAgree { changed = confirmed.insert(id).inserted } else { changed = confirmed.remove(id) != nil }
        store(confirmed, confirmedDefaultsKey, defaults)
        store(inFlight, inFlightDefaultsKey, defaults)
        if changed { rangesChanged() }
    }

    /// The phone got a NEW file for this episode (a download finished, or the file was removed):
    /// whatever the Watch holds or is receiving is no longer known to match it.
    static func forgetWatchCopy(episodeID: UUID, defaults: UserDefaults = .standard) {
        let id = episodeID.uuidString
        var confirmed = idSet(confirmedDefaultsKey, defaults)
        var inFlight = idSet(inFlightDefaultsKey, defaults)
        let changed = confirmed.remove(id) != nil
        let hadInFlight = inFlight.remove(id) != nil
        guard changed || hadInFlight else { return }
        store(confirmed, confirmedDefaultsKey, defaults)
        store(inFlight, inFlightDefaultsKey, defaults)
        if changed { rangesChanged() }
    }

    /// The phone replaced this episode's file (publisher copy -> server copy). Whatever the
    /// Watch holds is no longer known to match: stop sending ranges and send the new file.
    static func episodeFileReplaced(_ episode: Episode, defaults: UserDefaults = .standard) {
        if let id = episode.id?.uuidString {
            store(idSet(confirmedDefaultsKey, defaults).subtracting([id]), confirmedDefaultsKey, defaults)
            store(idSet(inFlightDefaultsKey, defaults).subtracting([id]), inFlightDefaultsKey, defaults)
        }
        resendReplacedFile(episode)
        rangesChanged()
    }

    /// Re-queues the file transfer (seam for tests).
    static var resendReplacedFile: (Episode) -> Void = { episode in
        WatchSyncCoordinator.shared.resendReplacedEpisodeFile(episode)
    }

    /// Episodes on the Watch or in transit that have usable ranges AND whose Watch copy is the
    /// server's copy.
    static func entries(
        context: NSManagedObjectContext = PersistenceController.shared.viewContext,
        defaults: UserDefaults = .standard
    ) -> [UUID: [AdRange]] {
        let confirmed = idSet(confirmedDefaultsKey, defaults)
        let request = NSFetchRequest<EpisodeWatchSyncState>(entityName: "EpisodeWatchSyncState")
        request.predicate = NSPredicate(format: "shouldSync == YES OR onWatch == YES")
        var result: [UUID: [AdRange]] = [:]
        for state in (try? context.fetch(request)) ?? [] {
            guard let episode = state.episode, !episode.isDeleted, let id = episode.id,
                  confirmed.contains(id.uuidString) else { continue }
            let ranges = rangesProvider(episode)
            if !ranges.isEmpty { result[id] = ranges }
        }
        return result
    }

    /// The message to send now, or nil when there is nothing to say (no ranges, and none were
    /// ever sent).
    static func message(
        context: NSManagedObjectContext = PersistenceController.shared.viewContext,
        defaults: UserDefaults = .standard
    ) -> [String: Any]? {
        let entries = entries(context: context, defaults: defaults)
        guard !entries.isEmpty || defaults.bool(forKey: sentNonEmptyDefaultsKey) else { return nil }
        return AdRangeWire.updateMessage(entries: entries, timestamp: now().timeIntervalSince1970)
    }

    /// Queues the full map for the Watch, replacing any undelivered earlier one.
    static func sendToWatch(
        context: NSManagedObjectContext = PersistenceController.shared.viewContext,
        defaults: UserDefaults = .standard
    ) {
        guard let message = message(context: context, defaults: defaults) else { return }
        guard deliver(message) else { return }
        let isEmpty = (message["episodes"] as? [[String: Any]] ?? []).isEmpty
        defaults.set(!isEmpty, forKey: sentNonEmptyDefaultsKey)
        logAdRanges.info("Queued ad ranges for the Watch (empty: \(isEmpty))")
    }

    /// Called whenever ranges may have changed (marks stored or cleared, switch, disconnect).
    /// Bursts collapse into one send.
    static func rangesChanged() {
        guard isWatchAvailable() else { return }
        pendingSend?.cancel()
        pendingSend = Task { @MainActor in
            try? await Task.sleep(for: .seconds(debounce))
            guard !Task.isCancelled else { return }
            pendingSend = nil
            sendToWatch()
        }
    }
}
