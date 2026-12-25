import DOM
import Foundation
import HTML
import Layout

extension SVGImage {
    /// Image documents are inert. Neither page images nor icons run scripts or load subresources.
    static func parse(_ data: Data) -> Node? {
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        var source = text.drop(while: { $0 == "\u{FEFF}" || $0.isWhitespace })
        while source.hasPrefix("<?xml") || source.hasPrefix("<!--") {
            let terminator = source.hasPrefix("<!--") ? "-->" : "?>"
            guard let end = source.range(of: terminator) else { return nil }
            source = source[end.upperBound...].drop(while: \.isWhitespace)
        }

        // HTML recovery can synthesize a document around fragments or leave
        // elements open at EOF. Only accept one complete, standalone SVG root.
        let markup = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let closesItself = markup.hasSuffix("/>")
        guard markup.hasPrefix("<svg"), closesItself || markup.hasSuffix("</svg>") else { return nil }
        let fragment = HTMLParser.parseInert(markup, fragmentContext: Node(tag: "div"))
        guard fragment.children.count == 1, let svg = fragment.children.first, svg.tag == "svg",
            svg.namespace == .svg, !closesItself || svg.children.isEmpty
        else { return nil }
        if let namespace = svg.attribute(qualified: "xmlns"), namespace.value != NodeNamespace.svg.uri {
            return nil
        }
        return svg
    }
}
