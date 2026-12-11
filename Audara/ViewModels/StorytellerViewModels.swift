//
//  StorytellerViewModels.swift
//  Audara
//
//  ST-06: state for the Storyteller connection screen and the one-book import picker.
//

import CoreData
import Foundation

// MARK: - Connection

@MainActor
final class StorytellerSettingsViewModel: ObservableObject {
    @Published var serverAddress = ""
    @Published var username = ""
    @Published var password = ""
    @Published private(set) var account: StorytellerAccount?
    @Published private(set) var isBusy = false
    @Published var errorMessage: String?
    @Published private(set) var syncStatusText = "Up to date"
    @Published private(set) var isSyncing = false

    private let store: StorytellerAccountStore
    private let connection: StorytellerConnectionService
    private let context: NSManagedObjectContext

    init(
        store: StorytellerAccountStore = .shared,
        connection: StorytellerConnectionService = StorytellerConnectionService(),
        context: NSManagedObjectContext = PersistenceController.shared.viewContext
    ) {
        self.store = store
        self.connection = connection
        self.context = context
        account = store.account
        if let account {
            serverAddress = account.serverURL
            username = account.username
        }
    }

    var canConnect: Bool {
        !isBusy && !serverAddress.trimmingCharacters(in: .whitespaces).isEmpty
            && !username.trimmingCharacters(in: .whitespaces).isEmpty && !password.isEmpty
    }

    /// Accepts `192.168.1.50:8001`, `storyteller.local`, or a full URL. Addresses without a
    /// scheme get http on a local network (IP, .local, localhost) and https elsewhere.
    static func normalizedServerURL(_ raw: String) -> URL? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if !text.contains("://") {
            let host = text.split(separator: "/").first.map(String.init) ?? text
            let hostOnly = host.split(separator: ":").first.map(String.init) ?? host
            let isLocal = hostOnly == "localhost" || hostOnly.hasSuffix(".local")
                || hostOnly.split(separator: ".").allSatisfy { Int($0) != nil }
            text = (isLocal ? "http://" : "https://") + text
        }
        guard let url = URL(string: text), let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme), url.host != nil else { return nil }
        return url
    }

    func connect() async {
        guard canConnect else { return }
        guard let url = Self.normalizedServerURL(serverAddress) else {
            errorMessage = "Enter your Storyteller server's address, for example 192.168.1.50:8001."
            return
        }
        isBusy = true
        errorMessage = nil
        defer { isBusy = false }
        do {
            let previous = store.account
            let account = try await connection.connect(serverURL: url, username: username.trimmingCharacters(in: .whitespaces), password: password)
            let repository = ExternalLinkRepository(context: context)
            if let previous, previous.connectionID != account.connectionID {
                // A different user or server: old work can never be sent under this account.
                try? repository.discardMutations(notMatchingGeneration: store.accountGeneration, connectionID: previous.connectionID)
                try? repository.deactivateLinks(connectionID: previous.connectionID, exceptAccount: nil)
            }
            try? repository.reactivateLinks(connectionID: account.connectionID, remoteAccountID: account.userID)
            try? repository.unblockAll(accountGeneration: store.accountGeneration)
            if context.hasChanges { try? context.save() }
            password = ""
            self.account = account
            Task { await StorytellerProgressBridge.shared.deliverNow() }
        } catch {
            errorMessage = Self.message(for: error)
        }
    }

    func refreshSyncStatus() {
        let deliverer = StorytellerSyncDeliverer(context: context, accounts: store, connection: connection)
        syncStatusText = Self.describe(deliverer.summary())
    }

    func syncNow() async {
        isSyncing = true
        defer { isSyncing = false }
        let repository = ExternalLinkRepository(context: context)
        try? repository.unblockAll(accountGeneration: store.accountGeneration)
        if context.hasChanges { try? context.save() }
        let deliverer = StorytellerSyncDeliverer(context: context, accounts: store, connection: connection)
        await deliverer.deliverPending()
        syncStatusText = Self.describe(deliverer.summary())
    }

    static func describe(_ summary: StorytellerSyncDeliverer.Summary) -> String {
        if summary.blockedReasons["authenticationRequired"] != nil || summary.blockedReasons["accountChanged"] != nil {
            return "Sign in again to sync"
        }
        if summary.blockedReasons["mappingInvalid"] != nil {
            return "A book changed on the server"
        }
        let blocked = summary.blockedReasons.values.reduce(0, +)
        if blocked > 0 { return "\(blocked) change\(blocked == 1 ? "" : "s") couldn't sync" }
        if summary.pending > 0 { return "\(summary.pending) change\(summary.pending == 1 ? "" : "s") waiting" }
        return "Up to date"
    }

    /// Stops network work and removes credentials. Downloaded books stay in the library.
    func signOut() {
        guard let account = store.account else { return }
        let generation = (try? store.signOut()) ?? store.accountGeneration
        let repository = ExternalLinkRepository(context: context)
        try? repository.discardMutations(notMatchingGeneration: generation, connectionID: account.connectionID)
        try? repository.deactivateLinks(connectionID: account.connectionID, exceptAccount: nil)
        if context.hasChanges { try? context.save() }
        self.account = nil
        password = ""
    }

    static func message(for error: Error) -> String {
        switch error {
        case StorytellerAPIError.unauthorized:
            return "That username or password wasn't accepted."
        case StorytellerAPIError.invalidServerURL:
            return "Enter your Storyteller server's address, for example 192.168.1.50:8001."
        case StorytellerAPIError.transport(let code) where code == .notConnectedToInternet:
            return "You're offline. Connect to the internet and try again."
        case StorytellerAPIError.transport:
            return "Couldn't reach that server. Check the address, and that Audara is allowed to use your local network (Settings › Privacy & Security › Local Network)."
        case StorytellerAPIError.notFound, StorytellerAPIError.decoding:
            return "That address doesn't look like a Storyteller server."
        case StorytellerAccountError.missingPermissions:
            return "This Storyteller account isn't allowed to download books. Ask your server's admin to enable downloads."
        case StorytellerAccountError.keychain:
            return "Audara couldn't save your sign-in securely. Try again."
        default:
            return "Couldn't connect to Storyteller. Try again."
        }
    }
}

