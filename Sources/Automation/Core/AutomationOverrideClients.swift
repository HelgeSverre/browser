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

    /// A page, or for an override that the pages of a browser context share, the context.
    private struct Key: Hashable {
        let override: AutomationOverride
        let scope: String
    }

    private struct Setting: Equatable {
        let owner: Owner
        let targetId: String
    }

    private struct Script {
        let owner: Owner
        let targetId: String?
        let world: String?
    }

    private let backend: any AutomationBackend
    private var settings: [Key: Setting] = [:]
    private var scripts: [String: Script] = [:]
    /// The owners of scripts that the backend has not added yet.
    private var addedScripts: [UUID: Owner] = [:]
    /// A command can start after its session ended.
    private var endedSessions: Set<Owner> = []

    init(_ backend: any AutomationBackend) { self.backend = backend }

    private func key(_ override: AutomationOverride, _ targetId: String) async -> Key {
        guard override.isShared else { return Key(override: override, scope: targetId) }
        let target = await backend.listTargets().first { $0.id == targetId }
        return Key(override: override, scope: target?.browserContextId ?? targetId)
    }

    private func checkIsActive(_ owner: Owner) throws {
        try Task.checkCancellation()
        guard !endedSessions.contains(owner) else {
            throw AutomationError.evaluationFailed("The session has ended")
        }
    }

    /// Runs `change`, which sets `override` on a page for `owner`.
    func set(
        _ override: AutomationOverride,
        on targetId: String,
        for owner: Owner,
        _ change: @Sendable () async throws -> Void
    ) async throws {
        let key = await key(override, targetId)
        try checkIsActive(owner)
        let previous = settings[key]
        let setting = Setting(owner: owner, targetId: targetId)
        settings[key] = setting
        do {
            try await change()
        } catch {
            if settings[key] == setting { settings[key] = previous }
            throw error
        }
        // The command of a client that disconnects can finish after `release`.
        if Task.isCancelled, settings[key] == setting { settings[key] = nil }
        if settings[key] == nil { try await override.end(on: targetId, backend) }
    }

    /// Records that `owner` set `override` in another way.
    func claim(_ override: AutomationOverride, on targetId: String, for owner: Owner) async throws {
        try await set(override, on: targetId, for: owner) {}
    }

    /// - Parameter world: The isolated world that every new document of the page gets with this script.
    func addScript(
        _ source: String,
        to targetId: String?,
        world: String? = nil,
        for owner: Owner
    ) async throws -> String {
        try checkIsActive(owner)
        let token = UUID()
        addedScripts[token] = owner
        defer { addedScripts[token] = nil }
        let id = try await backend.addPreloadScript(targetId: targetId, source: source)
        guard !Task.isCancelled, addedScripts[token] != nil else {
            try await backend.removePreloadScript(identifier: id)
            throw CancellationError()
        }
        scripts[id] = Script(owner: owner, targetId: targetId, world: world)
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
    func release(_ client: UUID, session: String? = nil) async {
        let isReleased = { (owner: Owner) in
            owner.client == client && (session == nil || owner.session == session)
        }
        if let session {
            endedSessions.insert(Owner(client: client, session: session))
        } else {
            endedSessions = endedSessions.filter { $0.client != client }
        }
        let ended = settings.filter { isReleased($0.value.owner) }
        let ids = scripts.filter { isReleased($0.value.owner) }.map(\.key)
        addedScripts = addedScripts.filter { !isReleased($0.value) }
        for key in ended.keys { settings[key] = nil }
        for id in ids { scripts[id] = nil }
        for id in ids { try? await backend.removePreloadScript(identifier: id) }
        // Another client can set the same while this waits.
        for (key, setting) in ended where settings[key] == nil {
            do {
                try await key.override.end(on: setting.targetId, backend)
            } catch {
                // The page is closed. The other pages of its context still have the change.
                guard key.override.isShared,
                    let page = await backend.listTargets().first(where: { $0.browserContextId == key.scope }),
                    settings[key] == nil
                else { continue }
                try? await key.override.end(on: page.id, backend)
            }
        }
    }
}
