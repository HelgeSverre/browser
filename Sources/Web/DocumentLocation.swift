import DOM
import Foundation
import JavaScript
import Networking
public import Platform

package enum DocumentNavigation: Sendable, Equatable {
    case navigate(URL, replace: Bool = false)
    case submit(FormNavigation)
    case reload
    case traverse(NavigationHistory.Entry)
}

struct LocationComponents {
    let href: String
    let origin: String
    let `protocol`: String
    let host: String
    let hostname: String
    let port: String
    let pathname: String
    let search: String
    let hash: String

    init(_ url: URL, initialHref: String? = nil) {
        // Foundation treats a data URL's entire payload, including its query,
        // as a resource specifier and returns no path or query components.
        let serialized = initialHref ?? (url.hasScheme(.data) ? url.absoluteString : nil)
        let initial = serialized.flatMap { URLRecord.parse($0) }
        let origin = HTTPOrigin(url)
        let path = url.path(percentEncoded: true)
        href = initialHref ?? url.absoluteString
        self.origin = origin?.serialized ?? "null"
        self.protocol = (url.scheme ?? "") + ":"
        host = origin?.host ?? ""
        hostname = origin?.hostname ?? ""
        port = origin?.port.map(String.init) ?? ""
        pathname = initial?.get(.pathname) ?? (path.isEmpty ? "/" : path)
        search =
            initial?.get(.search) ?? url.query(percentEncoded: true).map { $0.isEmpty ? "" : "?" + $0 } ?? ""
        hash =
            initial?.get(.hash) ?? url.fragment(percentEncoded: true).map { $0.isEmpty ? "" : "#" + $0 } ?? ""
    }

    static var readOnlyFields: [(String, KeyPath<LocationComponents, String>)] {
        [
            ("origin", \.origin), ("protocol", \.protocol), ("host", \.host),
            ("hostname", \.hostname), ("port", \.port), ("pathname", \.pathname), ("search", \.search),
        ]
    }
}

/// Location and History refer to one active entry. Only the embedder can
/// commit a new document. The realm may update its own entries synchronously.
final class DocumentLocation {
    weak var document: Node?
    weak var windowDocument: WindowDocument? {
        didSet { windowDocument?.currentURL = documentURL }
    }
    var history: NavigationHistory {
        didSet { windowDocument?.currentURL = documentURL }
    }
    var url: URL { history.current!.url }
    let inheritedBaseURL: URL?
    private let inheritedDocumentURL: URL?
    var documentURL: URL {
        windowDocument?.initialHref == nil ? inheritedDocumentURL ?? url : url
    }
    var pending: DocumentNavigation?
    enum Scroll {
        case position(Double)
        case fragment(String)
    }
    var pendingScroll: Scroll?
    var fragmentChanged: ((URL, URL) -> Void)?
    private(set) var rejected = false

    init(url: URL, inheritedBaseURL: URL? = nil, initialBlank: Bool = false) {
        self.inheritedBaseURL = inheritedBaseURL
        inheritedDocumentURL = inheritedBaseURL.map { _ in
            URL(string: initialBlank ? "about:blank" : "about:srcdoc")!
        }
        history = NavigationHistory()
        history.commit(url)
        pendingScroll = url.fragment(percentEncoded: true).map(Scroll.fragment)
    }

    func takeRequest() -> DocumentNavigation? {
        defer { pending = nil }
        return pending
    }

    func updateFragment(_ destination: URL, replace: Bool) {
        let old = url
        pendingScroll = .fragment(destination.fragment(percentEncoded: true) ?? "")
        if old.absoluteString != destination.absoluteString {
            history.update(destination, state: nil, replace: replace)
        }
        indicateTarget()
        if old.fragment != destination.fragment { fragmentChanged?(old, destination) }
    }

    /// HTML §7.4.6.4. The end of parsing and each navigation within the document choose the target
    /// element. `pushState()` and later changes to the tree keep it.
    func indicateTarget() {
        guard let document else { return }
        document.targetElement = url.fragment(percentEncoded: true).flatMap(document.elementIndicated)
    }

    func restoreScroll() {
        guard history.scrollRestoration == .auto else { return }
        pendingScroll =
            history.scroll.map(Scroll.position)
            ?? url.fragment(percentEncoded: true).map(Scroll.fragment)
    }

    func install(
        document: JSObject,
        window: JSObject,
        prototype: JSObject,
        stringLists: DOMStringLists,
        in context: JSContext
    ) {
        let location = context.makeHostObject(prototype: prototype)
        let navigate: (JSValue) -> Void = { [weak self] in self?.request($0.description) }
        for object in [window, document] {
            object.defineAccessor("location", getter: { .object(location) }, setter: navigate)
        }
        location.defineAccessor(
            "href",
            getter: { [self] in .string(documentURL.absoluteString) },
            setter: navigate
        )
        location.defineHostFunction("toString") { [self] _ in .string(documentURL.absoluteString) }
        location.defineAccessor(
            "hash",
            getter: { [self] in .string(LocationComponents(documentURL).hash) },
            setter: { [weak self] value in
                guard let self else { return }
                let fragment = value.description
                let target = fragment.hasPrefix("#") ? fragment : "#" + fragment
                let current = documentURL.fragment(percentEncoded: true)
                if target != "#" + (current ?? "") || current == nil { request(target) }
            }
        )
        for (key, field) in LocationComponents.readOnlyFields {
            location.defineAccessor(
                key,
                getter: { [self] in .string(LocationComponents(documentURL)[keyPath: field]) }
            )
        }
        let ancestors = stringLists.make(
            { [weak self] in
                self?.windowDocument?.ancestorOrigins ?? []
            },
            in: context
        )
        location.defineAccessor("ancestorOrigins", getter: { .object(ancestors) })
        for name in ["assign", "replace"] {
            location.defineHostFunction(name) { [weak self] args in
                guard let value = args.first else { throw JSError.type("Missing URL argument") }
                self?.request(value.description, replace: name == "replace")
                return .undefined
            }
        }
        location.defineHostFunction("reload") { [self] _ in
            pending = .reload
            return .undefined
        }
    }

    private func request(_ input: String, replace: Bool = false) {
        let reference = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let destination = URL(string: reference, relativeTo: url)?.absoluteURL
        else {
            rejected = true
            return
        }
        let fragmentChange = destination.fragment != nil && destination.hasSameDocumentURL(as: url)
        guard fragmentChange || (!url.isFileURL && destination.isNetworkNavigable) else {
            rejected = true
            return
        }
        if fragmentChange {
            // A popstate listener can request another navigation synchronously.
            pending = nil
            updateFragment(destination, replace: replace)
        } else {
            pending = .navigate(destination, replace: replace)
        }
    }
}

extension URL {
    public func hasSameDocumentURL(as other: URL) -> Bool {
        absoluteString.prefix { $0 != "#" } == other.absoluteString.prefix { $0 != "#" }
    }
}
