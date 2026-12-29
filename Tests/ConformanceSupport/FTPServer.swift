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
        var holdNextUpload = false
        var dropAfterCommand: String?
        var dropUploadAfterBytes: Int?
        var transferStartedWaiters: [CheckedContinuation<Void, Never>] = []
        var transferStarted = false
        var transferRelease: (() -> Void)?
        var uploadStartedWaiters: [CheckedContinuation<Void, Never>] = []
        var uploadStarted = false
        var uploadRelease: (() -> Void)?
        var unreadableDirectories: Set<String> = []
        var symlinks: [String: String] = [:]
        var holdListingDirectories: Set<String> = []
        var listingStartedWaiters: [CheckedContinuation<Void, Never>] = []
        var listingStarted = false
        var listingRelease: (() -> Void)?
        // Mutable filesystem overlay used by MKD/RNFR/RNTO/DELE/RMD/SITE CHMOD/STOR/MFMT.
        var files: [String: Data] = [:]
        var modifiedTimes: [String: Date] = [:]
        var directories: Set<String> = []
        var modes: [String: UInt16] = [:]
        var perms: [String: String] = [:]
        var defaultFilePerm: String?
        var defaultDirPerm: String?
        var refusedCommands: [String: String] = [:]
        var refusedPaths: [String: String] = [:]
        var onDeleteCommand: ((String) -> Void)?
        var storageInitialized = false
    }

    private let state = Mutex(State())

    package init(
        maxConnections: Int? = nil,
        loginDirectory: String = "/",
        extraFeatures: [String] = [],
        availableSpace: Int64? = nil,
        unreadableDirectories: Set<String> = [],
        symlinks: [String: String] = [:],
        holdListingDirectories: Set<String> = [],
        perms: [String: String] = [:],
        defaultFilePerm: String? = nil,
        defaultDirPerm: String? = nil,
        refusedCommands: [String: String] = [:],
        refusedPaths: [String: String] = [:]
    ) {
        state.withLock {
            $0.maxConnections = maxConnections
            $0.loginDirectory = loginDirectory
            $0.extraFeatures = extraFeatures
            $0.availableSpace = availableSpace
            $0.unreadableDirectories = unreadableDirectories
            $0.symlinks = symlinks
            $0.holdListingDirectories = holdListingDirectories
            $0.perms = perms
            $0.defaultFilePerm = defaultFilePerm
            $0.defaultDirPerm = defaultDirPerm
            $0.refusedCommands = refusedCommands
            $0.refusedPaths = refusedPaths
        }
    }

    package var loginCount: Int { state.withLock { $0.loginCount } }
    package var connectionCount: Int { state.withLock { $0.connectionCount } }
    package var activeConnections: Int { state.withLock { $0.activeSessions.count } }
    package var commands: [String] { state.withLock { $0.commands } }
    package var currentFiles: [String: Data] { state.withLock { $0.files } }
    package var currentDirectories: Set<String> { state.withLock { $0.directories } }
    package var currentSymlinks: [String: String] { state.withLock { $0.symlinks } }
    package var currentModes: [String: UInt16] { state.withLock { $0.modes } }
    package var currentModifiedTimes: [String: Date] { state.withLock { $0.modifiedTimes } }

    package func setModifiedTime(_ date: Date?, for path: String) {
        let normalized = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        state.withLock { $0.modifiedTimes[normalized] = date }
    }
    package func setFile(_ data: Data?, for path: String, modified: Date? = nil) {
        let normalized = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        state.withLock { s in
            if let data {
                s.files[normalized] = data
                if let modified { s.modifiedTimes[normalized] = modified }
            } else {
                s.files.removeValue(forKey: normalized)
                s.modifiedTimes.removeValue(forKey: normalized)
            }
        }
    }
    package func setHoldNextUpload(_ hold: Bool) {
        state.withLock {
            $0.holdNextUpload = hold
            if hold { $0.uploadStarted = false }
        }
    }
    package func setDropUploadAfterBytes(_ bytes: Int?) {
        state.withLock { $0.dropUploadAfterBytes = bytes }
    }
    package func waitForHeldUpload() async {
        await withCheckedContinuation { continuation in
            let alreadyStarted = state.withLock { s -> Bool in
                if s.uploadStarted { return true }
                s.uploadStartedWaiters.append(continuation)
                return false
            }
            if alreadyStarted { continuation.resume() }
        }
    }
    package func releaseHeldUpload() {
        let release = state.withLock { s -> (() -> Void)? in
            let action = s.uploadRelease
            s.uploadRelease = nil
            return action
        }
        release?()
    }

    package func setRefusedCommand(_ verb: String, reply: String?) {
        state.withLock { $0.refusedCommands[verb.uppercased()] = reply }
    }
    package func setRefusedPath(_ path: String, verb: String? = nil, reply: String?) {
        let key = verb.map { "\($0.uppercased()):\(path)" } ?? path
        state.withLock { $0.refusedPaths[key] = reply }
    }
    package func setOnDeleteCommand(_ handler: (@Sendable (String) -> Void)?) {
        state.withLock { $0.onDeleteCommand = handler }
    }
    package func addDirectory(_ path: String) {
        let normalized = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        state.withLock { $0.directories.insert(normalized) }
    }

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

    fileprivate func ensureInitialized(files initialFiles: [String: Data]) {
        state.withLock { s in
            guard !s.storageInitialized else { return }
            s.storageInitialized = true
            s.files = initialFiles
            for path in initialFiles.keys {
                let parts = path.split(separator: "/")
                if parts.count > 1 {
                    var prefix = ""
                    for part in parts.dropLast() {
                        prefix = prefix.isEmpty ? String(part) : "\(prefix)/\(part)"
                        s.directories.insert(prefix)
                    }
                }
            }
            for path in s.symlinks.keys {
                let parts = path.split(separator: "/")
                if parts.count > 1 {
                    var prefix = ""
                    for part in parts.dropLast() {
                        prefix = prefix.isEmpty ? String(part) : "\(prefix)/\(part)"
                        s.directories.insert(prefix)
                    }
                }
            }
            for dir in s.unreadableDirectories {
                s.directories.insert(dir)
            }
        }
    }

    fileprivate func withStorage<T>(_ body: (inout StorageView) -> T) -> T {
        state.withLock { s in
            var view = StorageView(
                files: s.files,
                modifiedTimes: s.modifiedTimes,
                directories: s.directories,
                symlinks: s.symlinks,
                modes: s.modes,
                perms: s.perms,
                defaultFilePerm: s.defaultFilePerm,
                defaultDirPerm: s.defaultDirPerm,
                refusedCommands: s.refusedCommands,
                refusedPaths: s.refusedPaths,
                onDeleteCommand: s.onDeleteCommand
            )
            let result = body(&view)
            s.files = view.files
            s.modifiedTimes = view.modifiedTimes
            s.directories = view.directories
            s.symlinks = view.symlinks
            s.modes = view.modes
            return result
        }
    }

    fileprivate struct StorageView {
        var files: [String: Data]
        var modifiedTimes: [String: Date]
        var directories: Set<String>
        var symlinks: [String: String]
        var modes: [String: UInt16]
        let perms: [String: String]
        let defaultFilePerm: String?
        let defaultDirPerm: String?
        let refusedCommands: [String: String]
        let refusedPaths: [String: String]
        let onDeleteCommand: ((String) -> Void)?

        func refusal(for verb: String, path: String) -> String? {
            if let specific = refusedPaths["\(verb.uppercased()):\(path)"] { return specific }
            if let byPath = refusedPaths[path] { return byPath }
            return refusedCommands[verb.uppercased()]
        }

        func perm(for path: String, isDir: Bool) -> String? {
            if let explicit = perms[path] { return explicit }
            return isDir ? defaultDirPerm : defaultFilePerm
        }

        func isDirectory(_ path: String) -> Bool {
            path.isEmpty
                || directories.contains(path)
                || files.keys.contains { $0.hasPrefix(path + "/") }
                || symlinks.keys.contains { $0.hasPrefix(path + "/") }
        }

        func exists(_ path: String) -> Bool {
            isDirectory(path) || files[path] != nil || symlinks[path] != nil
        }
    }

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

    fileprivate func cancelPendingUploads(for path: String) {
        let sessions = state.withLock { $0.activeSessions }
        for session in sessions {
            session.cancelPendingUpload(for: path)
        }
    }

    fileprivate func takeHoldUpload(release: @escaping @Sendable () -> Void) -> Bool {
        let (held, waiters) = state.withLock { s -> (Bool, [CheckedContinuation<Void, Never>]) in
            guard s.holdNextUpload else { return (false, []) }
            s.holdNextUpload = false
            s.uploadStarted = true
            s.uploadRelease = release
            let waiting = s.uploadStartedWaiters
            s.uploadStartedWaiters.removeAll()
            return (true, waiting)
        }
        for waiter in waiters { waiter.resume() }
        return held
    }

    fileprivate func takeDropUploadAfterBytes() -> Int? {
        state.withLock { s in
            defer { s.dropUploadAfterBytes = nil }
            return s.dropUploadAfterBytes
        }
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
    certificate: ClientIdentity? = nil,
    dataCertificate: ClientIdentity? = nil,
    isolation: isolated (any Actor)? = #isolation,
    run: (URL) async throws -> Void
) async throws {
    // The identity never changes, but its type predates Sendable.
    nonisolated(unsafe) let identity =
        scheme == "ftp" ? nil : try (certificate ?? ClientIdentity(named: "loopback.test")).securityIdentity
    nonisolated(unsafe) let dataIdentity = dataCertificate?.securityIdentity ?? identity
    @Sendable func parameters(data: Bool = false) -> NWParameters {
        guard let identity = data ? dataIdentity : identity else { return .tcp }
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
            dataParameters: { parameters(data: true) }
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
    private let controller: FTPServerController
    private let dataParameters: @Sendable () -> NWParameters
    private var input = Data()
    private var user = ""
    private var directory = ""
    private var pendingRenameSource: String?
    private var listener: NWListener?
    private var dataConnection: NWConnection?
    /// What to send once the client opens the data connection.
    private var outgoing: Data?
    private var holdingTransfer = false
    private var pendingRestartOffset: Int?
    private var incomingUpload:
        (path: String, offset: Int, buffer: Data, dropAfterBytes: Int?, holding: Bool, finishedEOF: Bool)?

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
        self.controller = controller ?? FTPServerController()
        self.controller.ensureInitialized(files: files)
        self.dataParameters = dataParameters
    }

    func start(greets: Bool) {
        control.start(queue: queue)
        if !controller.accept(self) {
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

    func cancelPendingUpload(for path: String) {
        queue.async { [self] in
            guard incomingUpload?.path == path else { return }
            incomingUpload = nil
            dataConnection?.cancel()
            dataConnection = nil
            listener?.cancel()
        }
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
                incomingUpload = nil
                controller.remove(self)
                listener?.cancel()
                return control.cancel()
            }
            input.append(data)
            while let end = input.firstIndex(of: 0x0A) {
                let line = String(decoding: input[..<end], as: UTF8.self).trimmingCharacters(in: .newlines)
                input = Data(input[input.index(after: end)...])
                let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
                if parts.isEmpty { continue }
                if controller.recordCommand(line, verb: parts[0]) == true {
                    controller.remove(self)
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
        let loginDir = controller.loginDirectory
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
        let loginDir = controller.loginDirectory.trimmingCharacters(
            in: CharacterSet(charactersIn: "/")
        )
        let combined = [loginDir, directory].filter { !$0.isEmpty }.joined(separator: "/")
        return "/" + combined
    }

    private func answer(_ command: String, _ argument: String) {
        let path = resolve(argument)
        let unreadable = controller.unreadableDirectories
        let isDirectory = controller.withStorage { $0.isDirectory(path) } || unreadable.contains(path)
        switch command {
        case "USER":
            user = argument
            reply("331 Password?")
        case "PASS":
            let isRight = login.map { $0 == ServerLogin(user: user, password: argument) } ?? true
            if isRight { controller.recordLogin() }
            reply(isRight ? "230 Welcome" : "530 Who are you?")
        case "TYPE", "PBSZ", "PROT": reply("200 Done")
        case "NOOP": reply("200 OK")
        case "PWD":
            let escaped = currentPWD().replacingOccurrences(of: "\"", with: "\"\"")
            reply("257 \"\(escaped)\" is current directory.")
        case "QUIT":
            controller.remove(self)
            control.send(
                content: Data("221 Bye\r\n".utf8),
                contentContext: .finalMessage,
                isComplete: true,
                completion: .contentProcessed { [control] _ in control.cancel() }
            )
        case "FEAT" where isModern:
            let extras = controller.extraFeatures
            let lines = (["MLST type*;size*;modify*;perm*;unix.mode*;"] + extras).map { " \($0)\r\n" }
                .joined()
            reply("211-Features\r\n\(lines)211 End")
        case "REST" where isModern:
            let supportsRest = controller.extraFeatures.contains {
                $0.uppercased().contains("REST") && $0.uppercased().contains("STREAM")
            }
            guard supportsRest else { return reply("500 REST not supported") }
            guard let offset = Int(argument.trimmingCharacters(in: .whitespaces)), offset >= 0 else {
                return reply("501 Invalid offset")
            }
            pendingRestartOffset = offset
            reply("350 Restarting at \(offset)")
        case "MFMT" where isModern:
            let supportsMFMT = controller.extraFeatures.contains {
                $0.uppercased().hasPrefix("MFMT")
            }
            guard supportsMFMT else { return reply("500 MFMT not supported") }
            let mfmtParts = argument.split(separator: " ", maxSplits: 1).map(String.init)
            guard mfmtParts.count == 2, let date = Self.parseMFMTDate(mfmtParts[0]) else {
                return reply("501 Syntax error in parameters")
            }
            let targetPath = resolve(mfmtParts[1])
            let updated = controller.withStorage { s -> Bool in
                guard s.exists(targetPath) else { return false }
                s.modifiedTimes[targetPath] = date
                return true
            }
            reply(updated ? "213 Modify=\(mfmtParts[0]); \(targetPath)" : "550 No such file")
        case "SIZE" where isModern:
            let size = controller.withStorage { $0.files[path]?.count }
            reply(size.map { "213 \($0)" } ?? "550 No such file")
        case "AVBL" where isModern:
            if let bytes = controller.availableSpace {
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
            if let refusal = controller.withStorage({ $0.refusal(for: "MKD", path: path) }) {
                return reply(refusal)
            }
            let created = controller.withStorage { s -> Bool in
                if s.exists(path) { return false }
                s.directories.insert(path)
                return true
            }
            reply(created ? "257 \"/\(path)\" created" : "550 File exists")
        case "RNFR":
            if let refusal = controller.withStorage({ $0.refusal(for: "RNFR", path: path) }) {
                pendingRenameSource = nil
                return reply(refusal)
            }
            guard controller.withStorage({ $0.exists(path) }) else {
                pendingRenameSource = nil
                return reply("550 No such file or directory")
            }
            pendingRenameSource = path
            reply("350 Ready for RNTO")
        case "RNTO":
            guard let source = pendingRenameSource else {
                return reply("503 Bad sequence of commands")
            }
            pendingRenameSource = nil
            if let refusal = controller.withStorage({ $0.refusal(for: "RNTO", path: source) }) {
                return reply(refusal)
            }
            if let refusal = controller.withStorage({ $0.refusal(for: "RNTO", path: path) }) {
                return reply(refusal)
            }
            // Intentionally allows RFC 959 silent replacement when destination exists.
            controller.withStorage { s in
                if let data = s.files.removeValue(forKey: source) {
                    s.files[path] = data
                } else if let target = s.symlinks.removeValue(forKey: source) {
                    s.symlinks[path] = target
                } else if s.directories.contains(source) {
                    s.directories.remove(source)
                    s.directories.insert(path)
                    let oldPrefix = source + "/"
                    let newPrefix = path + "/"
                    for (k, v) in Array(s.files) where k.hasPrefix(oldPrefix) {
                        s.files.removeValue(forKey: k)
                        s.files[newPrefix + k.dropFirst(oldPrefix.count)] = v
                    }
                    for d in Array(s.directories) where d.hasPrefix(oldPrefix) {
                        s.directories.remove(d)
                        s.directories.insert(newPrefix + d.dropFirst(oldPrefix.count))
                    }
                    for (k, v) in Array(s.symlinks) where k.hasPrefix(oldPrefix) {
                        s.symlinks.removeValue(forKey: k)
                        s.symlinks[newPrefix + k.dropFirst(oldPrefix.count)] = v
                    }
                }
            }
            reply("250 Rename successful")
        case "DELE":
            controller.withStorage { $0.onDeleteCommand?(path) }
            if let refusal = controller.withStorage({ $0.refusal(for: "DELE", path: path) }) {
                return reply(refusal)
            }
            if incomingUpload?.path == path {
                incomingUpload = nil
                dataConnection?.cancel()
                dataConnection = nil
                listener?.cancel()
            }
            controller.cancelPendingUploads(for: path)
            let removed = controller.withStorage { s -> Bool in
                if s.files.removeValue(forKey: path) != nil { return true }
                if s.symlinks.removeValue(forKey: path) != nil { return true }
                return false
            }
            reply(removed ? "250 Deleted" : "550 No such file")
        case "RMD":
            controller.withStorage { $0.onDeleteCommand?(path) }
            if let refusal = controller.withStorage({ $0.refusal(for: "RMD", path: path) }) {
                return reply(refusal)
            }
            let status = controller.withStorage { s -> String in
                guard s.directories.contains(path) else { return "550 No such directory" }
                let prefix = path + "/"
                let nonEmpty =
                    s.files.keys.contains { $0.hasPrefix(prefix) }
                    || s.directories.contains { $0.hasPrefix(prefix) }
                    || s.symlinks.keys.contains { $0.hasPrefix(prefix) }
                if nonEmpty { return "550 Directory not empty" }
                s.directories.remove(path)
                return "250 Removed"
            }
            reply(status)
        case "SITE":
            let siteParts = argument.split(separator: " ", maxSplits: 2).map(String.init)
            if siteParts.count == 3, siteParts[0].uppercased() == "CHMOD",
                let mode = UInt16(siteParts[1], radix: 8)
            {
                let targetPath = resolve(siteParts[2])
                guard controller.extraFeatures.contains(where: { $0.uppercased().contains("CHMOD") }) else {
                    return reply("500 SITE CHMOD not supported")
                }
                if let refusal = controller.withStorage({ $0.refusal(for: "CHMOD", path: targetPath) }) {
                    return reply(refusal)
                }
                let updated = controller.withStorage { s -> Bool in
                    guard s.exists(targetPath) else { return false }
                    s.modes[targetPath] = mode & 0o7777
                    return true
                }
                reply(updated ? "200 Permissions updated" : "550 No such file")
            } else {
                reply("500 Unknown SITE command")
            }
        case "MLST" where isModern:
            let entryLine = controller.withStorage { s -> String? in
                let name = path.split(separator: "/").last.map(String.init) ?? path
                let modifyFact = s.modifiedTimes[path].map { "modify=\(Self.formatMFMTDate($0));" } ?? ""
                if let target = s.symlinks[path] {
                    let perm = s.perm(for: path, isDir: false).map { "perm=\($0);" } ?? ""
                    return "type=OS.unix=slink:\(target);size=0;\(modifyFact)\(perm) \(name)"
                }
                if let data = s.files[path] {
                    let perm = s.perm(for: path, isDir: false).map { "perm=\($0);" } ?? ""
                    let mode = s.modes[path].map { String(format: "unix.mode=%04o;", $0) } ?? ""
                    return "type=file;size=\(data.count);\(modifyFact)\(perm)\(mode) \(name)"
                }
                if s.isDirectory(path) {
                    let perm = s.perm(for: path, isDir: true).map { "perm=\($0);" } ?? ""
                    let mode = s.modes[path].map { String(format: "unix.mode=%04o;", $0) } ?? ""
                    return "type=dir;size=0;\(modifyFact)\(perm)\(mode) \(name)"
                }
                return nil
            }
            if let entryLine {
                reply("250-Listing\r\n \(entryLine)\r\n250 End")
            } else {
                reply("550 No such file")
            }
        case "RETR":
            guard let file = controller.withStorage({ $0.files[path] }) else {
                pendingRestartOffset = nil
                return reply("550 No such file")
            }
            let offset = pendingRestartOffset ?? 0
            pendingRestartOffset = nil
            let slice = offset > 0 ? Data(file.dropFirst(min(offset, file.count))) : file
            transfer(slice, mayHold: true)
        case "STOR":
            let offset = pendingRestartOffset ?? 0
            pendingRestartOffset = nil
            if let refusal = controller.withStorage({ $0.refusal(for: "STOR", path: path) }) {
                return reply(refusal)
            }
            let dropAfter = controller.takeDropUploadAfterBytes()
            reply("150 Ok to send data")
            incomingUpload = (
                path: path,
                offset: offset,
                buffer: Data(),
                dropAfterBytes: dropAfter,
                holding: false,
                finishedEOF: false
            )
            let isHeld = controller.takeHoldUpload { [weak self] in
                guard let self else { return }
                queue.async {
                    guard var upload = self.incomingUpload else { return }
                    upload.holding = false
                    self.incomingUpload = upload
                    if upload.finishedEOF {
                        self.commitUpload(upload)
                    }
                }
            }
            if isHeld {
                incomingUpload?.holding = true
            }
            startReceivingUpload()
        case "MLSD" where isModern:
            transfer(
                listing { type, size, name, linkTarget, perm, mode, modified in
                    let permFact = perm.map { "perm=\($0);" } ?? ""
                    let modeFact = mode.map { String(format: "unix.mode=%04o;", $0) } ?? ""
                    let modFact = modified.map { "modify=\(Self.formatMFMTDate($0));" } ?? ""
                    if let linkTarget {
                        return
                            "type=OS.unix=slink:\(linkTarget);size=0;\(modFact)\(permFact)\(modeFact) \(name)"
                    } else {
                        return "type=\(type);size=\(size);\(modFact)\(permFact)\(modeFact) \(name)"
                    }
                },
                mayHoldListing: true
            )
        case "LIST":
            transfer(
                listing { type, size, name, linkTarget, _, _, _ in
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
        _ line: (
            _ type: String, _ size: Int, _ name: String, _ linkTarget: String?, _ perm: String?,
            _ mode: UInt16?, _ modified: Date?
        ) -> String
    ) -> Data {
        let start = directory.isEmpty ? "" : directory + "/"
        var lines: Set<String> = []
        controller.withStorage { s in
            for (path, data) in s.files where path.hasPrefix(start) {
                let parts = path.dropFirst(start.count).split(separator: "/")
                let name = String(parts[0])
                let fullPath = start + name
                let isDir = parts.count > 1
                lines.insert(
                    line(
                        isDir ? "dir" : "file",
                        isDir ? 0 : data.count,
                        name,
                        nil,
                        s.perm(for: fullPath, isDir: isDir),
                        s.modes[fullPath],
                        s.modifiedTimes[fullPath]
                    )
                )
            }
            for dir in s.directories where dir.hasPrefix(start) && !dir.isEmpty {
                let parts = dir.dropFirst(start.count).split(separator: "/")
                guard let first = parts.first else { continue }
                let name = String(first)
                let fullPath = start + name
                lines.insert(
                    line(
                        "dir",
                        0,
                        name,
                        nil,
                        s.perm(for: fullPath, isDir: true),
                        s.modes[fullPath],
                        s.modifiedTimes[fullPath]
                    )
                )
            }
            for (linkPath, target) in s.symlinks where linkPath.hasPrefix(start) {
                let parts = linkPath.dropFirst(start.count).split(separator: "/")
                let name = String(parts[0])
                let fullPath = start + name
                if parts.count == 1 {
                    lines.insert(
                        line(
                            "link",
                            0,
                            name,
                            target,
                            s.perm(for: fullPath, isDir: false),
                            s.modes[fullPath],
                            s.modifiedTimes[fullPath]
                        )
                    )
                } else {
                    lines.insert(
                        line(
                            "dir",
                            0,
                            name,
                            nil,
                            s.perm(for: fullPath, isDir: true),
                            s.modes[fullPath],
                            s.modifiedTimes[fullPath]
                        )
                    )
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
            startReceivingUpload()
        }
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            if case .ready = state, let port = listener?.port { self?.reply(text(port.rawValue)) }
        }
        listener.start(queue: queue)
    }

    private func transfer(_ data: Data, mayHold: Bool = false, mayHoldListing: Bool = false) {
        reply("150 Here it comes")
        outgoing = data
        if mayHold {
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
        if mayHoldListing {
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

    private func startReceivingUpload() {
        guard incomingUpload != nil, let connection = dataConnection else { return }
        receiveUploadChunk(from: connection)
    }

    private func receiveUploadChunk(from connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) {
            [weak self] data, _, isComplete, error in
            guard let self, var upload = self.incomingUpload else { return }
            if let data, !data.isEmpty {
                upload.buffer.append(data)
                if let limit = upload.dropAfterBytes, upload.buffer.count >= limit {
                    let partial = Data(upload.buffer.prefix(limit))
                    self.writeUploadBytes(partial, to: upload.path, offset: upload.offset)
                    self.incomingUpload = nil
                    self.dataConnection = nil
                    self.listener?.cancel()
                    connection.cancel()
                    self.controller.remove(self)
                    self.control.cancel()
                    return
                }
            }
            if error != nil {
                self.incomingUpload = nil
                self.dataConnection = nil
                self.listener?.cancel()
                connection.cancel()
                return
            }
            if isComplete {
                upload.finishedEOF = true
                self.incomingUpload = upload
                self.dataConnection = nil
                self.listener?.cancel()
                connection.cancel()
                if !upload.holding {
                    self.commitUpload(upload)
                }
                return
            }
            self.incomingUpload = upload
            self.receiveUploadChunk(from: connection)
        }
    }

    private func writeUploadBytes(_ incoming: Data, to path: String, offset: Int) {
        controller.withStorage { s in
            if offset > 0, var existing = s.files[path] {
                if offset < existing.count {
                    existing = Data(existing.prefix(offset))
                } else if offset > existing.count {
                    existing.append(Data(count: offset - existing.count))
                }
                existing.append(incoming)
                s.files[path] = existing
            } else {
                s.files[path] = incoming
            }
            // Ensure ancestor directories exist.
            let parts = path.split(separator: "/")
            if parts.count > 1 {
                var prefix = ""
                for part in parts.dropLast() {
                    prefix = prefix.isEmpty ? String(part) : "\(prefix)/\(part)"
                    s.directories.insert(prefix)
                }
            }
        }
    }

    private func commitUpload(
        _ upload: (
            path: String, offset: Int, buffer: Data, dropAfterBytes: Int?, holding: Bool, finishedEOF: Bool
        )
    ) {
        incomingUpload = nil
        writeUploadBytes(upload.buffer, to: upload.path, offset: upload.offset)
        reply("226 Transfer complete")
    }

    private static func formatMFMTDate(_ date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return String(
            format: "%04d%02d%02d%02d%02d%02d",
            parts.year ?? 1970,
            parts.month ?? 1,
            parts.day ?? 1,
            parts.hour ?? 0,
            parts.minute ?? 0,
            parts.second ?? 0
        )
    }

    private static func parseMFMTDate(_ text: String) -> Date? {
        let digits = Array(text.utf8.prefix(14))
        guard digits.count == 14, digits.allSatisfy({ (0x30...0x39).contains($0) }) else { return nil }
        func num(_ start: Int, _ len: Int) -> Int? {
            Int(String(decoding: digits[start..<(start + len)], as: UTF8.self))
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let comps = DateComponents(
            timeZone: .gmt,
            year: num(0, 4),
            month: num(4, 2),
            day: num(6, 2),
            hour: num(8, 2),
            minute: num(10, 2),
            second: num(12, 2)
        )
        return calendar.date(from: comps)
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
