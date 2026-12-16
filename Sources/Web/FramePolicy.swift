import Foundation
import Networking

enum FrameLoadError: Error, Equatable, Sendable {
    case unsupportedSandbox
}

struct FrameSandbox: Equatable, Sendable {
    let allowsScripts: Bool
    let preservesOrigin: Bool

    static func parse(_ value: String?) -> FrameSandbox? {
        guard let value else { return FrameSandbox(allowsScripts: true, preservesOrigin: true) }
        let tokens = Set(value.lowercased().split(whereSeparator: { $0.isWhitespace }).map(String.init))
        let supported = ["allow-same-origin", "allow-scripts"]
        guard tokens.isSubset(of: supported) else { return nil }
        return FrameSandbox(
            allowsScripts: tokens.contains("allow-scripts"),
            preservesOrigin: tokens.contains("allow-same-origin")
        )
    }
}

/// Applies the embedder's request policy and the child response's embedding policy.
/// Frame lifecycle owns creating a child document only after `load` succeeds.
struct FramePolicy: Sendable {
    let embedderURL: URL
    let ancestorURLs: [URL]
    let topLevelURL: URL
    let sandbox: FrameSandbox?
    let referrerPolicy: ReferrerPolicy
    private let sourceLists: [CSPSourceList]
    let network: DocumentNetwork?

    init(
        embedderURL: URL,
        ancestorURLs: [URL] = [],
        policy: ScriptPolicy? = nil,
        sandbox: String? = nil,
        topLevelURL: URL? = nil,
        referrerPolicy: ReferrerPolicy? = nil
    ) {
        self.embedderURL = embedderURL
        self.ancestorURLs = ancestorURLs
        self.topLevelURL = topLevelURL ?? ancestorURLs.last ?? embedderURL
        self.sandbox = FrameSandbox.parse(sandbox)
        self.referrerPolicy = referrerPolicy ?? policy?.referrerPolicy ?? .strictOriginWhenCrossOrigin
        network = policy?.network
        sourceLists = policy?.frameSources ?? []
    }

    func load(_ url: URL, using session: BrowserSession) async throws -> Response {
        let inspector = network?.source(.document, from: embedderURL, policy: "Frame policy")
        guard sandbox != nil else {
            inspector?.begin(url).fail(BrowserSessionError.policyRejected)
            throw FrameLoadError.unsupportedSandbox
        }
        return try await session.fetch(
            url,
            topLevel: topLevelURL,
            requestPolicy: requestPolicy,
            referrer: embedderURL,
            referrerPolicy: referrerPolicy,
            secureContext: embedderURL,
            inspector: inspector
        )
    }

    var requestPolicy: ResourceRequestPolicy {
        ResourceRequestPolicy(
            checkRequest: { allowsNavigation(to: $0) },
            checkResponse: { allowsNavigation(to: $0.url) && allowsEmbedding($0) }
        )
    }

    private var embeddingURLs: [URL] { [embedderURL] + ancestorURLs }

    private func allowsNavigation(to url: URL) -> Bool {
        sourceLists.allSatisfy { $0.allowsExternal(url, documentURL: embedderURL) }
    }

    private func allowsEmbedding(_ response: Response) -> Bool {
        guard !(300..<400).contains(response.status) else { return true }
        let ancestorLists = response.headerValues(for: "Content-Security-Policy")
            .flatMap(splitCSPPolicies)
            .compactMap { cspDirectives(in: $0)["frame-ancestors"].map(CSPSourceList.init(tokens:)) }
        if !ancestorLists.isEmpty {
            return ancestorLists.allSatisfy { sourceList in
                embeddingURLs.allSatisfy { sourceList.allowsExternal($0, documentURL: response.url) }
            }
        }
        return allowsXFrameOptions(response)
    }

    private func allowsXFrameOptions(_ response: Response) -> Bool {
        let values = response.headerValues(for: "X-Frame-Options").flatMap { value in
            value.split(separator: ",").map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            }
        }
        if values.contains("DENY") { return false }
        guard values.contains("SAMEORIGIN") else { return true }
        return embeddingURLs.allSatisfy { matchesCSPOrigin($0, response.url) }
    }
}
