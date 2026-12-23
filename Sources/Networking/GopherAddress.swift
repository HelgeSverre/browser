import Foundation

/// A `gopher:` address split as RFC 4266 §2.1 describes it. A selector is opaque bytes, which the
/// server gets back exactly as a menu spelled them.
package struct GopherAddress: Hashable, Sendable {
    package static let defaultPort = 70

    package let host: String
    package let port: Int
    /// The item type character of RFC 1436 §3.8.
    package let type: UInt8
    package let selector: Data
    /// The words sent to a search server, also when they are empty.
    package let search: Data?

    /// Nil when `host` cannot be part of an address, or the selector or the words would end the request
    /// line early. Then a link could choose more than the one line a Gopher request has.
    package init?(host: String, port: Int = defaultPort, type: UInt8, selector: Data, search: Data? = nil) {
        guard !host.isEmpty, host.utf8.allSatisfy(Self.isHostByte), UInt16(exactly: port) != nil,
            (0x21...0x7E).contains(type), Self.isField(selector), search.map(Self.isField) ?? true
        else { return nil }
        self.host = host
        self.port = port
        self.type = type
        self.selector = selector
        self.search = search
    }

    /// Nothing is reserved after the host, so a `?` belongs to the selector. A Gopher+ string, which
    /// follows a second tab, is not supported.
    package init?(_ url: URL) {
        guard url.isGopherAddress, url.user == nil, url.password == nil,
            let host = url.host(percentEncoded: false)
        else { return nil }
        let address = url.absoluteString.utf8.prefix { $0 != UInt8(ascii: "#") }
        let authority = address.dropFirst("gopher://".utf8.count)
        let path = authority.drop { $0 != UInt8(ascii: "/") && $0 != UInt8(ascii: "?") }
        guard path.first != UInt8(ascii: "?"), let bytes = Self.decode(path.dropFirst()) else { return nil }
        let fields = bytes.dropFirst().split(separator: 0x09, omittingEmptySubsequences: false)
        guard fields.count <= 2 else { return nil }
        self.init(
            host: host,
            port: url.port ?? Self.defaultPort,
            type: bytes.first ?? UInt8(ascii: "1"),
            selector: fields.first.map { Data($0) } ?? Data(),
            search: fields.count == 2 ? Data(fields[1]) : nil
        )
    }

    package var url: URL? {
        var path = [type] + selector
        if let search { path += [0x09] + search }
        let name = host.contains(":") ? "[\(host)]" : host
        let port = port == Self.defaultPort ? "" : ":\(port)"
        return URL(string: "gopher://\(name)\(port)/\(Self.encode(path))")
    }

    package func searching(for words: String) -> Self? {
        let line = words.map { $0.isNewline || $0 == "\t" || $0 == "\0" ? " " : $0 }
        return Self(host: host, port: port, type: type, selector: selector, search: Data(String(line).utf8))
    }

    /// RFC 1436 §2 and §3.7: the selector, for a search a tab and the words, then the end of the line.
    var request: Data {
        var line = selector
        if let search {
            line.append(0x09)
            line.append(search)
        }
        return line + Data("\r\n".utf8)
    }

    private static func isField(_ bytes: Data) -> Bool {
        bytes.allSatisfy { $0 != 0x00 && $0 != 0x09 && $0 != 0x0A && $0 != 0x0D }
    }

    private static func isHostByte(_ byte: UInt8) -> Bool {
        isAlphanumeric(byte) || "-._:".utf8.contains(byte)
    }

    private static func isAlphanumeric(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
            UInt8(ascii: "0")...UInt8(ascii: "9"):
            true
        default: false
        }
    }

    private static func decode(_ text: some Sequence<UInt8>) -> [UInt8]? {
        var result: [UInt8] = []
        var bytes = text.makeIterator()
        while let byte = bytes.next() {
            guard byte == UInt8(ascii: "%") else {
                result.append(byte)
                continue
            }
            guard let high = bytes.next().flatMap(hexDigit), let low = bytes.next().flatMap(hexDigit)
            else { return nil }
            result.append(high << 4 | low)
        }
        return result
    }

    private static func hexDigit(_ byte: UInt8) -> UInt8? {
        Character(UnicodeScalar(byte)).hexDigitValue.map(UInt8.init)
    }

    /// A URL parser removes `.` and `..` between slashes. Escape the slashes beside them so that the
    /// selector survives. Everything a URL could read as its own delimiter is escaped too.
    private static func encode(_ path: [UInt8]) -> String {
        let slash = UInt8(ascii: "/")
        let segments = path.split(separator: slash, omittingEmptySubsequences: false)
        let dots = segments.map { $0.elementsEqual(".".utf8) || $0.elementsEqual("..".utf8) }
        var result = ""
        for (index, segment) in segments.enumerated() {
            if index > 0 { result += dots[index - 1] || dots[index] ? "%2F" : "/" }
            for byte in segment {
                if isAlphanumeric(byte) || "-._~!$&'()*+,;=:@".utf8.contains(byte) {
                    result.unicodeScalars.append(UnicodeScalar(byte))
                } else {
                    result += "%" + (byte < 16 ? "0" : "") + String(byte, radix: 16, uppercase: true)
                }
            }
        }
        return result
    }
}

extension URL {
    /// Whether the address names a Gopher server. `GopherAddress` checks the rest.
    public var isGopherAddress: Bool {
        scheme?.lowercased() == "gopher" && host?.isEmpty == false
    }
}
