import DOM
import Foundation
import HTML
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
    static func html(_ response: Response) -> (text: String, encoding: Self) {
        let bytes = response.data
        if let mark = bom(bytes) { return (mark.decode(bytes.dropFirst(mark == .utf8 ? 3 : 2)), mark) }
        let encoding = response.charset.flatMap(Self.init(label:)) ?? prescan(bytes) ?? .utf8
        return (encoding.decode(bytes), encoding)
    }

    private static func prescan(_ data: Data) -> Self? {
        let prefix = String(decoding: data.prefix(1024), as: UTF8.self)
        for declaration in HTMLParser.encodingDeclarations(prefix) {
            guard
                let label = declaration.charset
                    ?? declaration.contentType.flatMap({ Response.mediaType([$0]).charset })
            else { continue }
            guard let encoding = Self(label: label) else { continue }
            if encoding == .singleByte(.xUserDefined) { return .singleByte(.windows1252) }
            return encoding.output
        }
        return nil
    }
}
