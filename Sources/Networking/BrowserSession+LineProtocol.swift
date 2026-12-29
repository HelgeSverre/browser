import Foundation

/// Gopher, Gemini and file servers. Only a top-level navigation reaches them. Every other request takes the
/// HTTP path, which rejects their schemes, also when a redirect leads to one.
extension BrowserSession {
    /// The documents get no origin, scripts, cookies or requests of their own. Images arrive as `data:`
    /// URLs made from the body, and styles are inline.
    private static let documentPolicy =
        "sandbox allow-forms allow-popups allow-downloads allow-top-navigation-by-user-activation; "
        + "default-src 'none'; img-src data:; style-src 'unsafe-inline'"
    /// The protocol's own limit.
    private static let maximumGeminiRedirects = 5

    func navigateGopher(
        to url: URL,
        requestPolicy: ResourceRequestPolicy?,
        downloadFolder: URL?,
        inspector: NetworkLog.Source?
    ) async throws -> Response {
        let hop = inspector?.begin(url)
        do {
            guard let address = GopherAddress(url) else { throw URLError(.badURL) }
            guard address.isSupported else { throw URLError(.unsupportedURL) }
            try checkNavigation(to: url, port: address.port, requestPolicy: requestPolicy)
            // The document asks for the words first.
            if address.isSearch, address.search == nil {
                let form = Self.document(url, fields: ["content-type": [GopherAddress.menuType]])
                hop?.finish(form)
                return form
            }
            return try await exchange(url, requestPolicy, downloadFolder, hop).response
        } catch {
            hop?.fail(error)
            throw error
        }
    }

    func navigateGemini(
        to url: URL,
        requestPolicy: ResourceRequestPolicy?,
        downloadFolder: URL?,
        inspector: NetworkLog.Source?
    ) async throws -> Response {
        var target = url
        var redirects = 0
        while true {
            let hop = inspector?.begin(target)
            do {
                var connection = GeminiConnection()
                connection.proxy = geminiProxy.withLock { $0 }
                // An identity belongs to one server, and the proxy is another.
                if connection.proxy == nil,
                    let (identity, use) = credentials.withLock({ $0.identities.use(for: target) })
                {
                    connection.identity = identity
                    connection.allowsTLS12 = use.allowsTLS12
                }
                guard let request = GeminiRequest(target, over: connection) else {
                    throw URLError(.badURL)
                }
                let port = target.port ?? GeminiRequest.defaultPort
                try checkNavigation(to: target, port: port, requestPolicy: requestPolicy)
                connection.known = knownServers.certificate(of: request.server, at: Date())
                let result = try await exchange(target, requestPolicy, downloadFolder, hop, over: connection)
                if result.refusal == .exposedIdentity { throw IdentityWouldBeExposed(url: target) }
                if let presented = result.certificate {
                    if let known = connection.known, result.refusal == .changedCertificate {
                        throw ServerCertificateChanged(
                            url: target,
                            server: request.server,
                            expected: known,
                            presented: presented
                        )
                    }
                    remember(presented, of: request.server)
                }
                guard let reply = result.response.gemini?.reply else { throw URLError(.badServerResponse) }
                guard reply.kind == .redirect else { return result.response }
                guard !reply.message.isEmpty,
                    var next = URL(string: reply.message, relativeTo: target)?.absoluteURL
                else { throw URLError(.badServerResponse) }
                // Another protocol may not be encrypted. The document lets the user decide.
                guard next.isGeminiAddress else { return result.response }
                guard redirects < Self.maximumGeminiRedirects else {
                    throw BrowserSessionError.tooManyRedirects
                }
                if next.fragment == nil, let fragment = target.fragment(percentEncoded: true) {
                    next = URL(string: "\(next.absoluteString)#\(fragment)") ?? next
                }
                redirects += 1
                target = next
            } catch {
                hop?.fail(error)
                throw error
            }
        }
    }

    /// A user name in the address comes first, then the login of an earlier visit, then a saved one.
    func navigateFileServer(
        to url: URL,
        requestPolicy: ResourceRequestPolicy?,
        downloadFolder: URL?,
        inspector: NetworkLog.Source?
    ) async throws -> Response {
        guard let address = FileServerAddress(url), let place = address.url else { throw URLError(.badURL) }
        let hop = inspector?.begin(place)
        do {
            // The ports that web pages may not reach include those of these protocols.
            try checkNavigation(
                to: place,
                port: address.isDefaultPort ? nil : address.port,
                requestPolicy: requestPolicy
            )
            guard let login = login(for: address), let target = address.url(with: login) else {
                throw LoginRequired(url: place, server: address.server, user: address.user, message: nil)
            }
            do {
                let response = try await exchange(place, requestPolicy, downloadFolder, hop, sending: target)
                    .response
                if login != .anonymous { logins[address.server] = login }
                return response
            } catch let error as URLError where error.code == .userAuthenticationRequired {
                logins[address.server] = nil
                throw LoginRequired(
                    url: place,
                    server: address.server,
                    user: login == .anonymous ? nil : login.user,
                    message: error.localizedDescription
                )
            }
        } catch {
            hop?.fail(error)
            throw error
        }
    }

