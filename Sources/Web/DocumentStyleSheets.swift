import DOM
import Foundation
import Networking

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
    final class Constructed {
        var text = ""
        var disabled = false
        var media = ""
    }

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
        let source: Sheet?
    }

    struct Link: Sendable, Equatable {
        let href: String
        let credentials: ScriptCredentials?
        let referrerPolicy: ReferrerPolicy?
        let integrity: String

        init?(_ node: Node) {
            guard DocumentStyleSheets.isStyleSheet(node), let href = node["href"],
                href.unicodeScalars.contains(where: { !" \t\n\u{c}\r".unicodeScalars.contains($0) })
            else { return nil }
            self.href = href
            credentials = node["crossorigin"].map {
                $0.asciiLowercased == "use-credentials" ? .include : .sameOrigin
            }
            referrerPolicy = ReferrerPolicy(rawValue: node["referrerpolicy"]?.asciiLowercased ?? "")
            integrity = node["integrity"] ?? ""
        }
    }

    struct Snapshot {
        var links: [(Node, Link)] = []
        var text: String { inputs.map { $0.css + "\n" }.joined() }
        var byteCount = 0
        var sheets: [Sheet] = []
        var inputs: [Input] = []
        var exceededLimit = false
        var shadows: [ObjectIdentifier: Snapshot] = [:]

        mutating func append(_ id: ObjectIdentifier, css: String, media: String, source: Sheet?) {
            guard !exceededLimit else { return }
            let input =
                media.isEmpty || media.lowercased() == "all"
                ? css : "@media \(media) {\n\(css)\n}"
            byteCount += input.utf8.count + 1
            guard byteCount <= 8_388_608 else {
                self = Snapshot(exceededLimit: true)
                return
            }
            inputs.append(Input(identifier: id, css: input, source: source))
        }

        func sheet(for node: Node) -> Sheet? {
            sheets.first { $0.node === node }
        }
    }

    private let document: Node
    private var adopted: [ObjectIdentifier: [Constructed]] = [:]

    func adopt(_ sheet: Constructed, at index: Int, in root: Node) {
        let id = ObjectIdentifier(root)
        if index == adopted[id, default: []].count {
            adopted[id, default: []].append(sheet)
        } else {
            adopted[id]?[index] = sheet
        }
    }

    func truncate(to count: Int, in root: Node) {
        adopted[ObjectIdentifier(root)]?.removeSubrange(count...)
    }

    private var requested: [ObjectIdentifier: Link] = [:]
    private var pending: Set<ObjectIdentifier> = []
    private var linked: [ObjectIdentifier: Sheet] = [:]
    private var edits: [ObjectIdentifier: (source: String, text: String)] = [:]
    private var cached: Snapshot? = Snapshot()
    private(set) var revision: UInt64 = 0

    init(document: Node) {
        self.document = document
    }

    func begin(_ elements: [Node]) {
        requested.removeAll()
        for node in elements where node.tag == "link" {
            requested[ObjectIdentifier(node)] = Link(node)
        }
        linked.removeAll()
        edits.removeAll()
        pending = Set(elements.lazy.filter(\.isStyleSheetOwner).map(ObjectIdentifier.init))
        invalidate()
    }

    func activate(_ node: Node, externalSheet: Sheet? = nil) {
        linked[ObjectIdentifier(node)] = externalSheet
        pending.remove(ObjectIdentifier(node))
        invalidate()
    }

    /// Observe the final connected set at the end of each script turn. Changes
    /// to presentation alone (media or tree order) reuse the existing response.
    func reconcileLinks(cancel: (ObjectIdentifier) -> Void, request: (Node, Link) -> Void) {
        let links = current.links
        guard !links.isEmpty || !requested.isEmpty else { return }
        var previous = requested
        requested.removeAll(keepingCapacity: true)
        func forget(_ id: ObjectIdentifier) {
            linked[id] = nil
            edits[id] = nil
            cancel(id)
        }
        for (node, link) in links {
            let id = ObjectIdentifier(node)
            requested[id] = link
            if let old = previous.removeValue(forKey: id) {
                if old == link { continue }
                forget(id)
            }
            request(node, link)
        }
        for id in previous.keys { forget(id) }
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

    func hasCurrentRequest(for node: Node) -> Bool {
        guard node.root(composed: false) === document, let link = Link(node) else { return false }
        return requested[ObjectIdentifier(node)] == link
    }

    private static func isStyleSheet(_ link: Node) -> Bool {
        guard link.namespace == .html, link.tag == "link", link["disabled"] == nil, let rel = link["rel"]
        else { return false }
        if let type = link["type"], !type.isEmpty, type.asciiLowercased != "text/css" { return false }
        let tokens = rel.lowercased().split { " \t\n\r\u{c}".contains($0) }
        return tokens.contains("stylesheet") && !tokens.contains("alternate")
    }

    var current: Snapshot {
        if let cached { return cached }
        var roots: [Node] = []
        var result = snapshot(for: document, collecting: &roots)
        while let root = roots.popLast() {
            result.shadows[ObjectIdentifier(root)] = snapshot(for: root, collecting: &roots)
        }
        cached = result
        return result
    }

    func snapshot(for root: Node) -> Snapshot {
        if root === document { return current }
        if let cached = current.shadows[ObjectIdentifier(root)] { return cached }
        var roots: [Node] = []
        return snapshot(for: root, collecting: &roots)
    }

    private func snapshot(for root: Node, collecting roots: inout [Node]) -> Snapshot {
        var result = Snapshot()
        let xhtml = document.children.first { $0.tag == "html" }?["xmlns"] == "http://www.w3.org/1999/xhtml"
        for node in root.descendants {
            if let shadow = node.shadowRoot { roots.append(shadow) }
            guard node.isStyleSheetOwner, !result.exceededLimit else { continue }
            let id = ObjectIdentifier(node)
            if node.tag == "link" {
                guard let link = Link(node) else { continue }
                result.links.append((node, link))
                guard requested[id] == link else { continue }
            }
            guard !pending.contains(id) else { continue }
            let sheet: Sheet
            if node.tag == "style" {
                let type = node["type"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
                guard type.isEmpty || type == "text/css" else { continue }
                sheet = Sheet(node: node, source: node.textContent, href: nil, originClean: true)
            } else {
                guard let external = linked[id] else { continue }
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
            result.append(id, css: css, media: media, source: sheet)
        }
        for sheet in adopted[ObjectIdentifier(root)] ?? [] where !sheet.disabled {
            result.append(ObjectIdentifier(sheet), css: sheet.text, media: sheet.media, source: nil)
        }
        return result
    }
}
