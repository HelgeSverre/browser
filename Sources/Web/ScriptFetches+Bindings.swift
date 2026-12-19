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
        ScriptEventSource.install(in: context, events: events, fetches: self, settings: settings)
        ScriptXMLHttpRequest.install(
            in: context,
            events: events,
            fetches: self,
            isWindow: isWindow,
            settings: settings
        )
        let headers = ScriptHeaders.install(in: context)
        installResponse(in: context, headers: headers, bodyPrototypes: bodyPrototypes, settings: settings)
        requestSettings = settings
        defaultReferrerPolicy = referrerPolicy
        requestPrototype = ScriptRequest.install(
            in: context,
            events: events,
            streams: streams,
            headers: headers,
            bodyPrototypes: bodyPrototypes,
            settings: settings
        )
        let fetch = makeFetch(in: context, referrerPolicy: referrerPolicy, settings: settings)
        context.setGlobal("fetch", value: .object(fetch))
    }

    /// A same-origin WindowProxy supplies another document's request settings.
    /// All script-facing values still belong to this interpreter.
    func makeFetch(
        in context: JSContext,
        referrerPolicy: ReferrerPolicy? = nil,
        client: WindowFetchClient? = nil,
        settings: @escaping () throws -> ScriptRequest.Settings
    ) -> JSObject {
        context.makeHostFunction("fetch", length: 1) {
            [weak self, weak events, weak context] arguments in
            guard let self, let context, let events, let streams else { return .undefined }
            let promise = try context.makePromise()
            do {
                if let client, !client.isActive { throw JSError.type("The document is no longer active") }
                let request = try ScriptRequest(
                    arguments,
                    in: context,
                    events: events,
                    streams: streams,
                    settings: settings
                )
                let environment = try settings()
                try request.start(
                    promise,
                    with: self,
                    in: context,
                    settings: environment,
                    defaultPolicy: referrerPolicy ?? environment.policy.referrerPolicy,
                    owner: client
                )
            } catch {
                try context.reject(promise, because: error)
            }
            return promise.value
        }
    }
}
