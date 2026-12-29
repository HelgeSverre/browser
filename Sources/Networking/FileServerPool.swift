import Foundation
import Synchronization

/// Keeps one reusable control connection per file server and account within a `BrowserSession`.
///
/// Commands on the primary connection run one at a time. A dropped idle connection is reopened once
/// before the next read, while mutating commands are never retried automatically. Transfers request a
/// separate connection so they do not block browsing, and fall back to waiting for the primary
/// connection when the server refuses a second login.
package actor FileServerPool {
    /// Identifies a distinct server and account slot within this pool.
    package struct AccountKey: Hashable, Sendable {
        package let service: FileServerAddress.Service
        package let host: String
        package let port: Int
        package let user: String
        package let password: String

        package init(address: FileServerAddress, login: ServerLogin) {
            service = address.service
            host = address.host
            port = address.port
            user = login.user
            password = login.password
        }
    }

    /// Identifies a refused action scoped to a single login session and folder path.
    package struct RefusalKey: Hashable, Sendable {
        package let folderPath: Data
        package let action: FileAction

        package init(folderPath: Data, action: FileAction) {
            self.folderPath = Self.normalizeFolderPath(folderPath)
            self.action = action
        }

        package static func normalizeFolderPath(_ path: Data) -> Data {
            let slash = UInt8(ascii: "/")
            var bytes = path
            while bytes.count > 1 && bytes.last == slash {
                bytes.removeLast()
            }
            return bytes
        }
    }

    /// Distinguishes read-only operations (safe to retry once on a dropped idle connection) from
    /// mutating operations (never retried automatically).
    package enum OperationKind: Sendable {
        case read
        case write
    }

    private final class Slot {
        var primary: (any FileServerClient)?
        var capabilities: FileServerCapabilities?
        var isBusy = false
        var waiters: [(id: UUID, continuation: CheckedContinuation<Void, any Error>)] = []
        var idleTask: Task<Void, Never>?
        var generation: UInt64 = 0
    }

    static let defaultConnect: StreamConnector = { try NetworkStream(host: $0, port: $1, security: $2) }

    /// How long an idle primary connection remains open before it is closed.
    package let idleTimeout: Duration
    private nonisolated let identities = Mutex<[String: String]>([:])

    package nonisolated func setTrustedServers(_ fingerprints: [String: String]) {
        identities.withLock { $0 = fingerprints }
    }

    private let connect: StreamConnector
    private var slots: [AccountKey: Slot] = [:]
    /// Persists server refusals per `(account, folderPath, action)` until the login is forgotten,
    /// surviving idle connection closes and directory refreshes.
    private var sessionRefusals: [AccountKey: [RefusalKey: String]] = [:]

    package init(idleTimeout: Duration = .seconds(60)) {
        self.idleTimeout = idleTimeout
        connect = Self.defaultConnect
    }

    init(idleTimeout: Duration = .seconds(60), connect: @escaping StreamConnector) {
        self.idleTimeout = idleTimeout
        self.connect = connect
    }

    // MARK: Operations

    /// Runs a read-only command on the primary connection for `(address, login)`.
    ///
    /// If an already-open idle connection drops during the command and `canRetry()` returns `true`,
    /// the pool opens a fresh connection once and retries `operation`.
    package func withRead<T: Sendable>(
        for address: FileServerAddress,
        login: ServerLogin,
        canRetry: @Sendable () -> Bool = { true },
        _ operation: @Sendable (any FileServerClient) async throws -> T
    ) async throws -> T {
        let key = AccountKey(address: address, login: login)
        try await reservePrimary(for: key)
        var client: (any FileServerClient)?
        var reused = false
        do {
            (client, reused) = try await ensurePrimary(for: key, address: address, login: login)
            let active = client!
            let value = try await withTaskCancellationHandler {
                try await operation(active)
            } onCancel: {
                active.close()
            }
            finishPrimary(key, client: active, keep: Self.canKeep(active))
            return value
        } catch {
            if let active = client, reused, !Task.isCancelled, canRetry(),
                Self.isConnectionDropped(error)
            {
                discardPrimary(key, client: active)
                do {
                    let (fresh, _) = try await ensurePrimary(for: key, address: address, login: login)
                    let value = try await withTaskCancellationHandler {
                        try await operation(fresh)
                    } onCancel: {
                        fresh.close()
                    }
                    finishPrimary(key, client: fresh, keep: Self.canKeep(fresh))
                    return value
                } catch {
                    // Release slot even if reconnect or retry failed.
                    finishPrimary(key, client: slots[key]?.primary, keep: false)
                    throw error
                }
            }
            finishPrimary(key, client: client, keep: client.map(Self.canKeep) ?? false)
            throw error
        }
    }

    /// Runs a mutating command on the primary connection for `(address, login)`.
    ///
    /// Mutating commands are never retried automatically because the server may have already applied
    /// the change before the connection dropped.
    package func withWrite<T: Sendable>(
        for address: FileServerAddress,
        login: ServerLogin,
        _ operation: @Sendable (any FileServerClient) async throws -> T
    ) async throws -> T {
        let key = AccountKey(address: address, login: login)
        try await reservePrimary(for: key)
        var client: (any FileServerClient)?
        do {
            (client, _) = try await ensurePrimary(for: key, address: address, login: login)
            let active = client!
            let value = try await withTaskCancellationHandler {
                try await operation(active)
            } onCancel: {
                active.close()
            }
            finishPrimary(key, client: active, keep: Self.canKeep(active))
            return value
        } catch {
            finishPrimary(key, client: client, keep: client.map(Self.canKeep) ?? false)
            throw error
        }
    }

    /// Establish the first authenticated connection through the primary queue. A concurrent
    /// browse and transfer must not race to consume a server's only login. Once connected,
    /// transfers use a dedicated second connection so they do not block browsing.
    ///
    /// If the server rejects the second connection due to a connection limit, the transfer waits for
    /// the primary connection and runs there instead. If no primary connection exists when a clean
    /// transfer completes, the transfer connection is promoted to become the primary connection.
    package func withTransfer<T: Sendable>(
        for address: FileServerAddress,
        login: ServerLogin,
        kind: OperationKind = .read,
        canRetry: @Sendable () -> Bool = { true },
        _ operation: @Sendable (any FileServerClient) async throws -> T
    ) async throws -> T {
        let key = AccountKey(address: address, login: login)
        func onPrimary() async throws -> T {
            switch kind {
            case .read: try await withRead(for: address, login: login, canRetry: canRetry, operation)
            case .write: try await withWrite(for: address, login: login, operation)
            }
        }
        guard slots[key]?.primary != nil else { return try await onPrimary() }
        let dedicated: any FileServerClient
        do {
            dedicated = try await openClient(for: address, login: login)
        } catch {
            guard !Task.isCancelled, Self.isConnectionLimitError(error) else { throw error }
            return try await onPrimary()
        }
        if let slot = slots[key] {
            slot.capabilities = dedicated.capabilities
        } else {
            let slot = Slot()
            slot.capabilities = dedicated.capabilities
            slots[key] = slot
        }
        do {
            let value = try await withTaskCancellationHandler {
                try await operation(dedicated)
            } onCancel: {
                dedicated.close()
            }
            completeTransfer(key, client: dedicated, keep: Self.canKeep(dedicated))
            return value
        } catch {
            completeTransfer(key, client: dedicated, keep: false)
            throw error
        }
    }

    // MARK: Convenience helpers

    /// Lists a directory on the primary connection.
    package func list(
        _ address: FileServerAddress,
        login: ServerLogin
    ) async throws -> (path: Data, listing: FileListing) {
        let key = AccountKey(address: address, login: login)
        let (path, enriched) = try await withRead(for: address, login: login) { client in
            switch try await client.open(address.path) {
            case .directory(let path, let listing):
                let place = FilePlace.server(
                    address,
                    account: login.user,
                    offers: client.capabilities.fileActions,
                    isEncrypted: address.service != .ftp
                )
                let freeSpace: Int64?
                if client.capabilities.supportsAvailableSpace, client.isUsable {
                    freeSpace = (try? await client.availableSpace(at: path)) ?? nil
                } else {
                    freeSpace = nil
                }
                let enriched = listing.enriched(
                    place: place,
                    path: path,
                    freeSpace: freeSpace,
                    readAt: Date()
                )
                return (path, enriched)
            case .file:
                client.close()
                throw URLError(.fileIsDirectory)
            }
        }
        return (path, applyingRefusals(to: enriched, at: path, key: key))
    }

    // MARK: Session refusal cache

    /// Records a server refusal for `(account, folderPath, action)` until the next login.
    package func recordRefusal(
        _ message: String,
        for action: FileAction,
        at folderPath: Data,
        address: FileServerAddress,
        login: ServerLogin
    ) {
        let key = AccountKey(address: address, login: login)
        let refusalKey = RefusalKey(folderPath: folderPath, action: action)
        sessionRefusals[key, default: [:]][refusalKey] = message
    }

    /// Returns all cached server refusals for `folderPath` under `(address, login)`.
    package func refusals(
        at folderPath: Data,
        address: FileServerAddress,
        login: ServerLogin
    ) -> [FileAction: String] {
        let key = AccountKey(address: address, login: login)
        guard let map = sessionRefusals[key] else { return [:] }
        let normalized = RefusalKey.normalizeFolderPath(folderPath)
        var result: [FileAction: String] = [:]
        for (refusalKey, message) in map where refusalKey.folderPath == normalized {
            result[refusalKey.action] = message
        }
        return result
    }

    /// Clears cached server refusals for `(address, login)`.
    package func clearRefusals(for address: FileServerAddress, login: ServerLogin) {
        sessionRefusals.removeValue(forKey: AccountKey(address: address, login: login))
    }

    /// Clears cached server refusals for every account on the given server (`scheme://host[:port]`).
    package func clearRefusals(forServer server: String) {
        sessionRefusals = sessionRefusals.filter { key, _ in
            let name = key.host.contains(":") ? "[\(key.host)]" : key.host
            let base = "\(key.service.rawValue)://\(name)"
            let candidate = key.port == key.service.defaultPort ? base : "\(base):\(key.port)"
            return candidate != server
        }
    }

    private func applyingRefusals(
        to listing: FileListing,
        at folderPath: Data,
        key: AccountKey
    ) -> FileListing {
        guard let map = sessionRefusals[key], !map.isEmpty else { return listing }
        let normalized = RefusalKey.normalizeFolderPath(folderPath)
        var folderRefusals: [FileAction: String] = [:]
        for (refusalKey, message) in map where refusalKey.folderPath == normalized {
            folderRefusals[refusalKey.action] = message
        }
        guard !folderRefusals.isEmpty else { return listing }

        var folderAccess = listing.access
        if let msg = folderRefusals[.newFolder] { folderAccess.refuse(.addFolders, by: .server(msg)) }
        if let msg = folderRefusals[.upload] { folderAccess.refuse(.addFiles, by: .server(msg)) }
        if let msg = folderRefusals[.delete] { folderAccess.refuse(.removeItems, by: .server(msg)) }
        if let msg = folderRefusals[.list] { folderAccess.refuse(.list, by: .server(msg)) }
        if let msg = folderRefusals[.open] { folderAccess.refuse(.open, by: .server(msg)) }

        let entries = listing.entries.map { entry -> FileListing.Entry in
            var updated = entry
            if let msg = folderRefusals[.rename] { updated.access.refuse(.rename, by: .server(msg)) }
            if let msg = folderRefusals[.move] { updated.access.refuse(.rename, by: .server(msg)) }
            if let msg = folderRefusals[.delete] { updated.access.refuse(.delete, by: .server(msg)) }
            if let msg = folderRefusals[.upload] { updated.access.refuse(.replace, by: .server(msg)) }
            return updated
        }
        return FileListing(
            entries,
            access: folderAccess,
            place: listing.place,
            path: listing.path,
            freeSpace: listing.freeSpace,
            readAt: listing.readAt
        )
    }

    /// Lists a single directory's entries on the primary connection without querying free space.
    package func listDirectory(
        _ address: FileServerAddress,
        login: ServerLogin
    ) async throws -> (path: Data, listing: FileListing) {
        try await withRead(for: address, login: login) { client in
            switch try await client.open(address.path) {
            case .directory(let path, let listing):
                return (path, listing)
            case .file:
                client.close()
                throw URLError(.fileIsDirectory)
            }
        }
    }

    /// Reads the target of a symbolic link on a server that supports link resolution (e.g., SFTP).
    package func readLink(
        at address: FileServerAddress,
        login: ServerLogin
    ) async throws -> Data? {
        try await withRead(for: address, login: login) { client in
            try await client.readLink(at: address.path)
        }
    }

    /// Returns the capabilities advertised at login, connecting if none are cached yet.
    package func capabilities(
        for address: FileServerAddress,
        login: ServerLogin
    ) async throws -> FileServerCapabilities {
        let key = AccountKey(address: address, login: login)
        if let cached = slots[key]?.capabilities { return cached }
        return try await withRead(for: address, login: login) { $0.capabilities }
    }

    /// Returns cached capabilities without opening a connection.
    package func cachedCapabilities(
        for address: FileServerAddress,
        login: ServerLogin
    ) -> FileServerCapabilities? {
        slots[AccountKey(address: address, login: login)]?.capabilities
    }

    /// Queries free space (`AVBL` on FTP, `statvfs@openssh.com` on SFTP) if the server offers it.
    package func availableSpace(
        at address: FileServerAddress,
        login: ServerLogin
    ) async throws -> Int64? {
        try await withRead(for: address, login: login) { client in
            try await client.availableSpace(at: address.path)
        }
    }

    // MARK: Lifecycle

    /// Closes the kept connection for a single account.
    package func close(for address: FileServerAddress, login: ServerLogin) {
        let key = AccountKey(address: address, login: login)
        guard let slot = slots[key] else { return }
        slot.idleTask?.cancel()
        slot.idleTask = nil
        slot.generation &+= 1
        if !slot.isBusy {
            let client = slot.primary
            slot.primary = nil
            client?.close()
            if slot.waiters.isEmpty { slots.removeValue(forKey: key) }
        }
    }

    /// Closes all kept connections, cancels idle timers, and wakes queued waiters with cancellation.
    package func closeAll() {
        let current = Array(slots.values)
        slots.removeAll(keepingCapacity: false)
        for slot in current {
            slot.idleTask?.cancel()
            slot.idleTask = nil
            slot.generation &+= 1
            slot.primary?.close()
            slot.primary = nil
            let waiters = slot.waiters
            slot.waiters.removeAll()
            for waiter in waiters {
                waiter.continuation.resume(throwing: CancellationError())
            }
        }
    }

    /// Whether an open primary connection is currently stored for `(address, login)`.
    package func hasOpenConnection(for address: FileServerAddress, login: ServerLogin) -> Bool {
        slots[AccountKey(address: address, login: login)]?.primary != nil
    }

    /// Number of open primary connections currently held by this pool.
    package func openConnectionCount() -> Int {
        slots.values.count { $0.primary != nil }
    }

    // MARK: Primary slot management

    private func slot(for key: AccountKey) -> Slot {
        if let existing = slots[key] { return existing }
        let created = Slot()
        slots[key] = created
        return created
    }

    private func reservePrimary(for key: AccountKey) async throws {
        try Task.checkCancellation()
        let slot = slot(for: key)
        if !slot.isBusy {
            slot.isBusy = true
            slot.idleTask?.cancel()
            slot.idleTask = nil
            return
        }
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                slot.waiters.append((id: waiterID, continuation: continuation))
            }
        } onCancel: {
            Task { await self.cancelWaiter(waiterID, for: key) }
        }
    }

    private func cancelWaiter(_ id: UUID, for key: AccountKey) {
        guard let slot = slots[key], let index = slot.waiters.firstIndex(where: { $0.id == id }) else {
            return
        }
        let waiter = slot.waiters.remove(at: index)
        waiter.continuation.resume(throwing: CancellationError())
    }

    private func ensurePrimary(
        for key: AccountKey,
        address: FileServerAddress,
        login: ServerLogin
    ) async throws -> (client: any FileServerClient, reused: Bool) {
        let slot = slot(for: key)
        if let existing = slot.primary, existing.isUsable, !existing.hasOpenTransfer {
            return (existing, true)
        }
        slot.primary?.close()
        slot.primary = nil
        let fresh = try await openClient(for: address, login: login)
        slot.primary = fresh
        slot.capabilities = fresh.capabilities
        slot.generation &+= 1
        return (fresh, false)
    }

    private func discardPrimary(_ key: AccountKey, client: any FileServerClient) {
        let slot = slot(for: key)
        client.close()
        if slot.primary === client {
            slot.primary = nil
            slot.generation &+= 1
        }
    }

    private func finishPrimary(_ key: AccountKey, client: (any FileServerClient)?, keep: Bool) {
        guard let slot = slots[key] else {
            client?.close()
            return
        }
        if keep, let client {
            slot.primary = client
            slot.capabilities = client.capabilities
        } else {
            if let client {
                client.close()
                if slot.primary === client { slot.primary = nil }
            } else {
                slot.primary?.close()
                slot.primary = nil
            }
            slot.generation &+= 1
        }
        if !slot.waiters.isEmpty {
            let next = slot.waiters.removeFirst()
            slot.isBusy = true
            next.continuation.resume()
        } else {
            slot.isBusy = false
            scheduleIdleClose(for: key, in: slot)
        }
    }

    private func completeTransfer(_ key: AccountKey, client: any FileServerClient, keep: Bool) {
        if keep, let slot = slots[key], !slot.isBusy, slot.primary == nil {
            slot.primary = client
            slot.capabilities = client.capabilities
            slot.generation &+= 1
            scheduleIdleClose(for: key, in: slot)
            return
        }
        client.close()
    }

    private func scheduleIdleClose(for key: AccountKey, in slot: Slot) {
        slot.idleTask?.cancel()
        slot.idleTask = nil
        guard slot.primary != nil, !slot.isBusy else { return }
        let generation = slot.generation
        let timeout = idleTimeout
        slot.idleTask = Task {
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            await self.closeIfIdle(key: key, generation: generation)
        }
    }

    private func closeIfIdle(key: AccountKey, generation: UInt64) {
        guard let slot = slots[key], !slot.isBusy, slot.generation == generation,
            let client = slot.primary
        else { return }
        slot.primary = nil
        slot.idleTask = nil
        slot.generation &+= 1
        Task { await client.quit() }
    }

    private func openClient(
        for address: FileServerAddress,
        login: ServerLogin
    ) async throws -> any FileServerClient {
        try Task.checkCancellation()
        let connect = self.connect
        let expected = identities.withLock { $0[address.server] }
        let client: any FileServerClient =
            address.service == .sftp
            ? try await SFTPClient.logIn(to: address, as: login, expected: expected, over: connect)
            : try await FTPClient.logIn(
                to: address,
                as: login,
                expected: expected,
                over: connect
            )
        return client
    }

    private static func canKeep(_ client: any FileServerClient) -> Bool {
        client.isUsable && !client.hasOpenTransfer && !Task.isCancelled
    }

    private static func isConnectionDropped(_ error: any Error) -> Bool {
        guard let urlError = error as? URLError else { return false }
        switch urlError.code {
        case .networkConnectionLost, .cannotConnectToHost, .notConnectedToInternet, .timedOut:
            return true
        default:
            return false
        }
    }

    private static func isConnectionLimitError(_ error: any Error) -> Bool {
        guard let urlError = error as? URLError else { return false }
        if urlError.code == .userAuthenticationRequired { return false }
        if (urlError.userInfo[FTPReply.codeUserInfoKey] as? Int) == 421 { return true }
        return urlError.code == .networkConnectionLost || urlError.code == .cannotConnectToHost
    }
}
