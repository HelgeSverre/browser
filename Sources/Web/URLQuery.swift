import Foundation

/// The URL query and form data use different percent-encode sets. In particular
/// an untouched query keeps the spelling of escapes, separators and spaces.
enum URLCoding {
    case form, path, userInfo, query, specialQuery, fragment, opaque

    private static let hex = Array("0123456789ABCDEF".utf8)

    private func escapes(_ byte: UInt8) -> Bool {
        if byte < 32 || byte > 126 { return true }
        if self == .opaque { return false }
        if self == .form {
            switch byte {
            case 48...57, 65...90, 97...122, 42, 45, 46, 95: return false
            default: return true
            }
        }
        if " \"<>".utf8.contains(byte) { return true }
        switch self {
        case .fragment: return byte == 96
        case .query: return byte == 35
        case .specialQuery: return byte == 35 || byte == 39
        case .path: return "#?^\u{60}{}".utf8.contains(byte)
        case .userInfo: return URLCoding.path.escapes(byte) || "/:;=@[\\]|".utf8.contains(byte)
        default: return false
        }
    }

    func encode(_ input: String) -> String { percentEncode(input.utf8) }

    func encode(_ input: String, using encoding: WebTextEncoding) -> String {
        if encoding == .utf8 { return encode(input) }
        return percentEncode(encoding.encode(input) { self == .form ? "&#\($0);" : "%26%23\($0)%3B" })
    }

    private func percentEncode(_ input: some Sequence<UInt8>) -> String {
        var bytes: [UInt8] = []
        for byte in input {
            if self == .form && byte == 32 {
                bytes.append(43)
            } else if escapes(byte) {
                bytes.append(37)
                bytes.append(Self.hex[Int(byte >> 4)])
                bytes.append(Self.hex[Int(byte & 15)])
            } else {
                bytes.append(byte)
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// Data resources reject malformed escapes. Form parsing keeps the percent
    /// byte and resumes decoding at the next byte.
    static func percentDecode(
        _ input: ArraySlice<UInt8>,
        plusAsSpace: Bool = false,
        invalidEscape: () throws -> Void
    ) rethrows -> Data {
        var bytes = Data()
        bytes.reserveCapacity(input.count)
        var i = input.startIndex
        while i < input.endIndex {
            let byte = input[i]
            if byte == 37, i + 2 < input.endIndex,
                let high = digit(input[i + 1]), let low = digit(input[i + 2])
            {
                bytes.append(high << 4 | low)
                i += 3
            } else {
                if byte == 37 { try invalidEscape() }
                bytes.append(plusAsSpace && byte == 43 ? 32 : byte)
                i += 1
            }
        }
        return bytes
    }

    static func decodeForm(_ input: ArraySlice<UInt8>) -> String {
        String(decoding: percentDecode(input, plusAsSpace: true, invalidEscape: {}), as: UTF8.self)
    }

    private static func digit(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 48...57: byte - 48
        case 65...70: byte - 55
        case 97...102: byte - 87
        default: nil
        }
    }
}

/// Both wrappers share this list. Neither needs a reference back to the other.
final class URLQuery {
    typealias Pair = (name: String, value: String)
    private var original: String?
    var pairs: [Pair] = [] {
        didSet { original = nil }
    }

    func replace(with query: String?) {
        pairs = Self.parse(Array((query ?? "").utf8))
        original = query
    }

    /// Body bytes can mix raw and escaped bytes of a single UTF-8 sequence.
    static func parse(_ bytes: [UInt8]) -> [Pair] {
        bytes.split(separator: 38).map { field in
            let split = field.firstIndex(of: 61) ?? field.endIndex
            return (URLCoding.decodeForm(field[..<split]), URLCoding.decodeForm(field[split...].dropFirst()))
        }
    }

    var serialized: String { serialized(using: .utf8) }

    func serialized(using encoding: WebTextEncoding) -> String {
        pairs.map {
            URLCoding.form.encode($0.name, using: encoding) + "="
                + URLCoding.form.encode($0.value, using: encoding)
        }
        .joined(separator: "&")
    }

    var query: String? { original ?? (pairs.isEmpty ? nil : serialized) }
}
