import Foundation

/// A change to a page that must end with the client that made it.
enum AutomationOverride: Hashable, CaseIterable {
    case viewport, media, userAgent, touch, geolocation, offline, cache, headers, blockedURLs

    func end(on targetId: String, _ backend: any AutomationBackend) async throws {
        switch self {
        case .viewport: try await backend.setViewport(targetId: targetId, override: nil)
        case .media: try await backend.setEmulatedMedia(targetId: targetId, media: AutomationEmulatedMedia())
        case .userAgent:
            try await backend.setUserAgent(
                targetId: targetId,
                userAgent: "",
                acceptLanguage: nil,
                platform: nil
            )
        case .touch: try await backend.setTouchEnabled(targetId: targetId, enabled: false)
        case .geolocation: try await backend.setGeolocation(targetId: targetId, geolocation: nil)
        case .offline: try await backend.setOffline(targetId: targetId, offline: false)
        case .cache: try await backend.setCacheDisabled(targetId: targetId, disabled: false)
        case .headers: try await backend.setExtraHTTPHeaders(targetId: targetId, headers: [:])
        case .blockedURLs: try await backend.setBlockedURLs(targetId: targetId, patterns: [])
        }
    }

    /// Whether the pages of a browser context share it, so that it outlasts the page it was set through.
    var isShared: Bool {
        switch self {
        case .userAgent, .offline, .cache, .headers, .blockedURLs: true
        case .viewport, .media, .touch, .geolocation: false
        }
    }
}

/// Ends the overrides and preload scripts of a client when it disconnects or detaches.
actor AutomationOverrideClients {
    struct Owner: Hashable {
        let client: UUID
        var session: String?
    }

    private struct Key: Hashable {
        let override: AutomationOverride
        let targetId: String
    }

    private let backend: any AutomationBackend
    private var owners: [Key: Owner] = [:]
    private struct Script {
        let owner: Owner
        let targetId: String?
        let world: String?
    }
    private var scripts: [String: Script] = [:]

    init(_ backend: any AutomationBackend) { self.backend = backend }

    /// Runs `change`, which sets `override` on a page for `owner`.
    func set(
        _ override: AutomationOverride,
        on targetId: String,
        for owner: Owner,
        _ change: @Sendable () async throws -> Void
    ) async throws {
        let key = Key(override: override, targetId: targetId)
        owners[key] = owner
        try await change()
        // The command of a client that disconnects can finish after `release`.
        if Task.isCancelled, owners[key] == owner { owners[key] = nil }
        if owners[key] == nil { try await override.end(on: targetId, backend) }
    }

    /// - Parameter world: The isolated world that every new document of the page gets with this script.
    func addScript(
        _ source: String,
        to targetId: String?,
        world: String? = nil,
        for owner: Owner
    ) async throws -> String {
        let id = try await backend.addPreloadScript(targetId: targetId, source: source)
        if Task.isCancelled {
            try await backend.removePreloadScript(identifier: id)
        } else {
            scripts[id] = Script(owner: owner, targetId: targetId, world: world)
        }
        return id
    }

    func removeScript(_ id: String) async throws {
        scripts[id] = nil
        try await backend.removePreloadScript(identifier: id)
    }

    func worlds(of targetId: String) -> [String] {
        Set(scripts.values.filter { $0.targetId == targetId }.compactMap(\.world)).sorted()
    }

    /// Ends what a client set, or what it set through one session.
    /// - Returns: The pages whose emulated media ended.
    @discardableResult
    func release(_ client: UUID, session: String? = nil) async -> [String] {
        let isReleased = { (owner: Owner) in
            owner.client == client && (session == nil || owner.session == session)
        }
        let keys = owners.filter { isReleased($0.value) }.map(\.key)
        let ids = scripts.filter { isReleased($0.value.owner) }.map(\.key)
        for key in keys { owners[key] = nil }
        for id in ids { scripts[id] = nil }
        for id in ids { try? await backend.removePreloadScript(identifier: id) }
        for key in keys where owners[key] == nil {
            do {
                try await key.override.end(on: key.targetId, backend)
            } catch {
                // The page is closed. Its context can still have the change.
                guard key.override.isShared else { continue }
                for target in await backend.listTargets()
                where owners[Key(override: key.override, targetId: target.id)] == nil {
                    try? await key.override.end(on: target.id, backend)
                }
            }
        }
        return keys.filter { $0.override == .media }.map(\.targetId)
    }
}
