import Foundation
import Network
import Networking
import Security
import Synchronization

/// Thread-safe inspection and fault-injection hooks for `withFTPServer`.
package final class FTPServerController: @unchecked Sendable {
    private struct State {
        var loginCount = 0
        var connectionCount = 0
        var activeSessions: [FTPServerSession] = []
        var commands: [String] = []
        var maxConnections: Int?
        var loginDirectory = "/"
        var extraFeatures: [String] = []
        var availableSpace: Int64?
        var holdNextTransfer = false
        var dropAfterCommand: String?
        var transferStartedWaiters: [CheckedContinuation<Void, Never>] = []
        var transferStarted = false
        var transferRelease: (() -> Void)?
        var unreadableDirectories: Set<String> = []
        var symlinks: [String: String] = [:]
        var holdListingDirectories: Set<String> = []
        var listingStartedWaiters: [CheckedContinuation<Void, Never>] = []
        var listingStarted = false
        var listingRelease: (() -> Void)?
    }

    private let state = Mutex(State())

    package init(
        maxConnections: Int? = nil,
        loginDirectory: String = "/",
        extraFeatures: [String] = [],
        availableSpace: Int64? = nil,
        unreadableDirectories: Set<String> = [],
        symlinks: [String: String] = [:],
        holdListingDirectories: Set<String> = []
    ) {
        state.withLock {
            $0.maxConnections = maxConnections
            $0.loginDirectory = loginDirectory
            $0.extraFeatures = extraFeatures
            $0.availableSpace = availableSpace
            $0.unreadableDirectories = unreadableDirectories
            $0.symlinks = symlinks
            $0.holdListingDirectories = holdListingDirectories
        }
    }

    package var loginCount: Int { state.withLock { $0.loginCount } }
    package var connectionCount: Int { state.withLock { $0.connectionCount } }
    package var activeConnections: Int { state.withLock { $0.activeSessions.count } }
    package var commands: [String] { state.withLock { $0.commands } }

    package func setMaxConnections(_ limit: Int?) { state.withLock { $0.maxConnections = limit } }
    package func setAvailableSpace(_ bytes: Int64?) { state.withLock { $0.availableSpace = bytes } }
    package func setHoldNextTransfer(_ hold: Bool) {
        state.withLock {
            $0.holdNextTransfer = hold
            if hold { $0.transferStarted = false }
        }
    }
    /// Drops the connection immediately after receiving the first command with this verb, without replying.
    package func dropAfterReceiving(_ verb: String?) { state.withLock { $0.dropAfterCommand = verb } }

    /// Closes all currently open control connections to simulate a server-side idle timeout.
    package func dropAllConnections() {
        let sessions = state.withLock { s -> [FTPServerSession] in
            let current = s.activeSessions
            s.activeSessions.removeAll()
            return current
        }
        for session in sessions { session.forceClose() }
    }

    /// Suspends until the held `RETR` transfer has received `RETR` and sent `150`.
    package func waitForHeldTransfer() async {
        await withCheckedContinuation { continuation in
            let alreadyStarted = state.withLock { s -> Bool in
                if s.transferStarted { return true }
                s.transferStartedWaiters.append(continuation)
                return false
            }
            if alreadyStarted { continuation.resume() }
        }
    }

    /// Releases the currently held `RETR` transfer so its body and `226` reply are sent.
    package func releaseHeldTransfer() {
        let release = state.withLock { s -> (() -> Void)? in
            let action = s.transferRelease
            s.transferRelease = nil
            return action
        }
        release?()
    }

    /// Suspends until a held `MLSD`/`LIST` request has sent `150` and is waiting to transmit.
    package func waitForHeldListing() async {
        await withCheckedContinuation { continuation in
            let alreadyStarted = state.withLock { s -> Bool in
                if s.listingStarted { return true }
                s.listingStartedWaiters.append(continuation)
                return false
            }
            if alreadyStarted { continuation.resume() }
        }
    }

    /// Releases the currently held `MLSD`/`LIST` response.
    package func releaseHeldListing() {
        let release = state.withLock { s -> (() -> Void)? in
            let action = s.listingRelease
            s.listingRelease = nil
            return action
        }
        release?()
    }

    fileprivate var loginDirectory: String { state.withLock { $0.loginDirectory } }
    fileprivate var extraFeatures: [String] { state.withLock { $0.extraFeatures } }
    fileprivate var availableSpace: Int64? { state.withLock { $0.availableSpace } }
    fileprivate var unreadableDirectories: Set<String> { state.withLock { $0.unreadableDirectories } }
    fileprivate var symlinks: [String: String] { state.withLock { $0.symlinks } }

    fileprivate func accept(_ session: FTPServerSession) -> Bool {
        state.withLock { s in
            s.connectionCount += 1
            if let max = s.maxConnections, s.activeSessions.count >= max {
                return false
            }
            s.activeSessions.append(session)
            return true
        }
    }

    fileprivate func remove(_ session: FTPServerSession) {
        state.withLock { s in
            s.activeSessions.removeAll { $0 === session }
        }
    }

    fileprivate func recordLogin() {
        state.withLock { $0.loginCount += 1 }
    }

    fileprivate func recordCommand(_ line: String, verb: String) -> Bool {
        state.withLock { s in
            s.commands.append(line)
            if s.dropAfterCommand == verb {
                s.dropAfterCommand = nil
                return true
            }
            return false
        }
    }

    fileprivate func takeHoldTransfer(release: @escaping @Sendable () -> Void) -> Bool {
        let (held, waiters) = state.withLock { s -> (Bool, [CheckedContinuation<Void, Never>]) in
            guard s.holdNextTransfer else { return (false, []) }
            s.holdNextTransfer = false
            s.transferStarted = true
            s.transferRelease = release
            let waiting = s.transferStartedWaiters
            s.transferStartedWaiters.removeAll()
            return (true, waiting)
        }
        for waiter in waiters { waiter.resume() }
        return held
    }

    fileprivate func takeHoldListing(directory: String, release: @escaping @Sendable () -> Void) -> Bool {
        let (held, waiters) = state.withLock { s -> (Bool, [CheckedContinuation<Void, Never>]) in
            guard s.holdListingDirectories.contains(directory) else { return (false, []) }
            s.holdListingDirectories.remove(directory)
            s.listingStarted = true
            s.listingRelease = release
            let waiting = s.listingStartedWaiters
            s.listingStartedWaiters.removeAll()
            return (true, waiting)
        }
        for waiter in waiters { waiter.resume() }
        return held
    }
}

