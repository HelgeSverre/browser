import Foundation

/// Serialized representation of an immutable host object inside a `JSStructuredClone`.
package struct JSHostCloneEncoding: Codable, Sendable, Equatable {
    package let type: String
    package let payload: Data

    package init(type: String, payload: Data) {
        self.type = type
        self.payload = payload
    }
}

/// Optional host-supplied codec used when encoding or decoding `.hostObject` nodes
/// inside a `JSStructuredClone`, keeping `JavaScript` independent of embedder types.
package struct JSStructuredCloneHostCodec: Sendable {
    package let encode: @Sendable (any JSImmutableClone) throws -> JSHostCloneEncoding?
    package let decode: @Sendable (JSHostCloneEncoding) throws -> (any JSImmutableClone)?

    package init(
        encode: @escaping @Sendable (any JSImmutableClone) throws -> JSHostCloneEncoding?,
        decode: @escaping @Sendable (JSHostCloneEncoding) throws -> (any JSImmutableClone)?
    ) {
        self.encode = encode
        self.decode = decode
    }
}

extension CodingUserInfoKey {
    /// Supplies a `JSStructuredCloneHostCodec` to `JSONEncoder`/`JSONDecoder`.
    package static let jsStructuredCloneHostCodec = CodingUserInfoKey(
        rawValue: "JavaScript.JSStructuredCloneHostCodec"
    )!
}

private struct EncodedDouble: Codable {
    let bits: UInt64

    init(_ value: Double) {
        bits = value.bitPattern
    }

    var value: Double {
        Double(bitPattern: bits)
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let hex = try container.decode(String.self)
        guard let parsed = UInt64(hex, radix: 16) else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid IEEE-754 hex bit pattern '\(hex)'"
            )
        }
        bits = parsed
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(String(bits, radix: 16))
    }
}

private struct EncodedJSString: Codable {
    let value: JSString

    init(_ value: JSString) {
        self.value = value
    }

    private enum CodingKeys: String, CodingKey {
        case text = "t"
        case utf16 = "u"
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let text = try container.decodeIfPresent(String.self, forKey: .text) {
            value = JSString(text)
        } else if let units = try container.decodeIfPresent([UInt16].self, forKey: .utf16) {
            value = JSString(utf16: units)
        } else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Encoded JSString must contain either 't' or 'u'"
                )
            )
        }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        if value.isWellFormed {
            try container.encode(value.text, forKey: .text)
        } else {
            try container.encode(value.utf16, forKey: .utf16)
        }
    }
}

private struct EncodedJSBigInt: Codable {
    let value: JSBigInt

    init(_ value: JSBigInt) {
        self.value = value
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        let negative = raw.hasPrefix("-")
        let digits = negative ? raw.dropFirst() : raw[...]
        guard !digits.isEmpty,
            let parsed = JSBigInt.parse(digits: digits.unicodeScalars, radix: 16, negative: negative),
            let integer = try? parsed.materialized()
        else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid encoded JSBigInt '\(raw)'"
            )
        }
        value = integer
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(value.string(radix: 16))
    }
}

extension JSStructuredCloneProperty: Codable {
    private enum CodingKeys: String, CodingKey {
        case name = "k"
        case value = "v"
    }

    package init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let name = try container.decode(EncodedJSString.self, forKey: .name).value
        let value = try container.decode(JSStructuredCloneValue.self, forKey: .value)
        self.init(name: name, value: value)
    }

    package func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(EncodedJSString(name), forKey: .name)
        try container.encode(value, forKey: .value)
    }
}

extension JSStructuredCloneValue: Codable {
    private enum CodingKeys: String, CodingKey {
        case kind = "k"
        case value = "v"
    }

    private enum Kind: String, Codable {
        case undefined
        case null
        case boolean
        case number
        case bigInt
        case string
        case reference
    }

    package init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Kind.self, forKey: .kind) {
        case .undefined:
            self = .undefined
        case .null:
            self = .null
        case .boolean:
            self = .boolean(try container.decode(Bool.self, forKey: .value))
        case .number:
            self = .number(try container.decode(EncodedDouble.self, forKey: .value).value)
        case .bigInt:
            self = .bigInt(try container.decode(EncodedJSBigInt.self, forKey: .value).value)
        case .string:
            self = .string(try container.decode(EncodedJSString.self, forKey: .value).value)
        case .reference:
            self = .reference(try container.decode(Int.self, forKey: .value))
        }
    }

    package func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .undefined:
            try container.encode(Kind.undefined, forKey: .kind)
        case .null:
            try container.encode(Kind.null, forKey: .kind)
        case .boolean(let boolean):
            try container.encode(Kind.boolean, forKey: .kind)
            try container.encode(boolean, forKey: .value)
        case .number(let number):
            try container.encode(Kind.number, forKey: .kind)
            try container.encode(EncodedDouble(number), forKey: .value)
        case .bigInt(let bigInt):
            try container.encode(Kind.bigInt, forKey: .kind)
            try container.encode(EncodedJSBigInt(bigInt), forKey: .value)
        case .string(let string):
            try container.encode(Kind.string, forKey: .kind)
            try container.encode(EncodedJSString(string), forKey: .value)
        case .reference(let index):
            try container.encode(Kind.reference, forKey: .kind)
            try container.encode(index, forKey: .value)
        }
    }
}

