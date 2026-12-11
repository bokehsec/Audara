//
//  StorytellerAccountStore.swift
//  Audara
//
//  The single connected Storyteller account (ST-02). Secrets (password, session token)
//  live in the Keychain with this-device-only accessibility; non-secret metadata lives
//  in UserDefaults. The password is kept because Storyteller sessions last 30 days with
//  no refresh token (product decision D3: silent re-sign-in).
//

import Foundation
import Security

/// Non-secret description of the connected account.
struct StorytellerAccount: Codable, Equatable {
    /// Local identity of this connection; part of every link's identity.
    let connectionID: String
    let serverURL: String
    /// Verified server user ID. Queued work and links are bound to it.
    let userID: String
    let username: String
    var serverVersion: String?
    let addedAt: Date
    var lastSignedInAt: Date?
}

/// Where secrets are kept. The Keychain in the app; an in-memory store in tests.
protocol StorytellerSecretStore: AnyObject {
    func read(_ key: String) throws -> String?
    func write(_ value: String, for key: String) throws
    func delete(_ key: String) throws
}

enum StorytellerAccountError: Error, Equatable {
    case keychain(OSStatus)
    case notConnected
    case missingPassword
    /// Re-sign-in produced a different server user; old links and work must not transfer.
    case accountChanged
    case missingPermissions([String])
}

final class StorytellerKeychainSecretStore: StorytellerSecretStore {
    private let service: String

    init(service: String = "com.audara.storyteller") {
        self.service = service
    }

    func read(_ key: String) throws -> String? {
        var query = baseQuery(key)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw StorytellerAccountError.keychain(status) }
        return String(data: data, encoding: .utf8)
    }

    func write(_ value: String, for key: String) throws {
        let data = Data(value.utf8)
        let update: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let status = SecItemUpdate(baseQuery(key) as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var add = baseQuery(key)
            add.merge(update) { _, new in new }
            let addStatus = SecItemAdd(add as CFDictionary, nil)
            guard addStatus == errSecSuccess else { throw StorytellerAccountError.keychain(addStatus) }
        } else if status != errSecSuccess {
            throw StorytellerAccountError.keychain(status)
        }
    }

    func delete(_ key: String) throws {
        let status = SecItemDelete(baseQuery(key) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw StorytellerAccountError.keychain(status) }
    }

    private func baseQuery(_ key: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key
        ]
    }
}

final class StorytellerAccountStore {
    static let shared = StorytellerAccountStore()

    private let defaults: UserDefaults
    private let secrets: StorytellerSecretStore
    private let accountKey = "com.audara.storyteller.account"
    private let generationKey = "com.audara.storyteller.accountGeneration"
    private let passwordKey = "password"
    private let tokenKey = "session-token"

    init(defaults: UserDefaults = .standard, secrets: StorytellerSecretStore = StorytellerKeychainSecretStore()) {
        self.defaults = defaults
        self.secrets = secrets
    }

    var account: StorytellerAccount? {
        guard let data = defaults.data(forKey: accountKey) else { return nil }
        return try? JSONDecoder().decode(StorytellerAccount.self, from: data)
    }

    var isConnected: Bool { account != nil }

    /// Monotonic; increases on every sign-out or account change. Work queued under an
    /// older generation can never be sent.
    var accountGeneration: Int64 {
        Int64(defaults.integer(forKey: generationKey))
    }

    /// Secrets first: if the Keychain write fails, no account metadata is stored.
    func save(_ account: StorytellerAccount, password: String, token: String) throws {
        try secrets.write(password, for: passwordKey)
        try secrets.write(token, for: tokenKey)
        let data = try JSONEncoder().encode(account)
        defaults.set(data, forKey: accountKey)
    }

    func updateAccount(_ account: StorytellerAccount) throws {
        defaults.set(try JSONEncoder().encode(account), forKey: accountKey)
    }

