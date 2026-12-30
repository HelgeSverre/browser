import CSS
import Foundation
import Networking

/// A stylesheet response bound to the URL and origin it came from.
struct ExternalStyleSheet: Hashable, Sendable {
    private(set) var css: String
    let href: URL
    let originClean: Bool
    /// Rewritten references leave no source map for diagnostics.
    private(set) var rebased: Bool
    /// The policy for requests the sheet starts, which never inherit the document's.
    let referrerPolicy: ReferrerPolicy

    init(_ response: Response, client: (url: URL, opaque: Bool)) {
        let original = String(decoding: response.data, as: UTF8.self)
        css = Page.rebaseStyleSheet(original, at: response.url)
        href = response.url
        originClean =
            response.isCORS
            || (!client.opaque && !response.crossedOrigin && matchesCSPOrigin(response.url, client.url))
        rebased = css != original
        referrerPolicy = response.referrerPolicy ?? .strictOriginWhenCrossOrigin
    }

    /// The same sheet after CSSOM changed its rules.
    func edited(_ css: String) -> Self {
        var result = self
        result.css = css
        result.rebased = true
        return result
    }
}

/// The distinct sheets that an owner imports, directly or not, and how they apply.
struct ImportedStyleSheets: Hashable, Sendable {
    let sheets: [ExternalStyleSheet]
    let sequence: ImportSequence
}

/// Every sheet loaded for an owner, including those that cannot affect the cascade.
struct StyleSheetGraph: Sendable {
    private var graph: ImportGraph
    /// Nil for the text of a style element.
    private var sheets: [ExternalStyleSheet?]
    let root: Int

    init(_ graph: ImportGraph, sheets: [ExternalStyleSheet?], root: Int) {
        self.graph = graph
        self.sheets = sheets
        self.root = root
    }

    /// An owner without loaded imports.
    init(css: String) {
        let prelude = ImportPrelude(css: css)
        let targets = [Int?](repeating: nil, count: prelude.imports.count)
        self.init(ImportGraph([.init(prelude, addresses: [], targets: targets)]), sheets: [nil], root: 0)
    }

    subscript(sheet: Int) -> ExternalStyleSheet? { sheets[sheet] }
    func addresses(of sheet: Int) -> Set<Int> { graph.sheets[sheet].addresses }
    func targets(of sheet: Int) -> [Int?] { graph.sheets[sheet].targets }

    mutating func duplicate(_ sheet: Int) -> Int {
        sheets.append(sheets[sheet])
        return graph.duplicate(sheet)
    }

    mutating func update(_ sheet: Int, css: String?, targets: [Int?]) {
        graph.update(sheet, css: css, targets: targets)
        if let css { sheets[sheet] = sheets[sheet]?.edited(css) }
    }

    /// What the imports of a sheet add to the cascade. Throws only when the task is cancelled.
    func imports(of sheet: Int) throws -> ImportedStyleSheets? {
        guard !graph.sheets[sheet].targets.isEmpty else { return nil }
        let (sequence, used) = try graph.sequence(of: sheet)
        return ImportedStyleSheets(sheets: used.compactMap { sheets[$0] }, sequence: sequence)
    }
}

/// Everything that determines the parse of one author sheet.
struct StyleSheetContent: Hashable, Sendable {
    typealias Report = (_ property: String, _ line: Int, _ column: Int, _ sheet: ExternalStyleSheet?) -> Void

    var css: String
    /// The media attribute or list of the owner, empty for all media.
    var media = ""
    /// Without loaded imports the parser ignores every import.
    var imports: ImportedStyleSheets?
    /// The parent element of a `<style>` owner, used as the root for prelude-less `@scope`.
    var implicitScopeRoot: ObjectIdentifier? = nil

    /// Flattened source for inspection and font discovery. It omits the
    /// layers and conditions of the imports.
    var text: String {
        let body = ((imports?.sheets.map(\.css) ?? []) + [css]).joined(separator: "\n")
        return media.isEmpty ? body : "@media \(media) {\n\(body)\n}"
    }

