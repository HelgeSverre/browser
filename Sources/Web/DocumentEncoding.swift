import DOM
import Foundation
import Networking

extension WebTextEncoding {
    var documentName: String {
        switch self {
        case .utf8, .utf16LE, .utf16BE: name.uppercased()
        case .multibyte(.big5): "Big5"
        case .multibyte(.shiftJIS): "Shift_JIS"
        case .multibyte(.gb18030): name
        case .multibyte: name.uppercased()
        case .singleByte:
            name.hasPrefix("iso-") || name.hasPrefix("koi8-") || name == "ibm866" ? name.uppercased() : name
        }
    }

    static func document(_ node: Node?) -> Self {
        node?.documentCharset.flatMap(Self.init(label:)) ?? .utf8
    }

    /// HTML's encoding sniffing algorithm gives a BOM priority over HTTP,
    /// then looks for a declaration within the first 1024 bytes.
    static func html(_ response: Response, fallback: Self = .utf8) -> (text: String, encoding: Self) {
        let bytes = response.data
        if let mark = bom(bytes) { return (mark.decode(bytes.dropFirst(mark == .utf8 ? 3 : 2)), mark) }
        let encoding = response.charset.flatMap(Self.init(label:)) ?? prescan(bytes) ?? fallback
        return (encoding.decode(bytes), encoding)
    }

    private static func prescan(_ data: Data) -> Self? {
        let bytes = Array(data.prefix(1024))
        guard !bytes.isEmpty else { return nil }
        if bytes.starts(with: [0x3C, 0x00, 0x3F, 0x00, 0x78, 0x00]) { return .utf16LE }
        if bytes.starts(with: [0x00, 0x3C, 0x00, 0x3F, 0x00, 0x78]) { return .utf16BE }

        var position = 0
        while position < bytes.count {
            if bytes[position...].starts(with: [0x3C, 0x21, 0x2D, 0x2D]) {
                guard let end = find([0x2D, 0x2D, 0x3E], in: bytes, from: position + 2) else {
                    return xmlEncoding(bytes)
                }
                position = end + 3
            } else if isMeta(at: position, in: bytes) {
                position += 5
                if let encoding = metaEncoding(bytes, position: &position) { return encoding }
            } else if startsNonTagMarkup(at: position, in: bytes) {
                guard let end = bytes[(position + 1)...].firstIndex(of: 0x3E) else {
                    return xmlEncoding(bytes)
                }
                position = end + 1
            } else if bytes[position] == 0x3C {
                if !skipTag(bytes, position: &position) {
                    if position == bytes.count { return xmlEncoding(bytes) }
                    position += 1
                }
            } else {
                position += 1
            }
        }
        return xmlEncoding(bytes)
    }

    private static func isMeta(at position: Int, in bytes: [UInt8]) -> Bool {
        guard position + 5 < bytes.count,
            bytes[position] == 0x3C,
            asciiEqual(bytes[position + 1], 0x6D),
            asciiEqual(bytes[position + 2], 0x65),
            asciiEqual(bytes[position + 3], 0x74),
            asciiEqual(bytes[position + 4], 0x61)
        else { return false }
        return isWhitespace(bytes[position + 5]) || bytes[position + 5] == 0x2F
    }

    private static func startsNonTagMarkup(at position: Int, in bytes: [UInt8]) -> Bool {
        guard position + 1 < bytes.count, bytes[position] == 0x3C else { return false }
        switch bytes[position + 1] {
        case 0x21, 0x3F:
            return true
        case 0x2F:
            return position + 2 == bytes.count || !isASCIIAlpha(bytes[position + 2])
        default:
            return false
        }
    }

    private static func metaEncoding(_ bytes: [UInt8], position: inout Int) -> Self? {
        var names = Set<String>()
        var gotPragma = false
        var needsPragma: Bool?
        var charset: Self?

        while let attribute = nextAttribute(bytes, position: &position) {
            guard names.insert(attribute.name).inserted else { continue }
            switch attribute.name {
            case "http-equiv":
                gotPragma = attribute.value.asciiLowercased == "content-type"
            case "content":
                guard
                    let candidate = Response.mediaType([attribute.value]).charset.flatMap(Self.init(label:)),
                    charset == nil
                else { continue }
                charset = candidate
                needsPragma = true
            case "charset":
                charset = Self(label: attribute.value)
                needsPragma = false
            default:
                continue
            }
        }
        guard position < bytes.count, bytes[position] == 0x3E else { return nil }
        position += 1
        guard let charset, needsPragma != true || gotPragma else { return nil }
        if charset == .singleByte(.xUserDefined) { return .singleByte(.windows1252) }
        return charset.output
    }

