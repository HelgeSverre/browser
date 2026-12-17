import Foundation

/// A normalized Fetch header. Web IDL performs ByteString conversion before
/// invoking the operation, which may give a state error precedence over syntax.
package struct FetchHeader: Sendable {
    package static let textContentType = "text/plain;charset=UTF-8"
    package let name: String
    package let value: String

    package init?(name: String, value: String) {
        guard Self.isToken(name), let normalized = Self.normalized(value) else { return nil }
        self.name = name.lowercased()
        self.value = normalized
    }

    static let whitespace = CharacterSet(charactersIn: " \t\r\n")
    private static let token = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789!#$%&'*+-.^_`|~"
    )

    package static func isToken(_ input: some StringProtocol) -> Bool {
        !input.isEmpty && input.unicodeScalars.allSatisfy(token.contains)
    }

    package static func normalized(_ value: String) -> String? {
        let result = value.trimmingCharacters(in: whitespace)
        guard result.utf16.allSatisfy({ $0 <= 255 && $0 != 0 && $0 != 10 && $0 != 13 }) else { return nil }
        return result
    }

    /// Quoted parameter values can contain both field and parameter separators.
    static func split(_ value: Substring, on separator: Character) -> [Substring] {
        var quoted = false
        var escaped = false
        return value.split(omittingEmptySubsequences: false) { character in
            if escaped {
                escaped = false
                return false
            }
            if character == "\"" { quoted.toggle() }
            if character == "\\" && quoted { escaped = true }
            return character == separator && !quoted
        }
    }

    private static let forbidden: Set<String> = [
        "accept-charset", "accept-encoding", "access-control-request-headers",
        "access-control-request-method",
        "connection", "content-length", "cookie", "cookie2", "date", "dnt", "expect", "host", "keep-alive",
        "origin", "referer", "set-cookie", "te", "trailer", "transfer-encoding", "upgrade", "via",
    ]

    package var forbiddenRequestHeader: Bool {
        if Self.forbidden.contains(name) || name.hasPrefix("proxy-") || name.hasPrefix("sec-") { return true }
        switch name {
        case "x-http-method", "x-http-method-override", "x-method-override":
            return Self.split(value[...], on: ",").contains {
                ["connect", "trace", "track"].contains(
                    $0.trimmingCharacters(in: Self.whitespace).lowercased()
                )
            }
        default: return false
        }
    }
}

/// Only author-controlled fields participate in the CORS preflight decision.
/// Cookie, Origin and Referer are computed independently for each hop.
package struct AuthorRequestHeaders: Sendable {
    private var fields: [String: String] = [:]
    private var remainingBytes = 64 * 1024

    package init() {}

    /// Fetch combine, including the separator for a previous empty value.
    /// Reject a capacity overflow atomically and ignore forbidden headers.
    package mutating func combine(_ header: FetchHeader) -> Bool {
        if header.forbiddenRequestHeader { return true }
        let name = header.name
        let existing = fields[name] != nil
        let size = (existing ? 2 : name.utf8.count + 4) + header.value.utf8.count
        guard size <= remainingBytes, existing || fields.count < 128 else { return false }
        remainingBytes -= size
        if existing { fields[name]?.append(", " + header.value) } else { fields[name] = header.value }
        return true
    }

    mutating func stripAuthorization() {
        fields.removeValue(forKey: "authorization")
    }

    mutating func stripBodyHeaders() {
        for name in ["content-encoding", "content-language", "content-location", "content-type"] {
            fields.removeValue(forKey: name)
        }
    }

    /// XMLHttpRequest sends UTF-8 strings even when the author supplied a different charset.
    package mutating func prepareTextBody() -> Bool {
        guard let value = fields["content-type"], let charset = Response.mediaType([value]).charset,
            charset != "utf-8"
        else { return true }
        let parts = FetchHeader.split(value[...], on: ";")
        let normalized = parts.map { field -> String in
            guard let equals = field.firstIndex(of: "="),
                field[..<equals].trimmingCharacters(in: FetchHeader.whitespace).lowercased() == "charset"
            else { return String(field) }
            return "charset=UTF-8"
        }.joined(separator: ";")
        let extra = normalized.utf8.count - value.utf8.count
        guard extra <= remainingBytes else { return false }
        remainingBytes -= extra
        fields["content-type"] = normalized
        return true
    }

    func apply(to request: inout URLRequest) {
        for (name, value) in fields { request.setValue(value, forHTTPHeaderField: name) }
    }

    private static let language = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789 *,-.;="
    )

    package var isCORSSafelisted: Bool {
        // At most five safelisted names, each combined into one ByteString,
        // so the 128-byte individual limit also guarantees the 1024-byte total.
        fields.allSatisfy { name, value in
            guard value.utf16.count <= 128 else { return false }
            switch name {
            case "accept": return !value.utf8.contains(where: Self.unsafe)
            case "accept-language", "content-language":
                return value.unicodeScalars.allSatisfy(Self.language.contains)
            case "content-type":
                guard !value.utf8.contains(where: Self.unsafe) else { return false }
                // Parse a single essence, never the last type in a response list.
                let essence = value.prefix { $0 != ";" }.trimmingCharacters(in: FetchHeader.whitespace)
                    .lowercased()
                return ["text/plain", "multipart/form-data", "application/x-www-form-urlencoded"].contains(
                    essence
                )
            case "range": return Self.singleRange(value)
            default: return false
            }
        }
    }

    private static func unsafe(_ byte: UInt8) -> Bool {
        switch byte {
        case 0...8, 10...31, 34, 40, 41, 58, 60, 62, 63, 64, 91, 92, 93, 123, 125, 127: true
        default: false
        }
    }

    private static func singleRange(_ value: String) -> Bool {
        guard value.hasPrefix("bytes="), let dash = value.firstIndex(of: "-") else { return false }
        let start = value[..<dash].dropFirst(6)
        let end = value[value.index(after: dash)...]
        let digits: ClosedRange<UInt8> = 48...57
        guard !start.isEmpty, start.utf8.allSatisfy(digits.contains), end.utf8.allSatisfy(digits.contains)
        else { return false }
        if end.isEmpty { return true }
        // The range grammar does not limit decimal positions to machine integers.
        let a = start.drop { $0 == "0" }
        let b = end.drop { $0 == "0" }
        return a.count == b.count ? a <= b : a.count < b.count
    }
}
