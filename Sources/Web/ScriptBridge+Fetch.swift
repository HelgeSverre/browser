import Foundation
import JavaScript
import Networking

extension ScriptBridge {
    func installFetch() {
        fetches.installResponse(in: context)
        window.defineHostFunction("fetch") { [weak self] arguments in
            guard let self else { return .undefined }
            let promise = try context.makePromise()
            do {
                guard let input = arguments.first else { throw JSError.type("Missing request URL") }
                let address = try context.string(input)
                let document = location.url
                guard address.utf8.count <= 65_536,
                    let url = URL(string: address, relativeTo: document)?.absoluteURL,
                    url.isWebAddress
                else { throw JSError.type("Invalid request URL") }
                let options = try FetchOptions(arguments.dropFirst().first, in: context)
                try fetches.enqueue(
                    promise,
                    url: url,
                    document: document,
                    credentials: options.credentials,
                    policy: policy.connectionPolicy(sameOriginOnly: options.sameOriginOnly),
                    inspector: policy.network?.source(
                        .fetch,
                        from: document,
                        position: PageConsole.position(in: context),
                        policy: options.sameOriginOnly && !matchesCSPOrigin(url, document)
                            ? "Same-origin policy" : "Content Security Policy"
                    )
                )
            } catch {
                try context.reject(promise, because: error)
            }
            return promise.value
        }
    }
}

/// Only issue simple GETs. Unsupported request options must never silently
/// turn a caller's request into one with different access or credentials.
private struct FetchOptions {
    var credentials: ScriptCredentials = .sameOrigin
    var sameOriginOnly = false

    init(_ options: JSValue?, in context: JSContext) throws {
        switch options {
        case nil, .undefined, .null: return
        case .object(let object):
            func field(_ name: String) throws -> JSValue? {
                let value = try context.property(name, of: .object(object))
                if case .undefined = value { return nil }
                return value
            }
            func string(_ key: String, default fallback: String) throws -> String {
                try field(key).map(context.string) ?? fallback
            }
            switch try field("body") {
            case nil, .null: break
            default: throw JSError.type("GET request cannot have a body")
            }
            let mode = try string("mode", default: "cors")
            guard
                let credentials = try ScriptCredentials(
                    rawValue: string("credentials", default: "same-origin")
                ),
                mode == "cors" || mode == "same-origin",
                try string("method", default: "GET").uppercased() == "GET",
                try string("redirect", default: "follow") == "follow",
                try string("integrity", default: "").isEmpty,
                try field("headers") == nil, try field("signal") == nil
            else {
                throw JSError.type("Unsupported fetch options")
            }
            self.credentials = credentials
            sameOriginOnly = mode == "same-origin"
        default:
            throw JSError.type("Invalid request options")
        }
    }
}