    private func login(for address: FileServerAddress) -> ServerLogin? {
        if let user = address.user, let password = address.password {
            return ServerLogin(user: user, password: password)
        }
        if let login = logins[address.server], address.user == nil || address.user == login.user {
            return login
        }
        if let saved = credentials.withLock({ $0.login(for: address.server, user: address.user) }) {
            return saved
        }
        return address.user == nil && address.service != .sftp ? .anonymous : nil
    }

    /// Uses the login for the server that asked for it, until the browser quits.
    package func signIn(_ login: ServerLogin, for question: LoginRequired) async {
        logins[question.server] = login
        await fileServerPool.clearRefusals(forServer: question.server)
    }

    /// Resolves the account credentials for a file server URL and returns the capabilities advertised
    /// at login (connecting if no cached capabilities exist yet).
    package func fileServerCapabilities(for url: URL) async throws -> FileServerCapabilities {
        let (address, login) = try resolvedFileServerLogin(for: url)
        return try await fileServerPool.capabilities(for: address, login: login)
    }

    /// Lists a directory on a file server through this session's connection pool.
    package func listFileServerDirectory(at url: URL) async throws -> (path: Data, listing: FileListing) {
        let (address, login) = try resolvedFileServerLogin(for: url)
        return try await fileServerPool.list(address, login: login)
    }

    /// Lists a single directory's entries through this session's pool without querying free space.
    package func listFileServerEntries(at url: URL) async throws -> (path: Data, listing: FileListing) {
        let (address, login) = try resolvedFileServerLogin(for: url)
        return try await fileServerPool.listDirectory(address, login: login)
    }

    /// Queries free bytes on a file server (`AVBL` on FTP, `statvfs@openssh.com` on SFTP) if offered.
    package func fileServerAvailableSpace(for url: URL) async throws -> Int64? {
        let (address, login) = try resolvedFileServerLogin(for: url)
        return try await fileServerPool.availableSpace(at: address, login: login)
    }

    /// Downloads a file from a file server directly into `downloadFolder` regardless of media type.
    package func downloadFileServerFile(at url: URL, to downloadFolder: URL) async throws -> Download? {
        guard let address = FileServerAddress(url), let place = address.url else { throw URLError(.badURL) }
        guard let login = login(for: address), let target = address.url(with: login) else {
            throw LoginRequired(url: place, server: address.server, user: address.user, message: nil)
        }
        let response = try await exchange(
            place,
            nil,
            downloadFolder,
            nil,
            sending: target,
            forceDownload: true
        ).response
        return response.download
    }

    /// Reads the target of a symbolic link on a file server on demand (e.g. SFTP `SSH_FXP_READLINK`).
    package func fileServerReadLink(for url: URL) async throws -> Data? {
        let (address, login) = try resolvedFileServerLogin(for: url)
        return try await fileServerPool.readLink(at: address, login: login)
    }

    /// Closes any kept connection for the server and account associated with `url`.
    package func disconnectFileServer(for url: URL) async {
        guard let address = FileServerAddress(url), let login = login(for: address) else { return }
        await fileServerPool.close(for: address, login: login)
    }

    /// Clears the in-memory login for `url`'s server and closes its pooled connection, returning a
    /// `LoginRequired` prompt for the caller to present immediately.
    @discardableResult
    package func forgetFileServerLogin(for url: URL) async -> LoginRequired? {
        guard let address = FileServerAddress(url), let place = address.url else { return nil }
        if let login = login(for: address) {
            await fileServerPool.close(for: address, login: login)
            await fileServerPool.clearRefusals(for: address, login: login)
        }
        await fileServerPool.clearRefusals(forServer: address.server)
        logins[address.server] = nil
        return LoginRequired(url: place, server: address.server, user: nil, message: nil)
    }

    /// Returns cached server refusal messages for `url`'s folder under the current login.
    package func fileServerRefusals(for url: URL) async -> [FileAction: String] {
        guard let address = FileServerAddress(url), let login = login(for: address) else { return [:] }
        return await fileServerPool.refusals(at: address.path, address: address, login: login)
    }