extension JSStructuredCloneNode.ViewKind: Codable {
    private enum CodingKeys: String, CodingKey {
        case kind = "k"
        case element = "e"
    }

    private enum Kind: String, Codable {
        case typedArray
        case dataView
    }

    package init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Kind.self, forKey: .kind) {
        case .dataView:
            self = .dataView
        case .typedArray:
            let raw = try container.decode(String.self, forKey: .element)
            guard let element = JSTypedElementKind(rawValue: raw) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .element,
                    in: container,
                    debugDescription: "Unknown typed array element kind '\(raw)'"
                )
            }
            self = .typedArray(element)
        }
    }

    package func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .dataView:
            try container.encode(Kind.dataView, forKey: .kind)
        case .typedArray(let element):
            try container.encode(Kind.typedArray, forKey: .kind)
            try container.encode(element.rawValue, forKey: .element)
        }
    }
}

extension JSStructuredCloneMapEntry: Codable {
    private enum CodingKeys: String, CodingKey {
        case key = "k"
        case value = "v"
    }

    package init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let key = try container.decode(JSStructuredCloneValue.self, forKey: .key)
        let value = try container.decode(JSStructuredCloneValue.self, forKey: .value)
        self.init(key: key, value: value)
    }

    package func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(key, forKey: .key)
        try container.encode(value, forKey: .value)
    }
}

extension JSStructuredCloneNode: Codable {
    private enum CodingKeys: String, CodingKey {
        case kind = "k"
        case length = "l"
        case properties = "p"
        case time = "t"
        case source = "s"
        case flags = "f"
        case bytes = "b"
        case host = "h"
        case references = "r"
        case viewKind = "vk"
        case buffer = "bf"
        case byteOffset = "bo"
        case byteLength = "bl"
        case maximumLength = "xl"
        case mapEntries = "me"
        case setValues = "sv"
        case name = "n"
        case message = "m"
        case stack = "st"
    }

    private enum Kind: String, Codable {
        case array
        case object
        case date
        case error
        case regExp
        case arrayBuffer
        case hostObject
        case view
        case map
        case set
    }

