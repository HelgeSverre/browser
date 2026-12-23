import Foundation

/// Gopher and Gemini. Only a top-level navigation reaches them. Every other request takes the HTTP path,
/// which rejects their schemes, also when a redirect leads to one.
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
                guard let request = GeminiRequest(target) else { throw URLError(.badURL) }
                try checkNavigation(to: target, port: request.port, requestPolicy: requestPolicy)
                let known = knownServers.certificate(of: request.server, at: Date())
                let result = try await exchange(target, requestPolicy, downloadFolder, hop, expecting: known)
                if let presented = result.certificate {
                    if let known, result.isRefused {
                        throw ServerCertificateChanged(url: target, expected: known, presented: presented)
                    }
                    remember(presented, of: request.server)
                }
                guard let reply = result.response.gemini else { throw URLError(.badServerResponse) }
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

    /// The user accepts the certificate that a server changed to.
    package func accept(_ change: ServerCertificateChanged) {
        guard let request = GeminiRequest(change.url) else { return }
        remember(change.presented, of: request.server)
    }

    private func remember(_ certificate: ServerCertificate, of server: String) {
        let previous = knownServers
        knownServers.remember(certificate, of: server)
        if knownServers != previous { _ = writeKnownServers?(knownServers) }
    }

    private func checkNavigation(to url: URL, port: Int, requestPolicy: ResourceRequestPolicy?) throws {
        try Task.checkCancellation()
        guard !automation.offline else { throw BrowserSessionError.offline }
        guard !automation.isBlocked(url) else { throw BrowserSessionError.blockedByClient }
        guard !HTTPOrigin.blocks(port: port), requestPolicy?.allows(url) ?? true
        else { throw BrowserSessionError.policyRejected }
    }

    private struct ExchangeResult {
        let response: Response
        let certificate: ServerCertificate?
        /// Nothing was requested, because the certificate was not the expected one.
        let isRefused: Bool
    }

    private func exchange(
        _ url: URL,
        _ requestPolicy: ResourceRequestPolicy?,
        _ downloadFolder: URL?,
        _ hop: NetworkLog.Hop?,
        expecting known: ServerCertificate? = nil
    ) async throws -> ExchangeResult {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        hop?.prepare(&request)
        if let known { request.setValue(known.field, forHTTPHeaderField: LineProtocol.certificateField) }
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
        let result = try await collector.load(task)
        var handedOff = false
        defer { if result.pending != nil && !handedOff { collector.cancel(task) } }
        try Task.checkCancellation()
        var fields = responseHeaders(result.response).fields
        let certificate = fields.removeValue(forKey: LineProtocol.certificateField.lowercased())?.first
            .flatMap(ServerCertificate.init(field:))
        let isRefused = fields.removeValue(forKey: LineProtocol.refusalField.lowercased()) != nil
        var response = Self.document(url, fields: fields, data: result.data)
        response.gemini = GeminiReply(result.response)
        if isRefused {
            return ExchangeResult(response: response, certificate: certificate, isRefused: true)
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
        return ExchangeResult(response: response, certificate: certificate, isRefused: false)
    }

    private static func document(_ url: URL, fields: [String: [String]], data: Data = Data()) -> Response {
        var headers = fields
        headers["content-security-policy"] = [documentPolicy]
        return Response(data: data, url: url, status: 200, mimeType: nil, headers: headers)
    }
}