    /// Each imported sheet is parsed once, however often it applies.
    func parse(
        viewportWidth: Double,
        preferences: MediaPreferences,
        report: Report = { _, _, _, _ in }
    ) -> ParsedAuthorStyleSheet {
        withoutActuallyEscaping(report) { report in
            let imported = imports.map { imports in
                (
                    imports.sequence,
                    imports.sheets.map { sheet in
                        StyleSheet.parseAuthorSheet(
                            sheet.css,
                            viewportWidth: viewportWidth,
                            preferences: preferences
                        ) { report($0, $1, $2, sheet) }
                    }
                )
            }
            return StyleSheet.parseAuthorSheet(
                css,
                media: media,
                imports: imported,
                viewportWidth: viewportWidth,
                preferences: preferences,
                implicitScopeRoot: implicitScopeRoot
            ) { report($0, $1, $2, nil) }
        }
    }
}

struct StyleSheetRequest: Hashable, Sendable {
    let url: URL
    var credentials: ScriptCredentials?
    var integrity = ""
    /// Authorizes the request of a link. CSS gives imports no nonce.
    var nonce: String?
    /// The document, or the importing sheet.
    let referrer: URL
    let referrerPolicy: ReferrerPolicy
}

extension StyleSheetRequest {
    init(
        _ link: DocumentStyleSheets.Link,
        nonce: String?,
        url: URL,
        document: URL,
        policy: ScriptPolicy
    ) {
        self.init(
            url: url,
            credentials: link.credentials,
            integrity: link.integrity,
            nonce: nonce,
            referrer: document,
            referrerPolicy: link.referrerPolicy ?? policy.referrerPolicy
        )
    }
}

extension Response {
    var isStyleSheet: Bool {
        guard url.isWebAddress else {
            // Local files have no media type metadata and use the stylesheet default.
            return mimeType == "text/css" || (url.isFileURL && mimeType == nil)
        }
        if let type = mimeType { return type == "text/css" }
        // The stylesheet default applies to absent or invalid metadata unless Fetch requires nosniff.
        return !requiresNoSniff
    }
}

/// Loads the sheets of a parsed document together with everything they import.
/// A sheet that fails leaves a gap in its parent, whose own rules still apply.
struct StyleSheetLoader {
    /// Requests with the same key share one download, keeping the `Referer`
    /// and referrer policy of the first request queued for that key.
    /// A link discovered before an opt-in or a meta policy can select a
    /// different response from a later link with the same URL.
    struct Key: Hashable, Sendable {
        let url: URL
        let credentials: ScriptCredentials?
        let integrity: String
        /// Authorizes the request of a link. CSS gives imports no nonce.
        let nonce: String?
        /// Index of the document policy in force where the owner was parsed.
        let policy: Int

        init(request: StyleSheetRequest, policy: Int) {
            url = request.url
            credentials = request.credentials
            integrity = request.integrity
            nonce = request.nonce
            self.policy = policy
        }
    }

    enum Owner: Sendable {
        case link(StyleSheetRequest, policy: Int)
        case style(css: String, base: URL, policy: Int)
    }

    struct Transfer: Sendable {
        let key: Key
        let response: Response
        let isImport: Bool
    }

    struct Loaded: Sendable {
        /// The sheet of a link. It stays nil when the request fails.
        fileprivate(set) var sheet: ExternalStyleSheet?
        /// Nil for an owner without imports.
        fileprivate(set) var imports: ImportedStyleSheets?
        fileprivate(set) var graph: StyleSheetGraph?
        /// Responses the document may observe, with the owner first.
        fileprivate(set) var transfers: [Transfer] = []
        fileprivate(set) var rejections: [(key: Key, violation: CSPResourceRejection)] = []
        fileprivate(set) var failed = false
    }

    /// The text of a style element, or a request shared by everything that makes it.
    private struct Source {
        let key: Key?
        let policy: Int
        var base: URL
        var referrer: URL
        var referrerPolicy: ReferrerPolicy
        /// The requested and final URL, without fragments.
        var addresses: Set<Int> = []
        var response: Response?
        var failedResponse: Response?
        var rejection: CSPResourceRejection?
        var sheet: ExternalStyleSheet?
        /// Nil until the source text is available.
        var prelude: ImportPrelude?
        /// The source for each import, or nil when it must not be fetched.
        var targets: [Int?] = []
        /// Addresses that every import chain to this source passes through. An
        /// import of any of them is circular wherever this source applies.
        var enclosing: Set<Int>?