    /// Creates a `FileServerMutations` backend wired to this session's pool and active logins.
    package nonisolated func makeFileServerMutations() -> FileServerMutations {
        let pool = fileServerPool
        return FileServerMutations(pool: pool) { [weak self] address in
            await self?.resolvedLogin(for: address)
        }
    }

    /// Uploads local files and folders (recursively) to a file server folder via `withTransfer`.
    package func uploadToFileServer(
        localURLs: [URL],
        to destinationURL: URL,
        options: FileServerTransfers.UploadOptions = FileServerTransfers.UploadOptions(),
        onConflict: (@Sendable (FileTransferConflict) async -> FileTransferConflictDecision)? = nil,
        onState: @escaping @Sendable (FileTransferState) -> Void,
        stopToken: FileTransferStopToken = FileTransferStopToken()
    ) async -> FileTransferState {
        do {
            let (address, login) = try resolvedFileServerLogin(for: destinationURL)
            return await FileServerTransfers.upload(
                localURLs: localURLs,
                to: address,
                login: login,
                using: fileServerPool,
                options: options,
                onConflict: onConflict,
                onState: onState,
                stopToken: stopToken
            )
        } catch {
            let failed = FileTransferState.failed(error.localizedDescription)
            onState(failed)
            return failed
        }
    }

    /// Downloads remote files and folders (recursively) to `localFolder` via `withTransfer`.
    package func downloadFromFileServer(
        remoteURLs: [URL],
        to localFolder: URL,
        options: FileServerTransfers.DownloadOptions = FileServerTransfers.DownloadOptions(),
        onConflict: (@Sendable (FileTransferConflict) async -> FileTransferConflictDecision)? = nil,
        onState: @escaping @Sendable (FileTransferState) -> Void,
        stopToken: FileTransferStopToken = FileTransferStopToken()
    ) async -> FileTransferState {
        guard let first = remoteURLs.first else {
            let done = FileTransferState.completed(
                destination: localFolder,
                bytes: 0,
                summary: "Nothing to download"
            )
            onState(done)
            return done
        }
        do {
            let (_, login) = try resolvedFileServerLogin(for: first)
            return await FileServerTransfers.download(
                remoteURLs: remoteURLs,
                to: localFolder,
                login: login,
                using: fileServerPool,
                options: options,
                onConflict: onConflict,
                onState: onState,
                stopToken: stopToken
            )
        } catch {
            let failed = FileTransferState.failed(error.localizedDescription)
            onState(failed)
            return failed
        }
    }

    /// Duplicates a remote file by downloading and re-uploading via `withTransfer` when the server
    /// does not offer server-side `copy-data`.
    package func duplicateOnFileServerViaTransfer(
        itemURL: URL,
        toFolder destinationURL: URL,
        name: Data,
        mayRename: Bool = true,
        onState: @escaping @Sendable (FileTransferState) -> Void,
        stopToken: FileTransferStopToken = FileTransferStopToken()
    ) async -> FileTransferState {
        do {
            let (source, login) = try resolvedFileServerLogin(for: itemURL)
            guard let destination = FileServerAddress(destinationURL) else {
                let failed = FileTransferState.failed("Invalid destination address.")
                onState(failed)
                return failed
            }
            return await FileServerTransfers.duplicateViaTransfer(
                source: source,
                toFolder: destination,
                name: name,
                login: login,
                using: fileServerPool,
                mayRename: mayRename,
                onState: onState,
                stopToken: stopToken
            )
        } catch {
            let failed = FileTransferState.failed(error.localizedDescription)
            onState(failed)
            return failed
        }
    }

    private func resolvedLogin(for address: FileServerAddress) -> ServerLogin? {
        login(for: address)
    }

    /// Returns a `FilePlace` describing the server and currently active account for `url`, useful
    /// when a folder cannot be listed (e.g. permission refused).
    package func fileServerPlace(for url: URL) async -> FilePlace? {
        guard let address = FileServerAddress(url) else { return nil }
        let resolvedLogin = login(for: address)
        let account = resolvedLogin?.user ?? address.user ?? "anonymous"
        let cached =
            if let resolvedLogin {
                await fileServerPool.cachedCapabilities(for: address, login: resolvedLogin)
            } else {
                nil as FileServerCapabilities?
            }
        let offers = cached?.fileActions ?? FileServerCapabilities.ftpDefault.fileActions
        return FilePlace.server(
            address,
            account: account,
            offers: offers,
            isEncrypted: address.service != .ftp
        )
    }

