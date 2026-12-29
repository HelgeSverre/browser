import CryptoKit
import Foundation
import Networking
import Platform
import Profile
import Security

/// The file identifies its Keychain item. A missing item for an existing vault is never recreated.
@MainActor struct CredentialKeychain {
    var load: (UUID) throws -> SymmetricKey
    var add: (UUID, SymmetricKey) throws -> Void

    static func query(_ id: UUID) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "Browser profile credentials",
            kSecAttrAccount as String: id.uuidString,
        ]
    }

    static let system = CredentialKeychain(
        load: { id in
            var query = query(id)
            query[kSecReturnData as String] = true
            var result: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            guard status == errSecSuccess, let bytes = result as? Data, bytes.count == 32 else {
                throw CocoaError(.fileReadNoPermission)
            }
            return SymmetricKey(data: bytes)
        },
        add: { id, key in
            var query = query(id)
            query[kSecValueData as String] = key.withUnsafeBytes { Data($0) }
            guard SecItemAdd(query as CFDictionary, nil) == errSecSuccess else {
                throw CocoaError(.fileWriteNoPermission)
            }
        }
    )
}

/// Only the sealed bytes, format version and opaque account identifier ever reach disk.
private struct CredentialVault: Codable {
    let version: Int
    let account: UUID
    let sealed: Data

    static func header(for account: UUID) -> Data {
        Data("Browser credentials v1 \(account.uuidString)".utf8)
    }

    init(_ value: Credentials, account: UUID, key: SymmetricKey) throws {
        version = 1
        self.account = account
        let box = try AES.GCM.seal(
            JSONEncoder().encode(value),
            using: key,
            authenticating: Self.header(for: account)
        )
        guard let bytes = box.combined else { throw CocoaError(.fileWriteUnknown) }
        sealed = bytes
    }

    func open(using key: SymmetricKey) throws -> Credentials {
        guard version == 1 else { throw CocoaError(.fileReadUnknown) }
        let bytes = try AES.GCM.open(
            AES.GCM.SealedBox(combined: sealed),
            using: key,
            authenticating: Self.header(for: account)
        )
        return try JSONDecoder().decode(Credentials.self, from: bytes)
    }
}

@MainActor
final class SecureCredentialStoreBackend: CredentialStoreBackend {
    private weak var profile: UserProfile?
    private let store = Store(memory: Credentials())
    private let keychain: CredentialKeychain
    private var encryption: (account: UUID, key: SymmetricKey)?
    private var canWrite = false
    private(set) var failure: StoreFailure?

    init(profile: UserProfile, keychain: CredentialKeychain = .system) {
        self.profile = profile
        self.keychain = keychain
        guard let directory = profile.storageDirectory else { return }
        do {
            if let data = try PrivateFile.read(at: directory.appending(path: "credentials.enc")) {
                let vault = try JSONDecoder().decode(CredentialVault.self, from: data)
                let key = try keychain.load(vault.account)
                let loaded = try vault.open(using: key)
                encryption = (vault.account, key)
                store.update { $0 = loaded }
            }
            canWrite = !profile.isReadOnly
        } catch {
            // Keep an inaccessible vault intact even if the user makes changes in this session.
            failure = .credentials
        }
    }

    var value: Credentials { store.value }

    func update(_ change: (inout Credentials) -> Void) {
        var next = value
        change(&next)
        guard next != value else { return }
        if canWrite, let profile, let directory = profile.storageDirectory {
            do {
                if encryption == nil {
                    let account = UUID()
                    let key = SymmetricKey(size: .bits256)
                    try keychain.add(account, key)
                    encryption = (account, key)
                }
                if let encryption {
                    let vault = try CredentialVault(next, account: encryption.account, key: encryption.key)
                    try PrivateFile.write(
                        JSONEncoder().encode(vault),
                        to: directory.appending(path: "credentials.enc")
                    )
                }
                failure = nil
            } catch {
                failure = .credentials
                profile.onWriteFailure?()
            }
        }
        store.update { $0 = next }
    }

    func observe(_ handler: @escaping @MainActor (Credentials, Credentials) -> Void) -> Profile.Observation {
        store.observe(handler)
    }
}