        mutating func read(_ css: String) {
            let prelude = ImportPrelude(css: css)
            targets = Array(repeating: nil, count: prelude.imports.count)
            self.prelude = prelude
        }
    }

    /// Sources that differ only in the referrer of their request apply alike.
    private struct Identity: Hashable {
        let sheet: ExternalStyleSheet
        let addresses: Set<Int>
        let policy: Int
    }

    let resources: Resources
    let policies: [ScriptPolicy]
    let opaqueOrigin: Bool

    private var sources: [Source] = []
    private var indices: [Key: Int] = [:]
    private var queue: [(key: Key, request: StyleSheetRequest)] = []
    private var addresses: [Substring: Int] = [:]
    /// Sources whose text or enclosing sheets changed since their imports were read.
    private var changed: [Int] = []

    init(resources: Resources, policies: [ScriptPolicy], opaqueOrigin: Bool) {
        self.resources = resources
        self.policies = policies
        self.opaqueOrigin = opaqueOrigin
    }

    mutating func load(_ owners: [Owner]) async throws -> [Loaded] {
        try Task.checkCancellation()
        var roots: [Int] = []
        for owner in owners {
            let root: Int
            switch owner {
            case .link(let request, let policy):
                root = source(for: request, policy: policy)
            case .style(let css, let base, let policy):
                root = sources.count
                var source = Source(
                    key: nil,
                    policy: policy,
                    base: base,
                    referrer: resources.base,
                    referrerPolicy: policies[policy].referrerPolicy
                )
                source.read(css)
                sources.append(source)
            }
            roots.append(root)
            enclose(root, in: [])
        }
        try discoverImports()
        try await withThrowingTaskGroup(of: (Key, Result<Response, Error>).self) { group in
            var next = 0
            var available = resources.session.requestConcurrency
            while true {
                while available > 0, next < queue.count {
                    let entry = queue[next]
                    group.addTask { [resources, policies] in
                        let policy = policies[entry.key.policy]
                        do {
                            return (
                                entry.key,
                                .success(try await resources.styleSheet(entry.request, policy: policy))
                            )
                        } catch {
                            return (entry.key, .failure(error))
                        }
                    }
                    next += 1
                    available -= 1
                }
                guard let (key, result) = try await group.next() else { break }
                try Task.checkCancellation()
                available += 1
                guard let index = indices[key] else { continue }
                switch result {
                case .success(let response) where response.isStyleSheet:
                    receive(response, at: index)
                    try discoverImports()
                case .failure(let error as HTTPStatusError):
                    sources[index].failedResponse = error.response
                case .failure(let error as BrowserSessionError) where error == .policyRejected:
                    sources[index].rejection = policies[key.policy].styleSheetRejection(
                        key.url,
                        nonce: key.nonce
                    )
                default:
                    break
                }
            }
        }
        try Task.checkCancellation()
        return try assemble(roots)
    }

    private mutating func source(for request: StyleSheetRequest, policy: Int) -> Int {
        let key = Key(request: request, policy: policy)
        if let index = indices[key] { return index }
        let url = request.url
        let index = sources.count
        sources.append(
            Source(
                key: key,
                policy: policy,
                base: url,
                referrer: url,
                referrerPolicy: request.referrerPolicy,
                addresses: [address(url)]
            )
        )
        indices[key] = index
        queue.append((key, request))
        return index
    }

    private mutating func receive(_ response: Response, at index: Int) {
        let sheet = ExternalStyleSheet(response, client: (resources.base, opaqueOrigin))
        sources[index].response = response
        sources[index].sheet = sheet
        sources[index].addresses.insert(address(response.url))
        sources[index].base = response.url
        sources[index].referrer = response.url
        sources[index].referrerPolicy = sheet.referrerPolicy
        sources[index].read(sheet.css)
        changed.append(index)
    }

    private mutating func address(_ url: URL) -> Int {
        let key = url.absoluteString.prefix { $0 != "#" }
        let index = addresses[key] ?? addresses.count
        addresses[key] = index
        return index
    }