// MARK: - Import picker

@MainActor
final class StorytellerImportViewModel: ObservableObject {
    @Published var searchText = ""
    @Published private(set) var books: [StorytellerBook] = []
    @Published private(set) var isLoading = false
    @Published var errorMessage: String?

    let coordinator: StorytellerImportCoordinator
    private let store: StorytellerAccountStore
    private let connection: StorytellerConnectionService

    struct Sections {
        let reading: [StorytellerBook]
        let available: [StorytellerBook]
        let finished: [StorytellerBook]
        let inAudara: [StorytellerBook]

        var isEmpty: Bool {
            reading.isEmpty && available.isEmpty && finished.isEmpty && inAudara.isEmpty
        }
    }

    init(
        coordinator: StorytellerImportCoordinator = .shared,
        store: StorytellerAccountStore = .shared,
        connection: StorytellerConnectionService = StorytellerConnectionService()
    ) {
        self.coordinator = coordinator
        self.store = store
        self.connection = connection
    }

    var isConnected: Bool { store.isConnected }

    var sections: Sections {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let linkedIDs = coordinator.linkedRemoteBookIDs()
        let matches = books.filter { book in
            query.isEmpty || ([book.title] + book.authors.map(\.name) + book.narrators.map(\.name))
                .contains { $0.localizedStandardContains(query) }
        }
        var reading: [StorytellerBook] = []
        var available: [StorytellerBook] = []
        var finished: [StorytellerBook] = []
        var inAudara: [StorytellerBook] = []
        for book in matches {
            if linkedIDs.contains(book.uuid) {
                inAudara.append(book)
            } else if book.status?.name == StorytellerStatus.readName {
                finished.append(book)
            } else if book.status?.name == StorytellerStatus.readingName || book.hasUnfinishedPosition {
                reading.append(book)
            } else {
                available.append(book)
            }
        }
        reading.sort {
            let left = $0.position?.timestamp ?? 0
            let right = $1.position?.timestamp ?? 0
            return left == right ? Self.titleBefore($0, $1) : left > right
        }
        available.sort(by: Self.titleBefore)
        finished.sort(by: Self.titleBefore)
        inAudara.sort(by: Self.titleBefore)
        return Sections(reading: reading, available: available, finished: finished, inAudara: inAudara)
    }

    private static func titleBefore(_ left: StorytellerBook, _ right: StorytellerBook) -> Bool {
        let comparison = left.title.localizedStandardCompare(right.title)
        return comparison == .orderedSame ? left.uuid < right.uuid : comparison == .orderedAscending
    }

    func reload() async {
        guard !isLoading else { return }
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        do {
            let client = try connection.makeClient()
            let catalog = try await client.importableCatalog()
            books = catalog
        } catch {
            errorMessage = Self.message(for: error)
        }
    }

    /// Wi-Fi, or cellular already allowed in Podcasts & Downloads settings.
    var needsCellularConfirmation: Bool {
        !NetworkMonitor.shared.isOnWiFi && !UserDefaults.standard.bool(forKey: "downloadOnCellular")
    }

    func add(_ book: StorytellerBook, allowCellular: Bool) {
        coordinator.startImport(book, allowsCellular: allowCellular || UserDefaults.standard.bool(forKey: "downloadOnCellular"))
    }

    func phase(for book: StorytellerBook) -> StorytellerImportPhase? {
        if let phase = coordinator.phases[book.uuid] { return phase }
        if let id = coordinator.linkedAudiobookID(forRemoteBook: book.uuid) { return .alreadyInLibrary(audiobookID: id) }
        return nil
    }

    static func message(for error: Error) -> String {
        switch error {
        case StorytellerAccountError.notConnected:
            return "Connect to Storyteller in Settings first."
        case StorytellerAccountError.accountChanged, StorytellerAccountError.missingPassword, StorytellerAPIError.unauthorized:
            return "Sign in to Storyteller again in Settings."
        case StorytellerAPIError.transport:
            return "Couldn't reach your Storyteller server."
        default:
            return "Couldn't load your Storyteller library."
        }
    }
}