/// Serve files over FTP on loopback, and over FTPS for the schemes `ftps` and `ftpes`.
///
/// - Parameters:
///   - files: The contents by path from the login directory. The paths imply the directories.
///   - login: The only login that works. Without one, every login does.
///   - isModern: Whether the server knows the commands that came after RFC 959.
///   - controller: Optional hooks for counting logins, dropping idle connections, or holding transfers.
package func withFTPServer(
    _ scheme: String = "ftp",
    files: [String: Data],
    login: ServerLogin? = nil,
    isModern: Bool = true,
    controller: FTPServerController? = nil,
    isolation: isolated (any Actor)? = #isolation,
    run: (URL) async throws -> Void
) async throws {
    // The identity never changes, but its type predates Sendable.
    nonisolated(unsafe) let identity =
        scheme == "ftp" ? nil : try ClientIdentity(named: "loopback.test").securityIdentity
    @Sendable func parameters() -> NWParameters {
        guard let identity else { return .tcp }
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, identity)
        return NWParameters(tls: tls)
    }
    let control = parameters()
    let isExplicit = scheme == "ftpes"
    if isExplicit {
        control.defaultProtocolStack.applicationProtocols.append(
            NWProtocolFramer.Options(definition: ExplicitTLSServer.definition)
        )
    }
    let listener = try loopbackListener(on: .any, parameters: control)
    try await withListener(listener, scheme: scheme, run: run) { connection, queue in
        FTPServerSession(
            connection,
            queue: queue,
            files: files,
            login: login,
            isModern: isModern,
            controller: controller,
            dataParameters: parameters
        )
        .start(greets: !isExplicit)
    }
}

