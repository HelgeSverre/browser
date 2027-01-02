import Foundation
import Web

/// The connected clients that answer permissions through one protocol router.
///
/// An answer holds for the whole browser, so it must not outlast the client that gave it: when such a
/// client leaves, every answer is forgotten and pages ask the user again.
actor AutomationPermissionClients {
    private let backend: any AutomationBackend
    private var clients: Set<UUID> = []

    init(_ backend: any AutomationBackend) { self.backend = backend }

    func set(_ permissions: [AutomationPermission], to state: ScriptPermissionState, for client: UUID)
        async throws
    {
        clients.insert(client)
        for permission in permissions { try await backend.setPermission(permission, to: state) }
        // A server cancels the commands of a client that disconnects, but one may still finish after
        // `release`.
        if Task.isCancelled || !clients.contains(client) { try await reset() }
    }

    /// `client` disconnected or ended its session.
    func release(_ client: UUID) async {
        if clients.contains(client) { try? await reset() }
    }

    func reset() async throws {
        clients.removeAll()
        try await backend.resetPermissions()
    }
}