    /// Records another chain of enclosing sheets for a source.
    private mutating func enclose(_ index: Int, in chain: Set<Int>) {
        let previous = sources[index].enclosing
        let common = previous?.intersection(chain) ?? chain
        guard common.count != previous?.count else { return }
        sources[index].enclosing = common
        changed.append(index)
    }

    private mutating func discoverImports() throws {
        while let index = changed.popLast() {
            try Task.checkCancellation()
            let source = sources[index]
            guard let prelude = source.prelude, let enclosing = source.enclosing,
                enclosing.isDisjoint(with: source.addresses)
            else { continue }
            let chain = enclosing.union(source.addresses)
            for (position, rule) in prelude.imports.enumerated() {
                var target = source.targets[position]
                if target == nil, rule.isSupported, !rule.url.isEmpty,
                    let url = Resources.resolve(rule.url, relativeTo: source.base),
                    !chain.contains(address(url))
                {
                    let request = StyleSheetRequest(
                        url: url,
                        referrer: source.referrer,
                        referrerPolicy: source.referrerPolicy
                    )
                    target = self.source(for: request, policy: source.policy)
                    sources[index].targets[position] = target
                }
                if let target { enclose(target, in: chain) }
            }
        }
    }

    private func assemble(_ roots: [Int]) throws -> [Loaded] {
        let (graph, numbers, sheets) = importGraph()
        return try roots.map { root in
            var result = try observe(root)
            result.sheet = sources[root].sheet
            guard let number = numbers[root], sources[root].prelude?.imports.isEmpty == false else {
                return result
            }
            let loaded = StyleSheetGraph(graph, sheets: sheets, root: number)
            result.imports = try loaded.imports(of: number)
            result.graph = loaded
            return result
        }
    }

    /// Combines equal sources and drops those that failed.
    private func importGraph() -> (ImportGraph, numbers: [Int?], sheets: [ExternalStyleSheet?]) {
        var identities: [Identity: Int] = [:]
        var members: [[Int]] = []
        let numbers = sources.indices.map { index -> Int? in
            let source = sources[index]
            guard source.prelude != nil else { return nil }
            let identity = source.sheet.map {
                Identity(sheet: $0, addresses: source.addresses, policy: source.policy)
            }
            if let number = identity.flatMap({ identities[$0] }) {
                members[number].append(index)
                return number
            }
            if let identity { identities[identity] = members.count }
            members.append([index])
            return members.count - 1
        }
        let graph = ImportGraph(
            members.map { members in
                let first = sources[members[0]]
                return ImportGraph.Sheet(
                    first.prelude!,
                    addresses: first.addresses,
                    // An import that is circular in one member can apply in another.
                    targets: first.targets.indices.map { position in
                        members.lazy.compactMap { sources[$0].targets[position].flatMap { numbers[$0] } }
                            .first
                    }
                )
            }
        )
        return (graph, numbers, members.map { sources[$0[0]].sheet })
    }

    /// Collects the transfers of an owner and everything it imports.
    private func observe(_ root: Int) throws -> Loaded {
        var result = Loaded()
        var visited: Set<Int> = [root]
        // Resource Timing hides requests started by a sheet the document cannot read.
        var pending = [(index: root, isVisible: true)]
        while let (index, isVisible) = pending.popLast() {
            try Task.checkCancellation()
            let source = sources[index]
            if let key = source.key {
                if let response = source.response {
                    if isVisible {
                        result.transfers.append(
                            Transfer(key: key, response: response, isImport: index != root)
                        )
                    }
                } else {
                    result.failed = true
                    if isVisible, let rejection = source.rejection {
                        result.rejections.append((key, rejection))
                    }
                    if isVisible, let failedResponse = source.failedResponse {
                        result.transfers.append(
                            Transfer(key: key, response: failedResponse, isImport: index != root)
                        )
                    }
                }
            }
            let isReadable = source.sheet?.originClean ?? true
            for case let target? in source.targets.reversed() where visited.insert(target).inserted {
                pending.append((target, isReadable))
            }
        }
        return result
    }
}
