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
        var type: String?
        for value in values {
            var start = value.startIndex
            var quoted = false
            var escaped = false
            for index in value.indices {
                if escaped {
                    escaped = false
                    continue
                }
                switch value[index] {
                case "\"": quoted.toggle()
                case "\\" where quoted: escaped = true
                case "," where !quoted:
                    type = mediaTypeEssence(value[start..<index]) ?? type
                    start = value.index(after: index)
                default: break
                }
            }
            type = mediaTypeEssence(value[start...]) ?? type
        }
        return type
    }

    private static func mediaTypeEssence(_ value: Substring) -> String? {
        let essence = value.prefix { $0 != ";" }.trimmingCharacters(in: httpWhitespace)
        let tokens = essence.split(separator: "/", omittingEmptySubsequences: false)
        guard tokens.count == 2, essence != "*/*",
            tokens.allSatisfy({ !$0.isEmpty && $0.unicodeScalars.allSatisfy(httpTokenCharacters.contains) })
        else { return nil }
        return essence.lowercased()
    }
}
