import SwiftUI
import Combine
import WatchConnectivity
import WatchKit

struct WatchPhoneOnDeckView: View {
    /// Which On Deck list this screen shows. `.phoneRemote` fetches the full queue live
    /// from the iPhone and plays remotely; `.watchLocal` renders only the queued episodes
    /// already downloaded to the Watch and plays them on-device.
    enum Source {
        case watchLocal
        case phoneRemote
    }

    @EnvironmentObject var viewModel: WatchViewModel
    @EnvironmentObject var router: WatchRouter

    var source: Source = .phoneRemote
    var onSelected: (() -> Void)? = nil

    @State private var isLoading = false
    @State private var items: [WatchOnDeckItem] = []
    @State private var loadError: String?
    @State private var activeRequestID: UUID?
    @State private var requestTimeoutWorkItem: DispatchWorkItem?
    @State private var markedPlayedItemIds: Set<UUID> = []
    @State private var refreshCancellable: AnyCancellable?

    private let requestTimeout: TimeInterval = 8

    private func phoneConnectionError(_ message: String) -> some View {
        WatchPhoneRecoveryView(viewModel: viewModel, message: message, onRetry: requestOnDeck)
    }

    private var isPhoneSource: Bool { source == .phoneRemote }

    var body: some View {
        Group {
            if let phoneSourceAvailabilityMessage, items.isEmpty {
                phoneConnectionError(phoneSourceAvailabilityMessage)
            } else if isPhoneSource && isLoading {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("Loading…")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if isPhoneSource, let loadError, items.isEmpty {
                phoneConnectionError(loadError)
            } else if items.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "tray")
                        .font(.title2)
                        .foregroundColor(.secondary)
                    Text(isPhoneSource ? "No episodes on deck" : "No On Deck episodes on Watch")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Text(
                        isPhoneSource
                            ? "Subscribe to podcasts on iPhone and enable On Deck."
                            : "Sync On Deck episodes from Manage Downloads to play them here."
                    )
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding()
            } else {
                List(items) { item in
                    Button(action: { play(item) }) {
                        OnDeckRow(item: item)
                    }
                    .buttonStyle(.plain)
                    .watchMarkedPlayedRow(isMarkedPlayed: markedPlayedItemIds.contains(item.id))
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        WatchMarkPlayedButton {
                            markPlayed(item)
                        }
                        .disabled(markedPlayedItemIds.contains(item.id))

                        WatchRemoveButton {
                            removeFromQueue(item)
                        }
                        .disabled(markedPlayedItemIds.contains(item.id))
                    }
                }
            }
        }
        .navigationTitle("On Deck")
        .onAppear {
            if isPhoneSource {
                requestOnDeck()
            } else {
                reloadLocal()
                setupLocalObservers()
            }
        }
        .onDisappear {
            refreshCancellable?.cancel()
            cancelPendingRequest()
        }
    }

    // MARK: - Local

    private func reloadLocal() {
        items = viewModel.loadLocalOnDeckItems()
    }

    private func setupLocalObservers() {
        guard !isPhoneSource else { return }
        refreshCancellable = NotificationCenter.default
            .publisher(for: .watchSyncStatusChanged)
            .merge(with: NotificationCenter.default.publisher(for: .watchFileReceived))
            .debounce(for: .milliseconds(300), scheduler: RunLoop.main)
            .sink { _ in reloadLocal() }
    }

    // MARK: - Network

    private var phoneSourceAvailabilityMessage: String? {
        guard isPhoneSource else { return nil }
        return viewModel.interactivePhoneRequestAvailabilityMessage()
    }

    private func requestOnDeck() {
        if let availabilityMessage = phoneSourceAvailabilityMessage {
            Log.error("❌ ON DECK REQUEST: unavailable - \(availabilityMessage)")
            loadError = availabilityMessage
            isLoading = false
            return
        }

        let requestID = UUID()
        activeRequestID = requestID
        Log.info("📡 ON DECK REQUEST: requesting iPhone On Deck list")
        isLoading = true
        loadError = nil
        scheduleRequestTimeout(for: requestID)

        WCSession.default.sendMessage(
            ["action": "requestOnDeck"],
            replyHandler: { reply in
                DispatchQueue.main.async {
                    guard completeRequest(requestID) else { return }
                    Log.info("📡 ON DECK REQUEST: received reply keys=\(Array(reply.keys))")
                    parseReply(reply)
                    isLoading = false
                }
            },
            errorHandler: { error in
                DispatchQueue.main.async {
                    guard completeRequest(requestID) else { return }
                    Log.error("❌ ON DECK REQUEST FAILED: \(error.localizedDescription)")
                    loadError = "iPhone not reachable. Open Audara on your iPhone and try again."
                    isLoading = false
                }
            }
        )
    }

    private func parseReply(_ reply: [String: Any]) {
        guard let episodesData = reply["episodes"] as? [[String: Any]] else {
            Log.error("❌ ON DECK PARSE FAILED: missing episodes payload")
            loadError = "Could not load On Deck. Try again."
            return
        }
        Log.info("📡 ON DECK PARSE: loaded \(episodesData.count) items")
        items = episodesData.compactMap { WatchOnDeckItem(from: $0) }
    }

    private func scheduleRequestTimeout(for requestID: UUID) {
        requestTimeoutWorkItem?.cancel()
        let work = DispatchWorkItem {
            guard activeRequestID == requestID, isLoading else { return }
            Log.error("❌ ON DECK REQUEST TIMED OUT")
            activeRequestID = nil
            requestTimeoutWorkItem = nil
            loadError = "iPhone not reachable. Open Audara on your iPhone and try again."
            isLoading = false
        }
        requestTimeoutWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + requestTimeout, execute: work)
    }

    private func completeRequest(_ requestID: UUID) -> Bool {
        guard activeRequestID == requestID else { return false }
        requestTimeoutWorkItem?.cancel()
        requestTimeoutWorkItem = nil
        activeRequestID = nil
        return true
    }

    private func cancelPendingRequest() {
        requestTimeoutWorkItem?.cancel()
        requestTimeoutWorkItem = nil
        activeRequestID = nil
    }

    // MARK: - Playback

    /// Resolves the on-disk episode record backing a local On Deck row.
    private func localEpisode(for item: WatchOnDeckItem) -> WatchEpisode? {
        viewModel.loadLocalEpisodes().first { $0.id == item.id }
    }

    private func play(_ item: WatchOnDeckItem) {
        let shortId = item.id.uuidString.prefix(8)
        guard !markedPlayedItemIds.contains(item.id) else {
            Log.audio("⌚ Tap did not start playback: episode \(shortId) already marked played (list=onDeck)")
            return
        }
        WKInterfaceDevice.current().play(.click)

        if !isPhoneSource {
            guard let episode = localEpisode(for: item) else {
                Log.error("⌚ Tap did not start playback: episode \(shortId) not in local episodes (list=onDeck)")
                viewModel.infoMessage = "Episode not found"
                viewModel.scheduleInfoClear()
                return
            }
            if viewModel.playLocalEpisode(episode: episode, sourceList: "onDeck") {
                onSelected?()
            }
            return
        }

        // Ask iPhone to play this episode remotely
        let message: [String: Any] = [
            "action": "play",
            "contentId": item.id.uuidString,
            "contentType": "podcastEpisode",
            "contentTitle": item.title,
            "timestamp": Date().timeIntervalSince1970
        ]
        viewModel.registerManualModeSelection(.remote)
        viewModel.sendMessage(message)
        viewModel.setMode(.remote)
        router.showPlayer()
    }

    private func markPlayed(_ item: WatchOnDeckItem) {
        WKInterfaceDevice.current().play(.success)
        markedPlayedItemIds.insert(item.id)

        if !isPhoneSource {
            // Local mark-played writes through to the phone via the Watch's normal
            // progress-sync path, so no interactive request is needed here.
            if let episode = localEpisode(for: item) {
                viewModel.markLocalEpisodePlayed(episode)
            }
            items.removeAll { $0.id == item.id }
            return
        }

        viewModel.sendMarkPlayedRequest(
            contentID: item.id,
            contentType: "podcastEpisode",
            allowBackgroundDelivery: false
        ) { success in
            guard success else {
                markedPlayedItemIds.remove(item.id)
                WKInterfaceDevice.current().play(.failure)
                return
            }
            loadError = nil
        }
    }

    private func removeFromQueue(_ item: WatchOnDeckItem) {
        WKInterfaceDevice.current().play(.success)
        markedPlayedItemIds.insert(item.id)

        if !isPhoneSource {
            // Removing on the Watch deletes the local copy — the episode stays queued on
            // iPhone (and keeps its position), matching the Remove swipe elsewhere on Watch.
            if let episode = localEpisode(for: item) {
                viewModel.removeEpisodeFromWatch(episode)
            }
            items.removeAll { $0.id == item.id }
            return
        }

        viewModel.sendRemoveFromQueueRequest(
            contentID: item.id,
            contentType: "podcastEpisode",
            allowBackgroundDelivery: false
        ) { success in
            guard success else {
                markedPlayedItemIds.remove(item.id)
                WKInterfaceDevice.current().play(.failure)
                return
            }
            loadError = nil
        }
    }
}

// MARK: - Row

private struct OnDeckRow: View {
    @Environment(\.appAccent) private var appAccent
    let item: WatchOnDeckItem

    var body: some View {
        HStack(spacing: 8) {
            if let data = item.artworkData, let uiImage = UIImage(data: data) {
                Image(uiImage: uiImage)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 36, height: 36)
                    .cornerRadius(4)
                    .clipped()
            } else {
                Image(systemName: "mic")
                    .font(.body)
                    .frame(width: 36, height: 36)
                    .background(Color.secondary.opacity(0.2))
                    .cornerRadius(4)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(item.title)
                    .font(.body)
                    .lineLimit(2)

                if let podcastTitle = item.podcastTitle {
                    Text(podcastTitle)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }

                HStack(spacing: 6) {
                    Text(item.formattedDuration)
                        .font(.caption2)
                        .foregroundColor(.secondary)

                    if item.isInProgress {
                        ProgressView(value: item.progressFraction)
                            .progressViewStyle(.linear)
                            .tint(appAccent)
                            .frame(maxWidth: .infinity)
                    }
                }
            }
        }
    }
}