    package init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Kind.self, forKey: .kind) {
        case .array:
            let length = try container.decode(Int.self, forKey: .length)
            let properties = try container.decode([JSStructuredCloneProperty].self, forKey: .properties)
            self = .array(length: length, properties: properties)
        case .object:
            let properties = try container.decode([JSStructuredCloneProperty].self, forKey: .properties)
            self = .object(properties: properties)
        case .date:
            self = .date(try container.decode(EncodedDouble.self, forKey: .time).value)
        case .error:
            self = .error(
                name: try container.decode(String.self, forKey: .name),
                message: try container.decodeIfPresent(EncodedJSString.self, forKey: .message)?.value,
                stack: try container.decodeIfPresent(EncodedJSString.self, forKey: .stack)?.value
            )
        case .regExp:
            let source = try container.decode(EncodedJSString.self, forKey: .source).value
            let flags = try container.decode(String.self, forKey: .flags)
            self = .regExp(source: source, flags: flags)
        case .arrayBuffer:
            let data = try container.decode(Data.self, forKey: .bytes)
            if let maximumLength = try container.decodeIfPresent(Int.self, forKey: .maximumLength) {
                self = .resizableArrayBuffer(Array(data), maximumLength: maximumLength)
            } else {
                self = .arrayBuffer(Array(data))
            }
        case .hostObject:
            let encoded = try container.decode(JSHostCloneEncoding.self, forKey: .host)
            let references = try container.decode([Int].self, forKey: .references)
            guard let codec = decoder.userInfo[.jsStructuredCloneHostCodec] as? JSStructuredCloneHostCodec,
                let state = try codec.decode(encoded)
            else {
                throw DecodingError.dataCorruptedError(
                    forKey: .host,
                    in: container,
                    debugDescription: "Cannot decode host object of type '\(encoded.type)'"
                )
            }
            self = .hostObject(JSHostClone(state: state, references: references))
        case .view:
            let viewKind = try container.decode(ViewKind.self, forKey: .viewKind)
            let buffer = try container.decode(Int.self, forKey: .buffer)
            let byteOffset = try container.decode(Int.self, forKey: .byteOffset)
            let byteLength = try container.decodeIfPresent(Int.self, forKey: .byteLength)
            self = .view(viewKind, buffer: buffer, byteOffset: byteOffset, byteLength: byteLength)
        case .map:
            let entries = try container.decode([JSStructuredCloneMapEntry].self, forKey: .mapEntries)
            self = .map(entries)
        case .set:
            let values = try container.decode([JSStructuredCloneValue].self, forKey: .setValues)
            self = .set(values)
        }
    }

    package func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .array(let length, let properties):
            try container.encode(Kind.array, forKey: .kind)
            try container.encode(length, forKey: .length)
            try container.encode(properties, forKey: .properties)
        case .object(let properties):
            try container.encode(Kind.object, forKey: .kind)
            try container.encode(properties, forKey: .properties)
        case .date(let time):
            try container.encode(Kind.date, forKey: .kind)
            try container.encode(EncodedDouble(time), forKey: .time)
        case .error(let name, let message, let stack):
            try container.encode(Kind.error, forKey: .kind)
            try container.encode(name, forKey: .name)
            try container.encodeIfPresent(message.map(EncodedJSString.init), forKey: .message)
            try container.encodeIfPresent(stack.map(EncodedJSString.init), forKey: .stack)
        case .regExp(let source, let flags):
            try container.encode(Kind.regExp, forKey: .kind)
            try container.encode(EncodedJSString(source), forKey: .source)
            try container.encode(flags, forKey: .flags)
        case .arrayBuffer(let bytes):
            try container.encode(Kind.arrayBuffer, forKey: .kind)
            try container.encode(Data(bytes), forKey: .bytes)
        case .resizableArrayBuffer(let bytes, let maximumLength):
            try container.encode(Kind.arrayBuffer, forKey: .kind)
            try container.encode(Data(bytes), forKey: .bytes)
            try container.encode(maximumLength, forKey: .maximumLength)
        case .hostObject(let host):
            guard let codec = encoder.userInfo[.jsStructuredCloneHostCodec] as? JSStructuredCloneHostCodec,
                let encoded = try codec.encode(host.state)
            else {
                throw EncodingError.invalidValue(
                    self,
                    EncodingError.Context(
                        codingPath: encoder.codingPath,
                        debugDescription:
                            "Unsupported host object in structured clone: \(type(of: host.state))"
                    )
                )
            }
            try container.encode(Kind.hostObject, forKey: .kind)
            try container.encode(encoded, forKey: .host)
            try container.encode(host.references, forKey: .references)
        case .hostTransfer:
            throw EncodingError.invalidValue(
                self,
                EncodingError.Context(
                    codingPath: encoder.codingPath,
                    debugDescription: "Transferred host objects cannot be serialized"
                )
            )
        case .view(let viewKind, let buffer, let byteOffset, let byteLength):
            try container.encode(Kind.view, forKey: .kind)
            try container.encode(viewKind, forKey: .viewKind)
            try container.encode(buffer, forKey: .buffer)
            try container.encode(byteOffset, forKey: .byteOffset)
            try container.encodeIfPresent(byteLength, forKey: .byteLength)
        case .map(let entries):
            try container.encode(Kind.map, forKey: .kind)
            try container.encode(entries, forKey: .mapEntries)
        case .set(let values):
            try container.encode(Kind.set, forKey: .kind)
            try container.encode(values, forKey: .setValues)
        }
    }
}

extension JSStructuredClone: Codable {
    private enum CodingKeys: String, CodingKey {
        case root
        case nodes
    }

    package init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let root = try container.decode(JSStructuredCloneValue.self, forKey: .root)
        let nodes = try container.decode([JSStructuredCloneNode].self, forKey: .nodes)
        self.init(root: root, nodes: nodes, hostTransfers: [])
    }

    package func encode(to encoder: any Encoder) throws {
        guard hostTransfers.isEmpty else {
            throw EncodingError.invalidValue(
                self,
                EncodingError.Context(
                    codingPath: encoder.codingPath,
                    debugDescription: "Structured clones with host transfers cannot be serialized"
                )
            )
        }
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(root, forKey: .root)
        try container.encode(nodes, forKey: .nodes)
    }
}