/// One client. Everything runs on the server's queue.
private final class FTPServerSession: @unchecked Sendable {
    private let control: NWConnection
    private let queue: DispatchQueue
    private let files: [String: Data]
    private let login: ServerLogin?
    private let isModern: Bool
    private let controller: FTPServerController?
    private let dataParameters: @Sendable () -> NWParameters
    private var input = Data()
    private var user = ""
    private var directory = ""
    private var listener: NWListener?
    private var dataConnection: NWConnection?
    /// What to send once the client opens the data connection.
    private var outgoing: Data?
    private var holdingTransfer = false

    init(
        _ control: NWConnection,
        queue: DispatchQueue,
        files: [String: Data],
        login: ServerLogin?,
        isModern: Bool,
        controller: FTPServerController?,
        dataParameters: @escaping @Sendable () -> NWParameters
    ) {
        self.control = control
        self.queue = queue
        self.files = files
        self.login = login
        self.isModern = isModern
        self.controller = controller
        self.dataParameters = dataParameters
    }

    func start(greets: Bool) {
        control.start(queue: queue)
        if let controller, !controller.accept(self) {
            control.send(
                content: Data("421 Too many connections\r\n".utf8),
                contentContext: .finalMessage,
                isComplete: true,
                completion: .contentProcessed { [control] _ in control.cancel() }
            )
            return
        }
        if greets { reply("220 Ready") }
        receive()
    }

    func forceClose() {
        queue.async { [self] in
            listener?.cancel()
            dataConnection?.cancel()
            control.cancel()
        }
    }

