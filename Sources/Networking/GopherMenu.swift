import Foundation

/// The lines of a menu, as RFC 1436 §3.4 and §3.8 describe them.
package enum GopherMenu {
    package enum Target: Equatable, Sendable {
        case item(GopherAddress)
        /// A page elsewhere, which menus spell as an HTML item with the selector `URL:` and its address.
        case page(URL)
    }

    package struct Line: Equatable, Sendable {
        package let type: UInt8
        /// The name in the server's encoding, which the protocol does not state.
        package let name: Data
        /// Nil for text, for items of other protocols and for a line without a usable address.
        package let target: Target?
    }

    package static func lines(_ body: Data) -> [Line] {
        var result: [Line] = []
        // A redundant server is another copy of the item above it.
        var previous = UInt8(ascii: "1")
        for line in GopherText.lines(body) {
            if line.elementsEqual(".".utf8) { break }
            let fields = line.split(separator: 0x09, omittingEmptySubsequences: false).map { Data($0) }
            guard let type = fields[0].first, fields.count > 1 else {
                result.append(Line(type: UInt8(ascii: "i"), name: fields[0], target: nil))
                continue
            }
            result.append(
                Line(type: type, name: Data(fields[0].dropFirst()), target: target(fields, type, previous))
            )
            if type != UInt8(ascii: "+") { previous = type }
        }
        return result
    }

    /// Gopher+ adds a field after the port. It does not change the address.
    private static func target(_ fields: [Data], _ type: UInt8, _ previous: UInt8) -> Target? {
        let type = type == UInt8(ascii: "+") ? previous : type
        guard !"i328T+".utf8.contains(type) else { return nil }
        let selector = fields[1]
        if type == UInt8(ascii: "h"), selector.starts(with: "URL:".utf8) {
            let url = URL(string: String(decoding: selector.dropFirst(4), as: UTF8.self))
            guard let url, ["http", "https", "gemini"].contains(url.scheme?.lowercased()),
                url.host?.isEmpty == false
            else { return nil }
            return .page(url)
        }
        guard fields.count >= 4, let port = Int(text(fields[3])) else { return nil }
        return GopherAddress(host: text(fields[2]), port: port, type: type, selector: selector).map(
            Target.item
        )
    }

    private static func text(_ field: Data) -> String {
        String(decoding: field, as: UTF8.self).trimmingCharacters(in: .whitespaces)
    }
}

package enum GopherText {
    /// The text of a file without the line that ends it. RFC 1436 §3.6 doubles a period that starts a
    /// line, but many servers send the file as it is. Undo that only when the last line is there.
    package static func body(_ data: Data) -> Data {
        var lines = Self.lines(data)
        guard let last = lines.last, last.elementsEqual(".".utf8) else { return data }
        lines.removeLast()
        var result = Data()
        for line in lines {
            result.append(line.starts(with: "..".utf8) ? line.dropFirst() : line)
            result.append(UInt8(ascii: "\n"))
        }
        return result
    }

    /// Lines end in CRLF or, from some servers, LF.
    fileprivate static func lines(_ data: Data) -> [Data] {
        var lines = data.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false)
        if lines.last?.isEmpty == true { lines.removeLast() }
        return lines.map { $0.last == UInt8(ascii: "\r") ? $0.dropLast() : $0 }
    }
}
