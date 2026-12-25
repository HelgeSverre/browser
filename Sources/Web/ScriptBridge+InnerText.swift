import CSS
import DOM
import Layout

extension ScriptBridge {
    func innerText(of element: Node) -> DOMString {
        guard !element.children.isEmpty else { return "" }
        guard element.root(composed: true) === document else { return element.domTextContent }
        var style: ComputedStyle = [:]
        for ancestor in element.flatTreeElementAncestors.reversed() {
            style = computedStyle(ancestor, nil)
            if style["display"] == "none" { return element.domTextContent }
        }

        // Required block boundaries collapse to their maximum count. Explicit
        // breaks, including leading and trailing br elements, always survive.
        enum Work {
            /// `isItem` marks the children of a flex or grid container, which are block-level.
            case visit(Node, ComputedStyle, isItem: Bool)
            case boundary(Int)
        }
        var text = InnerTextBuffer()
        func hasItems(_ style: ComputedStyle) -> Bool {
            let display = style["display"] ?? "inline"
            return display.hasSuffix("flex") || display.hasSuffix("grid")
        }
        var work = element.children.reversed().map { Work.visit($0, style, isItem: hasItems(style)) }
        while let item = work.popLast() {
            switch item {
            case .boundary(let count):
                text.boundary(count)
            case .visit(let node, let parentStyle, let isItem):
                if node.isText {
                    if (parentStyle["visibility"] ?? "visible") == "visible" {
                        text.append(node, style: parentStyle)
                    }
                    continue
                }
                guard node.isElement else { continue }
                let childStyle = computedStyle(node, nil)
                let display = childStyle["display"] ?? "inline"
                guard display != "none" else { continue }
                let visible = (childStyle["visibility"] ?? "visible") == "visible"
                if node.tag == "br" {
                    if visible { text.newline() }
                    text.insideWord = false
                    continue
                }
                if display != "contents", isItem || display != "inline" { text.insideWord = false }
                if visible {
                    let lines: Int
                    switch display {
                    case "block", "flow-root", "list-item", "flex", "grid", "-webkit-box", "table",
                        "table-caption",
                        "table-row", "table-row-group", "table-header-group", "table-footer-group":
                        lines = node.tag == "p" ? 2 : 1
                    default: lines = node.tag == "p" ? 2 : isItem && display != "contents" ? 1 : 0
                    }
                    if lines > 0 {
                        text.boundary(lines)
                        work.append(.boundary(lines))
                    }
                }
                let holdsItems = display == "contents" ? isItem : hasItems(childStyle)
                for child in node.children.reversed() {
                    work.append(.visit(child, childStyle, isItem: holdsItems))
                }
            }
        }
        return .unicode(text.value)
    }
}

private struct InnerTextBuffer {
    var value = ""
    var breaks = 0
    var space = false
    var insideWord = false

    mutating func boundary(_ count: Int) {
        space = false
        insideWord = false
        if !value.isEmpty { breaks = max(breaks, count) }
    }

    mutating func newline() {
        space = false
        flush()
        value.append("\n")
    }

    mutating func flush() {
        if breaks > 0 {
            value += String(repeating: "\n", count: breaks)
            breaks = 0
        } else if space {
            value.append(" ")
        }
        space = false
    }

    mutating func append(_ node: Node, style: ComputedStyle) {
        let mode = style["white-space-collapse"] ?? "collapse"
        let preserve = mode == "preserve" || mode == "break-spaces"
        let transform = TextTransform(style["text-transform"] ?? "", of: node.elementAncestors.first)
        let text = transform.apply(to: node.data, continuesWord: insideWord)
        insideWord = TextTransform.endsInsideWord(node.data, after: insideWord)
        for character in text {
            let lineBreak = character == "\r" || character == "\n" || character == "\r\n"
            if lineBreak && (preserve || mode == "preserve-breaks") {
                newline()
            } else if !preserve
                && (lineBreak || character == " " || character == "\t" || character == "\u{c}")
            {
                space = breaks == 0 && !value.isEmpty && value.last != "\n"
            } else {
                flush()
                value.append(character)
            }
        }
    }
}
