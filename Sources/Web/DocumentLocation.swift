import Foundation
import JavaScript
import Networking

package enum DocumentNavigation: Sendable, Equatable {
    case navigate(URL, replace: Bool = false)
    case reload
    case traverse(NavigationHistory.Entry)
}

/// Location and History refer to one active entry. Only the embedder can
/// commit a new document. The realm may update its own entries synchronously.
final class DocumentLocation {
    var history: NavigationHistory
    var url: URL { history.current!.url }
    var pending: DocumentNavigation?
    var scrollToFragment: String?
    var fragmentChanged: ((URL, URL) -> Void)?
    private(set) var rejected = false

    init(url: URL) {
        history = NavigationHistory()
        history.commit(url)
    }

    func takeRequest() -> DocumentNavigation? {
        defer { pending = nil }
        return pending
    }

    func updateFragment(_ destination: URL, replace: Bool) {
        let old = url
        history.update(destination, state: nil, replace: replace)
        if old.fragment != destination.fragment { fragmentChanged?(old, destination) }
    }

    func install(document: JSObject, window: JSObject) {
        let location = JSObject()
        let navigate: (JSValue) -> Void = { [weak self] in self?.request($0.description) }
        for object in [window, document] {
            object.defineAccessor("location", getter: { .object(location) }, setter: navigate)
        }
        for key in ["URL", "documentURI"] {
            document.defineAccessor(key, getter: { [self] in .string(url.absoluteString) })
        }
        location.defineAccessor("href", getter: { [self] in .string(url.absoluteString) }, setter: navigate)
        location.defineHostFunction("toString") { [self] _ in .string(url.absoluteString) }
        location.defineAccessor(
            "hash",
            getter: { [self] in
                .string(url.fragment.map { $0.isEmpty ? "" : "#" + $0 } ?? "")
            },
            setter: { [weak self] value in
                guard let self else { return }
                let fragment = value.description
                let target = fragment.hasPrefix("#") ? fragment : "#" + fragment
                if target != "#" + (url.fragment ?? "") || url.fragment == nil { request(target) }
            }
        )
        let origin = HTTPOrigin(url)
        location.defineAccessor("protocol", getter: { [self] in .string((url.scheme ?? "") + ":") })
        location.defineAccessor("hostname", getter: { .string(origin?.hostname ?? "") })
        location.defineAccessor("port", getter: { .string(origin?.port.map(String.init) ?? "") })
        location.defineAccessor("host", getter: { .string(origin?.host ?? "") })
        location.defineAccessor("origin", getter: { .string(origin?.serialized ?? "null") })
        location.defineAccessor(
            "pathname",
            getter: { [self] in
                let path = url.path(percentEncoded: true)
                return .string(path.isEmpty ? "/" : path)
            }
        )
        location.defineAccessor(
            "search",
            getter: { [self] in
                .string(url.query.map { $0.isEmpty ? "" : "?" + $0 } ?? "")
            }
        )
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
        guard reference.utf8.count <= 65_536,
            let destination = URL(string: reference, relativeTo: url)?.absoluteURL
        else {
            rejected = true
            return
        }
        let fragmentChange = destination.fragment != nil && destination.hasSameDocumentURL(as: url)
        guard fragmentChange || (!url.isFileURL && destination.isWebAddress) else {
            rejected = true
            return
        }
        if fragmentChange {
            updateFragment(destination, replace: replace)
            scrollToFragment = destination.fragment
            pending = nil
        } else {
            pending = .navigate(destination, replace: replace)
        }
    }
}

extension URL {
    public var isWebAddress: Bool {
        ["http", "https"].contains(scheme?.lowercased() ?? "") && host?.isEmpty == false
    }

    public func hasSameDocumentURL(as other: URL) -> Bool {
        absoluteString.prefix { $0 != "#" } == other.absoluteString.prefix { $0 != "#" }
    }
}
