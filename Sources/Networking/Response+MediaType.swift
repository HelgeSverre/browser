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

    package static func mediaType(_ values: [String]) -> (essence: String?, charset: String?) {
        let type = MediaType.extract(from: values)
        return (type?.essence, type?.charset?.lowercased())
    }

    package static func serializedMediaType(_ value: String?) -> String {
        guard let value else { return "" }
        return MediaType.extract(from: [value])?.serialized ?? ""
    }
}

/// Fetch extracts the last valid type, carrying a charset across repeated essences.
/// MIME Sniffing preserves the order and case of the first value for each parameter.
package struct MediaType {
    package let essence: String
    private var parameters: [(name: String, value: String)] = []

    var charset: String? { parameters.first { $0.name == "charset" }?.value }

    package var boundary: String? { parameters.first { $0.name == "boundary" }?.value }

    /// The first language tag of a `text/gemini` document.
    package var language: String? {
        parameters.first { $0.name == "lang" }?.value.split(separator: ",").first
            .map { $0.trimmingCharacters(in: .whitespaces) }
    }

    package var codecs: String? { parameters.first { $0.name == "codecs" }?.value }

    package static func extract(from values: [String]) -> Self? {
        var selected: Self?
        var charset: String?
        for value in values {
            for part in FetchHeader.split(value[...], on: ",") {
                guard var type = Self(part), type.essence != "*/*" else { continue }
                if selected?.essence != type.essence {
                    charset = type.charset
                } else if type.charset == nil, let charset {
                    type.parameters.append(("charset", charset))
                }
                selected = type
            }
        }
        return selected
    }

    private init?(_ input: Substring) {
        let first = input.prefix { $0 != ";" }
        let type = first.trimmingCharacters(in: FetchHeader.whitespace)
        let tokens = type.split(separator: "/", omittingEmptySubsequences: false)
        guard tokens.count == 2, tokens.allSatisfy(FetchHeader.isToken) else { return nil }
        essence = type.lowercased()

        var seen = Set<String>()
        var rest = input[first.endIndex...]
        while !rest.isEmpty {
            rest = rest.dropFirst().drop(while: { $0 == " " || $0 == "\t" })
            let key = rest.prefix { $0 != "=" && $0 != ";" }
            rest = rest[key.endIndex...]
            guard rest.first == "=" else { continue }
            rest.removeFirst()
            // Only a quote immediately after '=' can protect semicolons in a value.
            let value: String
            if rest.first == "\"" {
                rest.removeFirst()
                var unquoted = ""
                while let character = rest.popFirst(), character != "\"" {
                    unquoted.append(character == "\\" ? rest.popFirst() ?? "\\" : character)
                }
                rest = rest.drop(while: { $0 != ";" })
                value = unquoted
            } else {
                var trimmed = rest.prefix { $0 != ";" }
                rest = rest[trimmed.endIndex...]
                while trimmed.last == " " || trimmed.last == "\t" { trimmed.removeLast() }
                guard !trimmed.isEmpty else { continue }
                value = String(trimmed)
            }
            let name = key.lowercased()
            guard FetchHeader.isToken(name),
                value.utf16.allSatisfy({ $0 == 9 || (32...126).contains($0) || (128...255).contains($0) }),
                seen.insert(name).inserted
            else { continue }
            parameters.append((name, value))
        }
    }

    var serialized: String {
        var result = essence
        for (name, value) in parameters {
            result += ";\(name)="
            if FetchHeader.isToken(value) {
                result += value
            } else {
                let escaped = value.replacingOccurrences(of: "\\", with: "\\\\")
                    .replacingOccurrences(of: "\"", with: "\\\"")
                result += "\"\(escaped)\""
            }
        }
        return result
    }
}
