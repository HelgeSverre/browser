import Foundation

extension Response {
    package var requiresNoSniff: Bool {
        let option = headerValues(for: "X-Content-Type-Options").first?
            .prefix { $0 != "," }.trimmingCharacters(in: FetchHeader.whitespace)
        return option?.caseInsensitiveCompare("nosniff") == .orderedSame
    }

    /// Fetch uses the last valid media type in the response, skipping wildcard values.
    static func mediaTypeEssence(_ values: [String]) -> String? {
        mediaType(values).essence
    }

    /// Repeated types with the same essence can inherit the preceding charset.
    static func mediaType(_ values: [String]) -> (essence: String?, charset: String?) {
        var essence: String?
        var charset: String?
        for value in values {
            for part in FetchHeader.split(value[...], on: ",") {
                let fields = FetchHeader.split(part, on: ";")
                guard let first = fields.first else { continue }
                let type = first.trimmingCharacters(in: FetchHeader.whitespace).lowercased()
                let tokens = type.split(separator: "/", omittingEmptySubsequences: false)
                guard tokens.count == 2, type != "*/*", tokens.allSatisfy(FetchHeader.isToken) else {
                    continue
                }
                if type != essence { charset = nil }
                essence = type
                for field in fields.dropFirst() {
                    guard let separator = field.firstIndex(of: "="),
                        field[..<separator].trimmingCharacters(in: FetchHeader.whitespace).lowercased()
                            == "charset"
                    else { continue }
                    var label = field[field.index(after: separator)...].trimmingCharacters(
                        in: FetchHeader.whitespace
                    )
                    if label.count >= 2, label.first == "\"", label.last == "\"" {
                        label = label.dropFirst().dropLast().trimmingCharacters(in: FetchHeader.whitespace)
                    }
                    guard label.utf8.count <= 256, FetchHeader.isToken(label[...]) else { continue }
                    charset = label.lowercased()
                    break
                }
            }
        }
        return (essence, charset)
    }

}
