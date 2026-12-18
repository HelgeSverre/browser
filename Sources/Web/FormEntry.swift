/// Raw names and values remain visible to script. Newlines are normalized
/// only when an entry list is encoded for transmission.
struct FormEntry {
    let name: String
    let value: String
    let file: ScriptBlob?

    init(_ name: String, _ value: String) {
        self.name = name
        self.value = value
        file = nil
    }

    init(_ name: String, file: ScriptBlob) {
        self.name = name
        self.value = file.name ?? "blob"
        self.file = file
    }
}

extension FormEntry {
    var normalizedPair: URLQuery.Pair {
        (FormDataCodec.normalize(name), FormDataCodec.normalize(value))
    }
}
