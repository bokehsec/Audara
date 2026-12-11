//
//  PinePodsViewModels.swift
//  Audara
//
//  State for the Settings › PinePods screen (PP-1).
//

import Combine
import Foundation

@MainActor
final class PinePodsSettingsViewModel: ObservableObject {
    @Published var serverAddress = ""
    @Published var apiKey = ""
    @Published private(set) var account: PinePodsAccount?
    @Published private(set) var isBusy = false
    @Published var errorMessage: String?
    @Published private(set) var status = PinePodsSyncStatus()
    /// "Skip Ads": whether the server's AI add-on is ready, the master switch, what is chosen and
    /// how it is going.
    @Published private(set) var adRemovalReady = false
    @Published private(set) var skipAdsOn = false
    @Published private(set) var chosenPlaylists: [PinePodsPlaylistChoice] = []
    @Published private(set) var allPlaylists: [PinePodsPlaylistChoice] = []
    /// Matched shows with their switch (all of them; the screens filter).
    @Published private(set) var adShows: [PinePodsAdSkipCoordinator.ShowRow] = []
    @Published private(set) var episodesPerPlaylist = PinePodsAdSkipCoordinator.defaultPlaylistLimit
    @Published private(set) var coverage = PinePodsCoverageStatus()
    /// Set when the switch was just turned on with nothing chosen: Settings asks "Start with On Deck?".
    @Published var offerOnDeckStart = false

    private let adSkip: PinePodsAdSkipCoordinator
    private let store: PinePodsAccountStore
    private let connection: PinePodsConnectionService
    private let bridge: PinePodsSyncBridge
    private var cancellable: AnyCancellable?
    private var adCancellable: AnyCancellable?

    init(
        store: PinePodsAccountStore = .shared,
        connection: PinePodsConnectionService = PinePodsConnectionService(),
        bridge: PinePodsSyncBridge = .shared,
        adSkip: PinePodsAdSkipCoordinator? = nil
    ) {
        self.adSkip = adSkip ?? bridge.adSkip
        self.store = store
        self.connection = connection
        self.bridge = bridge
        account = store.account
        if let account { serverAddress = account.serverURL }
        status = bridge.status
        cancellable = bridge.$status.sink { [weak self] in self?.status = $0 }
        // The server's "AI add-on ready" answer and show matches arrive after connecting.
        adCancellable = self.adSkip.$revision
            .receive(on: DispatchQueue.main)
            .debounce(for: .milliseconds(200), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in self?.reloadAdShows() }
        reloadAdShows()
    }

    /// Shows that are switched on.
    var enabledAdShows: [PinePodsAdSkipCoordinator.ShowRow] { adShows.filter(\.enabled) }

    /// Matched shows that are not on yet, filtered by the search text.
    func addableAdShows(matching search: String) -> [PinePodsAdSkipCoordinator.ShowRow] {
        let query = search.trimmingCharacters(in: .whitespaces)
        let off = adShows.filter { !$0.enabled }
        return query.isEmpty ? off : off.filter { $0.title.localizedCaseInsensitiveContains(query) }
    }

    var playlistsValueText: String {
        chosenPlaylists.isEmpty ? "None" : chosenPlaylists.map(\.title).joined(separator: ", ")
    }

    var showsValueText: String {
        let count = enabledAdShows.count
        return count == 0 ? "None" : "\(count) show\(count == 1 ? "" : "s")"
    }

    /// Reads everything the "Skip Ads" section shows. Called when something changes, never while
    /// a view draws.
    func reloadAdShows() {
        adRemovalReady = account != nil && store.adRemovalReady
        skipAdsOn = adSkip.isSkipAdsOn
        episodesPerPlaylist = adSkip.episodesPerPlaylist
        adShows = adSkip.showRows()
        guard account != nil, adRemovalReady, skipAdsOn else {
            chosenPlaylists = adRemovalReady ? adSkip.chosenPlaylists() : []
            coverage = PinePodsCoverageStatus()
            return
        }
        chosenPlaylists = adSkip.chosenPlaylists()
        coverage = adSkip.coverageStatus()
    }

