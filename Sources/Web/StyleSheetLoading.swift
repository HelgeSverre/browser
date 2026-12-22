import CSS
import Foundation
import Networking

/// A stylesheet response bound to the URL and origin it came from.
struct ExternalStyleSheet: Hashable, Sendable {
    let content: StyleSheetContent
    let href: URL
    let originClean: Bool
    /// Rewritten references leave no source map for diagnostics.
    let rebased: Bool
    let referrerPolicy: ReferrerPolicy

    init(
        _ response: Response,
        source: (css: String, rebased: Bool)? = nil,
        client: (url: URL, opaque: Bool),
        imports: [ExternalStyleSheet?]? = nil
    ) {
        let source = source ?? Self.source(of: response)
        content = StyleSheetContent(css: source.css, imports: imports)
        href = response.url
        originClean =
            response.isCORS
            || (!client.opaque && !response.crossedOrigin && matchesCSPOrigin(response.url, client.url))
        rebased = source.rebased
        referrerPolicy = Self.referrerPolicy(of: response)
    }

    static func source(of response: Response) -> (css: String, rebased: Bool) {
        let original = String(decoding: response.data, as: UTF8.self)
        let css = Page.rebaseStyleSheet(original, at: response.url)
        return (css, css != original)
    }

    /// The policy for requests a sheet starts, which never inherit the document's.
    static func referrerPolicy(of response: Response) -> ReferrerPolicy {
        response.referrerPolicy ?? .strictOriginWhenCrossOrigin
    }
}

/// Everything that determines the parse of one author sheet.
struct StyleSheetContent: Hashable, Sendable {
    typealias Report = (_ property: String, _ line: Int, _ column: Int, _ sheet: ExternalStyleSheet?) -> Void

    var css: String
    /// The media attribute or list of the owner, empty for all media.
    var media = ""
    /// A loaded sheet, or nil after a failure, for each import in order.
    /// Without a list the parser ignores every import.
    var imports: [ExternalStyleSheet?]?

    /// Flattened source for inspection and font discovery. It omits the
    /// layers and conditions of the imports.
    var text: String {
        var body = ""
        for case let sheet? in imports ?? [] { body += sheet.content.text + "\n" }
        body += css
        return media.isEmpty ? body : "@media \(media) {\n\(body)\n}"
    }

    func parse(
        viewportWidth: Double,
        preferences: MediaPreferences,
        report: Report = { _, _, _, _ in }
    ) -> ParsedAuthorStyleSheet {
        parse(viewportWidth: viewportWidth, preferences: preferences, sheet: nil, report: report)
    }

    private func parse(
        viewportWidth: Double,
        preferences: MediaPreferences,
        sheet: ExternalStyleSheet?,
        report: Report
    ) -> ParsedAuthorStyleSheet {
        let nested = imports?.map { imported in
            imported?.content.parse(
                viewportWidth: viewportWidth,
                preferences: preferences,
                sheet: imported,
                report: report
            )
        }
        return withoutActuallyEscaping(report) { report in
            StyleSheet.parseAuthorSheet(
                css,
                media: media,
                imports: nested,
                viewportWidth: viewportWidth,
                preferences: preferences
            ) { report($0, $1, $2, sheet) }
        }
    }

    /// Follows the import indices that the parser records on a font face.
    func imported(at path: [Int]) -> ExternalStyleSheet? {
        var imports = imports
        var result: ExternalStyleSheet?
        for index in path {
            guard let list = imports, list.indices.contains(index), let sheet = list[index] else {
                return nil
            }
            result = sheet
            imports = sheet.content.imports
        }
        return result
    }
}

struct StyleSheetRequest: Hashable, Sendable {
    let url: URL
    var credentials: ScriptCredentials?
    var integrity = ""
    /// The document, or the importing sheet.
    let referrer: URL
    let referrerPolicy: ReferrerPolicy
}

