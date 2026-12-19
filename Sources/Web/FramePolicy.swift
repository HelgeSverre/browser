import DOM
import Foundation
import Networking

enum FrameLoadError: Error, Equatable, Sendable {
    case unsupportedSandbox
}

struct FrameSandbox: Equatable, Sendable {
    let allowsScripts: Bool
    let preservesOrigin: Bool
    let allowsForms: Bool

    static func parse(_ value: String?) -> FrameSandbox? {
        guard let value else {
            return FrameSandbox(allowsScripts: true, preservesOrigin: true, allowsForms: true)
        }
        let tokens = Set(classTokens(value.asciiLowercased))
        // Accept allow-popups on the container. Creating a popup still
        // requires an auxiliary browsing context, which frames do not own.
        // Popup escape is equally inert here, but accepting the standard token
        // keeps the surrounding origin and script flags intact.
        let supported = [
            "allow-same-origin", "allow-scripts", "allow-forms", "allow-popups",
            "allow-popups-to-escape-sandbox",
        ]
        guard tokens.isSubset(of: supported) else { return nil }
        return FrameSandbox(
            allowsScripts: tokens.contains("allow-scripts"),
            preservesOrigin: tokens.contains("allow-same-origin"),
            allowsForms: tokens.contains("allow-forms")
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
    let submission: FormNavigation?
    private let source: URL
    private let opaqueInitiator: Bool
    private let initiatingHints: ClientHintContext?

    init(
        embedderURL: URL,
        ancestorURLs: [URL] = [],
        policy: ScriptPolicy? = nil,
        sandbox: String? = nil,
        topLevelURL: URL? = nil,
        referrerPolicy: ReferrerPolicy? = nil,
        submission: FormNavigation? = nil,
        initiator: Page? = nil
    ) {
        self.embedderURL = embedderURL
        self.ancestorURLs = ancestorURLs
        self.topLevelURL = topLevelURL ?? ancestorURLs.last ?? embedderURL
        self.sandbox = FrameSandbox.parse(sandbox)
        self.submission = submission
        // A child location assignment uses that document's request settings.
        // Embedding and inherited permissions still come from the parent.
        source = submission?.source ?? initiator?.url ?? embedderURL
        opaqueInitiator = submission?.opaqueInitiator ?? initiator?.sandboxedOrigin ?? false
        initiatingHints = initiator?.framePolicy?.network?.clientHints
        self.referrerPolicy =
            submission?.referrerPolicy ?? initiator?.framePolicy?.referrerPolicy ?? referrerPolicy ?? policy?
            .referrerPolicy
            ?? .strictOriginWhenCrossOrigin
        network = policy?.network
        sourceLists = policy?.frameSources ?? []
    }

    func load(_ url: URL, using session: BrowserSession) async throws -> Response {
        let inspector = network?.source(.document, from: source, policy: "Frame policy")
        guard sandbox != nil else {
            inspector?.begin(url, method: submission?.post == nil ? "GET" : "POST").fail(
                BrowserSessionError.policyRejected
            )
            throw FrameLoadError.unsupportedSandbox
        }
        return try await session.fetch(
            url,
            topLevel: topLevelURL,
            requestPolicy: requestPolicy,
            referrer: source,
            referrerPolicy: referrerPolicy,
            secureContext: source,
            inspector: inspector,
            formPost: submission?.post,
            opaqueInitiator: opaqueInitiator,
            clientHints: initiatingHints ?? network?.clientHints,
            timingForDocument: true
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
        (submission?.allows(url) ?? true)
            && sourceLists.allSatisfy { $0.allowsExternal(url, documentURL: embedderURL) }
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
