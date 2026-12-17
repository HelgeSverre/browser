import JavaScript

extension JSContext {
    /// Web IDL's sequence of pairs or record conversion, shared by URLSearchParams and HeadersInit.
    func stringPairs(
        _ object: JSObject,
        validating validate: (String) throws -> Void = { _ in }
    ) throws -> [(name: String, value: String)] {
        var pairs: [(String, String)] = []
        let sequence = try forEachIterable(.object(object)) { entry in
            var fields: [String] = []
            let iterable = try forEachIterable(entry) { value in
                let field = try string(value)
                try validate(field)
                fields.append(field)
            }
            guard iterable, fields.count == 2 else { throw JSError.type("Expected a name/value pair") }
            pairs.append((fields[0], fields[1]))
        }
        if !sequence {
            try forEachRecordEntry(object) { name, value in
                try validate(name)
                let text = try string(value)
                try validate(text)
                pairs.append((name, text))
            }
        }
        return pairs
    }
}
