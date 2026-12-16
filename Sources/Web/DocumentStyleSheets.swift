import DOM
import Foundation

/// The author sources seen by scripts and layout. Parser-inserted sheets become
/// available in order. Script-inserted styles belong to the tree immediately.
final class DocumentStyleSheets {
    struct Sheet {
        let node: Node
        let source: String
        let href: URL?
        let originClean: Bool
    }

    struct Snapshot {
        var text = ""
        var sheets: [Sheet] = []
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

    init(document: Node) {
        self.document = document
    }

    func begin(_ elements: [Node]) {
        linked.removeAll()
        edits.removeAll()
        pending = Set(
            elements.lazy.filter { $0.tag == "style" || $0.tag == "link" }.map(ObjectIdentifier.init)
        )
        cached = nil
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
        cached = nil
    }

    static func isStyleSheet(_ link: Node) -> Bool {
        guard link.tag == "link", link["disabled"] == nil, let rel = link["rel"] else { return false }
        let tokens = rel.lowercased().split { " \t\n\r\u{c}".contains($0) }
        return tokens.contains("stylesheet") && !tokens.contains("alternate")
    }

    var current: Snapshot {
        if let cached { return cached }
        var result = Snapshot()
        let xhtml = document.children.first { $0.tag == "html" }?["xmlns"] == "http://www.w3.org/1999/xhtml"
        for node in document.descendants where node.tag == "style" || node.tag == "link" {
            guard !pending.contains(ObjectIdentifier(node)) else { continue }
            var css: String
            if node.tag == "style" {
                let type = node["type"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
                guard type.isEmpty || type == "text/css" else { continue }
                let source = node.textContent
                let text = xhtml ? source.trimmingCharacters(in: .whitespacesAndNewlines) : source
                if let edit = edits[ObjectIdentifier(node)], edit.source == source {
                    css = edit.text
                } else if xhtml, text.hasPrefix("<![CDATA["), text.hasSuffix("]]>") {
                    css = String(text.dropFirst(9).dropLast(3))
                } else {
                    css = source
                }
                result.sheets.append(Sheet(node: node, source: source, href: nil, originClean: true))
            } else {
                guard Self.isStyleSheet(node), let sheet = linked[ObjectIdentifier(node)] else {
                    continue
                }
                css = sheet.source
                if let edit = edits[ObjectIdentifier(node)], edit.source == sheet.source {
                    css = edit.text
                }
                result.sheets.append(sheet)
            }

            let media = node["media"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if media.isEmpty || media.lowercased() == "all" {
                result.text += css + "\n"
            } else {
                result.text += "@media \(media) {\n\(css)\n}\n"
            }
            guard result.text.utf8.count <= 8_388_608 else {
                result = Snapshot(exceededLimit: true)
                break
            }
        }
        cached = result
        return result
    }
}