    /// The pickers read every playlist once, when they open.
    func loadAllPlaylists() {
        allPlaylists = adSkip.playlistChoicesProvider()
    }

    func setSkipAdsOn(_ enabled: Bool) {
        adSkip.setSkipAdsOn(enabled)
        if enabled, adSkip.takeOnDeckStartOffer() { offerOnDeckStart = true }
        reloadAdShows()
    }

    func startWithOnDeck(_ yes: Bool) {
        offerOnDeckStart = false
        if yes { adSkip.setPlaylist(PinePodsAdSkipCoordinator.onDeckIdentifier, chosen: true) }
        reloadAdShows()
    }

    func setPlaylist(_ identifier: String, chosen: Bool) {
        adSkip.setPlaylist(identifier, chosen: chosen)
        reloadAdShows()
    }

    func setEpisodesPerPlaylist(_ limit: Int) {
        adSkip.setEpisodesPerPlaylist(limit)
        reloadAdShows()
    }

    func setSkipAds(_ enabled: Bool, for row: PinePodsAdSkipCoordinator.ShowRow) {
        adSkip.setSkipAds(enabled, podcastID: row.id)
        reloadAdShows()
    }

    var canConnect: Bool {
        !isBusy && !serverAddress.trimmingCharacters(in: .whitespaces).isEmpty
            && !apiKey.trimmingCharacters(in: .whitespaces).isEmpty
    }

    var needsAttention: Bool { account != nil && status.needsAttention }

    func connect() async {
        guard canConnect else { return }
        isBusy = true
        errorMessage = nil
        defer { isBusy = false }
        do {
            let previous = store.account
            let account = try await connection.connect(serverURL: serverAddress, apiKey: apiKey)
            apiKey = ""
            self.account = account
            serverAddress = account.serverURL
            bridge.didConnect(previous: previous, account: account)
        } catch {
            errorMessage = Self.message(for: error)
        }
    }

    func refresh() {
        account = store.account
        bridge.refreshStatus()
        reloadAdShows()
        Task {
            await adSkip.refreshAIStatus(force: true)
            reloadAdShows()
        }
    }

    func syncNow() async {
        errorMessage = nil
        await bridge.syncNow(full: true)
    }

    /// Removes the key and the link. Audara's own library, downloads and playlists are untouched.
    func disconnect() {
        do {
            try store.signOut()
            bridge.didSignOut()
            account = nil
            apiKey = ""
            errorMessage = nil
            reloadAdShows()
        } catch {
            errorMessage = "Audara couldn't remove the saved key from this device. Try again."
        }
    }

    static func message(for error: Error) -> String {
        switch error as? PinePodsAccountError {
        case .invalidAddress:
            return "Enter your PinePods server's address, for example http://pinepods.local:8040."
        case .serverUnreachable:
            return "Audara couldn't reach that server. Check the address, and that this phone is on the same network or Tailscale."
        case .notPinePods:
            return "Something answered at that address, but it doesn't look like a PinePods server."
        case .keyRejected:
            return "PinePods didn't accept that API key. Create a new one in PinePods › Settings › API Keys."
        case .keychain:
            return "Audara couldn't save the key on this device."
        default:
            return "Couldn't connect to PinePods. Please try again."
        }
    }

    static func lastSyncText(_ date: Date?, now: Date = Date()) -> String {
        guard let date else { return "Not yet" }
        if now.timeIntervalSince(date) < 60 { return "Just now" }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter.localizedString(for: date, relativeTo: now)
    }

    static func showsText(matched: Int, total: Int) -> String {
        total > 0 ? "\(matched) of \(total) shows matched" : "\(matched) shows matched"
    }
}
