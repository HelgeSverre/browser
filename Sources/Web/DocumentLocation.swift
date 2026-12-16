import Foundation
import JavaScript

package enum DocumentNavigation: Sendable, Equatable {
    case navigate(URL, replace: Bool = false)
    case reload
}

/// Host callbacks request a navigation. The embedder applies the request after
/// the script finishes, without exposing the network or window history.
final class DocumentLocation {

    private var url: URL
    private var pending: DocumentNavigation?
    private(set) var rejected = false

    init(url: URL) {
        self.url = url
    }

    func takeRequest() -> DocumentNavigation? {
        defer { pending = nil }
        return pending
    }

    func updateURL(_ url: URL) {
        self.url = url
    }

    func install(in context: JSContext, document: JSObject, window: JSObject) {
        let location = JSObject()
        window["document"] = .object(document)
        for name in ["window", "self", "globalThis"] {
            context.setGlobal(name, value: .object(window))
            window.defineAccessor(name, getter: { [weak window] in window.map(JSValue.object) ?? .undefined })
        }
        context.setGlobal("location", value: .object(location))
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
            })
        location.defineAccessor("protocol", getter: { [self] in .string((url.scheme ?? "") + ":") })
        location.defineAccessor("hostname", getter: { [self] in .string(url.host ?? "") })
        location.defineAccessor("port", getter: { [self] in .string(url.port.map(String.init) ?? "") })
        location.defineAccessor("host", getter: { [self] in .string(host) })
        location.defineAccessor(
            "origin",
            getter: { [self] in
                .string(url.isFileURL ? "null" : (url.scheme ?? "") + "://" + host)
            })
        location.defineAccessor(
            "pathname",
            getter: { [self] in
                let path = url.path(percentEncoded: true)
                return .string(path.isEmpty ? "/" : path)
            })
        location.defineAccessor(
            "search",
            getter: { [self] in
                .string(url.query.map { $0.isEmpty ? "" : "?" + $0 } ?? "")
            })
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

    private var host: String { (url.host ?? "") + (url.port.map { ":\($0)" } ?? "") }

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
        if fragmentChange { url = destination }
        pending = .navigate(destination, replace: replace)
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
