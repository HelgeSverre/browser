import Foundation
import Network
import Synchronization

public enum AutomationServerError: Error, Sendable, Equatable {
    case nonLoopbackHost(String)
    case invalidPort(UInt16)
    case listenerFailed(String)
    case connectionFailed(String)
    case connectionClosed
    case cancelled
}

/// Zero-dependency localhost HTTP + RFC 6455 WebSocket server built on `Network.framework`.
/// Binds strictly to loopback (`127.0.0.1` or `::1`).
public actor AutomationServer {
    public let backend: any AutomationBackend
    public let routers: [any AutomationProtocolRouter]
    public let host: String
    public let browserId: String

    private let requestedPort: UInt16
    private let queue = DispatchQueue(label: "browser.automation.server", qos: .userInitiated)
    private var listener: NWListener?
    private var activeConnections: [UUID: ActiveConnection] = [:]

    public private(set) var actualPort: UInt16?

    public var webSocketDebuggerURL: String? {
        guard let actualPort else { return nil }
        return "ws://\(formattedAuthority(port: actualPort))/devtools/browser/\(browserId)"
    }

    public var bidiWebSocketURL: String? {
        guard let actualPort else { return nil }
        return "ws://\(formattedAuthority(port: actualPort))/session"
    }

    private struct ActiveConnection: Sendable {
        let connection: NWConnection
        let task: Task<Void, Never>
    }

    public init(
        backend: any AutomationBackend,
        routers: [any AutomationProtocolRouter] = [],
        host: String = "127.0.0.1",
        port: UInt16 = 0
    ) {
        self.backend = backend
        self.routers = routers
        self.host = host
        self.requestedPort = port
        self.browserId = UUID().uuidString.lowercased()
    }

    /// Creates a loopback server pre-wired with both the CDP (`/devtools/...`) and
    /// W3C WebDriver BiDi (`/session`) protocol routers against `backend`.
    public static func makeDefault(
        backend: any AutomationBackend,
        host: String = "127.0.0.1",
        port: UInt16 = 0
    ) -> AutomationServer {
        AutomationServer(
            backend: backend,
            routers: [CDPRouter(backend: backend), BiDiRouter(backend: backend)],
            host: host,
            port: port
        )
    }

    /// Starts the loopback listener and returns the bound port (useful when `port == 0`).
    public func start() async throws -> UInt16 {
        if let actualPort {
            return actualPort
        }

        let bindHost: NWEndpoint.Host
        switch host {
        case "127.0.0.1", "localhost":
            bindHost = NWEndpoint.Host("127.0.0.1")
        case "::1":
            bindHost = NWEndpoint.Host("::1")
        default:
            throw AutomationServerError.nonLoopbackHost(host)
        }

        let nwPort: NWEndpoint.Port
        if requestedPort == 0 {
            nwPort = .any
        } else if let explicitPort = NWEndpoint.Port(rawValue: requestedPort) {
            nwPort = explicitPort
        } else {
            throw AutomationServerError.invalidPort(requestedPort)
        }

        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: bindHost, port: nwPort)

        let listener = try NWListener(using: parameters)
        self.listener = listener

        listener.newConnectionHandler = { [weak self] connection in
            guard let self else {
                connection.cancel()
                return
            }
            Task {
                await self.acceptConnection(connection)
            }
        }

        let boundPort: UInt16
        do {
            boundPort = try await startListenerAndWaitReady(listener, queue: queue)
        } catch {
            listener.cancel()
            self.listener = nil
            throw error
        }

        self.actualPort = boundPort
        return boundPort
    }

    /// Cancels the listener and closes all active client connections, awaiting teardown.
    public func stop() async {
        let currentListener = listener
        listener = nil
        actualPort = nil
        currentListener?.cancel()

        let entries = Array(activeConnections.values)
        activeConnections.removeAll()
        for entry in entries {
            entry.connection.cancel()
            entry.task.cancel()
        }
        for entry in entries {
            await entry.task.value
        }
    }

    private func formattedAuthority(port: UInt16) -> String {
        let displayHost = host.contains(":") ? "[\(host)]" : host
        return "\(displayHost):\(port)"
    }

    private func acceptConnection(_ connection: NWConnection) {
        guard let port = actualPort else {
            connection.cancel()
            return
        }

        let connectionID = UUID()
        let discovery = HTTPDiscovery(
            backend: backend,
            browserId: browserId,
            host: host,
            port: port
        )
        let routers = self.routers
        let queue = self.queue

        let task = Task { [weak self] in
            await Self.handleConnection(
                connection,
                queue: queue,
                discovery: discovery,
                routers: routers
            )
            await self?.removeConnection(connectionID)
        }

        activeConnections[connectionID] = ActiveConnection(connection: connection, task: task)
    }

    private func removeConnection(_ id: UUID) {
        activeConnections.removeValue(forKey: id)
    }

    private static func handleConnection(
        _ connection: NWConnection,
        queue: DispatchQueue,
        discovery: HTTPDiscovery,
        routers: [any AutomationProtocolRouter]
    ) async {
        do {
            try await waitUntilReady(connection, queue: queue)
        } catch {
            connection.cancel()
            return
        }

        var buffer = Data()
        var parsedRequest: AutomationHTTPRequest?
        var consumedBytes = 0

        while parsedRequest == nil {
            if Task.isCancelled {
                connection.cancel()
                return
            }

            switch HTTPWireCodec.parseRequest(buffer) {
            case .complete(let request, let bytesConsumed):
                parsedRequest = request
                consumedBytes = bytesConsumed
            case .invalid(let message):
                let response = AutomationHTTPResponse.text(
                    message,
                    status: 400,
                    reason: "Bad Request"
                )
                try? await sendData(
                    connection,
                    data: HTTPWireCodec.serializeResponse(response),
                    context: .finalMessage
                )
                connection.cancel()
                return
            case .incomplete:
                guard let chunk = await receiveChunk(connection) else {
                    connection.cancel()
                    return
                }
                if !chunk.isEmpty {
                    buffer.append(chunk)
                }
            }
        }

        guard let request = parsedRequest else {
            connection.cancel()
            return
        }

        if isWebSocketUpgrade(request), let clientKey = request.header("Sec-WebSocket-Key") {
            let leftover =
                consumedBytes < buffer.count
                ? Data(buffer[buffer.index(buffer.startIndex, offsetBy: consumedBytes)...])
                : Data()
            await handleWebSocketUpgrade(
                connection,
                request: request,
                clientKey: clientKey,
                initialBytes: leftover,
                routers: routers
            )
        } else {
            let response = await discovery.handle(request)
            try? await sendData(
                connection,
                data: HTTPWireCodec.serializeResponse(response),
                context: .finalMessage
            )
            connection.cancel()
        }
    }

    private static func isWebSocketUpgrade(_ request: AutomationHTTPRequest) -> Bool {
        guard request.method == "GET" else { return false }
        guard let upgrade = request.header("Upgrade"),
            upgrade.trimmingCharacters(in: .whitespaces).lowercased() == "websocket"
        else {
            return false
        }
        guard let connectionHeader = request.header("Connection") else {
            return false
        }
        let tokens = connectionHeader.lowercased()
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
        return tokens.contains("upgrade")
    }

    private static func handleWebSocketUpgrade(
        _ connection: NWConnection,
        request: AutomationHTTPRequest,
        clientKey: String,
        initialBytes: Data,
        routers: [any AutomationProtocolRouter]
    ) async {
        guard let router = routers.first(where: { $0.accepts(webSocketPath: request.path) }) else {
            let response = AutomationHTTPResponse.notFound("No WebSocket handler for \(request.path)")
            try? await sendData(
                connection,
                data: HTTPWireCodec.serializeResponse(response),
                context: .finalMessage
            )
            connection.cancel()
            return
        }

        let acceptKey = WebSocketCodec.acceptKey(for: clientKey)
        let handshake = WebSocketCodec.encodeHandshakeResponse(acceptKey: acceptKey)
        do {
            try await sendData(connection, data: handshake)
        } catch {
            connection.cancel()
            return
        }

        let client = NWWebSocketClient(path: request.path, connection: connection)
        await router.clientConnected(client)

        let inFlight = CommandTaskTracker()
        var decoder = WebSocketDecoder(requireMasked: true)
        var shouldContinue = true

        if !initialBytes.isEmpty {
            decoder.append(initialBytes)
            shouldContinue = await processDecodedMessages(
                decoder: &decoder,
                client: client,
                router: router,
                inFlight: inFlight
            )
        }

        while shouldContinue && !Task.isCancelled {
            if await client.isClosed {
                break
            }
            guard let chunk = await receiveChunk(connection) else {
                break
            }
            if chunk.isEmpty {
                continue
            }
            decoder.append(chunk)
            shouldContinue = await processDecodedMessages(
                decoder: &decoder,
                client: client,
                router: router,
                inFlight: inFlight
            )
        }

        inFlight.cancelAll()
        await client.markClosed()
        connection.cancel()
        await router.clientDisconnected(client.id)
    }

    private static func processDecodedMessages(
        decoder: inout WebSocketDecoder,
        client: NWWebSocketClient,
        router: any AutomationProtocolRouter,
        inFlight: CommandTaskTracker
    ) async -> Bool {
        let messages: [WebSocketMessage]
        do {
            messages = try decoder.drainMessages()
        } catch WebSocketCodecError.invalidUTF8, WebSocketCodecError.invalidClosePayload {
            await client.close(code: 1007, reason: "Invalid frame payload")
            return false
        } catch {
            await client.close(code: 1002, reason: "Protocol error")
            return false
        }

        for message in messages {
            switch message {
            case .text(let text):
                // Dispatch without blocking the read loop so concurrent commands
                // (e.g. handling an open JS dialog) can unblock in-flight requests.
                inFlight.launch {
                    await router.client(client, didReceiveText: text)
                }
            case .binary:
                continue
            case .ping(let payload):
                try? await client.sendPong(payload)
            case .pong:
                continue
            case .close(let code, let reason):
                // RFC 6455 forbids sending status code 1005 on the wire.
                let replyCode: UInt16 = code == 1005 ? 1000 : code
                await client.close(code: replyCode, reason: reason)
                return false
            }
        }
        return true
    }

    private func startListenerAndWaitReady(
        _ listener: NWListener,
        queue: DispatchQueue
    ) async throws -> UInt16 {
        try await withCheckedThrowingContinuation { continuation in
            let resumed = Mutex(false)
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    let shouldResume = resumed.withLock { done -> Bool in
                        guard !done else { return false }
                        done = true
                        return true
                    }
                    if shouldResume {
                        if let port = listener.port?.rawValue {
                            continuation.resume(returning: port)
                        } else {
                            continuation.resume(
                                throwing: AutomationServerError.listenerFailed(
                                    "Listener became ready without a bound port"
                                )
                            )
                        }
                    }
                case .failed(let error):
                    let shouldResume = resumed.withLock { done -> Bool in
                        guard !done else { return false }
                        done = true
                        return true
                    }
                    if shouldResume {
                        continuation.resume(
                            throwing: AutomationServerError.listenerFailed(error.localizedDescription)
                        )
                    }
                case .cancelled:
                    let shouldResume = resumed.withLock { done -> Bool in
                        guard !done else { return false }
                        done = true
                        return true
                    }
                    if shouldResume {
                        continuation.resume(throwing: AutomationServerError.cancelled)
                    }
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
    }

    private static func waitUntilReady(_ connection: NWConnection, queue: DispatchQueue) async throws {
        try await withCheckedThrowingContinuation { continuation in
            let resumed = Mutex(false)
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    let shouldResume = resumed.withLock { done -> Bool in
                        guard !done else { return false }
                        done = true
                        return true
                    }
                    if shouldResume {
                        continuation.resume()
                    }
                case .failed(let error):
                    let shouldResume = resumed.withLock { done -> Bool in
                        guard !done else { return false }
                        done = true
                        return true
                    }
                    if shouldResume {
                        continuation.resume(
                            throwing: AutomationServerError.connectionFailed(error.localizedDescription)
                        )
                    }
                case .cancelled:
                    let shouldResume = resumed.withLock { done -> Bool in
                        guard !done else { return false }
                        done = true
                        return true
                    }
                    if shouldResume {
                        continuation.resume(throwing: AutomationServerError.cancelled)
                    }
                default:
                    break
                }
            }
            connection.start(queue: queue)
        }
    }

    private static func receiveChunk(_ connection: NWConnection) async -> Data? {
        await withCheckedContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) {
                data,
                _,
                isComplete,
                error in
                if let data, !data.isEmpty {
                    continuation.resume(returning: data)
                } else if isComplete || error != nil {
                    continuation.resume(returning: nil)
                } else {
                    continuation.resume(returning: Data())
                }
            }
        }
    }

    fileprivate static func sendData(
        _ connection: NWConnection,
        data: Data,
        context: NWConnection.ContentContext = .defaultMessage,
        isComplete: Bool = true
    ) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(
                content: data,
                contentContext: context,
                isComplete: isComplete,
                completion: .contentProcessed { error in
                    if let error {
                        continuation.resume(
                            throwing: AutomationServerError.connectionFailed(error.localizedDescription)
                        )
                    } else {
                        continuation.resume()
                    }
                }
            )
        }
    }
}

