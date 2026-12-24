import JavaScript

/// Pair length is checked by the consuming API after Web IDL converts all
/// iterables and any later dictionary members. Conversion errors throw immediately.
typealias StringPairs = Result<[(name: String, value: String)], JSError>

extension JSContext {
    /// Web IDL's sequence of pairs or record conversion, shared by URLSearchParams and HeadersInit.
    func stringPairs(
        _ object: JSObject,
        validating validate: (String) throws -> Void = { _ in }
    ) throws -> StringPairs {
        var pairs: [(String, String)]? = []
        let sequence = try forEachIterable(.object(object)) { entry in
            var fields: [String] = []
            let iterable = try forEachIterable(entry) { value in
                let field = try string(value)
                try validate(field)
                fields.append(field)
            }
            guard iterable else { throw JSError.type("Expected an iterable entry") }
            guard fields.count == 2 else {
                pairs = nil
                return
            }
            pairs?.append((fields[0], fields[1]))
        }
        if !sequence {
            try forEachRecordEntry(object, validatingKey: validate) { name, value in
                let text = try string(value)
                try validate(text)
                pairs?.append((name, text))
            }
        }
        guard let pairs else { return .failure(.type("Expected a name/value pair")) }
        return .success(pairs)
    }
}

private final class PairCursor<Source, Snapshot>: JSReferenceHolder {
    var owner: JSValue?
    var index = 0
    let method: String
    let snapshot: Snapshot

    init(_ owner: JSValue, method: String, snapshot: Snapshot) {
        self.owner = owner
        self.method = method
        self.snapshot = snapshot
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        graph.visit(owner)
    }
}

extension JSContext {
    /// Fetch each pair by index at the time of the call. Deletion and
    /// insertion during iteration affect the remaining Web IDL pairs.
    func installPairIteration<Source>(
        _ name: String,
        on interface: JSHostInterface,
        require: @escaping (JSValue) throws -> Source,
        pair: @escaping (Source, Int) -> (String, JSValue)?
    ) {
        installPairIteration(name, on: interface, require: require, snapshot: { _ in }) { source, _, index in
            pair(source, index)
        }
    }

    /// `snapshot` runs once when an iteration starts. Each pair is fetched with its result.
    func installPairIteration<Source, Snapshot>(
        _ name: String,
        on interface: JSHostInterface,
        require: @escaping (JSValue) throws -> Source,
        snapshot: @escaping (Source) -> Snapshot,
        pair: @escaping (Source, Snapshot, Int) -> (String, JSValue)?
    ) {
        let iterator = makeHostIteratorPrototype("\(name) Iterator")
        iterator.method("next", length: 0) { [weak self] receiver, _ in
            guard let self, case .object(let object) = receiver,
                let cursor = object.hostState as? PairCursor<Source, Snapshot>
            else { throw JSError.type("Expected a \(name) iterator") }
            let result = try makeObject()
            if let owner = cursor.owner,
                let (key, value) = try pair(require(owner), cursor.snapshot, cursor.index)
            {
                cursor.index += 1
                result["done"] = .boolean(false)
                switch cursor.method {
                case "keys": result["value"] = .string(key)
                case "values": result["value"] = value
                default: result["value"] = try makeArray([.string(key), value])
                }
            } else {
                cursor.owner = nil
                result["done"] = .boolean(true)
                result["value"] = .undefined
            }
            return .object(result)
        }
        let prototype = iterator.prototype
        for method in ["entries", "keys", "values"] {
            interface.method(method, length: 0) { [weak self] receiver, _ in
                guard let self else { return .undefined }
                let source = try require(receiver)
                let object = makeHostObject(prototype: prototype)
                object.hostState = PairCursor<Source, Snapshot>(
                    receiver,
                    method: method,
                    snapshot: snapshot(source)
                )
                return .object(object)
            }
        }
        installIterator(on: interface.prototype, method: "entries")
        interface.method("forEach", length: 1) { [weak self] receiver, args in
            guard let self else { return .undefined }
            let source = try require(receiver)
            let callback = try callback(from: args.first ?? .undefined)
            let snapshot = snapshot(source)
            var index = 0
            while let (key, value) = pair(source, snapshot, index) {
                try hostIterationStep()
                index += 1
                _ = try invokeCallback(
                    callback,
                    this: args.dropFirst().first ?? .undefined,
                    arguments: [value, .string(key), receiver]
                )
            }
            return .undefined
        }
    }
}