    private func receive() {
        control.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [self] data, _, _, _ in
            guard let data else {
                controller?.remove(self)
                listener?.cancel()
                return control.cancel()
            }
            input.append(data)
            while let end = input.firstIndex(of: 0x0A) {
                let line = String(decoding: input[..<end], as: UTF8.self).trimmingCharacters(in: .newlines)
                input = Data(input[input.index(after: end)...])
                let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
                if parts.isEmpty { continue }
                if controller?.recordCommand(line, verb: parts[0]) == true {
                    controller?.remove(self)
                    listener?.cancel()
                    dataConnection?.cancel()
                    return control.cancel()
                }
                answer(parts[0], parts.count > 1 ? parts[1] : "")
            }
            receive()
        }
    }

    private func reply(_ text: String) {
        control.send(content: Data((text + "\r\n").utf8), completion: .contentProcessed { _ in })
    }

    private func resolve(_ argument: String) -> String {
        let loginDir = controller?.loginDirectory ?? "/"
        if loginDir != "/", argument == loginDir { return "" }
        if loginDir != "/", argument.hasPrefix(loginDir + "/") {
            return String(argument.dropFirst(loginDir.count)).trimmingCharacters(
                in: CharacterSet(charactersIn: "/")
            )
        }
        if argument.hasPrefix("/") {
            return argument.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        }
        return [directory, argument].filter { !$0.isEmpty }.joined(separator: "/")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    private func currentPWD() -> String {
        let loginDir = (controller?.loginDirectory ?? "/").trimmingCharacters(
            in: CharacterSet(charactersIn: "/")
        )
        let combined = [loginDir, directory].filter { !$0.isEmpty }.joined(separator: "/")
        return "/" + combined
    }

    private func answer(_ command: String, _ argument: String) {
        let path = resolve(argument)
        let unreadable = controller?.unreadableDirectories ?? []
        let symlinks = controller?.symlinks ?? [:]
        let isDirectory =
            path.isEmpty
            || unreadable.contains(path)
            || files.keys.contains { $0.hasPrefix(path + "/") }
            || symlinks.keys.contains { $0.hasPrefix(path + "/") }
        switch command {
        case "USER":
            user = argument
            reply("331 Password?")
        case "PASS":
            let isRight = login.map { $0 == ServerLogin(user: user, password: argument) } ?? true
            if isRight { controller?.recordLogin() }
            reply(isRight ? "230 Welcome" : "530 Who are you?")
        case "TYPE", "PBSZ", "PROT": reply("200 Done")
        case "NOOP": reply("200 OK")
        case "PWD":
            let escaped = currentPWD().replacingOccurrences(of: "\"", with: "\"\"")
            reply("257 \"\(escaped)\" is current directory.")
        case "QUIT":
            controller?.remove(self)
            control.send(
                content: Data("221 Bye\r\n".utf8),
                contentContext: .finalMessage,
                isComplete: true,
                completion: .contentProcessed { [control] _ in control.cancel() }
            )
        case "FEAT" where isModern:
            let extras = controller?.extraFeatures ?? []
            let lines = (["MLST type*;size*;"] + extras).map { " \($0)\r\n" }.joined()
            reply("211-Features\r\n\(lines)211 End")
        case "SIZE" where isModern: reply(files[path].map { "213 \($0.count)" } ?? "550 No such file")
        case "AVBL" where isModern:
            if let bytes = controller?.availableSpace {
                reply("213 \(bytes)")
            } else {
                reply("500 Not supported")
            }
        case "EPSV" where isModern: listen { "229 Extended (|||\($0)|)" }
        case "PASV": listen { "227 Passive (127,0,0,1,\($0 >> 8),\($0 & 0xFF))" }
        case "CWD":
            if unreadable.contains(path) { return reply("550 \(path): Permission denied") }
            guard isDirectory else { return reply("550 No such directory") }
            directory = path
            reply("250 Done")
        case "MKD":
            reply("257 \"/\(path)\" created")
        case "RETR":
            guard let file = files[path] else { return reply("550 No such file") }
            transfer(file, mayHold: true)
        case "MLSD" where isModern:
            transfer(
                listing { type, size, name, linkTarget in
                    if let linkTarget {
                        "type=OS.unix=slink:\(linkTarget);size=0; \(name)"
                    } else {
                        "type=\(type);size=\(size); \(name)"
                    }
                },
                mayHoldListing: true
            )
        case "LIST":
            transfer(
                listing { type, size, name, linkTarget in
                    if let linkTarget {
                        "lrwxr-xr-x 1 owner group 0 Jan 31 12:00 \(name) -> \(linkTarget)"
                    } else {
                        "\(type == "dir" ? "d" : "-")rw-r--r-- 1 owner group \(size) Jan 31 12:00 \(name)"
                    }
                },
                mayHoldListing: true
            )
        default: reply("500 What?")
        }
    }

    private func listing(
        _ line: (_ type: String, _ size: Int, _ name: String, _ linkTarget: String?) -> String
    ) -> Data {
        let start = directory.isEmpty ? "" : directory + "/"
        var lines: Set<String> = []
        for (path, data) in files where path.hasPrefix(start) {
            let parts = path.dropFirst(start.count).split(separator: "/")
            lines.insert(
                line(
                    parts.count > 1 ? "dir" : "file",
                    parts.count > 1 ? 0 : data.count,
                    String(parts[0]),
                    nil
                )
            )
        }
        if let controller {
            for dir in controller.unreadableDirectories where dir.hasPrefix(start) {
                let parts = dir.dropFirst(start.count).split(separator: "/")
                guard let first = parts.first else { continue }
                lines.insert(line("dir", 0, String(first), nil))
            }
            for (linkPath, target) in controller.symlinks where linkPath.hasPrefix(start) {
                let parts = linkPath.dropFirst(start.count).split(separator: "/")
                if parts.count == 1 {
                    lines.insert(line("link", 0, String(parts[0]), target))
                } else if let first = parts.first {
                    lines.insert(line("dir", 0, String(first), nil))
                }
            }
        }
        return Data(lines.sorted().map { $0 + "\r\n" }.joined().utf8)
    }

    // MARK: Data connection

    private func listen(_ text: @escaping @Sendable (UInt16) -> String) {
        guard let listener = try? loopbackListener(on: .any, parameters: dataParameters()) else {
            return reply("425 No port")
        }
        // The connection for a refused transfer is of no more use.
        self.listener?.cancel()
        dataConnection?.cancel()
        dataConnection = nil
        holdingTransfer = false
        self.listener = listener
        listener.newConnectionHandler = { [weak self, weak listener] connection in
            guard let self, let listener, listener === self.listener else { return connection.cancel() }
            connection.start(queue: queue)
            dataConnection = connection
            sendOutgoing()
        }
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            if case .ready = state, let port = listener?.port { self?.reply(text(port.rawValue)) }
        }
        listener.start(queue: queue)
    }

    private func transfer(_ data: Data, mayHold: Bool = false, mayHoldListing: Bool = false) {
        reply("150 Here it comes")
        outgoing = data
        if mayHold, let controller {
            let isHeld = controller.takeHoldTransfer { [weak self] in
                guard let self else { return }
                queue.async {
                    self.holdingTransfer = false
                    self.sendOutgoing()
                }
            }
            if isHeld {
                holdingTransfer = true
                return
            }
        }
        if mayHoldListing, let controller {
            let isHeld = controller.takeHoldListing(directory: directory) { [weak self] in
                guard let self else { return }
                queue.async {
                    self.holdingTransfer = false
                    self.sendOutgoing()
                }
            }
            if isHeld {
                holdingTransfer = true
                return
            }
        }
        sendOutgoing()
    }

    private func sendOutgoing() {
        guard !holdingTransfer, let connection = dataConnection, let data = outgoing else { return }
        (dataConnection, outgoing) = (nil, nil)
        listener?.cancel()
        connection.send(
            content: data,
            contentContext: .finalMessage,
            isComplete: true,
            completion: .contentProcessed { [self] _ in
                reply("226 Done")
                // TLS marks the end when the connection closes, not with the final message.
                connection.cancel()
            }
        )
    }
}

