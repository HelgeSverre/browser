import DOM
import Foundation
import HTML
import Networking

/// Documents for the items of a Gopher server. The bytes of a menu become text nodes and attributes,
/// so nothing in them can create an element.
enum GopherDocument {
    /// The document for a menu, a search, a text or an image, or nil for HTML.
    static func content(for response: Response, at address: GopherAddress) -> Node? {
        switch response.mimeType {
        case GopherAddress.menuType:
            address.isSearch && address.search == nil
                ? search(address) : menu(response.data, at: address)
        case "text/plain": text(GopherText.body(response.data))
        case let type? where type.hasPrefix("image/"):
            // The document may not send a second request for its own bytes.
            NavigatedDocument.imageDocument("data:\(type);base64,\(response.data.base64EncodedString())")
        default: nil
        }
    }

    /// Gopher does not name an encoding. Older servers used Latin-1.
    private static func encoding(of data: Data) -> WebTextEncoding {
        WebTextEncoding.bom(data)
            ?? (String(validating: data, as: UTF8.self) == nil ? .singleByte(.windows1252) : .utf8)
    }

    private static func text(_ data: Data) -> Node {
        let encoding = encoding(of: data)
        let document = NavigatedDocument.textDocument(WebTextEncoding.decode(data, charset: encoding.name))
        document.documentCharset = encoding.documentName
        return document
    }

    private static func menu(_ data: Data, at address: GopherAddress) -> Node {
        let encoding = encoding(of: data)
        let document = skeleton("<pre></pre>", titled: title(of: address, in: encoding))
        document.documentCharset = encoding.documentName
        guard let list = document.descendants.first(where: { $0.tag == "pre" }) else { return document }
        for line in GopherMenu.lines(data) {
            let label = label(for: line.type)
            list.append(
                Node(tag: "#text", data: label + String(repeating: " ", count: 6 - label.count))
            )
            let name = Node(tag: "#text", data: encoding.decode(line.name))
            if let target = line.target, let url = target.url {
                let link = Node(tag: "a", attributes: ["href": url.absoluteString])
                link.append(name)
                list.append(link)
            } else {
                list.append(name)
            }
            list.append(Node(tag: "#text", data: "\n"))
        }
        return document
    }

    private static func search(_ address: GopherAddress) -> Node {
        let document = skeleton(
            "<form><input type=search name=q aria-label=Search autofocus> <button>Search</button></form>",
            titled: title(of: address, in: .utf8)
        )
        document.documentCharset = WebTextEncoding.utf8.documentName
        return document
    }

    private static func skeleton(_ body: String, titled title: String) -> Node {
        let document = HTMLParser.parse(
            "<html><head><meta name=\"color-scheme\" content=\"light dark\"><title></title>"
                + "<style>pre { white-space: pre-wrap }</style></head><body>\(body)</body></html>",
            scriptingEnabled: false
        )
        document.quirksMode = false
        document.descendants.first { $0.tag == "title" }?.append(Node(tag: "#text", data: title))
        return document
    }

    private static func title(of address: GopherAddress, in encoding: WebTextEncoding) -> String {
        let place = address.host + encoding.decode(address.selector)
        guard let words = address.search, !words.isEmpty else { return place }
        return "\(String(decoding: words, as: UTF8.self)) – \(place)"
    }

    /// What a line leads to, in at most five characters. Text has no label.
    private static func label(for type: UInt8) -> String {
        switch type {
        case UInt8(ascii: "i"): ""
        case UInt8(ascii: "0"): "TEXT"
        case UInt8(ascii: "1"): "MENU"
        case UInt8(ascii: "2"): "PHONE"
        case UInt8(ascii: "3"): "ERROR"
        case UInt8(ascii: "7"): "FIND"
        case UInt8(ascii: "8"), UInt8(ascii: "T"): "TERM"
        case UInt8(ascii: "+"): "ALSO"
        case UInt8(ascii: "h"): "HTML"
        case UInt8(ascii: "g"), UInt8(ascii: "I"), UInt8(ascii: "p"), UInt8(ascii: ":"): "IMAGE"
        case UInt8(ascii: "s"), UInt8(ascii: "<"): "SOUND"
        case UInt8(ascii: ";"): "VIDEO"
        case UInt8(ascii: "4"), UInt8(ascii: "5"), UInt8(ascii: "6"), UInt8(ascii: "9"),
            UInt8(ascii: "d"), UInt8(ascii: "P"):
            "FILE"
        default: "?"
        }
    }
}

extension GopherMenu.Target {
    fileprivate var url: URL? {
        switch self {
        case .item(let address): address.url
        case .web(let url): url
        }
    }
}
