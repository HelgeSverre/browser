import JavaScript

/// Realm-local URL wrappers. The private slot is traced by the JavaScript
/// collector, including when a script links the parameters back to their URL.
final class URLBindings {
    private var record: URLRecord
    private let params = URLQuery()

    private init(_ record: URLRecord) {
        self.record = record
        params.replace(with: record.query)
    }

    private static func require(_ value: JSValue) throws -> URLBindings {
        guard case .object(let object) = value, let url = object.hostState as? URLBindings else {
            throw JSError.type("Expected URL")
        }
        return url
    }

    private static func parse(_ args: [JSValue], in context: JSContext) throws -> URLRecord? {
        guard let input = args.first else { throw JSError.type("Missing URL argument") }
        let text = try context.string(input)
        if let base = args.dropFirst().first {
            if case .undefined = base { return URLRecord.parse(text) }
            guard let parsed = URLRecord.parse(try context.string(base)) else { return nil }
            return URLRecord.parse(text, base: parsed)
        }
        return URLRecord.parse(text)
    }

    private func get(_ component: URLRecord.Component) -> JSValue {
        if component == .search || component == .href { record.query = params.query }
        return .string(record.get(component))
    }

    private func set(_ component: URLRecord.Component, to text: String) throws {
        guard record.set(component, text) else { throw JSError.type("Invalid URL") }
        if component == .search || component == .href { params.replace(with: record.query) }
    }

    static func install(
        in context: JSContext,
        fetches: ScriptFetches? = nil,
        mediaSources: ScriptMediaSource? = nil
    ) {
        let paramsPrototype = URLQuery.install(in: context)
        let paramsSlot = JSHostSlot("searchParams")
        let url = context.installHostInterface("URL", length: 1) { [weak context] object, args in
            guard let context, let parsed = try parse(args, in: context) else {
                throw JSError.type("Invalid URL")
            }
            object.hostState = URLBindings(parsed)
        }
        for key in URLRecord.Component.allCases {
            url.accessor(
                key.rawValue,
                get: { try require($0).get(key) },
                set: { [weak context] receiver, value in
                    let state = try require(receiver)
                    guard let context else { throw JSError.host("Context closed") }
                    try state.set(key, to: context.string(value))
                }
            )
        }
        url.getter("origin") { .string(try require($0).record.origin) }
        url.getter("searchParams") { [weak context] receiver in
            let state = try require(receiver)
            guard let context, case .object(let owner) = receiver else {
                throw JSError.host("Context closed")
            }
            if let cached = paramsSlot[owner] { return cached }
            let object = context.makeHostObject(prototype: paramsPrototype)
            object.hostState = state.params
            paramsSlot[owner] = .object(object)
            return .object(object)
        }
        for method in ["toString", "toJSON"] {
            url.method(method, length: 0) { receiver, _ in try require(receiver).get(.href) }
        }
        let prototype = url.prototype
        guard case .object(let constructor) = prototype["constructor"] else { return }
        constructor["createObjectURL"] = .object(
            context.makeHostFunction("createObjectURL", length: 1) { [weak fetches, weak mediaSources] args in
                if case .object(let object) = args.first, let url = mediaSources?.createURL(for: object) {
                    return .string(url)
                }
                let blob = try ScriptBlob.require(args.first ?? .undefined)
                guard let fetches else { throw JSError.host("Context closed") }
                return .string(fetches.blobURLs.create(bytes: blob.bytes, type: blob.type))
            }
        )
        constructor["revokeObjectURL"] = .object(
            context.makeHostFunction("revokeObjectURL", length: 1) {
                [weak context, weak fetches, weak mediaSources] args in
                guard let value = args.first else { throw JSError.type("Missing URL argument") }
                guard let context, let fetches else { throw JSError.host("Context closed") }
                if let record = URLRecord.parse(try context.string(value)), record.get(.protocol) == "blob:" {
                    mediaSources?.revoke(record.href)
                    fetches.blobURLs.revoke(record.href)
                }
                return .undefined
            }
        )
        constructor["canParse"] = .object(
            context.makeHostFunction("canParse", length: 1) { [weak context] args in
                guard let context else { throw JSError.host("Context closed") }
                return .boolean(try parse(args, in: context) != nil)
            }
        )
        let parseFunction = context.makeHostFunction("parse", length: 1) {
            [weak context, weak prototype] args in
            guard let context, let prototype, let parsed = try parse(args, in: context) else {
                return .null
            }
            let object = context.makeHostObject(prototype: prototype)
            object.hostState = URLBindings(parsed)
            return .object(object)
        }
        // Keep the intrinsic alive even when only the detached method survives.
        JSHostSlot("prototype")[parseFunction] = .object(prototype)
        constructor["parse"] = .object(parseFunction)
        ScriptURLPattern.install(in: context)
    }
}
