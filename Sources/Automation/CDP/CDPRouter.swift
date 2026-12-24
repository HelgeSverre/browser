import Foundation

/// Domains with explicit enable/disable state tracked per connection or flat session.
enum CDPDomain: Hashable, Sendable {
    case page
    case runtime
    case dom
    case accessibility
    case network
    case log
}

/// Per-command execution context passed into domain handlers.
struct CDPCommandContext: Sendable {
    let clientId: UUID
    let client: any WebSocketClient
    let sessionId: String?

    var owner: AutomationOverrideClients.Owner { .init(client: clientId, session: sessionId) }
}

/// Chrome DevTools Protocol (CDP 1.3) router implementing `AutomationProtocolRouter`.
///
/// Supports both browser-level WebSocket connections (`/devtools/browser/...`) with flat
/// session multiplexing (`Target.attachToTarget(flatten: true)` / `Target.setAutoAttach`)
/// and direct page-level connections (`/devtools/page/<targetId>`).
public actor CDPRouter: AutomationProtocolRouter {
    struct SessionState {
        let sessionId: String
        let targetId: String
        let flatten: Bool
        var enabledDomains: Set<CDPDomain> = []
        var lifecycleEventsEnabled: Bool = false
        var discoverTargets: Bool = false
        var autoAttach: Bool = false
        var autoAttachFlatten: Bool = false
        var downloadEventsEnabled: Bool = false
    }

    struct ClientConnection {
        let client: any WebSocketClient
        let directTargetId: String?
        var enabledDomains: Set<CDPDomain> = []
        var lifecycleEventsEnabled: Bool = false
        var discoverTargets: Bool = false
        var autoAttach: Bool = false
        var autoAttachFlatten: Bool = false
        var downloadEventsEnabled: Bool = false
        var sessions: [String: SessionState] = [:]
    }

    let backend: any AutomationBackend
    let permissionClients: AutomationPermissionClients
    let downloadClients: AutomationDownloadClients
    let overrideClients: AutomationOverrideClients

    var connections: [UUID: ClientConnection] = [:]
    var defaultContextIds: [String: Int] = [:]
    /// The frame of each execution context, for each page. The IDs are unique in the whole browser.
    var contextFrames: [String: [Int: String]] = [:]
    /// The ID that clients see for each execution context of a page. Every page counts its own from 1.
    private var contextIds: [String: [Int: Int]] = [:]
    var targetWindowIds: [String: Int] = [:]
    var windowTargets: [Int: String] = [:]

    private var nextSessionNumber: Int = 0
    private var nextContextId: Int = 1
    private var nextExceptionId: Int = 1
    private var nextWindowId: Int = 1

    private var isStartingEventLoop: Bool = false
    private var eventTask: Task<Void, Never>?
    private var deferringNavCount: [String: Int] = [:]
    private var deferredNavEvents: [String: [Delivery]] = [:]

    public init(backend: any AutomationBackend) {
        self.backend = backend
        permissionClients = AutomationPermissionClients(backend)
        downloadClients = AutomationDownloadClients(backend)
        overrideClients = AutomationOverrideClients(backend)
    }

    deinit {
        eventTask?.cancel()
    }

    // MARK: - AutomationProtocolRouter

    public nonisolated func accepts(webSocketPath path: String) -> Bool {
        let cleanPath = Self.stripQuery(from: path)
        if cleanPath == "/devtools/browser" || cleanPath.hasPrefix("/devtools/browser/") {
            return true
        }
        return Self.pageTargetId(from: cleanPath) != nil
    }

    public func clientConnected(_ client: any WebSocketClient) async {
        registerClientIfNeeded(client)
        await ensureEventLoopStarted()
    }

    public func clientDisconnected(_ clientID: UUID) async {
        connections.removeValue(forKey: clientID)
        if connections.isEmpty {
            // A page asks clients to answer its dialogs only while someone listens.
            eventTask?.cancel()
            eventTask = nil
        }
        await permissionClients.release(clientID)
        await downloadClients.release(clientID)
        await overrideClients.release(clientID)
    }

    public func client(_ client: any WebSocketClient, didReceiveText text: String) async {
        // The server cancels the commands of a client before it reports the disconnection.
        guard !Task.isCancelled else { return }
        registerClientIfNeeded(client)
        await ensureEventLoopStarted()

        let decoded: JSONValue
        do {
            decoded = try JSONValue.decode(text)
        } catch {
            await sendError(
                to: client,
                id: nil,
                sessionId: nil,
                code: -32700,
                message: "Parse error: \(error.localizedDescription)"
            )
            return
        }

        guard let message = decoded.objectValue else {
            await sendError(
                to: client,
                id: nil,
                sessionId: nil,
                code: -32600,
                message: "Invalid Request: expected JSON object"
            )
            return
        }

        guard let id = message["id"]?.intValue else {
            await sendError(
                to: client,
                id: nil,
                sessionId: nil,
                code: -32600,
                message: "Invalid Request: missing integer 'id'"
            )
            return
        }

        let sessionId: String?
        if let rawSession = message["sessionId"], !rawSession.isNull {
            guard let sid = rawSession.stringValue else {
                await sendError(
                    to: client,
                    id: id,
                    sessionId: nil,
                    code: -32602,
                    message: "Invalid parameter 'sessionId': expected string"
                )
                return
            }
            sessionId = sid
        } else {
            sessionId = nil
        }

        guard let method = message["method"]?.stringValue else {
            await sendError(
                to: client,
                id: id,
                sessionId: sessionId,
                code: -32600,
                message: "Invalid Request: missing string 'method'"
            )
            return
        }

        let paramsDict: [String: JSONValue]
        if let rawParams = message["params"], !rawParams.isNull {
            guard let object = rawParams.objectValue else {
                await sendError(
                    to: client,
                    id: id,
                    sessionId: sessionId,
                    code: -32602,
                    message: "Invalid params: expected JSON object"
                )
                return
            }
            paramsDict = object
        } else {
            paramsDict = [:]
        }

        if let sessionId, connections[client.id]?.sessions[sessionId] == nil {
            await sendError(
                to: client,
                id: id,
                sessionId: sessionId,
                code: -32001,
                message: "Session with given id not found: \(sessionId)"
            )
            return
        }

        let context = CDPCommandContext(clientId: client.id, client: client, sessionId: sessionId)
        let deferredTargetId: String? =
            if method == "Page.navigate" || method == "Page.reload"
                || method == "Page.navigateToHistoryEntry"
            {
                try? await resolveTargetId(for: context)
            } else {
                nil
            }
        if let deferredTargetId {
            deferringNavCount[deferredTargetId, default: 0] += 1
        }

        do {
            let result = try await dispatch(
                method: method,
                params: CDPParams(paramsDict),
                context: context
            )
            await sendResult(to: client, id: id, sessionId: sessionId, result: result)
        } catch let error as CDPError {
            await sendError(
                to: client,
                id: id,
                sessionId: sessionId,
                code: error.code,
                message: error.message
            )
        } catch let error as AutomationError {
            await sendError(
                to: client,
                id: id,
                sessionId: sessionId,
                code: error.cdpCode,
                message: error.message
            )
        } catch {
            await sendError(
                to: client,
                id: id,
                sessionId: sessionId,
                code: -32000,
                message: error.localizedDescription
            )
        }

        if let deferredTargetId {
            if deferringNavCount[deferredTargetId] == 1, deferredNavEvents[deferredTargetId] == nil {
                deferringNavCount[deferredTargetId] = nil
            } else {
                // Deliver post-navigation lifecycle events in a separate turn after the
                // Page.navigate/reload response has been written, matching Chromium's wire
                // timing so clients subscribing to Page.loadEventFired right after awaiting
                // Page.navigate never miss the event.
                Task {
                    try? await Task.sleep(for: .milliseconds(15))
                    await self.finishDeferring(deferredTargetId)
                }
            }
        }
    }

    // MARK: - Dispatch

    private func dispatch(
        method: String,
        params: CDPParams,
        context: CDPCommandContext
    ) async throws -> JSONValue {
        let parts = method.split(separator: ".", maxSplits: 1)
        guard parts.count == 2 else {
            throw CDPError.methodNotFound(method)
        }
        let domain = String(parts[0])
        let command = String(parts[1])

        switch domain {
        case "Browser":
            return try await handleBrowserCommand(command, params: params, context: context)
        case "Target":
            return try await handleTargetCommand(command, params: params, context: context)
        case "Page":
            return try await handlePageCommand(command, params: params, context: context)
        case "Emulation":
            return try await handleEmulationCommand(command, params: params, context: context)
        case "Runtime":
            return try await handleRuntimeCommand(command, params: params, context: context)
        case "DOM":
            return try await handleDOMCommand(command, params: params, context: context)
        case "Accessibility":
            return try await handleAccessibilityCommand(command, params: params, context: context)
        case "Input":
            return try await handleInputCommand(command, params: params, context: context)
        case "Network":
            return try await handleNetworkCommand(command, params: params, context: context)
        case "Storage":
            return try await handleStorageCommand(command, params: params, context: context)
        case "Log":
            return try await handleLogCommand(command, params: params, context: context)
        default:
            if let stub = handleCompatibilityStub(domain: domain, command: command) {
                return stub
            }
            throw CDPError.methodNotFound(method)
        }
    }

    // MARK: - Path Parsing

    nonisolated static func stripQuery(from path: String) -> String {
        if let index = path.firstIndex(of: "?") {
            return String(path[..<index])
        }
        return path
    }

    nonisolated static func pageTargetId(from path: String) -> String? {
        let clean = stripQuery(from: path)
        let prefix = "/devtools/page/"
        guard clean.hasPrefix(prefix) else { return nil }
        let remainder = String(clean.dropFirst(prefix.count))
        guard !remainder.isEmpty, !remainder.contains("/") else { return nil }
        return remainder
    }

    // MARK: - Connection & Session Helpers

    private func registerClientIfNeeded(_ client: any WebSocketClient) {
        guard connections[client.id] == nil else { return }
        let directTargetId = Self.pageTargetId(from: client.path)
        connections[client.id] = ClientConnection(
            client: client,
            directTargetId: directTargetId
        )
    }

    private func ensureEventLoopStarted() async {
        guard eventTask == nil, !isStartingEventLoop else { return }
        isStartingEventLoop = true
        let stream = await backend.events()
        isStartingEventLoop = false
        guard eventTask == nil, !connections.isEmpty else { return }
        eventTask = Task { [weak self] in
            for await event in stream {
                guard let self else { break }
                await self.handleBackendEvent(event)
            }
        }
    }

    func allocateSessionId() -> String {
        nextSessionNumber += 1
        return "cdp-session-\(nextSessionNumber)"
    }

    func allocateContextId() -> Int {
        let id = nextContextId
        nextContextId += 1
        return id
    }

    func defaultContextId(for targetId: String) -> Int {
        if let existing = defaultContextIds[targetId] {
            return existing
        }
        let id = allocateContextId()
        defaultContextIds[targetId] = id
        return id
    }

    func allocateExceptionId() -> Int {
        let id = nextExceptionId
        nextExceptionId += 1
        return id
    }

    func windowId(for targetId: String) -> Int {
        if let existing = targetWindowIds[targetId] {
            return existing
        }
        let id = nextWindowId
        nextWindowId += 1
        targetWindowIds[targetId] = id
        windowTargets[id] = targetId
        return id
    }

    func targetId(forWindowId windowId: Int) async throws -> String {
        if let targetId = windowTargets[windowId] {
            return targetId
        }
        throw AutomationError.targetNotFound("window-\(windowId)")
    }

    func isTargetAttached(_ targetId: String, on clientId: UUID? = nil) -> Bool {
        if let clientId, let connection = connections[clientId] {
            if connection.directTargetId == targetId { return true }
            return connection.sessions.values.contains { $0.targetId == targetId }
        }
        return connections.values.contains { connection in
            connection.directTargetId == targetId
                || connection.sessions.values.contains { $0.targetId == targetId }
        }
    }

    func attachSession(
        clientId: UUID,
        targetId: String,
        flatten: Bool
    ) -> SessionState {
        let sessionId = allocateSessionId()
        let state = SessionState(sessionId: sessionId, targetId: targetId, flatten: flatten)
        connections[clientId]?.sessions[sessionId] = state
        return state
    }

    func resolveTargetId(for context: CDPCommandContext) async throws -> String {
        if let sessionId = context.sessionId {
            guard let session = connections[context.clientId]?.sessions[sessionId] else {
                throw CDPError.sessionNotFound(sessionId)
            }
            return session.targetId
        }
        if let directTargetId = connections[context.clientId]?.directTargetId {
            return directTargetId
        }
        let targets = await backend.listTargets()
        if let active = targets.first {
            return active.id
        }
        throw AutomationError.targetNotFound("default")
    }

    func resolveOptionalTargetId(for context: CDPCommandContext) throws -> String? {
        if let sessionId = context.sessionId {
            guard let session = connections[context.clientId]?.sessions[sessionId] else {
                throw CDPError.sessionNotFound(sessionId)
            }
            return session.targetId
        }
        return connections[context.clientId]?.directTargetId
    }

    func setDomainEnabled(_ domain: CDPDomain, enabled: Bool, for context: CDPCommandContext) {
        if let sessionId = context.sessionId {
            if enabled {
                connections[context.clientId]?.sessions[sessionId]?.enabledDomains.insert(domain)
            } else {
                connections[context.clientId]?.sessions[sessionId]?.enabledDomains.remove(domain)
            }
        } else {
            if enabled {
                connections[context.clientId]?.enabledDomains.insert(domain)
            } else {
                connections[context.clientId]?.enabledDomains.remove(domain)
            }
        }
    }

    func isDomainEnabled(_ domain: CDPDomain, for context: CDPCommandContext) -> Bool {
        if let sessionId = context.sessionId {
            return connections[context.clientId]?.sessions[sessionId]?.enabledDomains.contains(
                domain
            ) ?? false
        }
        return connections[context.clientId]?.enabledDomains.contains(domain) ?? false
    }

    func setLifecycleEventsEnabled(_ enabled: Bool, for context: CDPCommandContext) {
        if let sessionId = context.sessionId {
            connections[context.clientId]?.sessions[sessionId]?.lifecycleEventsEnabled = enabled
        } else {
            connections[context.clientId]?.lifecycleEventsEnabled = enabled
        }
    }

    // MARK: - Wire Sending

    func sendResult(
        to client: any WebSocketClient,
        id: Int,
        sessionId: String?,
        result: JSONValue
    ) async {
        var payload: [String: JSONValue] = [
            "id": .int(id),
            "result": result,
        ]
        if let sessionId {
            payload["sessionId"] = .string(sessionId)
        }
        await sendJSON(.object(payload), to: client)
    }

    func sendError(
        to client: any WebSocketClient,
        id: Int?,
        sessionId: String?,
        code: Int,
        message: String
    ) async {
        var payload: [String: JSONValue] = [
            "id": id.map(JSONValue.int) ?? .null,
            "error": .object([
                "code": .int(code),
                "message": .string(message),
            ]),
        ]
        if let sessionId {
            payload["sessionId"] = .string(sessionId)
        }
        await sendJSON(.object(payload), to: client)
    }

    func sendEvent(
        to client: any WebSocketClient,
        method: String,
        params: JSONValue,
        sessionId: String? = nil
    ) async {
        var payload: [String: JSONValue] = [
            "method": .string(method),
            "params": params,
        ]
        if let sessionId {
            payload["sessionId"] = .string(sessionId)
        }
        await sendJSON(.object(payload), to: client)
    }

    private func sendJSON(_ value: JSONValue, to client: any WebSocketClient) async {
        guard let text = try? value.encodeString() else { return }
        try? await client.send(text: text)
    }

    // MARK: - Backend Event Fanout

    private func deferredNavigationTarget(for event: AutomationEvent) -> String? {
        switch event {
        case .frameNavigated(let targetId, _),
            .domContentLoaded(let targetId, _, _, _),
            .loadEventFired(let targetId, _, _, _),
            .lifecycleEvent(let targetId, _, _, _, _),
            .executionContextCreated(let targetId, _, _, _, _),
            .executionContextDestroyed(let targetId, _),
            .consoleMessage(let targetId, _),
            .exceptionThrown(let targetId, _, _):
            return targetId
        default:
            return nil
        }
    }

    /// Delivers the events that a navigation held back, unless another navigation of the page runs.
    /// Events that arrive meanwhile wait behind them.
    private func finishDeferring(_ targetId: String) async {
        while deferringNavCount[targetId] == 1, let next = deferredNavEvents[targetId]?.first {
            deferredNavEvents[targetId]?.removeFirst()
            await deliver(next)
        }
        let remaining = (deferringNavCount[targetId] ?? 1) - 1
        deferringNavCount[targetId] = remaining > 0 ? remaining : nil
        if remaining <= 0 { deferredNavEvents[targetId] = nil }
    }

    /// An event, with the changes to the execution contexts that belong to it. The router knows them at
    /// once, also while a navigation holds the event back, so a command cannot mix up two documents.
    struct Delivery {
        let event: AutomationEvent
        /// The context of the page when the event arrived.
        var contextId = 0
        var destroyed: [Int] = []
        var created: [(id: Int, name: String)] = []
    }

    private func handleBackendEvent(_ event: AutomationEvent) async {
        var worlds: [String] = []
        if case .executionContextCreated(let targetId, _, _, _, "") = event {
            worlds = await overrideClients.worlds(of: targetId)
        }
        let delivery = track(event, worlds: worlds)
        if let targetId = deferredNavigationTarget(for: event),
            (deferringNavCount[targetId] ?? 0) > 0
        {
            deferredNavEvents[targetId, default: []].append(delivery)
            return
        }
        await deliver(delivery)
    }

    private func track(_ event: AutomationEvent, worlds: [String]) -> Delivery {
        var delivery = Delivery(event: event)
        switch event {
        case .executionContextCreated(let targetId, let backendId, let frameId, _, let name):
            if name.isEmpty {
                // The frame has a new document, and a new page has new frames.
                let stale = contextFrames[targetId, default: [:]].filter {
                    frameId == targetId || $0.value == frameId
                }
                delivery.destroyed = stale.keys.sorted()
                for id in delivery.destroyed { forgetContext(id, in: targetId) }
            }
            for (index, name) in ([name] + worlds).enumerated() {
                let id = allocateContextId()
                contextFrames[targetId, default: [:]][id] = frameId
                delivery.created.append((id, name))
                guard index == 0 else { continue }
                contextIds[targetId, default: [:]][backendId] = id
                if name.isEmpty, frameId == targetId { defaultContextIds[targetId] = id }
            }
        case .executionContextDestroyed(let targetId, let backendId):
            // A document that was there before the client has no event that names its context.
            let known = contextIds[targetId, default: [:]]
            if let id = known[backendId] ?? (known.isEmpty ? defaultContextIds[targetId] : nil),
                contextFrames[targetId]?[id] != nil
            {
                delivery.destroyed = [id]
                forgetContext(id, in: targetId)
            }
        case .consoleMessage(let targetId, _), .exceptionThrown(let targetId, _, _):
            delivery.contextId = defaultContextId(for: targetId)
        default: break
        }
        return delivery
    }

    private func forgetContext(_ id: Int, in targetId: String) {
        contextFrames[targetId]?[id] = nil
        if let backendId = contextIds[targetId]?.first(where: { $0.value == id })?.key {
            contextIds[targetId]?[backendId] = nil
        }
        if defaultContextIds[targetId] == id { defaultContextIds[targetId] = nil }
    }

    private func deliver(_ delivery: Delivery) async {
        switch delivery.event {
        case .targetCreated(let info):
            await fanOutTargetCreated(info)

        case .targetDestroyed(let targetId):
            await fanOutTargetDestroyed(targetId)

        case .targetInfoChanged(let info):
            for connection in connections.values {
                let targetJSON = CDPSerializer.targetInfo(
                    info,
                    attached: isTargetAttached(info.id, on: connection.client.id)
                )
                if connection.discoverTargets {
                    await sendEvent(
                        to: connection.client,
                        method: "Target.targetInfoChanged",
                        params: .object(["targetInfo": targetJSON])
                    )
                }
                for session in connection.sessions.values where session.discoverTargets {
                    await sendEvent(
                        to: connection.client,
                        method: "Target.targetInfoChanged",
                        params: .object(["targetInfo": targetJSON]),
                        sessionId: session.sessionId
                    )
                }
            }

        case .navigationStarted(let targetId, let frameId, _, _):
            await fanOutTargetEvent(
                targetId: targetId,
                domain: .page,
                method: "Page.frameStartedLoading",
                params: .object(["frameId": .string(frameId)])
            )

        case .frameNavigated(let targetId, let frame):
            await fanOutTargetEvent(
                targetId: targetId,
                domain: .page,
                method: "Page.frameNavigated",
                params: .object(["frame": CDPSerializer.frame(frame)])
            )

        case .domContentLoaded(let targetId, _, _, let timestamp):
            await fanOutTargetEvent(
                targetId: targetId,
                domain: .page,
                method: "Page.domContentEventFired",
                params: .object(["timestamp": .double(timestamp)])
            )

        case .loadEventFired(let targetId, let frameId, _, let timestamp):
            await fanOutTargetEvent(
                targetId: targetId,
                domain: .page,
                method: "Page.loadEventFired",
                params: .object(["timestamp": .double(timestamp)])
            )
            await fanOutTargetEvent(
                targetId: targetId,
                domain: .page,
                method: "Page.frameStoppedLoading",
                params: .object(["frameId": .string(frameId)])
            )

        case .lifecycleEvent(let targetId, let frameId, let loaderId, let name, let timestamp):
            if name == "DOMContentLoaded" {
                await fanOutTargetEvent(
                    targetId: targetId,
                    domain: .page,
                    requiresLifecycle: true,
                    method: "Page.lifecycleEvent",
                    params: .object([
                        "frameId": .string(frameId),
                        "loaderId": .string(loaderId),
                        "name": .string("init"),
                        "timestamp": .double(timestamp),
                    ])
                )
            }
            await fanOutTargetEvent(
                targetId: targetId,
                domain: .page,
                requiresLifecycle: true,
                method: "Page.lifecycleEvent",
                params: .object([
                    "frameId": .string(frameId),
                    "loaderId": .string(loaderId),
                    "name": .string(name),
                    "timestamp": .double(timestamp),
                ])
            )
            if name == "load" {
                await fanOutTargetEvent(
                    targetId: targetId,
                    domain: .page,
                    requiresLifecycle: true,
                    method: "Page.lifecycleEvent",
                    params: .object([
                        "frameId": .string(frameId),
                        "loaderId": .string(loaderId),
                        "name": .string("networkIdle"),
                        "timestamp": .double(timestamp),
                    ])
                )
            }

        case .executionContextCreated(let targetId, _, let frameId, let origin, _):
            for id in delivery.destroyed { await announceContextDestroyed(id, in: targetId) }
            for (id, name) in delivery.created {
                await announceContext(id, in: targetId, frameId: frameId, origin: origin, name: name)
            }

        case .executionContextDestroyed(let targetId, _):
            for id in delivery.destroyed { await announceContextDestroyed(id, in: targetId) }

        case .consoleMessage(let targetId, let message):
            let args: [JSONValue]
            if message.args.isEmpty {
                args = [
                    CDPSerializer.remoteObject(
                        AutomationRemoteObject(
                            type: "string",
                            value: .string(message.text),
                            description: message.text
                        )
                    )
                ]
            } else {
                args = message.args.map(CDPSerializer.remoteObject)
            }
            var consoleParams: [String: JSONValue] = [
                "type": .string(CDPSerializer.consoleAPIType(for: message.level)),
                "args": .array(args),
                "executionContextId": .int(delivery.contextId),
                "timestamp": .double(message.timestamp),
            ]
            if let url = message.url {
                consoleParams["stackTrace"] = .object([
                    "callFrames": .array([
                        .object([
                            "functionName": .string(""),
                            "scriptId": .string("0"),
                            "url": .string(url),
                            "lineNumber": .int(message.line),
                            "columnNumber": .int(message.column),
                        ])
                    ])
                ])
            }
            await fanOutTargetEvent(
                targetId: targetId,
                domain: .runtime,
                method: "Runtime.consoleAPICalled",
                params: .object(consoleParams)
            )

            var logEntry: [String: JSONValue] = [
                "source": .string(CDPSerializer.logEntrySource(for: message.source)),
                "level": .string(CDPSerializer.logEntryLevel(for: message.level)),
                "text": .string(message.text),
                "timestamp": .double(message.timestamp),
            ]
            if let url = message.url {
                logEntry["url"] = .string(url)
                logEntry["lineNumber"] = .int(message.line)
            }
            await fanOutTargetEvent(
                targetId: targetId,
                domain: .log,
                method: "Log.entryAdded",
                params: .object(["entry": .object(logEntry)])
            )

        case .exceptionThrown(let targetId, let timestamp, let details):
            let detailsJSON = CDPSerializer.exceptionDetails(
                details,
                exceptionId: allocateExceptionId(),
                executionContextId: delivery.contextId
            )
            await fanOutTargetEvent(
                targetId: targetId,
                domain: .runtime,
                method: "Runtime.exceptionThrown",
                params: .object([
                    "timestamp": .double(timestamp),
                    "exceptionDetails": detailsJSON,
                ])
            )

        case .networkRequestWillBeSent(let targetId, let record):
            await fanOutTargetEvent(
                targetId: targetId,
                domain: .network,
                method: "Network.requestWillBeSent",
                params: .object([
                    "requestId": .string(record.requestId),
                    "loaderId": .string("loader-\(record.frameId)"),
                    "documentURL": .string(record.url),
                    "request": CDPSerializer.networkRequest(record),
                    "timestamp": .double(record.timestamp),
                    "wallTime": .double(record.timestamp),
                    "initiator": .object(["type": .string("other")]),
                    "type": .string(record.resourceType),
                    "frameId": .string(record.frameId),
                ])
            )

        case .networkResponseReceived(let targetId, let record):
            await fanOutTargetEvent(
                targetId: targetId,
                domain: .network,
                method: "Network.responseReceived",
                params: .object([
                    "requestId": .string(record.requestId),
                    "loaderId": .string("loader-\(record.frameId)"),
                    "timestamp": .double(record.timestamp),
                    "type": .string(record.resourceType),
                    "response": CDPSerializer.networkResponse(record),
                    "frameId": .string(record.frameId),
                ])
            )

        case .networkLoadingFinished(let targetId, let requestId, let timestamp, let encodedDataLength):
            await fanOutTargetEvent(
                targetId: targetId,
                domain: .network,
                method: "Network.loadingFinished",
                params: .object([
                    "requestId": .string(requestId),
                    "timestamp": .double(timestamp),
                    "encodedDataLength": .int(encodedDataLength),
                ])
            )

        case .networkLoadingFailed(let targetId, let requestId, let timestamp, let errorText):
            await fanOutTargetEvent(
                targetId: targetId,
                domain: .network,
                method: "Network.loadingFailed",
                params: .object([
                    "requestId": .string(requestId),
                    "timestamp": .double(timestamp),
                    "type": .string("Other"),
                    "errorText": .string(errorText),
                ])
            )

        case .dialogOpening(let targetId, let dialog):
            await fanOutTargetEvent(
                targetId: targetId,
                domain: .page,
                method: "Page.javascriptDialogOpening",
                params: .object([
                    "url": .string(dialog.url),
                    "message": .string(dialog.message),
                    "type": .string(dialog.kind.rawValue),
                    "hasBrowserHandler": .bool(true),
                    "defaultPrompt": .string(dialog.defaultPrompt),
                ])
            )

        case .dialogClosed(let targetId, let accepted, let userInput):
            await fanOutTargetEvent(
                targetId: targetId,
                domain: .page,
                method: "Page.javascriptDialogClosed",
                params: .object([
                    "result": .bool(accepted),
                    "userInput": .string(userInput ?? ""),
                ])
            )

        case .downloadStarted(_, let frameId, _, let id, let url, let filename):
            await fanOutDownloadEvent(
                "Browser.downloadWillBegin",
                params: .object([
                    "frameId": .string(frameId),
                    "guid": .string(id),
                    "url": .string(url),
                    "suggestedFilename": .string(filename),
                ])
            )

        case .downloadChanged(let download):
            var params: [String: JSONValue] = [
                "guid": .string(download.id),
                "totalBytes": .int(Int(download.total ?? 0)),
                "receivedBytes": .int(Int(download.received)),
                "state": .string(download.state.rawValue),
            ]
            if let path = download.path { params["filePath"] = .string(path) }
            await fanOutDownloadEvent("Browser.downloadProgress", params: .object(params))
        }
    }

    private func fanOutDownloadEvent(_ method: String, params: JSONValue) async {
        for connection in Array(connections.values) {
            if connection.downloadEventsEnabled {
                await sendEvent(to: connection.client, method: method, params: params)
            }
            for session in connection.sessions.values where session.downloadEventsEnabled {
                await sendEvent(
                    to: connection.client,
                    method: method,
                    params: params,
                    sessionId: session.sessionId
                )
            }
        }
    }

    private func fanOutTargetCreated(_ info: AutomationTargetInfo) async {
        let clientIds = Array(connections.keys)
        for clientId in clientIds {
            guard let connection = connections[clientId] else { continue }

            if connection.discoverTargets {
                let targetJSON = CDPSerializer.targetInfo(
                    info,
                    attached: isTargetAttached(info.id, on: clientId)
                )
                await sendEvent(
                    to: connection.client,
                    method: "Target.targetCreated",
                    params: .object(["targetInfo": targetJSON])
                )
            }

            if connection.autoAttach,
                info.type != "browser",
                !connection.sessions.values.contains(where: { $0.targetId == info.id })
            {
                let session = attachSession(
                    clientId: clientId,
                    targetId: info.id,
                    flatten: connection.autoAttachFlatten
                )
                let attachedTargetJSON = CDPSerializer.targetInfo(info, attached: true)
                await sendEvent(
                    to: connection.client,
                    method: "Target.attachedToTarget",
                    params: .object([
                        "sessionId": .string(session.sessionId),
                        "targetInfo": attachedTargetJSON,
                        "waitingForDebugger": .bool(false),
                    ])
                )
            }

            guard let refreshed = connections[clientId] else { continue }
            for session in refreshed.sessions.values where session.discoverTargets {
                let targetJSON = CDPSerializer.targetInfo(
                    info,
                    attached: isTargetAttached(info.id, on: clientId)
                )
                await sendEvent(
                    to: refreshed.client,
                    method: "Target.targetCreated",
                    params: .object(["targetInfo": targetJSON]),
                    sessionId: session.sessionId
                )
            }
        }
    }

    private func announceContext(
        _ contextId: Int,
        in targetId: String,
        frameId: String,
        origin: String,
        name: String
    ) async {
        let description = CDPSerializer.executionContextDescription(
            id: contextId,
            targetId: targetId,
            frameId: frameId,
            origin: origin,
            name: name,
            isDefault: name.isEmpty
        )
        await fanOutTargetEvent(
            targetId: targetId,
            domain: .runtime,
            method: "Runtime.executionContextCreated",
            params: .object(["context": description])
        )
    }

    private func announceContextDestroyed(_ contextId: Int, in targetId: String) async {
        await fanOutTargetEvent(
            targetId: targetId,
            domain: .runtime,
            method: "Runtime.executionContextDestroyed",
            params: .object([
                "executionContextId": .int(contextId),
                "executionContextUniqueId": .string("\(targetId)-\(contextId)"),
            ])
        )
    }

    private func fanOutTargetDestroyed(_ targetId: String) async {
        defaultContextIds.removeValue(forKey: targetId)
        contextFrames[targetId] = nil
        contextIds[targetId] = nil
        if let windowId = targetWindowIds.removeValue(forKey: targetId) {
            windowTargets.removeValue(forKey: windowId)
        }

        let clientIds = Array(connections.keys)
        for clientId in clientIds {
            guard var connection = connections[clientId] else { continue }
            let detachedSessions = connection.sessions.values.filter { $0.targetId == targetId }
            // What was set through this page can still hold for others. Ending it waits for them.
            let endsClient = connection.directTargetId == targetId
            Task { [overrideClients] in
                for session in detachedSessions {
                    await overrideClients.release(clientId, session: session.sessionId)
                }
                if endsClient { await overrideClients.release(clientId) }
            }
            for session in detachedSessions {
                connection.sessions.removeValue(forKey: session.sessionId)
            }
            connections[clientId] = connection

            for session in detachedSessions {
                await sendEvent(
                    to: connection.client,
                    method: "Target.detachedFromTarget",
                    params: .object([
                        "sessionId": .string(session.sessionId),
                        "targetId": .string(targetId),
                    ])
                )
            }

            if connection.discoverTargets {
                await sendEvent(
                    to: connection.client,
                    method: "Target.targetDestroyed",
                    params: .object(["targetId": .string(targetId)])
                )
            }
        }
    }

    private func fanOutTargetEvent(
        targetId: String,
        domain: CDPDomain,
        requiresLifecycle: Bool = false,
        method: String,
        params: JSONValue
    ) async {
        let snapshot = Array(connections.values)
        for connection in snapshot {
            for session in connection.sessions.values where session.targetId == targetId {
                guard session.enabledDomains.contains(domain) else { continue }
                if requiresLifecycle && !session.lifecycleEventsEnabled { continue }
                await sendEvent(
                    to: connection.client,
                    method: method,
                    params: params,
                    sessionId: session.sessionId
                )
            }

            let matchesDirect = connection.directTargetId == targetId
            let matchesBrowserFallback =
                connection.directTargetId == nil && connection.sessions.isEmpty
            if matchesDirect || matchesBrowserFallback {
                guard connection.enabledDomains.contains(domain) else { continue }
                if requiresLifecycle && !connection.lifecycleEventsEnabled { continue }
                await sendEvent(
                    to: connection.client,
                    method: method,
                    params: params,
                    sessionId: nil
                )
            }
        }
    }
}
