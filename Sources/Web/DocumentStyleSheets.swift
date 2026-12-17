import DOM
import Foundation

extension Node {
    var isStyleSheetOwner: Bool {
        switch tag {
        case "style": namespace == .html || namespace == .svg
        case "link": namespace == .html
        default: false
        }
    }
}

/// The author sources seen by scripts and layout. Parser-inserted sheets become
/// available in order. Script-inserted styles belong to the tree immediately.
final class DocumentStyleSheets {
    struct Sheet {
        let node: Node
        let source: String
        let href: URL?
        let originClean: Bool
        var rebased = false
    }

    struct Input {
        let identifier: ObjectIdentifier
        let css: String
    }

    struct Snapshot {
        var text = ""
        var sheets: [Sheet] = []
        var inputs: [Input] = []
        var exceededLimit = false

        func sheet(for node: Node) -> Sheet? {
            sheets.first { $0.node === node }
        }
    }

    private let document: Node
    private var pending: Set<ObjectIdentifier> = []
    private var linked: [ObjectIdentifier: Sheet] = [:]
    private var edits: [ObjectIdentifier: (source: String, text: String)] = [:]
    private var cached: Snapshot? = Snapshot()
    private(set) var revision: UInt64 = 0

    init(document: Node) {
        self.document = document
    }

    func begin(_ elements: [Node]) {
        linked.removeAll()
        edits.removeAll()
        pending = Set(elements.lazy.filter(\.isStyleSheetOwner).map(ObjectIdentifier.init))
        invalidate()
    }

    func activate(_ node: Node, externalSheet: Sheet? = nil) {
        if let externalSheet { linked[ObjectIdentifier(node)] = externalSheet }
        pending.remove(ObjectIdentifier(node))
        invalidate()
    }

    /// CSSOM edits affect the sheet, never the style element's child text.
    func replaceRules(in node: Node, source: String, with text: String) {
        edits[ObjectIdentifier(node)] = (source, text)
        invalidate()
    }

    func resetRules(in node: Node) {
        edits.removeValue(forKey: ObjectIdentifier(node))
        invalidate()
    }

    func invalidate() {
        revision &+= 1
        cached = nil
    }

    static func isStyleSheet(_ link: Node) -> Bool {
        guard link.namespace == .html, link.tag == "link", link["disabled"] == nil, let rel = link["rel"]
        else { return false }
        let tokens = rel.lowercased().split { " \t\n\r\u{c}".contains($0) }
        return tokens.contains("stylesheet") && !tokens.contains("alternate")
    }

    var current: Snapshot {
        if let cached { return cached }
        var result = Snapshot()
        let xhtml = document.children.first { $0.tag == "html" }?["xmlns"] == "http://www.w3.org/1999/xhtml"
        for node in document.descendants where node.isStyleSheetOwner {
            let id = ObjectIdentifier(node)
            guard !pending.contains(id) else { continue }
            let sheet: Sheet
            if node.tag == "style" {
                let type = node["type"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
                guard type.isEmpty || type == "text/css" else { continue }
                sheet = Sheet(node: node, source: node.textContent, href: nil, originClean: true)
            } else {
                guard Self.isStyleSheet(node), let external = linked[id] else { continue }
                sheet = external
            }
            result.sheets.append(sheet)

            var css = sheet.source
            if let edit = edits[id], edit.source == css {
                css = edit.text
            } else if xhtml, node.tag == "style" {
                let text = css.trimmingCharacters(in: .whitespacesAndNewlines)
                if text.hasPrefix("<![CDATA["), text.hasSuffix("]]>") {
                    css = String(text.dropFirst(9).dropLast(3))
                }
            }

            let media = node["media"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let input =
                media.isEmpty || media.lowercased() == "all"
                ? css : "@media \(media) {\n\(css)\n}"
            result.inputs.append(Input(identifier: id, css: input))
            result.text += input + "\n"
            guard result.text.utf8.count <= 8_388_608 else {
                result = Snapshot(exceededLimit: true)
                break
            }
        }
        cached = result
        return result
    }
}
