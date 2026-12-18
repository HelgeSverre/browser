import DOM
import Foundation
import Networking
import Web

struct RealmProperty: Sendable {
    let own: Bool
    /// JavaScript typeof for a data property, "null" for null, or "accessor".
    let kind: String

    var callable: Bool { kind == "function" }
    var accessor: Bool { kind == "accessor" }
}

struct RealmSnapshot: Sendable {
    typealias Properties = [String: RealmProperty]

    let worker: Bool
    let secure: Bool
    let global: Properties
    let statics: [String: Properties]
    let prototypes: [String: Properties]
    let instances: [String: Properties]
    let sampleErrors: [String: String]
    let sampleMismatches: [String: String]
    var prototypeParents: [String: [String]] = [:]
}

enum RealmProbe {
    private static let httpsOrigin = URL(string: "https://probe.test/")!
    private static let httpOrigin = URL(string: "http://probe.test/")!

    private enum Failure: Error {
        case noResult(String)
        case wrongSecurityContext
    }

    /// Use the page's worker loader so the classic worker gets the bindings installed
    /// during script loading, including fetch, location and importScripts.
    /// Only trusted, local expressions can be used as samples. Interface names are data.
    static func capture(
        interfaces: [String],
        worker: Bool,
        secure: Bool,
        samples: [String: String]? = nil
    ) async throws -> RealmSnapshot {
        let source = try script(
            interfaces: interfaces,
            samples: samples ?? InstanceSamples.expressions(worker: worker)
        )
        let session = BrowserSession(configuration: offlineConfiguration())
        let origin = secure ? httpsOrigin : httpOrigin
        let owner: String
        if worker {
            owner = """
                (() => {
                    const probe = new Worker("probe.js");
                    probe.onmessage = event => document.body.setAttribute("data-result", event.data);
                    probe.onerror = probe.onmessageerror = event => {
                        document.body.setAttribute("data-error", event.message || event.type);
                    };
                })();
                """
        } else {
            owner = """
                const collectWindowProbe = (() => {
                    \(samples == nil ? InstanceSamples.windowTasks : "")
                    return () => document.body.setAttribute("data-result", \(source));
                })();
                """
        }
        // Navigate before installing the probe so the Window has a real timing entry.
        let page = try await Page.load(origin, session: session)
        defer { page.close() }
        page.workerScriptLoader = { url in
            guard worker, url == origin.appendingPathComponent("probe.js") else { return "" }
            return "postMessage(\(source));"
        }
        _ = try await page.evaluateConsole(owner, in: page.console, session: session)
        let body = page.document.descendants.first { $0.tag == "body" }
        if worker {
            let (signals, wake) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            defer { wake.finish() }
            var iterator = signals.makeAsyncIterator()
            while body?.attributes["data-result"] == nil && body?.attributes["data-error"] == nil
                && page.diagnostics.isEmpty
            {
                try Task.checkCancellation()
                let state = page.observeTasks(wake)
                if let deadline = state.deadline, deadline <= .now {
                    _ = try await page.runDueTask(session: session)
                } else if state.fetching {
                    guard await iterator.next() != nil else { throw CancellationError() }
                } else {
                    break
                }
            }
        } else {
            if samples == nil {
                // One paint queues the initial observer entries. Drain only ready tasks,
                // so absent callbacks become sample errors without waiting for a timer.
                _ = page.layout(viewport: CGSize(width: 320, height: 240))
                while let deadline = page.nextTaskDeadline, deadline <= .now {
                    try Task.checkCancellation()
                    _ = try await page.runDueTask(session: session)
                }
            }
            _ = try await page.evaluateConsole("collectWindowProbe()", in: page.console, session: session)
        }
        guard let result = body?.attributes["data-result"], !result.isEmpty else {
            throw Failure.noResult(
                body?.attributes["data-error"] ?? page.detailedDiagnosticSummary ?? "Missing probe reply"
            )
        }
        let decoded = try JSONDecoder().decode(Reply.self, from: Data(result.utf8))
        guard decoded.secure == secure else { throw Failure.wrongSecurityContext }
        return decoded.snapshot(worker: worker, interfaces: interfaces)
    }

