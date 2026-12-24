import Foundation

extension BiDiRouter {
    // MARK: - session.*

    func handleSessionStatus() -> JSONValue {
        [
            "ready": true,
            "message": "",
        ]
    }

    func handleSessionNew(
        params: [String: JSONValue],
        client: any WebSocketClient
    ) -> JSONValue {
        let sessionId = UUID().uuidString.lowercased()
        sessions[client.id] = SessionState(id: sessionId, clientID: client.id)
        clients[client.id] = client

        var capabilities: [String: JSONValue] = [
            "browserName": .string(backend.browserName),
            "browserVersion": .string(backend.browserVersion),
            "platformName": "mac",
            "acceptInsecureCerts": false,
            "proxy": [:],
            "setWindowRect": true,
            "userAgent": .string(backend.userAgent),
        ]
        if let webSocketURL {
            capabilities["webSocketUrl"] = .string(webSocketURL)
        }

        return [
            "sessionId": .string(sessionId),
            "capabilities": .object(capabilities),
        ]
    }

    func handleSessionEnd(client: any WebSocketClient) async -> JSONValue {
        sessions.removeValue(forKey: client.id)
        subscriptions.removeAll { $0.clientID == client.id }
        await release(client.id)
        return [:]
    }

    func handleSessionSubscribe(
        params: [String: JSONValue],
        client: any WebSocketClient
    ) async throws -> JSONValue {
        guard let eventList = try Self.optionalStringArray(params, key: "events"), !eventList.isEmpty else {
            throw AutomationError.invalidParams("Parameter 'events' must be a non-empty array of strings")
        }
        for event in eventList {
            guard Self.isValidEventName(event) else {
                throw AutomationError.invalidParams("Unknown BiDi event: \(event)")
            }
        }
        let contexts = try Self.optionalStringArray(params, key: "contexts")
        if let contexts, contexts.isEmpty {
            throw AutomationError.invalidParams("Parameter 'contexts', if provided, must not be empty")
        }

        clients[client.id] = client
        await ensureEventPumpStarted()

        let subscriptionId = UUID().uuidString.lowercased()
        subscriptions.append(
            Subscription(
                id: subscriptionId,
                clientID: client.id,
                events: Set(eventList),
                contexts: contexts.map(Set.init)
            )
        )
        if eventList.contains(where: Self.isNetworkEvent) {
            for target in await backend.listTargets() where contexts?.contains(target.id) ?? true {
                // A tab can close meanwhile.
                try? await backend.observeNetwork(targetId: target.id)
            }
        }
        return ["subscription": .string(subscriptionId)]
    }

    static func isNetworkEvent(_ name: String) -> Bool { name == "network" || name.hasPrefix("network.") }

    func handleSessionUnsubscribe(
        params: [String: JSONValue],
        client: any WebSocketClient
    ) throws -> JSONValue {
        if let subIDs = try Self.optionalStringArray(params, key: "subscriptions") {
            let toRemove = Set(subIDs)
            subscriptions.removeAll { $0.clientID == client.id && toRemove.contains($0.id) }
            return [:]
        }

        guard let eventList = try Self.optionalStringArray(params, key: "events"), !eventList.isEmpty else {
            throw AutomationError.invalidParams(
                "session.unsubscribe requires either 'subscriptions' or non-empty 'events'"
            )
        }
        let contexts = try Self.optionalStringArray(params, key: "contexts")
        let targetEvents = Set(eventList)
        let targetContexts = contexts.map(Set.init)

        var updated: [Subscription] = []
        updated.reserveCapacity(subscriptions.count)
        for var sub in subscriptions {
            guard sub.clientID == client.id else {
                updated.append(sub)
                continue
            }
            if let targetContexts {
                if sub.contexts == targetContexts {
                    sub.events.subtract(targetEvents)
                }
            } else {
                sub.events.subtract(targetEvents)
            }
            if !sub.events.isEmpty {
                updated.append(sub)
            }
        }
        subscriptions = updated
        return [:]
    }

    // MARK: - browser.*

    func handleBrowserClose() async -> JSONValue {
        await backend.closeBrowser()
        return [:]
    }

    func handleBrowserGetUserContexts() async -> JSONValue {
        let ids = await backend.listUserContexts()
        return [
            "userContexts": .array(ids.map { ["userContext": .string($0)] })
        ]
    }

    func handleBrowserCreateUserContext() async throws -> JSONValue {
        let id = try await backend.createUserContext()
        return ["userContext": .string(id)]
    }

    func handleBrowserRemoveUserContext(params: [String: JSONValue]) async throws -> JSONValue {
        let id = try Self.requireString(params, key: "userContext")
        try await backend.removeUserContext(id)
        return [:]
    }

    func handleBrowserSetDownloadBehavior(
        params: [String: JSONValue],
        client: any WebSocketClient
    ) async throws -> JSONValue {
        let behavior: AutomationDownloadBehavior?
        switch params["downloadBehavior"] {
        case .null?:
            behavior = nil
        case .object(let choice)?:
            switch choice["type"]?.stringValue {
            case "denied": behavior = .deny
            case "allowed":
                let folder = try Self.requireString(choice, key: "destinationFolder")
                guard folder.hasPrefix("/") else {
                    throw AutomationError.invalidParams(
                        "Parameter 'destinationFolder' must be an absolute path"
                    )
                }
                behavior = .allow(folder: folder, namedByID: false)
            default:
                throw AutomationError.invalidParams("Parameter 'type' must be 'allowed' or 'denied'")
            }
        default:
            throw AutomationError.invalidParams("Parameter 'downloadBehavior' must be an object or null")
        }

        var contexts: [String?] = [nil]
        if let ids = try Self.optionalStringArray(params, key: "userContexts") {
            guard !ids.isEmpty else {
                throw AutomationError.invalidParams(
                    "Parameter 'userContexts', if provided, must not be empty"
                )
            }
            let known = await backend.listUserContexts()
            for id in ids where !known.contains(id) { throw AutomationError.userContextNotFound(id) }
            contexts = ids
        }
        try await downloadClients.set(behavior, for: contexts, by: client.id)
        return [:]
    }
}
