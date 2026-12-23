import Foundation

/// What an item type character says about a response. Gopher sends no status, type or length.
extension GopherAddress {
    package static let menuType = "application/gopher-menu"

    /// Menus and searches reply with a menu.
    package var isMenu: Bool { type == UInt8(ascii: "1") || isSearch }
    package var isSearch: Bool { type == UInt8(ascii: "7") }

    /// A phone book, telnet or tn3270 item needs another protocol. A redundant server has the type of
    /// the item above it, which an address of its own does not tell.
    package var isSupported: Bool { !"28T+".utf8.contains(type) }

    private var isImage: Bool { "gIp:".utf8.contains(type) }

    /// The last name in the selector, for a file saved from this address.
    package var filename: String {
        let name = String(decoding: selector, as: UTF8.self).split { "/\\:".contains($0) }.last ?? ""
        return name.contains { $0 != "." } ? String(name) : "Download"
    }

    /// Header fields with the meaning an HTTP response would give this item, so that documents and
    /// downloads treat both alike. Nil asks for more of the body: image items do not name their format.
    func headers(startingWith body: Data, isComplete: Bool) -> [String: String]? {
        switch type {
        case UInt8(ascii: "1"), UInt8(ascii: "7"): return ["Content-Type": Self.menuType]
        case UInt8(ascii: "0"), UInt8(ascii: "3"), UInt8(ascii: "i"): return ["Content-Type": "text/plain"]
        case UInt8(ascii: "h"): return ["Content-Type": "text/html"]
        default: break
        }
        if isImage {
            guard isComplete || body.count >= Self.imagePrefix else { return nil }
            if let type = Self.imageType(body) { return ["Content-Type": type] }
        }
        let quoted = filename.unicodeScalars.allSatisfy { $0.isASCII && $0.value >= 32 && $0 != "\"" }
        let name =
            quoted
            ? "filename=\"\(filename)\""
            : "filename*=UTF-8''"
                + (filename.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")
        return [
            "Content-Type": "application/octet-stream", "Content-Disposition": "attachment; \(name)",
        ]
    }

    /// Whether a menu that ends with `tail` is complete. RFC 1436 lets either side close, and no item
    /// can look like the last line.
    func endsMenu(_ tail: Data) -> Bool {
        isMenu && (tail.suffix(4) == Data("\n.\r\n".utf8) || tail.suffix(3) == Data("\n.\n".utf8))
    }

    private static let imagePrefix = 12

    /// The signatures of MIME Sniffing §6.1 for the image formats in use.
    private static func imageType(_ body: Data) -> String? {
        let bytes = Array(body.prefix(imagePrefix))
        func starts(_ signature: [UInt8]) -> Bool { bytes.starts(with: signature) }
        if starts(Array("GIF87a".utf8)) || starts(Array("GIF89a".utf8)) { return "image/gif" }
        if starts([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) { return "image/png" }
        if starts([0xFF, 0xD8, 0xFF]) { return "image/jpeg" }
        if starts(Array("BM".utf8)) { return "image/bmp" }
        if starts(Array("RIFF".utf8)), bytes.dropFirst(8).elementsEqual("WEBP".utf8) { return "image/webp" }
        return nil
    }
}