    func updateToken(_ token: String) throws {
        try secrets.write(token, for: tokenKey)
    }

    func token() throws -> String? { try secrets.read(tokenKey) }

    func password() throws -> String? { try secrets.read(passwordKey) }

    /// Invalidates in-flight and queued work first, then removes credentials.
    /// Imported audio and local playback state are not touched here.
    @discardableResult
    func signOut() throws -> Int64 {
        let next = bumpGeneration()
        try secrets.delete(tokenKey)
        try secrets.delete(passwordKey)
        defaults.removeObject(forKey: accountKey)
        return next
    }

    @discardableResult
    func bumpGeneration() -> Int64 {
        let next = accountGeneration + 1
        defaults.set(Int(next), forKey: generationKey)
        return next
    }
}

/// Connects, verifies identity and permissions, and renews sessions silently.
final class StorytellerConnectionService {
    private let store: StorytellerAccountStore
    private let transport: StorytellerHTTPTransport
    private let now: () -> Date

    init(
        store: StorytellerAccountStore = .shared,
        transport: StorytellerHTTPTransport = StorytellerURLSessionTransport(),
        now: @escaping () -> Date = Date.init
    ) {
        self.store = store
        self.transport = transport
        self.now = now
    }

    /// Signs in, verifies the user and required permissions, then stores the account.
    /// Connecting as a different user than before starts a new account generation.
    @discardableResult
    func connect(serverURL: URL, username: String, password: String) async throws -> StorytellerAccount {
        let client = try StorytellerAPIClient(serverURL: serverURL, transport: transport)
        let token = try await client.signIn(usernameOrEmail: username, password: password)
        client.setToken(token.accessToken)
        let user = try await client.currentUser()
        let missing = user.missingPermissions
        guard missing.isEmpty else { throw StorytellerAccountError.missingPermissions(missing) }
        let details = try? await client.serverDetails()

        let previous = store.account
        let sameIdentity = previous?.userID == user.id && previous?.serverURL == client.baseURL.absoluteString
        if !sameIdentity { store.bumpGeneration() }

        let account = StorytellerAccount(
            connectionID: sameIdentity ? previous!.connectionID : UUID().uuidString,
            serverURL: client.baseURL.absoluteString,
            userID: user.id,
            username: user.username ?? username,
            serverVersion: details?.version,
            addedAt: sameIdentity ? previous!.addedAt : now(),
            lastSignedInAt: now()
        )
        try store.save(account, password: password, token: token.accessToken)
        return account
    }

    /// A client for the connected account that renews its session silently on 401,
    /// refusing to continue if the server now reports a different user.
    func makeClient() throws -> StorytellerAPIClient {
        guard let account = store.account, let url = URL(string: account.serverURL) else {
            throw StorytellerAccountError.notConnected
        }
        let store = self.store
        let transport = self.transport
        let now = self.now
        return try StorytellerAPIClient(
            serverURL: url,
            token: try store.token(),
            transport: transport,
            reauthenticate: {
                try await Self.renew(account: account, store: store, transport: transport, now: now)
            }
        )
    }

    static func renew(
        account: StorytellerAccount,
        store: StorytellerAccountStore,
        transport: StorytellerHTTPTransport,
        now: () -> Date
    ) async throws -> String {
        guard let password = try store.password() else { throw StorytellerAccountError.missingPassword }
        guard let url = URL(string: account.serverURL) else { throw StorytellerAccountError.notConnected }
        let client = try StorytellerAPIClient(serverURL: url, transport: transport)
        let token = try await client.signIn(usernameOrEmail: account.username, password: password)
        client.setToken(token.accessToken)
        let user = try await client.currentUser()
        guard user.id == account.userID else { throw StorytellerAccountError.accountChanged }
        try store.updateToken(token.accessToken)
        var updated = account
        updated.lastSignedInAt = now()
        try store.updateAccount(updated)
        return token.accessToken
    }
}
