import Foundation
import JavaScript

/// Script requests are applied by the document loader after evaluation. None
/// of the callbacks can directly access the network or the window's history.
final class DocumentLocation {
    enum Request: Equatable {
        case navigate(URL)
        case reload
    }

    private var url: URL
    private(set) var pending: Request?
    private(set) var rejected = false

    init(url: URL) {
        self.url = url
    }

    func install(in context: JSContext, document: JSObject) {
        let location = JSObject()
        let window = JSObject()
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
        // During initial parsing there is no user activation. HTML §7.2
        // replaces the pending history entry for either navigation method.
        for name in ["assign", "replace"] {
            location.defineHostFunction(name) { args in
                guard let value = args.first else { throw JSError.type("Missing URL argument") }
                navigate(value)
                return .undefined
            }
        }
        location.defineHostFunction("reload") { [self] _ in
            pending = .reload
            return .undefined
        }
    }

    private var host: String { (url.host ?? "") + (url.port.map { ":\($0)" } ?? "") }

    private func request(_ input: String) {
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
        pending = .navigate(destination)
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