    private static func nextAttribute(_ bytes: [UInt8], position: inout Int) -> (name: String, value: String)?
    {
        while position < bytes.count, isWhitespace(bytes[position]) || bytes[position] == 0x2F {
            position += 1
        }
        guard position < bytes.count, bytes[position] != 0x3E else { return nil }

        let nameStart = position
        while position < bytes.count, !isWhitespace(bytes[position]), bytes[position] != 0x2F,
            bytes[position] != 0x3E, bytes[position] != 0x3D
        {
            position += 1
        }
        let name = asciiLowercased(bytes[nameStart..<position])
        while position < bytes.count, isWhitespace(bytes[position]) { position += 1 }
        guard position < bytes.count, bytes[position] == 0x3D else { return (name, "") }
        position += 1
        while position < bytes.count, isWhitespace(bytes[position]) { position += 1 }
        guard position < bytes.count else { return (name, "") }

        let valueStart: Int
        let quote = bytes[position]
        if quote == 0x22 || quote == 0x27 {
            position += 1
            valueStart = position
            while position < bytes.count, bytes[position] != quote { position += 1 }
            let value = String(decoding: bytes[valueStart..<position], as: UTF8.self)
            if position < bytes.count { position += 1 }
            return (name, value)
        }
        valueStart = position
        while position < bytes.count, !isWhitespace(bytes[position]), bytes[position] != 0x3E {
            position += 1
        }
        return (name, String(decoding: bytes[valueStart..<position], as: UTF8.self))
    }

    /// Skips a raw-byte start or end tag. This is deliberately narrower than the HTML tokenizer:
    /// the encoding pre-scan keeps looking for `<meta>` inside raw-text elements, but must still
    /// respect quotes while it passes an ordinary tag's attributes.
    private static func skipTag(_ bytes: [UInt8], position: inout Int) -> Bool {
        let start = position
        position += 1
        if position < bytes.count, bytes[position] == 0x2F { position += 1 }
        guard position < bytes.count, isASCIIAlpha(bytes[position]) else {
            position = start
            return false
        }
        while position < bytes.count, !isWhitespace(bytes[position]), bytes[position] != 0x3E {
            position += 1
        }
        while nextAttribute(bytes, position: &position) != nil {}
        guard position < bytes.count else { return false }
        position += 1
        return true
    }

    private static func xmlEncoding(_ bytes: [UInt8]) -> Self? {
        guard bytes.starts(with: [0x3C, 0x3F, 0x78, 0x6D, 0x6C]),
            let end = bytes.firstIndex(of: 0x3E),
            let start = find([0x65, 0x6E, 0x63, 0x6F, 0x64, 0x69, 0x6E, 0x67], in: bytes, from: 5),
            start < end
        else { return nil }
        var position = start + 8
        while position < end, bytes[position] <= 0x20 { position += 1 }
        guard position < end, bytes[position] == 0x3D else { return nil }
        position += 1
        while position < end, bytes[position] <= 0x20 { position += 1 }
        guard position < end, bytes[position] == 0x22 || bytes[position] == 0x27 else { return nil }
        let quote = bytes[position]
        position += 1
        let valueStart = position
        while position < end, bytes[position] != quote { position += 1 }
        guard position < end else { return nil }
        let label = bytes[valueStart..<position]
        guard !label.contains(where: { $0 <= 0x20 }) else { return nil }
        return Self(label: String(decoding: label, as: UTF8.self))?.output
    }

    private static func find(_ needle: [UInt8], in bytes: [UInt8], from start: Int) -> Int? {
        guard needle.count <= bytes.count - start else { return nil }
        return (start...(bytes.count - needle.count)).first {
            bytes[$0..<$0 + needle.count].elementsEqual(needle)
        }
    }

    private static func isWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x09 || byte == 0x0A || byte == 0x0C || byte == 0x0D || byte == 0x20
    }

    private static func asciiEqual(_ byte: UInt8, _ lowercase: UInt8) -> Bool {
        byte == lowercase || byte == lowercase - 0x20
    }

    private static func isASCIIAlpha(_ byte: UInt8) -> Bool {
        (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte)
    }

    private static func asciiLowercased(_ bytes: ArraySlice<UInt8>) -> String {
        String(decoding: bytes.map { asciiLowercased($0) }, as: UTF8.self)
    }

    private static func asciiLowercased(_ byte: UInt8) -> UInt8 {
        (0x41...0x5A).contains(byte) ? byte + 0x20 : byte
    }
}
