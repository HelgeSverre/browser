import DOM
import Foundation
import Networking

struct FrameSandbox: Equatable, Sendable {
    let allowsScripts: Bool
    let preservesOrigin: Bool
    let allowsForms: Bool
    let navigation: Navigation

    /// What a sandboxed document's navigations can still reach beyond its own subtree.
    struct Navigation: OptionSet, Sendable {
        let rawValue: UInt8

        /// No keyword restores this. It covers frames other than descendants and the top.
        static let otherFrames = Self(rawValue: 1 << 0)
        static let newWindows = Self(rawValue: 1 << 1)
        static let activatedTop = Self(rawValue: 1 << 2)
        static let unactivatedTop = Self(rawValue: 1 << 3)
        static let downloads = Self(rawValue: 1 << 4)
        static let unrestricted: Self = [
            .otherFrames, .newWindows, .activatedTop, .unactivatedTop, .downloads,
        ]
    }

    /// The tokens that `parse` acts on.
    static let supportedTokens: Set<String> = [
        "allow-downloads", "allow-forms", "allow-popups", "allow-same-origin", "allow-scripts",
        "allow-top-navigation", "allow-top-navigation-by-user-activation",
    ]

    static func policies(in headers: [String]) -> [Self] {
        headers.flatMap(splitCSPPolicies).compactMap {
            cspDirectives(in: $0)["sandbox"].map(Self.parse(tokens:))
        }
    }

    /// Parses a sandboxing directive per HTML §7.1.4. All sandboxing flags
    /// start set; recognized tokens clear their flag while unimplemented
    /// standard tokens and unknown tokens are ignored.
    static func parse(_ value: String?) -> FrameSandbox {
        guard let value else {
            return FrameSandbox(
                allowsScripts: true,
                preservesOrigin: true,
                allowsForms: true,
                navigation: .unrestricted
            )
        }
        return parse(tokens: classTokens(value))
    }

    static func parse(tokens: [String]) -> FrameSandbox {
        let flags = Set(tokens.map(\.asciiLowercased))
        var navigation: Navigation = []
        if flags.contains("allow-popups") { navigation.insert(.newWindows) }
        if flags.contains("allow-downloads") { navigation.insert(.downloads) }
        if flags.contains("allow-top-navigation-by-user-activation") { navigation.insert(.activatedTop) }
        if flags.contains("allow-top-navigation") {
            navigation.formUnion([.activatedTop, .unactivatedTop])
        }
        return FrameSandbox(
            allowsScripts: flags.contains("allow-scripts"),
            preservesOrigin: flags.contains("allow-same-origin"),
            allowsForms: flags.contains("allow-forms"),
            navigation: navigation
        )
    }
}

/// A link followed into a frame, with what its own document contributes to the request.
struct FrameLink {
    let url: URL
    let initiator: Page
    let referrerPolicy: ReferrerPolicy?
    let downloadFolder: URL?
}

/// Applies the embedder's request policy and the child response's embedding policy.
/// Frame lifecycle owns creating a child document only after `load` succeeds.
struct FramePolicy: Sendable {
    let embedderURL: URL
    let opaqueEmbedder: Bool
    let ancestorURLs: [URL]
    let topLevelURL: URL
    let sandbox: FrameSandbox
    let referrerPolicy: ReferrerPolicy
    private let sourceLists: [CSPSourceList]
    let network: DocumentNetwork?
    private let destination: RequestDestination
    let submission: FormNavigation?
    /// A link may load an embedding page's address, and shows an error document when it fails.
    let followsLink: Bool
    /// A reload re-requests the frame's active document, even when it matches an ancestor's address.
    let isReload: Bool
    let allowsDownloads: Bool
    private let downloadFolder: URL?
    private let source: URL
    private let opaqueInitiator: Bool
    private let initiatingHints: ClientHintContext?

    init(
        embedderURL: URL,
        ancestorURLs: [URL] = [],
        policy: ScriptPolicy? = nil,
        sandbox: String? = nil,
        isObject: Bool = false,
        topLevelURL: URL? = nil,
        referrerPolicy: ReferrerPolicy? = nil,
        submission: FormNavigation? = nil,
        initiator: Page? = nil,
        link: FrameLink? = nil,
        isReload: Bool = false
    ) {
        let initiator = link?.initiator ?? initiator
        followsLink = link != nil
        self.isReload = isReload
        allowsDownloads = link?.initiator.allowedNavigation.contains(.downloads) ?? false
        downloadFolder = link?.downloadFolder
        self.embedderURL = embedderURL
        opaqueEmbedder = policy?.opaqueOrigin ?? false
        self.ancestorURLs = ancestorURLs
        self.topLevelURL = topLevelURL ?? ancestorURLs.last ?? embedderURL
        self.sandbox = FrameSandbox.parse(sandbox)
        self.submission = submission
        // A location assignment or a link uses its own document's request settings.
        // Embedding and inherited permissions still come from the parent.
        source = submission?.source ?? initiator?.url ?? embedderURL
        opaqueInitiator =
            submission?.opaqueInitiator
            ?? initiator.map { $0.sandboxedOrigin || $0.inlineFrameContext.sandboxedOrigin } ?? false
        initiatingHints = initiator?.framePolicy?.network?.clientHints
        self.referrerPolicy =
            submission?.referrerPolicy
            ?? link?.referrerPolicy
            ?? initiator?.framePolicy?.referrerPolicy
            ?? referrerPolicy
            ?? policy?.referrerPolicy
            ?? .strictOriginWhenCrossOrigin
        destination = isObject ? .object : .iframe
        network = policy?.network
        sourceLists = (isObject ? policy?.objectSources : policy?.frameSources) ?? []
    }

    func load(_ url: URL, using session: BrowserSession) async throws -> Response {
        let inspector = network?.source(.document, from: source, policy: "Frame policy")
        return try await session.fetch(
            url,
            topLevel: topLevelURL,
            requestPolicy: requestPolicy,
            referrer: source,
            referrerPolicy: referrerPolicy,
            secureContext: source,
            destination: destination,
            inspector: inspector,
            formPost: submission?.post,
            opaqueInitiator: opaqueInitiator,
            clientHints: initiatingHints ?? network?.clientHints,
            timingForDocument: true,
            downloadFolder: downloadFolder
        )
    }

    var requestPolicy: ResourceRequestPolicy {
        ResourceRequestPolicy(
            checkRequest: { allowsNavigation(to: $0) },
            checkResponse: { allowsNavigation(to: $0.url) && allowsEmbedding($0) },
            filter: network?.filter
        )
    }

    private var embeddingURLs: [URL] { [embedderURL] + ancestorURLs }

    private func allowsNavigation(to url: URL) -> Bool {
        (submission?.allows(url, inFrame: true) ?? true)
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
