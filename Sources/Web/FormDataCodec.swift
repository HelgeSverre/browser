import Foundation
import JavaScript
import Networking

enum FormDataCodec {
    static func normalize(_ value: String) -> String {
        guard value.utf8.contains(13) || value.utf8.contains(10) else { return value }
        return value.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\n", with: "\r\n")
    }

    /// HTML normalizes field names and text values, but filenames are escaped as given.
    static func multipart(_ entries: [FormEntry]) -> FormPost {
        func escape(_ value: String) -> String {
            value.replacingOccurrences(of: "\r", with: "%0D", options: .literal)
                .replacingOccurrences(of: "\n", with: "%0A", options: .literal)
                .replacingOccurrences(of: "\"", with: "%22", options: .literal)
        }

        let boundary = UUID().uuidString
        var data = Data()
        for entry in entries {
            let name = escape(normalize(entry.name))
            data.append(contentsOf: "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"".utf8)
            if let file = entry.file {
                let type = file.type.isEmpty ? "application/octet-stream" : file.type
                data.append(
                    contentsOf: "; filename=\"\(escape(entry.value))\"\r\nContent-Type: \(type)\r\n\r\n".utf8
                )
                data.append(file.bytes)
            } else {
                data.append(contentsOf: "\r\n\r\n\(normalize(entry.value))".utf8)
            }
            data.append(contentsOf: "\r\n".utf8)
        }
        data.append(contentsOf: "--\(boundary)--\r\n".utf8)
        return FormPost(data: data, contentType: "multipart/form-data; boundary=\(boundary)")
    }

    static func parse(_ data: Data, contentType: String?) throws -> [FormEntry] {
        let type = contentType.flatMap { MediaType.extract(from: [$0]) }
        switch type?.essence {
        case "application/x-www-form-urlencoded":
            return URLQuery.parse(Array(data)).map { FormEntry($0.name, $0.value) }
        case "multipart/form-data":
            guard let boundary = type?.boundary, !boundary.isEmpty else { throw malformed }
            return try multipart(data, boundary: boundary)
        default:
            throw JSError.type("Expected a form body content type")
        }
    }

    private static var malformed: JSError { .type("Invalid multipart form data") }

    /// Delimiters occupy complete lines. Preamble and epilogue are discarded.
    /// A boundary prefix inside a file does not terminate the part.
    private static func multipart(_ data: Data, boundary: String) throws -> [FormEntry] {
        // MIME parameters are ByteStrings. Match their bytes case-sensitively.
        let marker = Data([45, 45] + boundary.utf16.map { UInt8($0) })
        var entries: [FormEntry] = []
        var start: Data.Index?
        var search = data.startIndex
        while let range = data.range(of: marker, in: search..<data.endIndex) {
            search = range.upperBound
            let line = range.lowerBound
            guard
                line == data.startIndex
                    || (line >= data.startIndex + 2 && data[line - 2] == 13 && data[line - 1] == 10)
            else { continue }
            var suffix = data[range.upperBound...]
            let closing = suffix.starts(with: [45, 45])
            if closing { suffix = suffix.dropFirst(2) }
            suffix = suffix.drop(while: { $0 == 32 || $0 == 9 })
            guard (closing && suffix.isEmpty) || suffix.starts(with: [13, 10]) else { continue }
            if let start {
                guard start <= line - 2 else { throw malformed }
                entries.append(try part(data[start..<(line - 2)]))
            }
            if closing { return entries }
            start = suffix.startIndex + 2
        }
        throw malformed
    }

    private static func part(_ data: Data) throws -> FormEntry {
        guard let separator = data.range(of: Data([13, 10, 13, 10])) else { throw malformed }
        let headers = String(decoding: data[..<separator.lowerBound], as: UTF8.self)
        var disposition: String?
        var contentType: String?
        for line in headers.split(separator: "\r\n") {
            guard let colon = line.firstIndex(of: ":"), FetchHeader.isToken(line[..<colon]),
                !line.utf8.contains(10), !line.utf8.contains(13)
            else { throw malformed }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            switch line[..<colon].lowercased() {
            case "content-disposition":
                guard disposition == nil else { throw malformed }
                disposition = value
            case "content-type":
                guard contentType == nil else { throw malformed }
                contentType = value
            default: break
            }
        }
        guard let disposition else { throw malformed }
        let (name, filename) = try parameters(disposition)
        let bytes = data[separator.upperBound...]
        if let filename {
            return FormEntry(
                name,
                file: ScriptBlob(bytes: Data(bytes), type: contentType ?? "text/plain", name: filename)
            )
        }
        // Fetch always uses UTF-8 without BOM handling for non-file parts.
        return FormEntry(name, String(decoding: bytes, as: UTF8.self))
    }

    private static func parameters(_ disposition: String) throws -> (String, String?) {
        let whitespace = CharacterSet(charactersIn: " \t")
        // A combining mark at the start of a name can share a grapheme with the quote.
        let scalars = disposition.unicodeScalars
        let kind = scalars.prefix { $0 != ";" }
        guard String(kind).trimmingCharacters(in: whitespace).lowercased() == "form-data" else {
            throw malformed
        }
        var rest = scalars[kind.endIndex...]
        var name: String?
        var filename: String?
        while !rest.isEmpty {
            guard rest.popFirst() == ";" else { throw malformed }
            let attribute = rest.prefix { $0 != "=" && $0 != ";" }
            let key = String(attribute).trimmingCharacters(in: whitespace)
            rest = rest[attribute.endIndex...]
            guard FetchHeader.isToken(key), rest.popFirst() == "=" else { throw malformed }
            rest = rest.drop(while: { $0 == " " || $0 == "\t" })
            var value = ""
            if rest.first == "\"" {
                rest.removeFirst()
                while true {
                    guard let quote = rest.firstIndex(of: "\"") else { throw malformed }
                    let segment = rest[..<quote]
                    rest = rest[quote...].dropFirst()
                    let suffix = rest.drop(while: { $0 == " " || $0 == "\t" })
                    if suffix.isEmpty || suffix.first == ";" {
                        value += String(segment)
                        rest = suffix
                        break
                    }
                    // HTML emits literal backslashes. Accept a quoted-pair
                    // for an interior quote without stripping other slashes.
                    guard segment.last == "\\" else { throw malformed }
                    value += String(segment.dropLast()) + "\""
                }
            } else {
                let token = rest.prefix { $0 != ";" }
                rest = rest[token.endIndex...]
                value = String(token).trimmingCharacters(in: whitespace)
                guard FetchHeader.isToken(value) else { throw malformed }
            }
            switch key.lowercased() {
            case "name": if name == nil { name = value }
            case "filename": if filename == nil { filename = value }
            default: break
            }
        }
        guard let name else { throw malformed }
        return (name, filename)
    }
}