extension StyleSheetRequest {
    init(_ link: DocumentStyleSheets.Link, url: URL, document: URL, policy: ScriptPolicy) {
        self.init(
            url: url,
            credentials: link.credentials,
            integrity: link.integrity,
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
    /// A link discovered before an opt-in or a meta policy can select a
    /// different response from a later link with the same URL.
    struct Key: Hashable, Sendable {
        let request: StyleSheetRequest
        /// Index of the document policy in force where the owner was parsed.
        let policy: Int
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
        /// The imports of a style element, or nil if it has none.
        fileprivate(set) var imports: [ExternalStyleSheet?]?
        /// Responses the document may observe, with the owner first.
        fileprivate(set) var transfers: [Transfer] = []
        fileprivate(set) var failed = false
    }

    private struct Entry {
        let owner: Int
        let parent: Int?
        let key: Key?
        let policy: Int
        var response: Response?
        var source: (css: String, rebased: Bool)?
        /// An entry for each import, or nil when it must not be fetched.
        var imports: [Int?] = []
    }

    let resources: Resources
    let policies: [ScriptPolicy]
    let opaqueOrigin: Bool

    private var entries: [Entry] = []
    private var waiting: [Key: [Int]] = [:]
    private var responses: [Key: Response?] = [:]
    private var queue: [Key] = []
    /// Entries with a response or inline text that still need their imports found.
    private var ready: [Int] = []

    init(resources: Resources, policies: [ScriptPolicy], opaqueOrigin: Bool) {
        self.resources = resources
        self.policies = policies
        self.opaqueOrigin = opaqueOrigin
    }

    mutating func load(_ owners: [Owner]) async throws -> [Loaded] {
        try Task.checkCancellation()
        for (index, owner) in owners.enumerated() {
            switch owner {
            case .link(let request, let policy):
                add(
                    Entry(
                        owner: index,
                        parent: nil,
                        key: Key(request: request, policy: policy),
                        policy: policy
                    )
                )
            case .style(let css, _, let policy):
                entries.append(
                    Entry(owner: index, parent: nil, key: nil, policy: policy, source: (css, false))
                )
                ready.append(entries.count - 1)
            }
        }
        discoverImports(of: owners)
        try await withThrowingTaskGroup(of: (Key, Response?).self) { group in
            var next = 0
            var available = resources.session.requestConcurrency
            while true {
                while available > 0, next < queue.count {
                    let key = queue[next]
                    group.addTask { [resources, policies] in
                        let policy = policies[key.policy]
                        return (key, try? await resources.styleSheet(key.request, policy: policy))
                    }
                    next += 1
                    available -= 1
                }
                guard let (key, response) = try await group.next() else { break }
                try Task.checkCancellation()
                available += 1
                let accepted = response.flatMap { $0.isStyleSheet ? $0 : nil }
                responses[key] = .some(accepted)
                for index in waiting.removeValue(forKey: key) ?? [] { receive(accepted, at: index) }
                discoverImports(of: owners)
            }
        }
        try Task.checkCancellation()
        return assemble(count: owners.count)
    }

    /// Entries with identical requests share one transfer.
    @discardableResult
    private mutating func add(_ entry: Entry) -> Int {
        let index = entries.count
        entries.append(entry)
        guard let key = entry.key else { return index }
        if let response = responses[key] {
            receive(response, at: index)
        } else {
            if waiting[key] == nil { queue.append(key) }
            waiting[key, default: []].append(index)
        }
        return index
    }

    private mutating func receive(_ response: Response?, at index: Int) {
        entries[index].response = response
        guard let response, !isCircular(response.url, importedBy: entries[index].parent) else { return }
        entries[index].source = ExternalStyleSheet.source(of: response)
        ready.append(index)
    }

    private mutating func discoverImports(of owners: [Owner]) {
        while let index = ready.popLast() {
            let entry = entries[index]
            guard let css = entry.source?.css else { continue }
            let base: URL
            let referrer: (url: URL, policy: ReferrerPolicy)
            if let response = entry.response {
                base = response.url
                referrer = (response.url, ExternalStyleSheet.referrerPolicy(of: response))
            } else {
                guard case .style(_, let documentBase, _) = owners[entry.owner] else { continue }
                base = documentBase
                referrer = (resources.base, policies[entry.policy].referrerPolicy)
            }
            for rule in StyleSheet.imports(in: css) {
                var child: Int?
                if rule.isSupported, !rule.url.isEmpty,
                    let url = Resources.resolve(rule.url, relativeTo: base),
                    !isCircular(url, importedBy: index)
                {
                    let request = StyleSheetRequest(
                        url: url,
                        referrer: referrer.url,
                        referrerPolicy: referrer.policy
                    )
                    child = add(
                        Entry(
                            owner: entry.owner,
                            parent: index,
                            key: Key(request: request, policy: entry.policy),
                            policy: entry.policy
                        )
                    )
                }
                entries[index].imports.append(child)
            }
        }
    }

    /// A sheet that imports one of its ancestors, before or after a redirect,
    /// contributes nothing. Other repeated imports apply each time.
    private func isCircular(_ url: URL, importedBy parent: Int?) -> Bool {
        let address = Self.address(url)
        var current = parent
        while let index = current {
            let entry = entries[index]
            if entry.key.map({ Self.address($0.request.url) }) == address
                || entry.response.map({ Self.address($0.url) }) == address
            {
                return true
            }
            current = entry.parent
        }
        return false
    }

    private static func address(_ url: URL) -> Substring {
        url.absoluteString.prefix { $0 != "#" }
    }

    private func assemble(count: Int) -> [Loaded] {
        var result = [Loaded](repeating: Loaded(), count: count)
        var sheets = [ExternalStyleSheet?](repeating: nil, count: entries.count)
        // An import always follows its parent, so the reverse order is bottom-up.
        for index in entries.indices.reversed() {
            let entry = entries[index]
            let imports = entry.imports.isEmpty ? nil : entry.imports.map { $0.flatMap { sheets[$0] } }
            if let response = entry.response, let source = entry.source {
                sheets[index] = ExternalStyleSheet(
                    response,
                    source: source,
                    client: (resources.base, opaqueOrigin),
                    imports: imports
                )
            }
            if entry.parent == nil {
                result[entry.owner].sheet = sheets[index]
                if entry.key == nil { result[entry.owner].imports = imports }
            }
        }
        for entry in entries {
            guard let key = entry.key else { continue }
            guard let response = entry.response else {
                result[entry.owner].failed = true
                continue
            }
            // Resource Timing hides requests started by a sheet the document cannot read.
            if let parent = entry.parent, entries[parent].key != nil, sheets[parent]?.originClean != true {
                continue
            }
            result[entry.owner].transfers.append(
                Transfer(key: key, response: response, isImport: entry.parent != nil)
            )
        }
        return result
    }
}
