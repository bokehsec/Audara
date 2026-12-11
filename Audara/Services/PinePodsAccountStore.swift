//
//  PinePodsAccountStore.swift
//  Audara
//
//  The single linked PinePods account. The API key lives in the Keychain (this device only);
//  non-secret metadata lives in UserDefaults. PinePods is a linked account, not a library:
//  Audara keeps its own subscriptions and downloads and only syncs play state with it.
//

import Foundation

/// Non-secret description of the linked account.
struct PinePodsAccount: Codable, Equatable {
    /// Local identity of this link; every `PinePods*Link` row carries it. New on every connect.
    let connectionID: String
    let serverURL: String
    let userID: Int
    let addedAt: Date
    var serverVersion: String?
}

/// Secrets use the same seam as Storyteller's (Keychain in the app, memory in tests).
typealias PinePodsSecretStore = StorytellerSecretStore

enum PinePodsAccountError: Error, Equatable {
    case keychain(OSStatus)
    case notConnected
    case invalidAddress
    /// Nothing answered at the address (or the connection failed).
    case serverUnreachable
    /// The address answered but is not a PinePods server.
    case notPinePods
    /// The server rejected the key.
    case keyRejected
    case unexpected(String)
}

final class PinePodsAccountStore {
    static let shared = PinePodsAccountStore()

    static func keychainStore() -> PinePodsSecretStore {
        StorytellerKeychainSecretStore(service: "com.audara.pinepods")
    }

    private let defaults: UserDefaults
    private let secrets: PinePodsSecretStore
    private let accountKey = "com.audara.pinepods.account"
    private let attentionKey = "com.audara.pinepods.needsAttention"
    private let lastSyncKey = "com.audara.pinepods.lastSyncAt"
    private let remoteShowCountKey = "com.audara.pinepods.remoteShowCount"
    private let adRemovalReadyKey = "com.audara.pinepods.adRemovalReady"
    private let apiKeyName = "api-key"

    init(defaults: UserDefaults = .standard, secrets: PinePodsSecretStore = PinePodsAccountStore.keychainStore()) {
        self.defaults = defaults
        self.secrets = secrets
    }

    var account: PinePodsAccount? {
        guard let data = defaults.data(forKey: accountKey) else { return nil }
        return try? JSONDecoder().decode(PinePodsAccount.self, from: data)
    }

    var isConnected: Bool { account != nil }

    /// The key was rejected by the server (revoked or wrong). Pending pushes are kept and
    /// resume once the user reconnects with a valid key.
    var needsAttention: Bool {
        get { defaults.bool(forKey: attentionKey) }
        set { defaults.set(newValue, forKey: attentionKey) }
    }

    var lastSyncAt: Date? {
        get { defaults.object(forKey: lastSyncKey) as? Date }
        set { defaults.set(newValue, forKey: lastSyncKey) }
    }

    /// How many shows the server has, for "34 of 36 shows matched".
    var remoteShowCount: Int {
        get { defaults.integer(forKey: remoteShowCountKey) }
        set { defaults.set(newValue, forKey: remoteShowCountKey) }
    }

    /// Cached `ai_status.ad_removal_ready`: the server can analyse episodes for ads (PP-2).
    var adRemovalReady: Bool {
        get { defaults.bool(forKey: adRemovalReadyKey) }
        set { defaults.set(newValue, forKey: adRemovalReadyKey) }
    }

    /// Secret first: if the Keychain write fails, no account metadata is stored.
    func save(_ account: PinePodsAccount, apiKey: String) throws {
        try secrets.write(apiKey, for: apiKeyName)
        defaults.set(try JSONEncoder().encode(account), forKey: accountKey)
        needsAttention = false
    }

    func updateAccount(_ account: PinePodsAccount) throws {
        defaults.set(try JSONEncoder().encode(account), forKey: accountKey)
    }

    func apiKey() throws -> String? { try secrets.read(apiKeyName) }

    /// Removes the key and the account. Core Data link rows are deleted by the caller
    /// (`PinePodsLinkRepository.deleteAllLinks`), since they are pure sync state.
    func signOut() throws {
        try secrets.delete(apiKeyName)
        defaults.removeObject(forKey: accountKey)
        defaults.removeObject(forKey: attentionKey)
        defaults.removeObject(forKey: lastSyncKey)
        defaults.removeObject(forKey: remoteShowCountKey)
        defaults.removeObject(forKey: adRemovalReadyKey)
    }
}

