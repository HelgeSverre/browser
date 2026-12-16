import Foundation
import JavaScript
import Networking

extension ScriptFetches {
    func install(
        in context: JSContext,
        referrerPolicy: ReferrerPolicy? = nil,
        settings: @escaping () -> (URL, ScriptPolicy)
    ) {
        installResponse(in: context)
        context.globalObject.defineHostFunction("fetch") { [weak self, weak context] arguments in
            guard let self, let context else { return .undefined }
            let promise = try context.makePromise()
            do {
                guard let input = arguments.first else { throw JSError.type("Missing request URL") }
                let address = try context.string(input)
                let (client, policy) = settings()
                guard address.utf8.count <= 65_536,
                    let url = URL(string: address, relativeTo: client)?.absoluteURL,
                    url.isWebAddress
                else { throw JSError.type("Invalid request URL") }
                let options = try FetchOptions(arguments.dropFirst().first, in: context)
                try enqueue(
                    promise,
                    url: url,
                    client: client,
                    referrer: (options.referrerPolicy ?? referrerPolicy).map {
                        RequestReferrer(client, policy: $0)
                    },
                    method: options.method,
                    credentials: options.credentials,
                    policy: policy.connectionPolicy(sameOriginOnly: options.sameOriginOnly),
                    inspector: policy.network?.source(
                        .fetch,
                        from: client,
                        position: PageConsole.position(in: context),
                        policy: options.sameOriginOnly && !matchesCSPOrigin(url, client)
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

/// Unsupported request options must never silently
/// turn a caller's request into one with different access or credentials.
private struct FetchOptions {
    var method = FetchMethod.get
    var credentials: ScriptCredentials = .sameOrigin
    var sameOriginOnly = false
    var referrerPolicy: ReferrerPolicy?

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
            let body = try field("body")
            let rawMethod = try string("method", default: "GET")
            guard rawMethod.utf8.allSatisfy({ $0 < 128 }) else { throw JSError.type("Invalid method") }
            switch (rawMethod.uppercased(), body) {
            case ("GET", nil), ("GET", .null): break
            case ("POST", nil), ("POST", .null): method = .post(nil)
            case ("POST", .string(let text)): method = .post(Data(text.utf8))
            default: throw JSError.type("Unsupported fetch method or body")
            }
            let mode = try string("mode", default: "cors")
            let referrer = try string("referrer", default: "about:client")
            let policyName = try string("referrerPolicy", default: "")
            let policy = ReferrerPolicy(rawValue: policyName)
            guard
                referrer.isEmpty || referrer == "about:client",
                policyName.isEmpty || policy != nil,
                let credentials = try ScriptCredentials(
                    rawValue: string("credentials", default: "same-origin")
                ),
                mode == "cors" || mode == "same-origin",
                try string("redirect", default: "follow") == "follow",
                try string("integrity", default: "").isEmpty,
                try field("headers") == nil, try field("signal") == nil
            else {
                throw JSError.type("Unsupported fetch options")
            }
            self.credentials = credentials
            referrerPolicy = referrer.isEmpty ? .noReferrer : policy
            sameOriginOnly = mode == "same-origin"
            if case .post = method { sameOriginOnly = true }
        default:
            throw JSError.type("Invalid request options")
        }
    }
}
