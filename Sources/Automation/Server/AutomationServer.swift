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

    /// Writes the port and the path of the browser endpoint to `DevToolsActivePort` in the profile, where
    /// clients of Chromium look for them. Only this user can read it. It is removed on `stop`.
    public func publishPort(in profile: URL) throws {
        guard let actualPort else { return }
        let file = profile.appending(path: "DevToolsActivePort", directoryHint: .notDirectory)
        try? FileManager.default.removeItem(at: file)
        let contents = Data("\(actualPort)\n/devtools/browser/\(browserId)".utf8)
        let created = FileManager.default.createFile(
            atPath: file.path,
            contents: contents,
            attributes: [.posixPermissions: 0o600]
        )
        guard created else { throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: file.path]) }
        portFile = (file, contents)
    }

    /// Cancels the listener and closes all active client connections, awaiting teardown.
    public func stop() async {
        let currentListener = listener
        listener = nil
        actualPort = nil
        currentListener?.cancel()
        // Another instance with the same profile can have replaced it.
        if let portFile, (try? Data(contentsOf: portFile.url)) == portFile.contents {
            try? FileManager.default.removeItem(at: portFile.url)
        }
        portFile = nil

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
        guard let port = actualPort ?? listener?.port?.rawValue,
            activeConnections.count < Self.maximumConnections
        else {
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

    private static let maximumConnections = 100
    /// How long a connection may take to send its request.
    private static let requestTimeLimit = Duration.seconds(10)

    private var portFile: (url: URL, contents: Data)?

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

        let expiry = Task {
            try await Task.sleep(for: requestTimeLimit)
            connection.cancel()
        }
        defer { expiry.cancel() }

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

        expiry.cancel()
        guard let request = parsedRequest else {
            connection.cancel()
            return
        }

        guard !request.comesFromAWebPage else {
            let response = AutomationHTTPResponse.text(
                "Web pages cannot use remote control",
                status: 403,
                reason: "Forbidden"
            )
            try? await sendData(
                connection,
                data: HTTPWireCodec.serializeResponse(response),
                context: .finalMessage
            )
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
        // Undoing what the client set waits for the pages. A page with an endless script must not hold up
        // `stop` or keep the place of this connection.
        Task { await router.clientDisconnected(client.id) }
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
        } catch WebSocketCodecError.messageTooLarge {
            await client.close(code: 1009, reason: "Message too large")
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
                let launched = inFlight.launch(bytes: text.utf8.count) {
                    await router.client(client, didReceiveText: text)
                }
                guard launched else {
                    await client.close(code: 1008, reason: "Too many commands")
                    return false
                }
            case .binary:
                continue
            case .ping(let payload):
                await client.sendPong(payload)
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
    /// The limit for all unfinished commands together. Each also counts for the task that runs it.
    private static let maximumBytes = 100 << 20
    private static let taskBytes = 1024

    private struct State {
        var tasks: [UUID: Task<Void, Never>] = [:]
        var bytes = 0
    }
    private let state = Mutex(State())

    /// Starts `operation`, or returns `false` when too much is unfinished. One command of any size passes.
    func launch(bytes: Int, _ operation: @escaping @Sendable () async -> Void) -> Bool {
        let id = UUID()
        let bytes = bytes + Self.taskBytes
        return state.withLock { state in
            guard state.tasks.isEmpty || state.bytes + bytes <= Self.maximumBytes else { return false }
            state.bytes += bytes
            state.tasks[id] = Task { [weak self] in
                await operation()
                self?.state.withLock {
                    if $0.tasks.removeValue(forKey: id) != nil { $0.bytes -= bytes }
                }
            }
            return true
        }
    }

    func cancelAll() {
        let remaining = state.withLock { state -> [Task<Void, Never>] in
            let values = Array(state.tasks.values)
            state = State()
            return values
        }
        for task in remaining {
            task.cancel()
        }
    }
}

/// Sends without waiting for the peer to read, so a client that stops reading cannot hold up the others.
private actor NWWebSocketClient: WebSocketClient {
    /// A client that leaves more than this unread is disconnected when it has also stopped reading.
    private static let maximumStalledBytes = 64 << 20
    private static let stallLimit = Duration.seconds(5)
    /// A client that reads, but slower than the pages report, is disconnected here.
    private static let maximumUnsentBytes = 1 << 30
    /// Frames go out in parts, so that a long one shows whether the client reads.
    private static let partBytes = 256 << 10
    nonisolated let id: UUID
    nonisolated let path: String
    private let connection: NWConnection
    private(set) var isClosed = false
    private let unsent = Mutex((bytes: 0, progress: ContinuousClock.now))

    init(id: UUID = UUID(), path: String, connection: NWConnection) {
        self.id = id
        self.path = path
        self.connection = connection
    }

    func send(text: String) async throws {
        guard !isClosed else {
            throw AutomationServerError.connectionClosed
        }
        enqueue(WebSocketCodec.encodeText(text))
    }

    func sendPong(_ payload: Data) {
        guard !isClosed else { return }
        enqueue(WebSocketCodec.encodePong(payload))
    }

    private func enqueue(_ frame: Data) {
        let isStuck = unsent.withLock { unsent in
            if unsent.bytes == 0 { unsent.progress = .now }
            if unsent.bytes > Self.maximumUnsentBytes { return true }
            if unsent.bytes > Self.maximumStalledBytes,
                unsent.progress.duration(to: .now) > Self.stallLimit
            {
                return true
            }
            unsent.bytes += frame.count
            return false
        }
        guard !isStuck else {
            isClosed = true
            connection.forceCancel()
            return
        }
        var rest = frame[...]
        while !rest.isEmpty {
            let part = rest.prefix(Self.partBytes)
            rest = rest.dropFirst(part.count)
            connection.send(
                content: part,
                completion: .contentProcessed { [weak self] _ in
                    self?.unsent.withLock { $0 = ($0.bytes - part.count, .now) }
                }
            )
        }
    }

    func close(code: UInt16, reason: String) async {
        guard !isClosed else { return }
        isClosed = true
        let frame = WebSocketCodec.encodeClose(code: code, reason: reason)
        let expiry = Task { [connection] in
            try await Task.sleep(for: .seconds(1))
            connection.forceCancel()
        }
        defer { expiry.cancel() }
        try? await AutomationServer.sendData(connection, data: frame, context: .finalMessage)
        connection.cancel()
    }

    func markClosed() {
        isClosed = true
    }
}