/// Validates an address and key, and builds clients for the connected account.
final class PinePodsConnectionService {
    private let store: PinePodsAccountStore
    private let transport: PinePodsHTTPTransport
    private let now: () -> Date

    init(
        store: PinePodsAccountStore = .shared,
        transport: PinePodsHTTPTransport = PinePodsURLSessionTransport(),
        now: @escaping () -> Date = Date.init
    ) {
        self.store = store
        self.transport = transport
        self.now = now
    }

    /// URLs to try, in order, for what the user typed. Input with a scheme is used as typed;
    /// without one, local-looking addresses (IP, `.local`, a port) try http first.
    static func candidateURLs(from raw: String) -> [URL] {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return [] }
        while text.hasSuffix("/") { text.removeLast() }
        guard !text.isEmpty else { return [] }

        func valid(_ string: String) -> URL? {
            guard let url = URL(string: string), let scheme = url.scheme?.lowercased(),
                  ["http", "https"].contains(scheme), url.host != nil else { return nil }
            return url
        }

        if text.contains("://") { return valid(text).map { [$0] } ?? [] }

        let host = text.split(separator: "/").first.map(String.init) ?? text
        let hostOnly = host.split(separator: ":").first.map(String.init) ?? host
        let looksLocal = host.contains(":") || hostOnly == "localhost" || hostOnly.hasSuffix(".local")
            || hostOnly.split(separator: ".").allSatisfy { Int($0) != nil }
        let order = looksLocal ? ["http://", "https://"] : ["https://", "http://"]
        return order.compactMap { valid($0 + text) }
    }

    @discardableResult
    func connect(serverURL input: String, apiKey rawKey: String) async throws -> PinePodsAccount {
        let apiKey = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidates = Self.candidateURLs(from: input)
        guard !candidates.isEmpty else { throw PinePodsAccountError.invalidAddress }
        guard !apiKey.isEmpty else { throw PinePodsAccountError.keyRejected }

        var firstFailure: PinePodsAccountError?
        for url in candidates {
            do {
                return try await connect(to: url, apiKey: apiKey)
            } catch let error as PinePodsAccountError {
                // A rejected key is final; an unreachable or wrong server may be the wrong scheme.
                if error == .keyRejected { throw error }
                firstFailure = firstFailure ?? error
            }
        }
        throw firstFailure ?? PinePodsAccountError.serverUnreachable
    }

    private func connect(to url: URL, apiKey: String) async throws -> PinePodsAccount {
        let client: PinePodsAPIClient
        do {
            client = try PinePodsAPIClient(serverURL: url, apiKey: apiKey, transport: transport)
        } catch {
            throw PinePodsAccountError.invalidAddress
        }
        do {
            guard try await client.pinepodsCheck() else { throw PinePodsAccountError.notPinePods }
            let userID = try await client.getUser()
            let account = PinePodsAccount(
                connectionID: UUID().uuidString,
                serverURL: client.baseURL.absoluteString,
                userID: userID,
                addedAt: now(),
                serverVersion: nil
            )
            try store.save(account, apiKey: apiKey)
            return account
        } catch let error as PinePodsAccountError {
            throw error
        } catch let error as PinePodsAPIError {
            switch error {
            case .unauthorized, .forbidden: throw PinePodsAccountError.keyRejected
            case .transport, .serverUnavailable: throw PinePodsAccountError.serverUnreachable
            case .notFound, .decoding, .unexpectedStatus, .invalidServerURL: throw PinePodsAccountError.notPinePods
            }
        } catch let error as StorytellerAccountError {
            if case .keychain(let status) = error { throw PinePodsAccountError.keychain(status) }
            throw PinePodsAccountError.unexpected(String(describing: error))
        }
    }

    /// A client for the connected account.
    func makeClient() throws -> PinePodsAPIClient {
        guard let account = store.account, let url = URL(string: account.serverURL) else {
            throw PinePodsAccountError.notConnected
        }
        guard let key = try? store.apiKey() else { throw PinePodsAccountError.notConnected }
        return try PinePodsAPIClient(serverURL: url, apiKey: key, userID: account.userID, transport: transport)
    }
}
