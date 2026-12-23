import Foundation
import Network
import Networking
import Security

/// Serve files over FTP on loopback, and over FTPS for the schemes `ftps` and `ftpes`.
///
/// - Parameters:
///   - files: The contents by path from the login directory. The paths imply the directories.
///   - login: The only login that works. Without one, every login does.
///   - isModern: Whether the server knows the commands that came after RFC 959.
package func withFTPServer(
    _ scheme: String = "ftp",
    files: [String: Data],
    login: ServerLogin? = nil,
    isModern: Bool = true,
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
    private let dataParameters: @Sendable () -> NWParameters
    private var input = Data()
    private var user = ""
    private var directory = ""
    private var listener: NWListener?
    private var dataConnection: NWConnection?
    /// What to send once the client opens the data connection.
    private var outgoing: Data?

    init(
        _ control: NWConnection,
        queue: DispatchQueue,
        files: [String: Data],
        login: ServerLogin?,
        isModern: Bool,
        dataParameters: @escaping @Sendable () -> NWParameters
    ) {
        self.control = control
        self.queue = queue
        self.files = files
        self.login = login
        self.isModern = isModern
        self.dataParameters = dataParameters
    }

    func start(greets: Bool) {
        control.start(queue: queue)
        if greets { reply("220 Ready") }
        receive()
    }

    private func receive() {
        control.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [self] data, _, _, _ in
            guard let data else {
                listener?.cancel()
                return control.cancel()
            }
            input.append(data)
            while let end = input.firstIndex(of: 0x0A) {
                let line = String(decoding: input[..<end], as: UTF8.self).trimmingCharacters(in: .newlines)
                input = Data(input[input.index(after: end)...])
                let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
                answer(parts[0], parts.count > 1 ? parts[1] : "")
            }
            receive()
        }
    }

    private func reply(_ text: String) {
        control.send(content: Data((text + "\r\n").utf8), completion: .contentProcessed { _ in })
    }

    private func answer(_ command: String, _ argument: String) {
        let path = [directory, argument].filter { !$0.isEmpty }.joined(separator: "/")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let isDirectory = path.isEmpty || files.keys.contains { $0.hasPrefix(path + "/") }
        switch command {
        case "USER":
            user = argument
            reply("331 Password?")
        case "PASS":
            let isRight = login.map { $0 == ServerLogin(user: user, password: argument) } ?? true
            reply(isRight ? "230 Welcome" : "530 Who are you?")
        case "TYPE", "PBSZ", "PROT": reply("200 Done")
        case "FEAT" where isModern: reply("211-Features\r\n MLST type*;size*;\r\n211 End")
        case "SIZE" where isModern: reply(files[path].map { "213 \($0.count)" } ?? "550 No such file")
        case "EPSV" where isModern: listen { "229 Extended (|||\($0)|)" }
        case "PASV": listen { "227 Passive (127,0,0,1,\($0 >> 8),\($0 & 0xFF))" }
        case "CWD":
            guard isDirectory else { return reply("550 No such directory") }
            directory = path
            reply("250 Done")
        case "RETR":
            guard let file = files[path] else { return reply("550 No such file") }
            transfer(file)
        case "MLSD" where isModern: transfer(listing { "type=\($0);size=\($1); \($2)" })
        case "LIST":
            transfer(
                listing { type, size, name in
                    "\(type == "dir" ? "d" : "-")rw-r--r-- 1 owner group \(size) Jan 31 12:00 \(name)"
                }
            )
        default: reply("500 What?")
        }
    }

    private func listing(_ line: (_ type: String, _ size: Int, _ name: String) -> String) -> Data {
        let start = directory.isEmpty ? "" : directory + "/"
        var lines: Set<String> = []
        for (path, data) in files where path.hasPrefix(start) {
            let parts = path.dropFirst(start.count).split(separator: "/")
            lines.insert(
                line(parts.count > 1 ? "dir" : "file", parts.count > 1 ? 0 : data.count, String(parts[0]))
            )
        }
        return Data(lines.map { $0 + "\r\n" }.joined().utf8)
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

    private func transfer(_ data: Data) {
        reply("150 Here it comes")
        outgoing = data
        sendOutgoing()
    }

    private func sendOutgoing() {
        guard let connection = dataConnection, let data = outgoing else { return }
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