private final class CommandTaskTracker: Sendable {
    private let tasks = Mutex<[UUID: Task<Void, Never>]>([:])

    func launch(_ operation: @escaping @Sendable () async -> Void) {
        let id = UUID()
        let task = Task { [weak self] in
            await operation()
            self?.tasks.withLock { _ = $0.removeValue(forKey: id) }
        }
        tasks.withLock { $0[id] = task }
    }

    func cancelAll() {
        let remaining = tasks.withLock { map -> [Task<Void, Never>] in
            let values = Array(map.values)
            map.removeAll()
            return values
        }
        for task in remaining {
            task.cancel()
        }
    }
}

private actor NWWebSocketClient: WebSocketClient {
    nonisolated let id: UUID
    nonisolated let path: String
    private let connection: NWConnection
    private(set) var isClosed = false

    init(id: UUID = UUID(), path: String, connection: NWConnection) {
        self.id = id
        self.path = path
        self.connection = connection
    }

    func send(text: String) async throws {
        guard !isClosed else {
            throw AutomationServerError.connectionClosed
        }
        let frame = WebSocketCodec.encodeText(text)
        try await AutomationServer.sendData(connection, data: frame)
    }

    func sendPong(_ payload: Data) async throws {
        guard !isClosed else { return }
        let frame = WebSocketCodec.encodePong(payload)
        try await AutomationServer.sendData(connection, data: frame)
    }

    func close(code: UInt16, reason: String) async {
        guard !isClosed else { return }
        isClosed = true
        let frame = WebSocketCodec.encodeClose(code: code, reason: reason)
        try? await AutomationServer.sendData(connection, data: frame, context: .finalMessage)
        connection.cancel()
    }

    func markClosed() {
        isClosed = true
    }
}
