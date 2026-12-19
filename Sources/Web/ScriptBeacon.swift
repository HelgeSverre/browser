import Foundation
import JavaScript
import Networking

/// W3C Beacon API (`Navigator.prototype.sendBeacon`). Window-only.
enum ScriptBeacon {
    /// W3C Beacon §3.1 & Fetch §4.1 keepalive quota: a document may have at most
    /// 64 KiB (65,536 bytes) of in-flight keepalive/beacon payload data.
    static let maxPayloadBytes = 65_536

    static func install(on navigator: Navigator.Installed, in bridge: ScriptBridge) {
        let navigatorObject = navigator.object
        navigator.interface.method("sendBeacon", length: 1) {
            [weak bridge, weak navigatorObject] receiver, arguments in
            guard case .object(let target) = receiver, target === navigatorObject else {
                throw JSError.type("Navigator.sendBeacon requires a Navigator receiver")
            }
            guard let bridge else { return .boolean(false) }
            return .boolean(try send(arguments, in: bridge))
        }
    }

    private static func send(_ arguments: [JSValue], in bridge: ScriptBridge) throws -> Bool {
        let context = bridge.context
        guard let urlArgument = arguments.first else {
            throw JSError.type("Failed to execute 'sendBeacon' on 'Navigator': 1 argument required")
        }
        let urlString = try context.string(urlArgument)
        guard let parsed = URLRecord.parse(urlString, base: bridge.documentBaseURL) else {
            throw JSError.type("Failed to execute 'sendBeacon' on 'Navigator': Invalid URL")
        }
        let scheme = parsed.get(.protocol)
        guard scheme == "http:" || scheme == "https:" else {
            throw JSError.type("Failed to execute 'sendBeacon' on 'Navigator': Invalid URL scheme")
        }
        guard let targetURL = URL(string: parsed.href), targetURL.isWebAddress else {
            throw JSError.type("Failed to execute 'sendBeacon' on 'Navigator': Invalid URL")
        }

        var body: Data?
        var headers = AuthorRequestHeaders()
        if let dataArgument = arguments.dropFirst().first {
            switch dataArgument {
            case .undefined, .null:
                break
            default:
                // W3C Beacon §3.1 step 4.1: ReadableStream is explicitly disallowed.
                if bridge.fetches.streams?.contains(dataArgument) == true {
                    throw JSError.type(
                        "Failed to execute 'sendBeacon' on 'Navigator': ReadableStream is not supported"
                    )
                }
                if let bodyInit = try ScriptBodyInit(dataArgument, in: context) {
                    let extracted = try bodyInit.extract(in: context)
                    body = extracted.data
                    if let contentType = extracted.contentType,
                        let field = FetchHeader(name: "content-type", value: contentType)
                    {
                        headers.combine(field)
                    }
                }
            }
        }

        guard !bridge.isClosed else { return false }

        let client = bridge.location.url
        let referrer = RequestReferrer(client, policy: bridge.policy.referrerPolicy)
        return bridge.fetches.enqueueBeacon(
            url: targetURL,
            client: client,
            referrer: referrer,
            body: body,
            headers: headers,
            policy: bridge.policy,
            context: context
        )
    }
}