    static func offlineConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OfflineProtocol.self]
        return configuration
    }

    private final class OfflineProtocol: URLProtocol, @unchecked Sendable {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            guard let url = request.url, url == httpsOrigin || url == httpOrigin,
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: [
                        "Content-Type": "text/html",
                        "Content-Security-Policy": "connect-src 'none'",
                    ]
                )
            else {
                client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
                return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("<!doctype html><body>".utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }

    /// Shared prototypes cross the worker boundary once, even for large interface hierarchies.
    private struct Reply: Decodable {
        struct Entry: Decodable {
            let properties: [String: String]
            let parent: Int?
        }

        let secure: Bool
        let objects: [Entry]
        let global: Int
        let statics: [String: Int]
        let prototypes: [String: Int]
        let instances: [String: Int]
        let sampleErrors: [String: String]
        let sampleMismatches: [String: String]

        func snapshot(worker: Bool, interfaces: [String]) -> RealmSnapshot {
            func properties(_ index: Int) -> RealmSnapshot.Properties {
                var result: RealmSnapshot.Properties = [:]
                var current: Int? = index
                while let id = current {
                    let object = objects[id]
                    for (key, kind) in object.properties where result[key] == nil {
                        result[key] = RealmProperty(own: id == index, kind: kind)
                    }
                    current = object.parent
                }
                return result
            }
            var globals = properties(global)
            let namespaces = statics.mapValues(properties)
            let names = Dictionary(grouping: prototypes.keys, by: { prototypes[$0]! })
            let parents = prototypes.mapValues { id in
                objects[id].parent.flatMap { names[$0]?.sorted() } ?? []
            }
            // Keep a namespaced interface at its qualified path, even when it is
            // exposed as an accessor and therefore has no traversable data value.
            for path in interfaces {
                guard let dot = path.lastIndex(of: ".") else { continue }
                let namespace = String(path[..<dot])
                let key = String(path[path.index(after: dot)...])
                globals[path] = namespaces[namespace]?[key]
            }
            return RealmSnapshot(
                worker: worker,
                secure: secure,
                global: globals,
                statics: namespaces,
                prototypes: prototypes.mapValues(properties),
                instances: instances.mapValues(properties),
                sampleErrors: sampleErrors,
                sampleMismatches: sampleMismatches,
                prototypeParents: parents
            )
        }
    }

    private static func script(interfaces: [String], samples: [String: String]) throws -> String {
        func literal<T: Encodable>(_ value: T) throws -> String {
            String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
                .replacingOccurrences(of: "<", with: #"\u003c"#)
        }
        let expressions = try samples.sorted { $0.key < $1.key }.map { name, expression in
            "sample(\(try literal(name)), () => (\(expression)));"
        }
        return """
            (() => {
                const objects = [], ids = new Map(), symbols = new Map();
                const statics = Object.create(null), prototypes = Object.create(null);
                const instances = Object.create(null), sampleErrors = Object.create(null);
                const sampleMismatches = Object.create(null);
                const descriptor = Object.getOwnPropertyDescriptor;
                for (const name of Object.getOwnPropertyNames(Symbol)) {
                    const symbol = descriptor(Symbol, name).value;
                    if (typeof symbol === "symbol") symbols.set(symbol, "Symbol." + name);
                }
                const object = value => value !== null &&
                    (typeof value === "object" || typeof value === "function");
                function record(value) {
                    if (!object(value)) return null;
                    if (ids.has(value)) return ids.get(value);
                    const properties = Object.create(null);
                    for (const key of Reflect.ownKeys(value)) {
                        const name = typeof key === "symbol" ? symbols.get(key) : key;
                        if (name === undefined) continue;
                        const d = descriptor(value, key);
                        if (d) properties[name] = !("value" in d) ? "accessor" :
                            d.value === null ? "null" : typeof d.value;
                    }
                    // Object.prototype.toString, for example, provides no evidence of an IDL stringifier.
                    const proto = Object.getPrototypeOf(value);
                    const parent = proto === Object.prototype || proto === Function.prototype ? null : record(proto);
                    const id = objects.length;
                    objects.push({ properties, parent });
                    ids.set(value, id);
                    return id;
                }
                // Follow only data descriptors. Never invoke a JS getter to classify a member.
                function data(value, key) {
                    while (object(value)) {
                        const d = descriptor(value, key);
                        if (d) return d.value;
                        value = Object.getPrototypeOf(value);
                    }
                }
                const global = record(globalThis);
                for (const name of \(try literal(interfaces))) {
                    let value = globalThis, path = "";
                    for (const key of name.split(".")) {
                        value = data(value, key);
                        if (!object(value)) break;
                        path = path ? path + "." + key : key;
                        statics[path] = record(value);
                        const prototype = data(value, "prototype");
                        if (object(prototype)) prototypes[path] = record(prototype);
                    }
                }
                function sample(name, make) {
                    try {
                        const value = make();
                        if (!object(value)) {
                            sampleErrors[name] = value === null ? "null" : typeof value;
                            return;
                        }
                        const id = record(value);
                        instances[name] = id;
                        if (name in prototypes) {
                            let parent = objects[id].parent;
                            while (parent !== null && parent !== prototypes[name]) parent = objects[parent].parent;
                            if (parent === null) sampleMismatches[name] = "Missing " + name + ".prototype";
                        }
                    } catch (error) {
                        const type = data(error, "name");
                        sampleErrors[name] = typeof type === "string" ? type : "Exception";
                    }
                }
                \(expressions.joined(separator: "\n"))
                return JSON.stringify({ secure: isSecureContext, global, objects, statics, prototypes,
                    instances, sampleErrors, sampleMismatches });
            })()
            """
    }
}
