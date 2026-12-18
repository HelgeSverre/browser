import Foundation
import JavaScript
import Networking

extension ScriptFetches {
    func install(
        in context: JSContext,
        isWindow: Bool,
        referrerPolicy: ReferrerPolicy? = nil,
        settings: @escaping () -> ScriptRequest.Settings
    ) {
        guard let events, let streams, let bodyPrototypes else {
            preconditionFailure("Install the realm's streams and Blob before fetch")
        }
        blobURLs = settings().policy.blobURLs
        ScriptWebSocket.install(in: context, events: events, fetches: self, settings: settings)
        ScriptXMLHttpRequest.install(
            in: context,
            events: events,
            fetches: self,
            isWindow: isWindow,
            settings: settings
        )
        let headers = ScriptHeaders.install(in: context)
        installResponse(in: context, headers: headers, bodyPrototypes: bodyPrototypes)
        ScriptRequest.install(
            in: context,
            events: events,
            streams: streams,
            headers: headers,
            bodyPrototypes: bodyPrototypes,
            settings: settings
        )
        let fetch = context.makeHostFunction("fetch", length: 1) {
            [weak self, weak events, weak context] arguments in
            guard let self, let context, let events else { return .undefined }
            let promise = try context.makePromise()
            do {
                let request = try ScriptRequest(
                    arguments,
                    in: context,
                    events: events,
                    streams: streams,
                    settings: settings
                )
                let client = settings()
                try request.start(
                    promise,
                    with: self,
                    in: context,
                    settings: client,
                    defaultPolicy: referrerPolicy ?? client.policy.referrerPolicy
                )
            } catch {
                try context.reject(promise, because: error)
            }
            return promise.value
        }
        context.setGlobal("fetch", value: .object(fetch))
    }
}
