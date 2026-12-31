import CSS
import DOM
import Foundation
import Networking

extension Node {
    var isStyleSheetOwner: Bool {
        isStyleElement || (tag == "link" && namespace == .html)
    }

    var isBaseElement: Bool {
        tag == "base" && namespace == .html
    }

    var enclosingStyleElement: Node? {
        guard isInsideStyleElement else { return nil }
        var current: Node? = self
        while let node = current {
            if node.isStyleElement {
                return node
            }
            current = node.parent
        }
        return nil
    }

    var containsStyleSheetAffectingNode: Bool {
        if isStyleSheetAffectingTag || shadowRoot != nil { return true }
        let direct = children
        guard !direct.isEmpty else { return false }
        if direct.count == 1 {
            let only = direct[0]
            if !only.isElement { return false }
            if only.isStyleSheetAffectingTag || only.shadowRoot != nil { return true }
            if only.children.isEmpty { return false }
        }
        var stack: [Node] = []
        for child in direct where child.isElement {
            if child.isStyleSheetAffectingTag || child.shadowRoot != nil { return true }
            if !child.children.isEmpty { stack.append(contentsOf: child.children) }
        }
        while let node = stack.popLast() {
            guard node.isElement else { continue }
            if node.isStyleSheetAffectingTag || node.shadowRoot != nil {
                return true
            }
            if !node.children.isEmpty {
                stack.append(contentsOf: node.children)
            }
        }
        return false
    }

    func affectsStyleSheets(attribute name: String) -> Bool {
        if isStyleSheetOwner {
            let lower = name.asciiLowercased
            if tag == "style" {
                return lower == "type" || lower == "media"
            }
            switch lower {
            case "rel", "href", "disabled", "type", "media", "crossorigin", "referrerpolicy", "integrity",
                "as":
                return true
            default:
                return false
            }
        }
        if isBaseElement {
            return name.asciiLowercased == "href"
        }
        return false
    }
}

extension ScriptBridge {
    /// A same-origin frame's document is styled and laid out by the frame's
    /// page, even when a script in this realm changes it.
    private func framePage(rendering node: Node) -> Page? {
        guard !node.isOwnedBy(document) else { return nil }
        return frames?.owner(of: node)
    }

    func authorSheets(for node: Node) -> DocumentStyleSheets {
        framePage(rendering: node)?.authorSheets ?? authorSheets
    }

    /// The child owns its layout. Its content does not size the iframe, so
    /// painting the new content can reuse the parent's viewport measurement.
    func frameContentChanged(_ page: Page) {
        if page.embeddingFrame?.parent?.document === document {
            needsPaint = true
        } else {
            needsLayout = true
        }
    }

    /// Whether the node is in this document or in the document of a frame. Only those are laid out.
    func isInRenderedDocument(_ node: Node) -> Bool {
        guard node.isConnected else { return false }
        if node.isOwnedBy(document) { return true }
        guard let owner = node.nodeDocument else { return false }
        return frames?.owner(of: owner) != nil
    }

    func invalidateLayout(
        rendering node: Node,
        reason: String = "dom",
        inlineStyleTarget: Node? = nil,
        classMutation: (target: Node, changedNames: Set<String>)? = nil
    ) {
        guard isInRenderedDocument(node) else {
            if reason == "style-attribute" { clientGeometry?.recordChildStyleChange(on: node) }
            changedOutsideDocument()
            return
        }
        invalidateRenderedLayout(
            for: node,
            reason: reason,
            inlineStyleTarget: inlineStyleTarget,
            classMutation: classMutation
        )
    }

    func invalidateRenderedLayout(
        for node: Node,
        reason: String = "dom",
        inlineStyleTarget: Node? = nil,
        classMutation: (target: Node, changedNames: Set<String>)? = nil
    ) {
        guard let page = framePage(rendering: node) else {
            invalidateLayout(
                reason: reason,
                inlineStyleTarget: inlineStyleTarget,
                classMutation: classMutation
            )
            return
        }
        if let realm = page.scripts, realm !== self {
            realm.invalidateLayout(
                reason: reason,
                inlineStyleTarget: inlineStyleTarget,
                classMutation: classMutation
            )
        } else {
            page.clientGeometry?.invalidate(
                reason: reason,
                inlineStyleTarget: inlineStyleTarget,
                classMutation: classMutation
            )
        }
        frameContentChanged(page)
    }

