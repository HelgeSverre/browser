import CoreGraphics
import Foundation

/// W3C WebDriver BiDi protocol router operating against any `AutomationBackend`.
public actor BiDiRouter: AutomationProtocolRouter {
    struct Subscription: Sendable {
        let id: String
        let clientID: UUID
        var events: Set<String>
        var contexts: Set<String>?
    }

    struct SessionState: Sendable {
        let id: String
        let clientID: UUID
    }

    struct RealmInfo: Sendable {
        let realm: String
        let origin: String
        let type: String
        let context: String
        let sandbox: String?
    }

    struct DataCollector: Sendable {
        let id: String
        let dataTypes: Set<String>
        let maxEncodedDataSize: Int
        let contexts: Set<String>?
    }

    static let knownEventModules: Set<String> = [
        "browsingContext",
        "network",
        "log",
        "script",
        "input",
        "storage",
        "emulation",
        "browser",
        "session",
    ]

    let backend: any AutomationBackend
    let permissionClients: AutomationPermissionClients
    let downloadClients: AutomationDownloadClients
    let overrideClients: AutomationOverrideClients
    let webSocketURL: String?

    var clients: [UUID: any WebSocketClient] = [:]
    var sessions: [UUID: SessionState] = [:]
    var subscriptions: [Subscription] = []
    var eventTask: Task<Void, Never>?

    var knownRealms: [String: RealmInfo] = [:]
    var preloadScriptIDs: [String: [String]] = [:]
    var dataCollectors: [String: DataCollector] = [:]
    var networkRequestTargets: [String: String] = [:]
    var networkRecords: [String: AutomationNetworkRecord] = [:]
    var navigationByFrame: [String: String] = [:]
    /// What both events of a download that still arrives say about it.
    private var downloads: [String: (targetId: String, frameId: String, info: [String: JSONValue])] = [:]

    var pointerPositions: [String: (x: Double, y: Double)] = [:]
    var heldModifiers: [String: AutomationModifiers] = [:]
    var pressedButtons: [String: Int] = [:]
    /// What each client emulates on a page, the latest change last.
    var emulatedMedia: [String: [(client: UUID, media: AutomationEmulatedMedia)]] = [:]

    public init(backend: any AutomationBackend, webSocketURL: String? = nil) {
        self.backend = backend
        permissionClients = AutomationPermissionClients(backend)
        downloadClients = AutomationDownloadClients(backend)
        overrideClients = AutomationOverrideClients(backend)
        self.webSocketURL = webSocketURL
    }

    // MARK: - AutomationProtocolRouter

    nonisolated public func accepts(webSocketPath path: String) -> Bool {
        let clean = path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? path
        return clean == "/session" || clean.hasPrefix("/session/")
    }

    public func clientConnected(_ client: any WebSocketClient) async {
        clients[client.id] = client
        await ensureEventPumpStarted()
    }

    public func clientDisconnected(_ clientID: UUID) async {
        clients.removeValue(forKey: clientID)
        sessions.removeValue(forKey: clientID)
        subscriptions.removeAll { $0.clientID == clientID }
        if clients.isEmpty {
            eventTask?.cancel()
            eventTask = nil
        }
        await release(clientID)
    }

    /// Ends what the client changed for the whole browser or on a page.
    func release(_ clientID: UUID) async {
        await permissionClients.release(clientID)
        await downloadClients.release(clientID)
        await overrideClients.release(clientID)
        await releaseMedia(of: clientID)
    }

    public func client(_ client: any WebSocketClient, didReceiveText text: String) async {
        // The server cancels the commands of a client before it reports the disconnection.
        guard !Task.isCancelled else { return }
        let message: JSONValue
        do {
            message = try JSONValue.decode(text)
        } catch {
            await sendError(
                to: client,
                id: nil,
                error: "invalid argument",
                message: "Malformed JSON: \(error.localizedDescription)"
            )
            return
        }

        guard case .object(let root) = message else {
            await sendError(
                to: client,
                id: nil,
                error: "invalid argument",
                message: "BiDi command must be a JSON object"
            )
            return
        }

        guard let id = root["id"]?.intValue else {
            await sendError(
                to: client,
                id: nil,
                error: "invalid argument",
                message: "BiDi command requires integer 'id'"
            )
            return
        }

        guard let method = root["method"]?.stringValue, !method.isEmpty else {
            await sendError(
                to: client,
                id: id,
                error: "invalid argument",
                message: "BiDi command requires string 'method'"
            )
            return
        }

        let params: [String: JSONValue]
        if let rawParams = root["params"] {
            guard case .object(let map) = rawParams else {
                await sendError(
                    to: client,
                    id: id,
                    error: "invalid argument",
                    message: "BiDi 'params' must be an object"
                )
                return
            }
            params = map
        } else {
            params = [:]
        }

        do {
            let result = try await dispatch(method: method, params: params, client: client)
            await sendSuccess(to: client, id: id, result: result)
        } catch let error as AutomationError {
            await sendError(to: client, id: id, error: error.bidiError, message: error.message)
        } catch {
            await sendError(
                to: client,
                id: id,
                error: "unknown error",
                message: error.localizedDescription
            )
        }
    }

    // MARK: - Command Dispatch

    private func dispatch(
        method: String,
        params: [String: JSONValue],
        client: any WebSocketClient
    ) async throws -> JSONValue {
        switch method {
        // session
        case "session.status":
            return handleSessionStatus()
        case "session.new":
            return handleSessionNew(params: params, client: client)
        case "session.end":
            return await handleSessionEnd(client: client)
        case "session.subscribe":
            return try await handleSessionSubscribe(params: params, client: client)
        case "session.unsubscribe":
            return try handleSessionUnsubscribe(params: params, client: client)

        // browser
        case "browser.close":
            return await handleBrowserClose()
        case "browser.getUserContexts":
            return await handleBrowserGetUserContexts()
        case "browser.createUserContext":
            return try await handleBrowserCreateUserContext()
        case "browser.removeUserContext":
            return try await handleBrowserRemoveUserContext(params: params)
        case "browser.setDownloadBehavior":
            return try await handleBrowserSetDownloadBehavior(params: params, client: client)

        // browsingContext
        case "browsingContext.getTree":
            return try await handleBrowsingContextGetTree(params: params)
        case "browsingContext.create":
            return try await handleBrowsingContextCreate(params: params)
        case "browsingContext.close":
            return try await handleBrowsingContextClose(params: params)
        case "browsingContext.activate":
            return try await handleBrowsingContextActivate(params: params)
        case "browsingContext.navigate":
            return try await handleBrowsingContextNavigate(params: params)
        case "browsingContext.reload":
            return try await handleBrowsingContextReload(params: params)
        case "browsingContext.traverseHistory":
            return try await handleBrowsingContextTraverseHistory(params: params)
        case "browsingContext.captureScreenshot":
            return try await handleBrowsingContextCaptureScreenshot(params: params)
        case "browsingContext.setViewport":
            return try await handleBrowsingContextSetViewport(params: params, owner: .init(client: client.id))
        case "browsingContext.handleUserPrompt":
            return try await handleBrowsingContextHandleUserPrompt(params: params)
        case "browsingContext.locateNodes":
            return try await handleBrowsingContextLocateNodes(params: params)

        // script
        case "script.evaluate":
            return try await handleScriptEvaluate(params: params)
        case "script.callFunction":
            return try await handleScriptCallFunction(params: params)
        case "script.addPreloadScript":
            return try await handleScriptAddPreloadScript(params: params, owner: .init(client: client.id))
        case "script.removePreloadScript":
            return try await handleScriptRemovePreloadScript(params: params)
        case "script.disown":
            return try await handleScriptDisown(params: params)
        case "script.getRealms":
            return await handleScriptGetRealms(params: params)

        // input
        case "input.performActions":
            return try await handleInputPerformActions(params: params)
        case "input.releaseActions":
            return try handleInputReleaseActions(params: params)
        case "input.setFiles":
            return try await handleInputSetFiles(params: params)

        // storage
        case "storage.getCookies":
            return try await handleStorageGetCookies(params: params)
        case "storage.setCookie":
            return try await handleStorageSetCookie(params: params)
        case "storage.deleteCookies":
            return try await handleStorageDeleteCookies(params: params)

        // network
        case "network.setCacheBehavior":
            return try await handleNetworkSetCacheBehavior(params: params, owner: .init(client: client.id))
        case "network.addDataCollector":
            return try handleNetworkAddDataCollector(params: params)
        case "network.removeDataCollector":
            return try handleNetworkRemoveDataCollector(params: params)
        case "network.getData":
            return try await handleNetworkGetData(params: params)

        // permissions
        case "permissions.setPermission":
            return try await handlePermissionsSetPermission(params: params, client: client)

        // emulation
        case "emulation.setGeolocationOverride":
            return try await handleEmulationSetGeolocationOverride(
                params: params,
                owner: .init(client: client.id)
            )
        case "emulation.setMediaFeaturesOverride":
            return try await handleEmulationSetMediaFeaturesOverride(
                params: params,
                owner: .init(client: client.id)
            )
        case "emulation.setColorSchemeOverride":
            return try await handleEmulationSetColorSchemeOverride(
                params: params,
                owner: .init(client: client.id)
            )
        case "emulation.setReducedMotionOverride":
            return try await handleEmulationSetReducedMotionOverride(
                params: params,
                owner: .init(client: client.id)
            )
        case "emulation.setNetworkConditions":
            return try await handleEmulationSetNetworkConditions(
                params: params,
                owner: .init(client: client.id)
            )
        case "emulation.setUserAgentOverride":
            return try await handleEmulationSetUserAgentOverride(
                params: params,
                owner: .init(client: client.id)
            )

        default:
            throw AutomationError.unsupported("Unknown command: \(method)")
        }
    }

    // MARK: - Event Pump & Fanout

    func ensureEventPumpStarted() async {
        guard eventTask == nil else { return }
        let stream = await backend.events()
        guard eventTask == nil else { return }
        eventTask = Task { [weak self] in
            for await event in stream {
                guard !Task.isCancelled else { break }
                guard let self else { break }
                await self.handleBackendEvent(event)
            }
        }
    }

    private func handleBackendEvent(_ event: AutomationEvent) async {
        switch event {
        case .targetCreated(let info):
            if subscriptions.contains(where: {
                $0.contexts == nil && $0.events.contains(where: Self.isNetworkEvent)
            }) {
                try? await backend.observeNetwork(targetId: info.id)
            }
            let params: JSONValue = [
                "context": .string(info.id),
                "url": .string(info.url),
                "parent": .null,
                "userContext": .string(info.browserContextId),
                "children": .array([]),
                "originalOpener": info.openerId.map(JSONValue.string) ?? .null,
                "clientWindow": .string(info.id),
            ]
            await broadcastEvent(
                method: "browsingContext.contextCreated",
                params: params,
                contexts: [info.id]
            )

        case .targetDestroyed(let targetId):
            let params: JSONValue = [
                "context": .string(targetId),
                "url": .string(""),
                "parent": .null,
                "userContext": .string("default"),
                "children": .array([]),
                "originalOpener": .null,
                "clientWindow": .string(targetId),
            ]
            await broadcastEvent(
                method: "browsingContext.contextDestroyed",
                params: params,
                contexts: [targetId]
            )

        case .targetInfoChanged, .frameNavigated, .lifecycleEvent:
            break

        case .navigationStarted(let targetId, let frameId, let url, let navigationId):
            let contextId = frameId.isEmpty ? targetId : frameId
            navigationByFrame[contextId] = navigationId
            let params: JSONValue = [
                "context": .string(contextId),
                "navigation": .string(navigationId),
                "timestamp": .int(Self.currentTimestampMilliseconds()),
                "url": .string(url),
            ]
            await broadcastEvent(
                method: "browsingContext.navigationStarted",
                params: params,
                contexts: [targetId, contextId]
            )

        case .domContentLoaded(let targetId, let frameId, let url, let timestamp):
            let contextId = frameId.isEmpty ? targetId : frameId
            let params: JSONValue = [
                "context": .string(contextId),
                "navigation": navigationByFrame[contextId].map(JSONValue.string) ?? .null,
                "timestamp": .int(Self.timestampMilliseconds(timestamp)),
                "url": .string(url),
            ]
            await broadcastEvent(
                method: "browsingContext.domContentLoaded",
                params: params,
                contexts: [targetId, contextId]
            )

        case .loadEventFired(let targetId, let frameId, let url, let timestamp):
            let contextId = frameId.isEmpty ? targetId : frameId
            let params: JSONValue = [
                "context": .string(contextId),
                "navigation": navigationByFrame[contextId].map(JSONValue.string) ?? .null,
                "timestamp": .int(Self.timestampMilliseconds(timestamp)),
                "url": .string(url),
            ]
            await broadcastEvent(
                method: "browsingContext.load",
                params: params,
                contexts: [targetId, contextId]
            )

        case .executionContextCreated(let targetId, let contextId, let frameId, let origin, let name):
            let bidiContext = frameId.isEmpty ? targetId : frameId
            let realmId = "\(targetId):\(contextId)"
            let sandbox = name.isEmpty ? nil : name
            knownRealms[realmId] = RealmInfo(
                realm: realmId,
                origin: origin,
                type: "window",
                context: bidiContext,
                sandbox: sandbox
            )
            var dict: [String: JSONValue] = [
                "realm": .string(realmId),
                "origin": .string(origin),
                "type": .string("window"),
                "context": .string(bidiContext),
            ]
            if let sandbox {
                dict["sandbox"] = .string(sandbox)
            }
            await broadcastEvent(
                method: "script.realmCreated",
                params: .object(dict),
                contexts: [targetId, bidiContext]
            )

        case .executionContextDestroyed(let targetId, let contextId):
            let realmId = "\(targetId):\(contextId)"
            let removed = knownRealms.removeValue(forKey: realmId)
            var contexts = [targetId]
            if let ctx = removed?.context { contexts.append(ctx) }
            await broadcastEvent(
                method: "script.realmDestroyed",
                params: ["realm": .string(realmId)],
                contexts: contexts
            )

        case .consoleMessage(let targetId, let message):
            let level = Self.mapConsoleLevel(message.level)
            let args = message.args.map {
                BiDiSerializer.serializeRemoteObject($0, resultOwnership: "none")
            }
            let params: JSONValue = [
                "type": "console",
                "level": .string(level),
                "method": .string(message.level),
                "source": [
                    "realm": .string(targetId),
                    "context": .string(targetId),
                ],
                "text": .string(message.text),
                "timestamp": .int(Self.timestampMilliseconds(message.timestamp)),
                "args": .array(args),
            ]
            await broadcastEvent(
                method: "log.entryAdded",
                params: params,
                contexts: [targetId]
            )

        case .exceptionThrown(let targetId, let timestamp, let details):
            let params: JSONValue = [
                "type": "javascript",
                "level": "error",
                "source": [
                    "realm": .string(targetId),
                    "context": .string(targetId),
                ],
                "text": .string(details.text),
                "timestamp": .int(Self.timestampMilliseconds(timestamp)),
                "stackTrace": ["callFrames": []],
            ]
            await broadcastEvent(
                method: "log.entryAdded",
                params: params,
                contexts: [targetId]
            )

        case .networkRequestWillBeSent(let targetId, let record):
            networkRequestTargets[record.requestId] = targetId
            networkRecords[record.requestId] = record
            let contextId = record.frameId.isEmpty ? targetId : record.frameId
            let params: JSONValue = [
                "context": .string(contextId),
                "isBlocked": false,
                "navigation": .null,
                "redirectCount": 0,
                "request": Self.serializeNetworkRequest(record),
                "timestamp": .int(Self.timestampMilliseconds(record.timestamp)),
                "initiator": ["type": "other"],
            ]
            await broadcastEvent(
                method: "network.beforeRequestSent",
                params: params,
                contexts: [targetId, contextId]
            )

        case .networkResponseReceived(let targetId, let record):
            networkRequestTargets[record.requestId] = targetId
            networkRecords[record.requestId] = record
            let contextId = record.frameId.isEmpty ? targetId : record.frameId
            let params: JSONValue = [
                "context": .string(contextId),
                "isBlocked": false,
                "navigation": .null,
                "redirectCount": 0,
                "request": Self.serializeNetworkRequest(record),
                "response": Self.serializeNetworkResponse(record, bytesReceived: record.encodedDataLength),
                "timestamp": .int(Self.timestampMilliseconds(record.timestamp)),
            ]
            await broadcastEvent(
                method: "network.responseStarted",
                params: params,
                contexts: [targetId, contextId]
            )

        case .networkLoadingFinished(let targetId, let requestId, let timestamp, let encodedDataLength):
            let record =
                networkRecords.removeValue(forKey: requestId)
                ?? AutomationNetworkRecord(
                    requestId: requestId,
                    frameId: targetId,
                    url: "",
                    method: "GET",
                    timestamp: timestamp,
                    encodedDataLength: encodedDataLength
                )
            let contextId = record.frameId.isEmpty ? targetId : record.frameId
            let params: JSONValue = [
                "context": .string(contextId),
                "isBlocked": false,
                "navigation": .null,
                "redirectCount": 0,
                "request": Self.serializeNetworkRequest(record),
                "response": Self.serializeNetworkResponse(record, bytesReceived: encodedDataLength),
                "timestamp": .int(Self.timestampMilliseconds(timestamp)),
            ]
            await broadcastEvent(
                method: "network.responseCompleted",
                params: params,
                contexts: [targetId, contextId]
            )

        case .networkLoadingFailed(let targetId, let requestId, let timestamp, let errorText):
            let record =
                networkRecords.removeValue(forKey: requestId)
                ?? AutomationNetworkRecord(
                    requestId: requestId,
                    frameId: targetId,
                    url: "",
                    method: "GET",
                    timestamp: timestamp,
                    errorText: errorText
                )
            let contextId = record.frameId.isEmpty ? targetId : record.frameId
            let params: JSONValue = [
                "context": .string(contextId),
                "isBlocked": false,
                "navigation": .null,
                "redirectCount": 0,
                "request": Self.serializeNetworkRequest(record),
                "timestamp": .int(Self.timestampMilliseconds(timestamp)),
                "errorText": .string(errorText),
            ]
            await broadcastEvent(
                method: "network.fetchError",
                params: params,
                contexts: [targetId, contextId]
            )

        case .dialogOpening(let targetId, let dialog):
            let params: JSONValue = [
                "context": .string(targetId),
                "type": .string(dialog.kind.rawValue),
                "message": .string(dialog.message),
                "defaultValue": .string(dialog.defaultPrompt),
                "handler": .string("dismiss"),
            ]
            await broadcastEvent(
                method: "browsingContext.userPromptOpened",
                params: params,
                contexts: [targetId]
            )

        case .dialogClosed(let targetId, let accepted, let userInput):
            var dict: [String: JSONValue] = [
                "context": .string(targetId),
                "accepted": .bool(accepted),
                "type": .string("prompt"),
            ]
            if let userInput {
                dict["userText"] = .string(userInput)
            }
            await broadcastEvent(
                method: "browsingContext.userPromptClosed",
                params: .object(dict),
                contexts: [targetId]
            )

        case .downloadStarted(let targetId, let frameId, let navigationId, let id, let url, let filename):
            let info: [String: JSONValue] = [
                "download": .string(id),
                "context": .string(frameId),
                "navigation": navigationId.map(JSONValue.string) ?? .null,
                "url": .string(url),
            ]
            downloads[id] = (targetId, frameId, info)
            await broadcastDownload(
                "browsingContext.downloadWillBegin",
                id: id,
                adding: ["suggestedFilename": .string(filename)]
            )

        case .downloadChanged(let download):
            guard download.state != .inProgress else { return }
            var result: [String: JSONValue] = ["status": "canceled"]
            if download.state == .completed {
                result = ["status": "complete", "filepath": download.path.map(JSONValue.string) ?? .null]
            }
            await broadcastDownload("browsingContext.downloadEnd", id: download.id, adding: result)
            downloads[download.id] = nil
        }
    }

    private func broadcastDownload(_ method: String, id: String, adding: [String: JSONValue]) async {
        // It began before the first client connected.
        guard let (targetId, frameId, info) = downloads[id] else { return }
        var params = info.merging(adding) { $1 }
        params["timestamp"] = .int(Self.currentTimestampMilliseconds())
        await broadcastEvent(method: method, params: .object(params), contexts: [targetId, frameId])
    }

    private func broadcastEvent(
        method: String,
        params: JSONValue,
        contexts eventContexts: [String]
    ) async {
        let contextSet = Set(eventContexts)
        var recipients = Set<UUID>()
        for sub in subscriptions {
            guard Self.subscriptionMatches(sub.events, method: method) else { continue }
            if let subContexts = sub.contexts {
                guard !subContexts.isDisjoint(with: contextSet) else { continue }
            }
            recipients.insert(sub.clientID)
        }
        guard !recipients.isEmpty else { return }

        let payload: JSONValue = [
            "type": "event",
            "method": .string(method),
            "params": params,
        ]
        guard let encoded = try? payload.encodeString() else { return }
        for clientID in recipients {
            guard let client = clients[clientID] else { continue }
            try? await client.send(text: encoded)
        }
    }

    // MARK: - Wire Helpers

    private func sendSuccess(to client: any WebSocketClient, id: Int, result: JSONValue) async {
        let payload: JSONValue = [
            "type": "success",
            "id": .int(id),
            "result": result,
        ]
        guard let encoded = try? payload.encodeString() else { return }
        try? await client.send(text: encoded)
    }

    private func sendError(
        to client: any WebSocketClient,
        id: Int?,
        error: String,
        message: String
    ) async {
        let payload: JSONValue = [
            "type": "error",
            "id": id.map(JSONValue.int) ?? .null,
            "error": .string(error),
            "message": .string(message),
        ]
        guard let encoded = try? payload.encodeString() else { return }
        try? await client.send(text: encoded)
    }

    // MARK: - Shared Resolution Helpers

    func resolveContext(_ contextId: String) async throws -> (targetId: String, frameId: String?) {
        let targets = await backend.listTargets()
        if targets.contains(where: { $0.id == contextId }) {
            return (contextId, nil)
        }
        for target in targets {
            if let tree = try? await backend.frameTree(targetId: target.id),
                Self.containsFrame(tree, frameId: contextId)
            {
                return (target.id, contextId)
            }
        }
        throw AutomationError.targetNotFound(contextId)
    }

    func resolveTargetIDs(for contexts: [String]?) async throws -> [String] {
        if let contexts, !contexts.isEmpty {
            var ids: [String] = []
            for context in contexts {
                let (targetId, _) = try await resolveContext(context)
                if !ids.contains(targetId) {
                    ids.append(targetId)
                }
            }
            return ids
        }
        return await backend.listTargets().map(\.id)
    }

    static func containsFrame(_ frame: AutomationFrameInfo, frameId: String) -> Bool {
        if frame.id == frameId { return true }
        return frame.children.contains { containsFrame($0, frameId: frameId) }
    }

    static func subscriptionMatches(_ entries: Set<String>, method: String) -> Bool {
        if entries.contains(method) { return true }
        if let dotIndex = method.firstIndex(of: ".") {
            let module = String(method[..<dotIndex])
            if entries.contains(module) { return true }
        }
        return false
    }

    static func isValidEventName(_ name: String) -> Bool {
        if knownEventModules.contains(name) { return true }
        let parts = name.split(separator: ".", maxSplits: 1)
        guard parts.count == 2, !parts[1].isEmpty else { return false }
        return knownEventModules.contains(String(parts[0]))
    }

    static func boundingRect(from box: AutomationBoxModel) -> CGRect {
        let quad = box.border.count == 8 ? box.border : box.content
        guard quad.count == 8 else { return .zero }
        let xs = [quad[0], quad[2], quad[4], quad[6]]
        let ys = [quad[1], quad[3], quad[5], quad[7]]
        let minX = xs.min() ?? 0
        let maxX = xs.max() ?? 0
        let minY = ys.min() ?? 0
        let maxY = ys.max() ?? 0
        return CGRect(x: minX, y: minY, width: max(0, maxX - minX), height: max(0, maxY - minY))
    }

    static func originFromURL(_ urlString: String) -> String {
        guard let components = URLComponents(string: urlString),
            let scheme = components.scheme,
            let host = components.host
        else {
            return "null"
        }
        if let port = components.port {
            return "\(scheme)://\(host):\(port)"
        }
        return "\(scheme)://\(host)"
    }

    static func timestampMilliseconds(_ value: Double) -> Int {
        if value > 100_000_000_000 {
            return Int(value.rounded())
        }
        return Int((value * 1000.0).rounded())
    }

    static func currentTimestampMilliseconds() -> Int {
        Int((Date().timeIntervalSince1970 * 1000.0).rounded())
    }

    static func mapConsoleLevel(_ level: String) -> String {
        switch level.lowercased() {
        case "warning", "warn": "warn"
        case "error", "assert": "error"
        case "debug", "trace": "debug"
        default: "info"
        }
    }

    static func serializeHeaders(_ headers: [String: String]) -> JSONValue {
        let items: [JSONValue] = headers.keys.sorted().compactMap { name in
            guard let value = headers[name] else { return nil }
            return [
                "name": .string(name),
                "value": ["type": "string", "value": .string(value)],
            ]
        }
        return .array(items)
    }

    static func serializeNetworkRequest(_ record: AutomationNetworkRecord) -> JSONValue {
        [
            "request": .string(record.requestId),
            "url": .string(record.url),
            "method": .string(record.method),
            "bodySize": .null,
            "headersSize": 0,
            "headers": serializeHeaders(record.requestHeaders),
            "cookies": .array([]),
            "destination": "",
            "initiatorType": .string(record.resourceType),
            "timings": [
                "timeOrigin": 0,
                "requestTime": 0,
                "redirectStart": 0,
                "redirectEnd": 0,
                "fetchStart": 0,
                "dnsStart": 0,
                "dnsEnd": 0,
                "connectStart": 0,
                "connectEnd": 0,
                "tlsStart": 0,
                "requestStart": 0,
                "responseStart": 0,
                "responseEnd": 0,
            ],
        ]
    }

    static func serializeNetworkResponse(
        _ record: AutomationNetworkRecord,
        bytesReceived: Int
    ) -> JSONValue {
        [
            "url": .string(record.url),
            "protocol": "http/1.1",
            "status": .int(record.status ?? 0),
            "statusText": .string(record.statusText ?? ""),
            "fromCache": false,
            "headers": serializeHeaders(record.responseHeaders),
            "mimeType": .string(record.mimeType ?? ""),
            "bytesReceived": .int(bytesReceived),
            "headersSize": 0,
            "bodySize": .int(bytesReceived),
            "content": ["size": .int(bytesReceived)],
        ]
    }

    static func requireString(_ params: [String: JSONValue], key: String) throws -> String {
        guard let value = params[key]?.stringValue else {
            throw AutomationError.invalidParams("Missing or invalid string parameter '\(key)'")
        }
        return value
    }

    static func requireInt(_ params: [String: JSONValue], key: String) throws -> Int {
        guard let value = params[key]?.intValue else {
            throw AutomationError.invalidParams("Missing or invalid integer parameter '\(key)'")
        }
        return value
    }

    static func optionalStringArray(_ params: [String: JSONValue], key: String) throws -> [String]? {
        guard let raw = params[key], !raw.isNull else { return nil }
        guard let array = raw.arrayValue else {
            throw AutomationError.invalidParams("Parameter '\(key)' must be an array of strings")
        }
        var result: [String] = []
        result.reserveCapacity(array.count)
        for item in array {
            guard let string = item.stringValue else {
                throw AutomationError.invalidParams("Parameter '\(key)' must contain only strings")
            }
            result.append(string)
        }
        return result
    }
}
