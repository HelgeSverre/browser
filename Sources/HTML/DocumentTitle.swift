import DOM

extension Node {
    /// HTML document titles use the first HTML title, ignoring titles in embedded SVG.
    /// https://html.spec.whatwg.org/multipage/dom.html#document.title
    package var documentTitle: String? {
        guard let title = titleElement else { return nil }
        let text: String = title.children.lazy.filter { $0.tag == "#text" }.map(\.data).joined()
        return text.unicodeScalars.split {
            switch $0 {
            case "\t", "\n", "\u{c}", "\r", " ": true
            default: false
            }
        }.map(String.init).joined(separator: " ")
    }

    package func setDocumentTitle(_ text: String) {
        if let title = titleElement {
            title.textContent = text
        } else if let root = children.first(where: { $0.tag == "html" && $0.namespace == .html }),
            let head = root.children.first(where: { $0.tag == "head" && $0.namespace == .html })
        {
            let title = Node(tag: "title")
            title.textContent = text
            head.append(title)
        }
    }

    private var titleElement: Node? {
        descendants.first { $0.tag == "title" && $0.namespace == .html }
    }
}