    /// Clear CSSOM rule edits and cached sheet wrappers when a `<style>` element's text changes.
    func resetStyleElementRules(for style: Node) {
        let id = ObjectIdentifier(style)
        authorSheets(for: style).resetRules(in: style)
        styleSheetObjects[id] = nil
        if let realm = framePage(rendering: style)?.scripts, realm !== self {
            realm.styleSheetObjects[id] = nil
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
        var adoptionCount = 0
    }

    struct Sheet {
        let node: Node
        let source: String
        let href: URL?
        let originClean: Bool
        var rebased = false
        var referrerPolicy: ReferrerPolicy?
        var imports: ImportedStyleSheets?
        var graph: StyleSheetGraph?
    }

    struct Input {
        let identifier: ObjectIdentifier
        let content: StyleSheetContent
        let source: Sheet?
    }

    struct Link: Sendable, Equatable {
        let href: String
        let credentials: ScriptCredentials?
        let referrerPolicy: ReferrerPolicy?
        let integrity: String

        enum Relation: String { case stylesheet, preload, modulepreload }

        init?(_ node: Node, relation: Relation = .stylesheet) {
            guard node.namespace == .html, node.tag == "link", let rel = node["rel"], let href = node["href"],
                href.unicodeScalars.contains(where: { !" \t\n\u{c}\r".unicodeScalars.contains($0) })
            else { return nil }
            let tokens = rel.asciiLowercased.split { " \t\n\r\u{c}".contains($0) }
            guard tokens.contains(Substring(relation.rawValue)) else { return nil }
            if relation == .stylesheet {
                guard node["disabled"] == nil, !tokens.contains("alternate") else { return nil }
                if let type = node["type"], !type.isEmpty, type.asciiLowercased != "text/css" { return nil }
            }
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
        var styles: [(Node, String)] = []
        var fontLinks: [Node] = []
        var moduleLinks: [(Node, Link)] = []
        var baseHref: String?
        var text: String { inputs.map { $0.content.text + "\n" }.joined() }
        var sheets: [Sheet] = []
        var inputs: [Input] = []
        var shadows: [ObjectIdentifier: Snapshot] = [:]

        mutating func append(
            _ id: ObjectIdentifier,
            css: String,
            media: String,
            source: Sheet?,
            implicitScopeRoot: ObjectIdentifier? = nil
        ) {
            let content = StyleSheetContent(
                css: css,
                media: media.lowercased() == "all" ? "" : media,
                imports: source?.imports,
                implicitScopeRoot: implicitScopeRoot
            )
            inputs.append(Input(identifier: id, content: content, source: source))
        }

    }

    private let document: Node
    private var adopted: [ObjectIdentifier: [Constructed]] = [:]

    func adopt(_ sheet: Constructed, at index: Int, in root: Node) {
        let id = ObjectIdentifier(root)
        var list = adopted[id, default: []]
        if index == list.count {
            sheet.adoptionCount += 1
            list.append(sheet)
            adopted[id] = list
            invalidate()
        } else if list.indices.contains(index), list[index] !== sheet {
            list[index].adoptionCount -= 1
            sheet.adoptionCount += 1
            list[index] = sheet
            adopted[id] = list
            invalidate()
        }
    }

    func truncate(to count: Int, in root: Node) {
        let id = ObjectIdentifier(root)
        guard let existing = adopted[id], count < existing.count else { return }
        for index in count..<existing.count {
            existing[index].adoptionCount -= 1
        }
        adopted[id]?.removeSubrange(count...)
        invalidate()
    }

    private var requested: [ObjectIdentifier: Link] = [:]
    private var requestedStyles: [ObjectIdentifier: String] = [:]
    /// Connected CSS `<style>` elements confirmed to have no `@import` rules for the recorded text.
    private var importlessStyles: [ObjectIdentifier: String] = [:]
    private var reconciledStyles: (revision: UInt64, isXHTML: Bool)?
    private var pending: Set<ObjectIdentifier> = []
    private var linked: [ObjectIdentifier: Sheet] = [:]
    /// The imports loaded for a style element apply until its text changes.
    private var styleImports:
        [ObjectIdentifier: (source: String, sheets: ImportedStyleSheets, graph: StyleSheetGraph?)] = [:]
    private var edits: [ObjectIdentifier: (source: String, text: String, imports: ImportedStyleSheets?)] = [:]
    /// The text of each sheet that a script disabled. A sheet for another text starts out enabled.
    private var disabled: [ObjectIdentifier: String] = [:]
    private var cached: Snapshot? = Snapshot()
    private(set) var revision: UInt64 = 0

    init(document: Node) {
        self.document = document
    }

    func begin(_ elements: [Node]) {
        requested.removeAll()
        requestedStyles.removeAll()
        importlessStyles.removeAll()
        reconciledStyles = nil
        for node in elements where node.tag == "link" {
            requested[ObjectIdentifier(node)] = Link(node)
        }
        linked.removeAll()
        styleImports.removeAll()
        edits.removeAll()
        disabled.removeAll()
        pending = Set(elements.lazy.filter(\.isStyleSheetOwner).map(ObjectIdentifier.init))
        invalidate()
    }

    /// Records the sheets fetched for the text of a style element.
    func setImports(
        _ sheets: ImportedStyleSheets?,
        graph: StyleSheetGraph?,
        of style: Node,
        source: String
    ) {
        let id = ObjectIdentifier(style)
        importlessStyles[id] = nil
        requestedStyles[id] = source
        if let sheets {
            styleImports[id] = (source, sheets, graph)
        } else {
            styleImports[id] = nil
        }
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
            disabled[id] = nil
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

    /// Observe connected CSS `<style>` elements at the end of each script turn.
    /// Removing an element or changing its text cancels any outstanding import load.
    func reconcileStyles(
        cancel: (ObjectIdentifier) -> Void,
        request: (Node, String, String) -> Void
    ) {
        let xhtml = isXHTML
        if let reconciled = reconciledStyles,
            reconciled.revision == revision,
            reconciled.isXHTML == xhtml
        {
            return
        }
        let previousXHTML = reconciledStyles?.isXHTML
        let styles = current.styles
        reconciledStyles = (revision, xhtml)
        guard !styles.isEmpty || !requestedStyles.isEmpty || !importlessStyles.isEmpty else { return }
        var previous = requestedStyles
        var previousImportless = importlessStyles
        requestedStyles.removeAll(keepingCapacity: true)
        importlessStyles.removeAll(keepingCapacity: true)
        func forget(_ id: ObjectIdentifier) {
            styleImports[id] = nil
            cancel(id)
        }
        for (node, source) in styles {
            let id = ObjectIdentifier(node)
            if let old = previous.removeValue(forKey: id) {
                if old == source {
                    requestedStyles[id] = source
                    continue
                }
                forget(id)
            }
            if previousXHTML == xhtml, previousImportless.removeValue(forKey: id) == source {
                importlessStyles[id] = source
                continue
            }
            let css = styleText(source)
            guard ImportPrelude.hasImports(in: css) else {
                importlessStyles[id] = source
                continue
            }
            requestedStyles[id] = source
            request(node, source, css)
        }
        for id in previous.keys { forget(id) }
    }

    /// CSSOM edits affect the sheet, never the style element's child text.
    func replaceRules(in node: Node, source: String, with text: String, imports: ImportedStyleSheets?) {
        edits[ObjectIdentifier(node)] = (source, text, imports)
        invalidate()
    }

    func resetRules(in node: Node) {
        edits.removeValue(forKey: ObjectIdentifier(node))
        disabled.removeValue(forKey: ObjectIdentifier(node))
        invalidate()
    }

    func isDisabled(_ node: Node, source: String) -> Bool {
        disabled[ObjectIdentifier(node)] == source
    }

    /// A disabled sheet stays in the list of sheets but does not apply.
    func setDisabled(_ value: Bool, node: Node, source: String) {
        disabled[ObjectIdentifier(node)] = value ? source : nil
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

    func hasCurrentStyleRequest(for node: Node, source: String) -> Bool {
        let root = node.root(composed: false)
        guard node.isStyleSheetOwner, node.tag == "style", Self.isCSS(node),
            root.tag == "#document" || root.shadowOptions != nil
        else { return false }
        return requestedStyles[ObjectIdentifier(node)] == source && node.textContent == source
    }

    func hasRuleEdit(for node: Node) -> Bool {
        edits[ObjectIdentifier(node)] != nil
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

    static func isCSS(_ style: Node) -> Bool {
        let type = style["type"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        return type.isEmpty || type == "text/css"
    }

    private var isXHTML: Bool {
        document.children.first { $0.tag == "html" }?["xmlns"] == "http://www.w3.org/1999/xhtml"
    }

    /// The CSS in the text of a style element.
    func styleText(_ source: String) -> String {
        guard isXHTML else { return source }
        let text = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix("<![CDATA["), text.hasSuffix("]]>") else { return source }
        return String(text.dropFirst(9).dropLast(3))
    }

    func snapshot(for root: Node) -> Snapshot {
        if root === document { return current }
        if let cached = current.shadows[ObjectIdentifier(root)] { return cached }
        var roots: [Node] = []
        return snapshot(for: root, collecting: &roots)
    }

    /// The sheet that an element has now. Only elements in a document or shadow tree have one.
    func sheet(of node: Node) -> Sheet? {
        let id = ObjectIdentifier(node)
        let root = node.root(composed: false)
        guard node.isStyleSheetOwner, root.tag == "#document" || root.shadowOptions != nil,
            !pending.contains(id)
        else { return nil }
        guard node.tag == "style" else {
            guard let link = Link(node), requested[id] == link else { return nil }
            return linked[id]
        }
        guard Self.isCSS(node) else { return nil }
        let source = node.textContent
        let loaded = styleImports[id].flatMap { $0.source == source ? $0 : nil }
        return Sheet(
            node: node,
            source: source,
            href: nil,
            originClean: true,
            imports: loaded?.sheets,
            graph: loaded?.graph
        )
    }

    private func snapshot(for root: Node, collecting roots: inout [Node]) -> Snapshot {
        var result = Snapshot()
        for node in root.descendants {
            if let shadow = node.shadowRoot { roots.append(shadow) }
            if node.tag == "base", node.namespace == .html, result.baseHref == nil {
                result.baseHref = node["href"]
            }
            guard node.isStyleSheetOwner else { continue }
            let id = ObjectIdentifier(node)
            if node.tag == "link" {
                if node["as"]?.asciiLowercased == "font" { result.fontLinks.append(node) }
                if let link = Link(node) { result.links.append((node, link)) }
                if let link = Link(node, relation: .modulepreload) {
                    result.moduleLinks.append((node, link))
                }
            } else if node.tag == "style", Self.isCSS(node), !pending.contains(id) {
                result.styles.append((node, node.textContent))
            }
            guard let sheet = sheet(of: node) else { continue }
            result.sheets.append(sheet)
            if isDisabled(node, source: sheet.source) { continue }

            var applied = sheet
            var css = sheet.source
            if node.tag == "style" { css = styleText(css) }
            if let edit = edits[id], edit.source == sheet.source {
                css = edit.text
                applied.imports = edit.imports
            }

            let media = node["media"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let scopeRoot = node.tag == "style" ? node.parent.map(ObjectIdentifier.init) : nil
            result.append(id, css: css, media: media, source: applied, implicitScopeRoot: scopeRoot)
        }
        for sheet in adopted[ObjectIdentifier(root)] ?? [] where !sheet.disabled {
            result.append(ObjectIdentifier(sheet), css: sheet.text, media: sheet.media, source: nil)
        }
        return result
    }
}

extension DocumentStyleSheets.Sheet {
    init(
        node: Node,
        external: ExternalStyleSheet,
        imports: ImportedStyleSheets? = nil,
        graph: StyleSheetGraph? = nil
    ) {
        self.init(
            node: node,
            source: external.css,
            href: external.href,
            originClean: external.originClean,
            rebased: external.rebased,
            referrerPolicy: external.referrerPolicy,
            imports: imports,
            graph: graph
        )
    }
}