/// The server's half of `AUTH TLS`, below the TLS layer.
private final class ExplicitTLSServer: NWProtocolFramerImplementation {
    static let label = "AUTH TLS server"
    static let definition = NWProtocolFramer.Definition(implementation: ExplicitTLSServer.self)

    init(framer: NWProtocolFramer.Instance) {}

    func start(framer: NWProtocolFramer.Instance) -> NWProtocolFramer.StartResult {
        framer.writeOutput(data: Data("220 Ready\r\n".utf8))
        return .willMarkReady
    }

    func handleInput(framer: NWProtocolFramer.Instance) -> Int {
        let request = Data("AUTH TLS\r\n".utf8)
        var isAsked = false
        _ = framer.parseInput(minimumIncompleteLength: request.count, maximumLength: request.count) {
            buffer,
            _ in
            guard let buffer, buffer.count == request.count else { return 0 }
            isAsked = buffer.elementsEqual(request)
            return buffer.count
        }
        if isAsked {
            framer.writeOutput(data: Data("234 Go ahead\r\n".utf8))
            framer.passThroughInput()
            framer.passThroughOutput()
            framer.markReady()
        }
        return 0
    }

    func handleOutput(
        framer: NWProtocolFramer.Instance,
        message: NWProtocolFramer.Message,
        messageLength: Int,
        isComplete: Bool
    ) {}

    func wakeup(framer: NWProtocolFramer.Instance) {}
    func stop(framer: NWProtocolFramer.Instance) -> Bool { true }
    func cleanup(framer: NWProtocolFramer.Instance) {}
}
