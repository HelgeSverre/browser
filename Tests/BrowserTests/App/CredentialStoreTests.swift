import CryptoKit
import Foundation
import Networking
import Profile
import Security
import Testing

@testable import Browser

@MainActor
struct CredentialStoreTests {
    private let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private let login = ServerLogin(user: "user", password: "passphrase-for-test")
    private let server = "sftp://example.test"

    @MainActor private final class Keys {
        var items: [UUID: SymmetricKey] = [:]
        var keychain: CredentialKeychain {
            CredentialKeychain(
                load: { id in
                    guard let key = self.items[id] else { throw CocoaError(.fileReadNoPermission) }
                    return key
                },
                add: { self.items[$0] = $1 }
            )
        }
    }

    @Test func passwordsAndPrivateKeysSurviveRestartOnlyWithTheKey() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let identity = try ClientIdentity(named: "A private identity")
        let keys = Keys()
        let file = directory.appending(path: "credentials.enc")
        let saved: Credentials
        do {
            let profile = UserProfile(location: .directory(directory))
            let backend = profile.component {
                SecureCredentialStoreBackend(profile: profile, keychain: keys.keychain)
            }
            profile.credentials.update { $0.save(login, for: server) }
            profile.credentials.update { $0.identities.add(identity) }
            saved = backend.value
            #expect(keys.items.count == 1)
            #expect(saved.login(for: server) == login && saved.identities.identities == [identity])
            let reader = UserProfile(location: .directory(directory))
            let other = SecureCredentialStoreBackend(profile: reader, keychain: keys.keychain)
            #expect(reader.isReadOnly && other.value == saved)
            other.update { $0 = Credentials() }
        }
        let entries = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        )
        let encoded =
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(identity)) as? [String: String]
        let secret = try #require(encoded?["privateKey"])
        let rawKey = try #require(Data(base64Encoded: secret))
        for entry in entries {
            let bytes = try Data(contentsOf: entry)
            #expect(bytes.range(of: Data(login.password.utf8)) == nil)
            #expect(bytes.range(of: Data(secret.utf8)) == nil)
            #expect(bytes.range(of: rawKey) == nil)
            #expect(!entry.lastPathComponent.hasPrefix("credentials.json"))
        }
        let original = try Data(contentsOf: file)
        func reopen(using keys: Keys, expectFailure: Bool) throws {
            let profile = UserProfile(location: .directory(directory))
            let backend = SecureCredentialStoreBackend(profile: profile, keychain: keys.keychain)
            if expectFailure {
                #expect(backend.failure == .credentials)
                #expect(backend.value == Credentials())
                backend.update { $0.save(login, for: server) }
            } else {
                #expect(backend.value == saved)
            }
        }
        try reopen(using: keys, expectFailure: false)
        try reopen(using: Keys(), expectFailure: true)
        #expect(try Data(contentsOf: file) == original)
        var damaged = original
        damaged[damaged.startIndex] ^= 1
        try damaged.write(to: file)
        try reopen(using: keys, expectFailure: true)
        #expect(try Data(contentsOf: file) == damaged)
    }

    @Test func aFailedKeychainWriteNeverCreatesAPlaintextFile() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let profile = UserProfile(location: .directory(directory))
        var keys = Keys().keychain
        keys.add = { _, _ in throw CocoaError(.fileWriteNoPermission) }
        let store = SecureCredentialStoreBackend(profile: profile, keychain: keys)
        var reported = false
        profile.onWriteFailure = { reported = true }
        store.update { $0.save(login, for: server) }
        #expect(reported && store.failure == .credentials)
        #expect(store.value.login(for: server) == login)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["profile.lock"])
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["BROWSER_TEST_KEYCHAIN"] == "1"))
    func theDefaultBackendReopensWithTheMacKeychain() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let saved: Credentials
        do {
            let profile = UserProfile(location: .directory(directory))
            let identity = try ClientIdentity(named: "Example")
            profile.credentials.update {
                $0.save(login, for: server)
                $0.identities.add(identity)
            }
            saved = profile.credentials.value
            try #require(profile.credentials.failure == nil)
        }
        let file = try Data(contentsOf: directory.appending(path: "credentials.enc"))
        let json = try JSONSerialization.jsonObject(with: file) as? [String: Any]
        let account = try #require(json?["account"] as? String)
        let id = try #require(UUID(uuidString: account))
        defer { #expect(SecItemDelete(CredentialKeychain.query(id) as CFDictionary) == errSecSuccess) }
        let reopened = UserProfile(location: .directory(directory))
        #expect(reopened.credentials.value == saved)
        #expect(reopened.credentials.value.login(for: server) == login)
    }
}
