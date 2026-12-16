import Foundation

extension Response {
    package var requiresNoSniff: Bool {
        let option = headerValues(for: "X-Content-Type-Options").first?
            .prefix { $0 != "," }.trimmingCharacters(in: Self.httpWhitespace)
        return option?.caseInsensitiveCompare("nosniff") == .orderedSame
    }

    private static let httpWhitespace = CharacterSet(charactersIn: " \t\r\n")
    private static let httpTokenCharacters = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789!#$%&'*+-.^`_|~"
    )

    /// Fetch uses the last valid media type in the response, skipping wildcard values.
    static func mediaTypeEssence(_ values: [String]) -> String? {
        mediaType(values).essence
    }

    /// Repeated types with the same essence can inherit the preceding charset.
    static func mediaType(_ values: [String]) -> (essence: String?, charset: String?) {
        var essence: String?
        var charset: String?
        for value in values {
            for part in split(value[...], on: ",") {
                let fields = split(part, on: ";")
                guard let first = fields.first else { continue }
                let type = first.trimmingCharacters(in: httpWhitespace).lowercased()
                let tokens = type.split(separator: "/", omittingEmptySubsequences: false)
                guard tokens.count == 2, type != "*/*", tokens.allSatisfy(isToken) else { continue }
                if type != essence { charset = nil }
                essence = type
                for field in fields.dropFirst() {
                    guard let separator = field.firstIndex(of: "="),
                        field[..<separator].trimmingCharacters(in: httpWhitespace).lowercased() == "charset"
                    else { continue }
                    var label = field[field.index(after: separator)...].trimmingCharacters(in: httpWhitespace)
                    if label.count >= 2, label.first == "\"", label.last == "\"" {
                        label = label.dropFirst().dropLast().trimmingCharacters(in: httpWhitespace)
                    }
                    guard label.utf8.count <= 256, isToken(label[...]) else { continue }
                    charset = label.lowercased()
                    break
                }
            }
        }
        return (essence, charset)
    }

    private static func isToken(_ value: Substring) -> Bool {
        !value.isEmpty && value.unicodeScalars.allSatisfy(httpTokenCharacters.contains)
    }

    /// Quoted parameter values can contain both field and parameter separators.
    private static func split(_ value: Substring, on separator: Character) -> [Substring] {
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
}