    private func resolvedFileServerLogin(for url: URL) throws -> (FileServerAddress, ServerLogin) {
        guard let address = FileServerAddress(url), let place = address.url else { throw URLError(.badURL) }
        guard let login = login(for: address) else {
            throw LoginRequired(url: place, server: address.server, user: address.user, message: nil)
        }
        return (address, login)
    }

    /// The user accepts the certificate that a server changed to.
    package func accept(_ change: ServerCertificateChanged) {
        remember(change.presented, of: change.server)
    }

    private func remember(_ certificate: ServerCertificate, of server: String) {
        let previous = knownServers
        knownServers.remember(certificate, of: server)
        if knownServers != previous { _ = writeKnownServers?(knownServers) }
    }

    private func checkNavigation(to url: URL, port: Int?, requestPolicy: ResourceRequestPolicy?) throws {
        try Task.checkCancellation()
        guard !automation.offline else { throw BrowserSessionError.offline }
        guard !automation.isBlocked(url) else { throw BrowserSessionError.blockedByClient }
        guard port.map(HTTPOrigin.blocks) != true, requestPolicy?.allows(url) ?? true
        else { throw BrowserSessionError.policyRejected }
    }

    private struct ExchangeResult {
        let response: Response
        let certificate: ServerCertificate?
        var refusal: LineProtocol.Refusal?
    }

    /// - Parameter target: The address with the login, which stays out of the log and the response.
    private func exchange(
        _ url: URL,
        _ requestPolicy: ResourceRequestPolicy?,
        _ downloadFolder: URL?,
        _ hop: NetworkLog.Hop?,
        over connection: GeminiConnection? = nil,
        sending target: URL? = nil,
        forceDownload: Bool = false
    ) async throws -> ExchangeResult {
        var request = URLRequest(url: target ?? url, cachePolicy: .reloadIgnoringLocalCacheData)
        if forceDownload {
            request.setValue("1", forHTTPHeaderField: FileServerProtocol.forceDownloadHeader)
        }
        hop?.prepare(&request)
        let name = connection?.attach(to: &request)
        defer { name.map { _ = GeminiConnection.remove($0) } }
        let poolKey = target.map { _ in FileServerProtocol.attach(fileServerPool, to: &request) }
        defer { poolKey.map { _ = FileServerProtocol.removePool($0) } }
        let collector = ResponseCollector(
            limit: .max,
            downloadFolder: downloadFolder,
            transfers: downloadTransfers,
            hop: hop,
            streaming: false,
            allowCaching: false,
            timingForDocument: true
        )
        let task = session.dataTask(with: request)
        let fetchStart = ContinuousClock.now
        let result: ResponseCollector.Received
        do {
            result = try await collector.load(task)
        } catch {
            if let poolKey, let challenge = FileServerProtocol.removePool(poolKey) { throw challenge }
            throw error
        }
        var handedOff = false
        defer { if result.pending != nil && !handedOff { collector.cancel(task) } }
        try Task.checkCancellation()
        var fields = responseHeaders(result.response).fields
        let certificate = fields.removeValue(forKey: LineProtocol.certificateField.lowercased())?.first
            .flatMap(ServerCertificate.init(field:))
        let refusal = fields.removeValue(forKey: LineProtocol.refusalField.lowercased())?.first
            .flatMap(LineProtocol.Refusal.init)
        let isIncomplete = name.flatMap(GeminiConnection.remove)?.isIncomplete ?? false
        // A directory is only known as one after the request, and its address then ends with a slash.
        let place = fields.removeValue(forKey: "content-location")?.first.flatMap(URL.init(string:))
        var response = Self.document(place ?? url, fields: fields, data: result.data)
        if let refusal {
            return ExchangeResult(response: response, certificate: certificate, refusal: refusal)
        }
        response.gemini = GeminiReply(result.response).map {
            GeminiVisit(
                reply: $0,
                identity: connection?.identity?.id,
                proxy: connection?.proxy,
                isIncomplete: isIncomplete
            )
        }
        guard requestPolicy?.allows(response) ?? true else { throw BrowserSessionError.policyRejected }
        if let pending = result.pending {
            try collector.accept(response, pending: pending)
            handedOff = true
            response.download = pending.download
        } else {
            hop?.finish(response)
            response.navigationTiming = NavigationFetchTiming(
                restart: nil,
                redirectStart: nil,
                redirectEnd: nil,
                redirectCount: 0,
                fetchStart: fetchStart,
                result: result
            )
        }
        return ExchangeResult(response: response, certificate: certificate)
    }

    private static func document(_ url: URL, fields: [String: [String]], data: Data = Data()) -> Response {
        var headers = fields
        headers["content-security-policy"] = [documentPolicy]
        return Response(data: data, url: url, status: 200, mimeType: nil, headers: headers)
    }
}
