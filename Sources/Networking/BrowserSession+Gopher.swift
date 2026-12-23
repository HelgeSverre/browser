import Foundation

extension BrowserSession {
    /// A Gopher document gets no origin, scripts, cookies or requests of its own. Its images arrive as
    /// `data:` URLs made from the body, and its styles are inline.
    private static let gopherPolicy =
        "sandbox allow-forms allow-popups allow-downloads allow-top-navigation-by-user-activation; "
        + "default-src 'none'; img-src data:; style-src 'unsafe-inline'"

    /// Loads a top-level Gopher document. Every other request takes the HTTP path, which rejects the
    /// scheme, also when a redirect leads to it.
    func navigateGopher(
        to url: URL,
        requestPolicy: ResourceRequestPolicy?,
        downloadFolder: URL?,
        inspector: NetworkLog.Source?
    ) async throws -> Response {
        let hop = inspector?.begin(url)
        do {
            try Task.checkCancellation()
            guard let address = GopherAddress(url) else { throw URLError(.badURL) }
            guard address.isSupported else { throw URLError(.unsupportedURL) }
            guard !automation.offline else { throw BrowserSessionError.offline }
            guard !automation.isBlocked(url) else { throw BrowserSessionError.blockedByClient }
            guard !HTTPOrigin.blocks(port: address.port), requestPolicy?.allows(url) ?? true
            else { throw BrowserSessionError.policyRejected }
            // The document asks for the words first.
            if address.isSearch, address.search == nil {
                let form = Self.gopherResponse(url, fields: ["Content-Type": [GopherAddress.menuType]])
                hop?.finish(form)
                return form
            }
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
            hop?.prepare(&request)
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
            var response = Self.gopherResponse(
                url,
                fields: responseHeaders(result.response).fields,
                data: result.data
            )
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
            return response
        } catch {
            hop?.fail(error)
            throw error
        }
    }

    private static func gopherResponse(_ url: URL, fields: [String: [String]], data: Data = Data())
        -> Response
    {
        var headers = fields
        headers["Content-Security-Policy"] = [gopherPolicy]
        return Response(data: data, url: url, status: 200, mimeType: nil, headers: headers)
    }
}
