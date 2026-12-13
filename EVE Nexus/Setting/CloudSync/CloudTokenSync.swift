import Foundation
import Security

struct CloudToken: Codable {
    let characterID: Int
    let owner: String
    let clientID: String
    let refreshToken: String
    let revision: UUID

    enum Action: Equatable {
        case keep, publish, link, restore, independent, expired
    }

    static func action(local: WidgetCredential?, remote: CloudToken?) -> Action {
        guard let local else { return remote == nil ? .keep : .restore }
        guard !local.refreshToken.isEmpty else {
            guard local.invalidGrant == true, let remote else { return .keep }
            return local.syncRevision == remote.revision ? .expired : .restore
        }
        guard let remote else { return local.syncRevision == nil ? .publish : .keep }
        if local.refreshToken == remote.refreshToken {
            return local.syncRevision == remote.revision ? .keep : .link
        }
        return local.syncRevision == remote.revision ? .publish : .independent
    }
}

struct CloudTokenKeychain {
    let account: String

    var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "EVE.CloudRefresh.v1.\(account)",
            kSecAttrSynchronizable as String: true,
            kSecUseDataProtectionKeychain as String: true,
        ]
    }

    func tokens(id: Int? = nil) throws -> [Int: CloudToken] {
        var search = query
        if let id {
            search[kSecAttrAccount as String] = String(id)
        }
        search[kSecMatchLimit as String] = kSecMatchLimitAll
        search[kSecReturnData as String] = true
        search[kSecReturnAttributes as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(search as CFDictionary, &result)
        if status == errSecItemNotFound {
            return [:]
        }
        guard status == errSecSuccess else { throw WidgetAuthorizationError.keychain(status) }
        guard let items = result as? [[String: Any]] else { throw WidgetAuthorizationError.invalidResponse }
        var tokens = [Int: CloudToken]()
        for item in items {
            guard let data = item[kSecValueData as String] as? Data,
                  let key = item[kSecAttrAccount as String] as? String,
                  let token = try? JSONDecoder().decode(CloudToken.self, from: data),
                  token.characterID > 0, String(token.characterID) == key,
                  token.clientID == EVEConfig.OAuth.clientId,
                  !token.owner.isEmpty, !token.refreshToken.isEmpty
            else { throw WidgetAuthorizationError.invalidResponse }
            tokens[token.characterID] = token
        }
        return tokens
    }

    func save(_ token: CloudToken, replacing revision: UUID?) throws {
        var key = query
        key[kSecAttrAccount as String] = String(token.characterID)
        let value: [String: Any] = try [
            kSecValueData as String: JSONEncoder().encode(token),
            kSecAttrGeneric as String: Data(token.revision.uuidString.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlocked,
        ]
        let status: OSStatus
        if let revision {
            key[kSecAttrGeneric as String] = Data(revision.uuidString.utf8)
            status = SecItemUpdate(key as CFDictionary, value as CFDictionary)
        } else {
            status = SecItemAdd(key.merging(value) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw WidgetAuthorizationError.keychain(status) }
    }
}

actor CloudTokenSync {
    private let authorization: WidgetAuthorization

    init(authorization: WidgetAuthorization = .shared) {
        self.authorization = authorization
    }

    struct Summary {
        var restored = 0
        var independent = 0
        var failures = 0
    }

    func run(account: String) async throws -> Summary {
        let keychain = CloudTokenKeychain(account: account)
        let remote = try keychain.tokens()
        let ids = Set(EVELogin.shared.loadCharacters().map(\.character.CharacterID)).union(remote.keys)
        var summary = Summary()
        for id in ids.sorted() {
            try Task.checkCancellation()
            do {
                switch try await sync(id: id, remote: remote[id], keychain: keychain) {
                case .restore: summary.restored += 1
                case .independent: summary.independent += 1
                case .expired: summary.failures += 1
                default: break
                }
            } catch {
                try Task.checkCancellation()
                summary.failures += 1
            }
        }
        return summary
    }

    func sync(id: Int, remote: CloudToken?, keychain: CloudTokenKeychain) async throws -> CloudToken.Action {
        if try WidgetCredentialStore.read(id) == nil {
            _ = try await authorization.prepareExistingCredential(for: id, clientID: EVEConfig.OAuth.clientId)
        }
        let lock = try await WidgetFileLock.acquire("auth-\(id)")
        defer { withExtendedLifetime(lock) {} }
        var existing = EVELogin.shared.getCharacterByID(id)?.character
        var local = try WidgetCredentialStore.read(id)
        if let local, !local.refreshToken.isEmpty, local.clientID != EVEConfig.OAuth.clientId {
            throw WidgetAuthorizationError.invalidResponse
        }
        if let existing, let remote, existing.CharacterOwnerHash != remote.owner {
            throw WidgetAuthorizationError.invalidResponse
        }
        if existing == nil, remote != nil, let credential = local, !credential.refreshToken.isEmpty,
           credential.usableAccessToken(at: Date()) == nil
        {
            do {
                local = try await authorization.renewStored(
                    credential, id: id, deadline: Date().addingTimeInterval(15), holding: lock
                )
            } catch WidgetAuthorizationError.needsLogin {
                local = try WidgetCredentialStore.read(id)
            }
        }
        var restoredLocally = false
        if existing == nil, let remote, let local, !local.refreshToken.isEmpty {
            guard let access = local.usableAccessToken(at: Date()),
                  let character = JWTTokenValidator.shared.parseToken(access),
                  character.CharacterID == id, character.CharacterOwnerHash == remote.owner
            else { throw WidgetAuthorizationError.invalidResponse }
            try await saveRestoredCharacter(character)
            existing = character
            restoredLocally = true
        }
        let action = CloudToken.action(local: local, remote: remote)
        switch action {
        case .keep, .independent, .expired:
            break
        case .link:
            guard var linked = local, let remote, existing != nil else { return .keep }
            linked.syncRevision = remote.revision
            try WidgetCredentialStore.write(linked, id: id)
        case .publish:
            guard let existing, !existing.refreshTokenExpired, !existing.CharacterOwnerHash.isEmpty,
                  var credential = local else { return .keep }
            try publish(&credential, character: existing, replacing: remote, keychain: keychain)
        case .restore:
            guard let remote else { return .keep }
            let candidate = WidgetCredential(
                refreshToken: remote.refreshToken, clientID: remote.clientID, syncRevision: remote.revision
            )
            var renewed = try await authorization.renewed(candidate, deadline: Date().addingTimeInterval(15))
            try Task.checkCancellation()
            guard let access = renewed.accessToken, let character = JWTTokenValidator.shared.parseToken(access),
                  character.CharacterID == id, character.CharacterOwnerHash == remote.owner,
                  try keychain.tokens(id: id)[id]?.revision == remote.revision,
                  existing == nil || EVELogin.shared.getCharacterByID(id) != nil
            else { throw WidgetAuthorizationError.invalidResponse }
            try WidgetCredentialStore.write(renewed, id: id)
            var saved = existing ?? character
            saved.refreshTokenExpired = false
            try await saveRestoredCharacter(saved)
            if renewed.refreshToken != remote.refreshToken {
                try Task.checkCancellation()
                try publish(&renewed, character: character, replacing: remote, keychain: keychain)
            }
        }
        return restoredLocally ? .restore : action
    }

    private func saveRestoredCharacter(_ character: EVECharacterInfo) async throws {
        try Task.checkCancellation()
        try await EVELogin.shared.saveCharacterInfo(character)
        await MainActor.run {
            NotificationCenter.default.post(
                name: Notification.Name("CharacterDetailsUpdated"), object: nil, userInfo: ["character": character]
            )
        }
    }

    private func publish(
        _ credential: inout WidgetCredential, character: EVECharacterInfo,
        replacing remote: CloudToken?, keychain: CloudTokenKeychain
    ) throws {
        let token = CloudToken(
            characterID: character.CharacterID, owner: character.CharacterOwnerHash, clientID: credential.clientID,
            refreshToken: credential.refreshToken, revision: UUID()
        )
        try keychain.save(token, replacing: remote?.revision)
        credential.syncRevision = token.revision
        try WidgetCredentialStore.write(credential, id: character.CharacterID)
    }
}
