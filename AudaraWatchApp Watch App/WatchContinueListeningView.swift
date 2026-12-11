import SwiftUI
import Combine
import WatchConnectivity
import WatchKit

struct WatchContinueListeningView: View {
    enum Source {
        case watchLocal
        case phoneRemote
    }

    @ObservedObject var viewModel: WatchViewModel
    let source: Source
    var onSelected: (() -> Void)? = nil

    @State private var items: [WatchContinueListeningItem] = []
    @State private var itemToDelete: WatchContinueListeningItem?
    @State private var showCannotDeleteAlert = false
    @State private var refreshCancellable: AnyCancellable?
    @State private var isLoading = false
    @State private var loadError: String?
    @State private var activeRequestID: UUID?
    @State private var requestTimeoutWorkItem: DispatchWorkItem?
    @State private var markedPlayedItemIds: Set<String> = []

    private let requestTimeout: TimeInterval = 8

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
                    Image(systemName: "play.circle")
                        .font(.title2)
                        .foregroundColor(.secondary)
                    Text(isPhoneSource ? "No in-progress content on iPhone" : "No in-progress content on Watch")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Text(
                        isPhoneSource
                            ? "Start something on iPhone to see it here."
                            : "Start an audiobook or sync from Manage Downloads."
                    )
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding()
            } else {
                List {
                    ForEach(items) { item in
                        Button(action: { select(item) }) {
                            HStack(spacing: 8) {
                                if let data = item.artwork, let uiImage = UIImage(data: data) {
                                    Image(uiImage: uiImage)
                                        .resizable()
                                        .aspectRatio(contentMode: .fill)
                                        .frame(width: 36, height: 36)
                                        .cornerRadius(4)
                                        .clipped()
                                } else {
                                    Image(systemName: item.kind == .audiobook ? "book.closed" : "mic")
                                        .font(.body)
                                        .frame(width: 36, height: 36)
                                        .background(Color.secondary.opacity(0.2))
                                        .cornerRadius(4)
                                }
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.title)
                                        .font(.body)
                                        .lineLimit(2)
                                    HStack {
                                        if let subtitle = item.subtitle, !subtitle.isEmpty {
                                            Text(subtitle)
                                                .font(.caption2)
                                                .foregroundColor(.secondary)
                                                .lineLimit(1)
                                        }
                                        Spacer()
                                        Text(item.formattedProgress)
                                            .font(.caption2)
                                            .foregroundColor(.secondary)
                                    }
                                }
                            }
                        }
                        .buttonStyle(.plain)
                        .watchMarkedPlayedRow(isMarkedPlayed: markedPlayedItemIds.contains(item.id))
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            WatchMarkPlayedButton {
                                markPlayed(item)
                            }
                            .disabled(markedPlayedItemIds.contains(item.id))

                            Button(role: .destructive) {
                                WKInterfaceDevice.current().play(.click)
                                itemToDelete = item
                            } label: {
                                Label(
                                    isPhoneSource
                                        ? "Remove"
                                        : (item.kind == .audiobook ? "Delete" : "Remove"),
                                    systemImage: isPhoneSource
                                        ? "minus.circle"
                                        : (item.kind == .audiobook ? "trash" : "minus.circle")
                                )
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("Continue Listening")
        .onAppear {
            if isPhoneSource {
                requestPhoneContinueListening()
            } else {
                reload()
                setupObservers()
            }
        }
        .onDisappear {
            refreshCancellable?.cancel()
            cancelPendingRequest()
        }
        .alert(item: $itemToDelete) { item in
            if isPhoneSource {
                return Alert(
                    title: Text("Remove from iPhone"),
                    message: Text("Remove '\(item.title)' from Continue Listening on iPhone?"),
                    primaryButton: .destructive(Text("Remove")) {
                        removeFromPhoneContinueListening(item)
                    },
                    secondaryButton: .cancel()
                )
            }

            switch item.kind {
            case .audiobook:
                return Alert(
                    title: Text("Delete Audiobook"),
                    message: Text("Remove '\(item.title)' from Watch?"),
                    primaryButton: .destructive(Text("Delete")) {
                        deleteAudiobook(item)
                    },
                    secondaryButton: .cancel()
                )
            case .episode:
                return Alert(
                    title: Text("Remove Episode"),
                    message: Text("Remove '\(item.title)' from Watch?"),
                    primaryButton: .destructive(Text("Remove")) {
                        removeEpisode(item)
                    },
                    secondaryButton: .cancel()
                )
            }
        }
        .alert(isPresented: $showCannotDeleteAlert) {
            Alert(
                title: Text("Cannot Delete"),
                message: Text("This audiobook is currently playing. Stop playback before deleting."),
                dismissButton: .default(Text("OK"))
            )
        }
    }

    private func phoneConnectionError(_ message: String) -> some View {
        WatchPhoneRecoveryView(viewModel: viewModel, message: message, onRetry: requestPhoneContinueListening)
    }

    private var isPhoneSource: Bool {
        source == .phoneRemote
    }

    private var phoneSourceAvailabilityMessage: String? {
        guard isPhoneSource else { return nil }
        return viewModel.interactivePhoneRequestAvailabilityMessage()
    }

    private func setupObservers() {
        guard !isPhoneSource else { return }
        refreshCancellable = NotificationCenter.default
            .publisher(for: .watchSyncStatusChanged)
            .merge(with: NotificationCenter.default.publisher(for: .watchFileReceived))
            .debounce(for: .milliseconds(300), scheduler: RunLoop.main)
            .sink { _ in reload() }
    }

    private func reload() {
        items = viewModel.loadContinueListeningItems()
    }

    private func select(_ item: WatchContinueListeningItem) {
        guard !markedPlayedItemIds.contains(item.id) else {
            Log.audio("⌚ Tap did not start playback: item \(item.id.prefix(8)) already marked played (list=continueListening)")
            return
        }
        if isPhoneSource {
            playRemote(item)
        } else if viewModel.playContinueListeningItem(item) {
            onSelected?()
        }
    }

    private func deleteAudiobook(_ item: WatchContinueListeningItem) {
        guard item.kind == .audiobook else { return }

        if let currentBook = viewModel.currentAudiobook, currentBook.id == item.contentID {
            WKInterfaceDevice.current().play(.failure)
            showCannotDeleteAlert = true
            return
        }

        WKInterfaceDevice.current().play(.success)
        items.removeAll { $0.id == item.id }
        viewModel.deleteLocalAudiobook(id: item.contentID)
    }

    private func removeEpisode(_ item: WatchContinueListeningItem) {
        guard item.kind == .episode,
              let episode = viewModel.loadLocalEpisodes().first(where: { $0.id == item.contentID }) else {
            return
        }

        WKInterfaceDevice.current().play(.success)
        items.removeAll { $0.id == item.id }
        viewModel.removeEpisodeFromWatch(episode)
    }

    private func markPlayed(_ item: WatchContinueListeningItem) {
        WKInterfaceDevice.current().play(.success)
        markedPlayedItemIds.insert(item.id)

        if isPhoneSource {
            viewModel.sendMarkPlayedRequest(
                contentID: item.contentID,
                contentType: item.kind == .audiobook ? "audiobook" : "podcastEpisode",
                allowBackgroundDelivery: false
            ) { success in
                guard success else {
                    markedPlayedItemIds.remove(item.id)
                    WKInterfaceDevice.current().play(.failure)
                    return
                }
                loadError = nil
            }
            return
        }

        switch item.kind {
        case .audiobook:
            viewModel.markLocalAudiobookPlayed(id: item.contentID)
        case .episode:
            if let episode = viewModel.loadLocalEpisodes().first(where: { $0.id == item.contentID }) {
                viewModel.markLocalEpisodePlayed(episode)
            }
        }
    }

    private func requestPhoneContinueListening() {
        if let availabilityMessage = phoneSourceAvailabilityMessage {
            loadError = availabilityMessage
            isLoading = false
            return
        }

        let requestID = UUID()
        activeRequestID = requestID
        isLoading = true
        loadError = nil
        scheduleRequestTimeout(for: requestID)

        WCSession.default.sendMessage(
            ["action": "requestContinueListening"],
            replyHandler: { reply in
                DispatchQueue.main.async {
                    guard completeRequest(requestID) else { return }
                    parsePhoneReply(reply)
                    isLoading = false
                }
            },
            errorHandler: { error in
                DispatchQueue.main.async {
                    guard completeRequest(requestID) else { return }
                    Log.error("❌ CONTINUE LISTENING REQUEST FAILED: \(error.localizedDescription)")
                    loadError = "iPhone not reachable. Open Audara on your iPhone and try again."
                    isLoading = false
                }
            }
        )
    }

    private func scheduleRequestTimeout(for requestID: UUID) {
        requestTimeoutWorkItem?.cancel()
        let work = DispatchWorkItem {
            guard activeRequestID == requestID, isLoading else { return }
            Log.error("❌ CONTINUE LISTENING REQUEST TIMED OUT")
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

    private func parsePhoneReply(_ reply: [String: Any]) {
        guard let remoteItems = reply["items"] as? [[String: Any]] else {
            loadError = "Could not load Continue Listening. Try again."
            return
        }

        items = remoteItems.compactMap(WatchContinueListeningItem.init(remoteDictionary:))
    }

    private func playRemote(_ item: WatchContinueListeningItem) {
        WKInterfaceDevice.current().play(.click)

        let message: [String: Any] = [
            "action": "play",
            "contentId": item.contentID.uuidString,
            "contentType": item.kind == .audiobook ? "audiobook" : "podcastEpisode",
            "contentTitle": item.title,
            "timestamp": Date().timeIntervalSince1970
        ]

        viewModel.registerManualModeSelection(.remote)
        viewModel.setMode(.remote)
        viewModel.sendMessage(message)
        onSelected?()
    }

    private func removeFromPhoneContinueListening(_ item: WatchContinueListeningItem) {
        // Episodes are archived so they keep their listening position and unplayed status,
        // matching the Remove swipe on every other Watch surface. Audiobooks have no
        // archive flag, so they keep the older position-clearing behaviour.
        let action = item.kind == .audiobook ? "removeFromContinueListening" : "removeFromQueue"
        let message: [String: Any] = [
            "action": action,
            "contentId": item.contentID.uuidString,
            "contentType": item.kind == .audiobook ? "audiobook" : "podcastEpisode"
        ]

        WCSession.default.sendMessage(
            message,
            replyHandler: { reply in
                DispatchQueue.main.async {
                    let status = reply["status"] as? String ?? "error"
                    guard status == "ok" else {
                        WKInterfaceDevice.current().play(.failure)
                        return
                    }

                    WKInterfaceDevice.current().play(.success)
                    items.removeAll { $0.id == item.id }
                    loadError = nil
                }
            },
            errorHandler: { _ in
                DispatchQueue.main.async {
                    WKInterfaceDevice.current().play(.failure)
                }
            }
        )
    }
}

struct WatchMarkPlayedButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label("Mark Played", systemImage: "checkmark.circle.fill")
        }
        .tint(.green)
    }
}

/// Removes an item from the queue without marking it played.
///
/// Tinted orange to sit between the green Mark Played action and the red destructive
/// delete used for local content — this action is reversible on iPhone (marking the
/// episode unplayed restores it), so it is deliberately not styled as destructive.
struct WatchRemoveButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label("Remove", systemImage: "minus.circle")
        }
        .tint(.orange)
    }
}

extension View {
    func watchMarkedPlayedRow(isMarkedPlayed: Bool) -> some View {
        opacity(isMarkedPlayed ? 0.45 : 1.0)
    }
}
