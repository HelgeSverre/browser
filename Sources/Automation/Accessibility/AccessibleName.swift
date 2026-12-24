import DOM
import Foundation

/// WAI-ARIA AccName 1.2 + HTML-AAM accessible name and description computation.
enum AccessibleName {
    struct LookupIndex {
        /// Maps element `id` to the first matching element in document order.
        let elementsByID: [String: Node]
        /// Maps each labelable control (`ObjectIdentifier`) to its associated `<label>` elements in document order.
        let labelsByControl: [ObjectIdentifier: [Node]]

        init(document: Node) {
            var byID: [String: Node] = [:]
            var allLabels: [Node] = []

            func visit(_ node: Node) {
                if HTMLAAM.isElement(node) {
                    if let id = node["id"], !id.isEmpty, byID[id] == nil {
                        byID[id] = node
                    }
                    if node.namespace == .html && HTMLAAM.asciiLowercased(node.tag) == "label" {
                        allLabels.append(node)
                    }
                }
                for child in node.children {
                    visit(child)
                }
            }
            visit(document)

            var byControl: [ObjectIdentifier: [Node]] = [:]
            for label in allLabels {
                let target: Node?
                if let forID = label["for"] {
                    if !forID.isEmpty, let candidate = byID[forID], HTMLAAM.isLabelable(candidate) {
                        target = candidate
                    } else {
                        target = nil
                    }
                } else {
                    target = Self.firstLabelableDescendant(of: label)
                }
                if let target {
                    byControl[ObjectIdentifier(target), default: []].append(label)
                }
            }

            self.elementsByID = byID
            self.labelsByControl = byControl
        }

        private static func firstLabelableDescendant(of root: Node) -> Node? {
            for child in root.children {
                if HTMLAAM.isLabelable(child) { return child }
                if let found = firstLabelableDescendant(of: child) { return found }
            }
            return nil
        }
    }

    struct ComputationResult {
        let name: String
        let source: String
        let usedTitle: Bool
    }

    // MARK: - Public-Facing Internal Entry Points

    /// Computes the accessible name and its source for `node` following AccName 1.2.
    static func compute(
        for node: Node,
        role: String,
        index: LookupIndex,
        computedStyle: ((Node) -> [String: String])? = nil,
        inPreformatted: Bool = false
    ) -> (name: String, source: String)? {
        guard
            let result = computeDetailed(
                for: node,
                role: role,
                index: index,
                computedStyle: computedStyle,
                inPreformatted: inPreformatted
            )
        else { return nil }
        return (result.name, result.source)
    }

    /// Computes the accessible name, source, and whether the `title` attribute was consumed.
    static func computeDetailed(
        for node: Node,
        role: String,
        index: LookupIndex,
        computedStyle: ((Node) -> [String: String])? = nil,
        inPreformatted: Bool = false
    ) -> ComputationResult? {
        if node.tag == "#document" {
            if let explicit = nameFromLabelledByOrLabel(
                for: node,
                index: index,
                computedStyle: computedStyle
            ) {
                return ComputationResult(name: explicit.name, source: explicit.source, usedTitle: false)
            }
            if let titleText = documentTitle(of: node) {
                return ComputationResult(name: titleText, source: "relatedElement", usedTitle: false)
            }
            return nil
        }

        if node.tag == "#text" {
            let value = inPreformatted ? node.data : HTMLAAM.collapseASCIIWhitespace(node.data)
            return value.isEmpty ? nil : ComputationResult(name: value, source: "contents", usedTitle: false)
        }

        guard HTMLAAM.isElement(node) else { return nil }

        var visited = Set<ObjectIdentifier>()
        return computeElementName(
            for: node,
            role: role,
            index: index,
            computedStyle: computedStyle,
            allowLabelledBy: true,
            includeHidden: false,
            skippingControl: nil,
            visited: &visited
        )
    }

    /// Checks whether `node` has an accessible name from `aria-labelledby`, `aria-label`, or `title`.
    /// Used by HTML-AAM to resolve `<section>` → `"region"` vs `"generic"` and `<form>` → `"form"` vs `"generic"`
    /// without invoking content-based recursion.
    static func hasExplicitLabelOrTitle(
        for node: Node,
        index: LookupIndex,
        computedStyle: ((Node) -> [String: String])? = nil
    ) -> Bool {
        if nameFromLabelledByOrLabel(for: node, index: index, computedStyle: computedStyle) != nil {
            return true
        }
        if let title = node["title"], !HTMLAAM.collapseASCIIWhitespace(title).isEmpty {
            return true
        }
        return false
    }

    /// Computes accessible description: `aria-describedby` → `aria-description` → `title` (when unused as name).
    static func computeDescription(
        for node: Node,
        usedTitleAsName: Bool,
        index: LookupIndex,
        computedStyle: ((Node) -> [String: String])? = nil
    ) -> String? {
        guard HTMLAAM.isElement(node) else { return nil }

        if let targets = references("aria-describedby", of: node, index: index) {
            var visited = Set<ObjectIdentifier>()
            visited.insert(ObjectIdentifier(node))
            let parts = resolveReferences(
                targets,
                from: node,
                index: index,
                computedStyle: computedStyle,
                visited: &visited
            )
            let combined = HTMLAAM.collapseASCIIWhitespace(parts.joined(separator: " "))
            if !combined.isEmpty { return combined }
        }

        if let ariaDescription = node.ariaValue("aria-description") {
            let collapsed = HTMLAAM.collapseASCIIWhitespace(ariaDescription)
            if !collapsed.isEmpty { return collapsed }
        }

        if !usedTitleAsName, let title = node["title"] {
            let collapsed = HTMLAAM.collapseASCIIWhitespace(title)
            if !collapsed.isEmpty { return collapsed }
        }

        return nil
    }

    // MARK: - Core AccName 1.2 Algorithm

    private static func nameFromLabelledByOrLabel(
        for node: Node,
        index: LookupIndex,
        computedStyle: ((Node) -> [String: String])?,
        visited: inout Set<ObjectIdentifier>
    ) -> (name: String, source: String)? {
        guard HTMLAAM.isElement(node) else { return nil }

        if let targets = references("aria-labelledby", of: node, index: index) {
            let parts = resolveReferences(
                targets,
                from: node,
                index: index,
                computedStyle: computedStyle,
                visited: &visited
            )
            let combined = HTMLAAM.collapseASCIIWhitespace(parts.joined(separator: " "))
            if !combined.isEmpty {
                return (combined, "relatedElement")
            }
        }

        if let label = node.ariaValue("aria-label") {
            let collapsed = HTMLAAM.collapseASCIIWhitespace(label)
            if !collapsed.isEmpty {
                return (collapsed, "attribute")
            }
        }

        return nil
    }

    private static func nameFromLabelledByOrLabel(
        for node: Node,
        index: LookupIndex,
        computedStyle: ((Node) -> [String: String])?
    ) -> (name: String, source: String)? {
        var visited = Set<ObjectIdentifier>()
        return nameFromLabelledByOrLabel(
            for: node,
            index: index,
            computedStyle: computedStyle,
            visited: &visited
        )
    }

    private static func computeElementName(
        for node: Node,
        role: String,
        index: LookupIndex,
        computedStyle: ((Node) -> [String: String])?,
        allowLabelledBy: Bool,
        includeHidden: Bool,
        skippingControl: Node?,
        visited: inout Set<ObjectIdentifier>
    ) -> ComputationResult? {
        let id = ObjectIdentifier(node)
        guard !visited.contains(id) else { return nil }

        // Step 2A: Skip hidden nodes during traversal unless directly referenced by aria-labelledby/describedby.
        if !includeHidden && isHiddenForNameCalculation(node, computedStyle: computedStyle) {
            return nil
        }

        let tag = HTMLAAM.asciiLowercased(node.tag)
        if node.namespace == .html && HTMLAAM.nonRenderedTags.contains(tag) {
            return nil
        }

        visited.insert(id)
        defer { visited.remove(id) }

        // Step 2B: aria-labelledby
        if allowLabelledBy, let targets = references("aria-labelledby", of: node, index: index) {
            let parts = resolveReferences(
                targets,
                from: node,
                index: index,
                computedStyle: computedStyle,
                visited: &visited,
                allowSelfReference: true
            )
            let combined = HTMLAAM.collapseASCIIWhitespace(parts.joined(separator: " "))
            if !combined.isEmpty {
                return ComputationResult(name: combined, source: "relatedElement", usedTitle: false)
            }
        }

        // Step 2C: aria-label
        if let label = node.ariaValue("aria-label") {
            let collapsed = HTMLAAM.collapseASCIIWhitespace(label)
            if !collapsed.isEmpty {
                return ComputationResult(name: collapsed, source: "attribute", usedTitle: false)
            }
        }

        // Step 2D: Native HTML label mechanisms
        if let native = nativeLabelName(
            for: node,
            index: index,
            computedStyle: computedStyle,
            visited: &visited
        ) {
            return native
        }

        // Step 2F: Name from content (when allowed by role or directly referenced by ID)
        if includeHidden || allowsNameFromContents(node: node, role: role) {
            let content = collectSubtreeText(
                of: node,
                index: index,
                computedStyle: computedStyle,
                includeHiddenRoot: includeHidden,
                skippingControl: skippingControl,
                visited: &visited
            )
            if !content.isEmpty {
                return ComputationResult(name: content, source: "contents", usedTitle: false)
            }
        }

        // Step 2I: Fallback attributes (placeholder for text controls, then title)
        if isPlaceholderEligible(node: node, role: role), let placeholder = node["placeholder"] {
            let collapsed = HTMLAAM.collapseASCIIWhitespace(placeholder)
            if !collapsed.isEmpty {
                return ComputationResult(name: collapsed, source: "placeholder", usedTitle: false)
            }
        }

        if let title = node["title"] {
            let collapsed = HTMLAAM.collapseASCIIWhitespace(title)
            if !collapsed.isEmpty {
                return ComputationResult(name: collapsed, source: "attribute", usedTitle: true)
            }
        }

        return nil
    }

    private static func references(_ attribute: String, of node: Node, index: LookupIndex) -> [Node]? {
        if let elements = node.ariaReferenceOverride(attribute) { return elements }
        return node[attribute].map { HTMLAAM.splitASCIIWhitespace($0).compactMap { index.elementsByID[$0] } }
    }

    private static func resolveReferences(
        _ targets: [Node],
        from origin: Node,
        index: LookupIndex,
        computedStyle: ((Node) -> [String: String])?,
        visited: inout Set<ObjectIdentifier>,
        allowSelfReference: Bool = false
    ) -> [String] {
        var parts: [String] = []
        let originID = ObjectIdentifier(origin)
        for target in targets {
            let targetID = ObjectIdentifier(target)
            let isAllowedSelf = allowSelfReference && targetID == originID
            if isAllowedSelf {
                // AccName 1.2 permits a single self-reference inside aria-labelledby without re-entering aria-labelledby.
                let wasPresent = visited.remove(targetID) != nil
                defer { if wasPresent { visited.insert(targetID) } }
                if let result = computeElementName(
                    for: target,
                    role: HTMLAAM.explicitRole(of: target) ?? "generic",
                    index: index,
                    computedStyle: computedStyle,
                    allowLabelledBy: false,
                    includeHidden: true,
                    skippingControl: nil,
                    visited: &visited
                ) {
                    parts.append(result.name)
                }
                continue
            }
            guard !visited.contains(targetID) else { continue }
            if let result = computeElementName(
                for: target,
                role: HTMLAAM.explicitRole(of: target) ?? "generic",
                index: index,
                computedStyle: computedStyle,
                allowLabelledBy: false,
                includeHidden: true,
                skippingControl: nil,
                visited: &visited
            ) {
                parts.append(result.name)
            }
        }
        return parts
    }

    private static func nativeLabelName(
        for node: Node,
        index: LookupIndex,
        computedStyle: ((Node) -> [String: String])?,
        visited: inout Set<ObjectIdentifier>
    ) -> ComputationResult? {
        let tag = HTMLAAM.asciiLowercased(node.tag)

        // SVG <title> child
        if node.namespace == .svg && tag == "svg" {
            if let titleChild = node.children.first(where: {
                HTMLAAM.isElement($0) && HTMLAAM.asciiLowercased($0.tag) == "title"
            }) {
                let text = HTMLAAM.collapseASCIIWhitespace(titleChild.textContent)
                if !text.isEmpty {
                    return ComputationResult(name: text, source: "relatedElement", usedTitle: false)
                }
            }
            return nil
        }

        guard node.namespace == .html else { return nil }

        // Associated <label> elements for form controls
        if HTMLAAM.isLabelable(node), let labels = index.labelsByControl[ObjectIdentifier(node)],
            !labels.isEmpty
        {
            var labelTexts: [String] = []
            for label in labels {
                let labelID = ObjectIdentifier(label)
                if visited.contains(labelID) { continue }
                visited.insert(labelID)
                let text = collectSubtreeText(
                    of: label,
                    index: index,
                    computedStyle: computedStyle,
                    includeHiddenRoot: true,
                    skippingControl: node,
                    visited: &visited
                )
                visited.remove(labelID)
                if !text.isEmpty {
                    labelTexts.append(text)
                }
            }
            let combined = HTMLAAM.collapseASCIIWhitespace(labelTexts.joined(separator: " "))
            if !combined.isEmpty {
                return ComputationResult(name: combined, source: "relatedElement", usedTitle: false)
            }
        }

        switch tag {
        case "input":
            let type = HTMLAAM.inputType(of: node)
            switch type {
            case "button":
                if let value = node["value"] {
                    let collapsed = HTMLAAM.collapseASCIIWhitespace(value)
                    if !collapsed.isEmpty {
                        return ComputationResult(name: collapsed, source: "attribute", usedTitle: false)
                    }
                }
            case "submit":
                if let value = node["value"] {
                    let collapsed = HTMLAAM.collapseASCIIWhitespace(value)
                    return collapsed.isEmpty
                        ? nil
                        : ComputationResult(name: collapsed, source: "attribute", usedTitle: false)
                }
                return ComputationResult(name: "Submit", source: "attribute", usedTitle: false)
            case "reset":
                if let value = node["value"] {
                    let collapsed = HTMLAAM.collapseASCIIWhitespace(value)
                    return collapsed.isEmpty
                        ? nil
                        : ComputationResult(name: collapsed, source: "attribute", usedTitle: false)
                }
                return ComputationResult(name: "Reset", source: "attribute", usedTitle: false)
            case "image":
                if let alt = node["alt"] {
                    let collapsed = HTMLAAM.collapseASCIIWhitespace(alt)
                    if !collapsed.isEmpty {
                        return ComputationResult(name: collapsed, source: "attribute", usedTitle: false)
                    }
                }
                if let title = node["title"] {
                    let collapsed = HTMLAAM.collapseASCIIWhitespace(title)
                    if !collapsed.isEmpty {
                        return ComputationResult(name: collapsed, source: "attribute", usedTitle: true)
                    }
                }
                return ComputationResult(name: "Submit", source: "attribute", usedTitle: false)
            default:
                break
            }

        case "img", "area":
            if let alt = node["alt"] {
                let collapsed = HTMLAAM.collapseASCIIWhitespace(alt)
                if !collapsed.isEmpty {
                    return ComputationResult(name: collapsed, source: "attribute", usedTitle: false)
                }
            }

        case "fieldset":
            if let legend = node.children.first(where: {
                HTMLAAM.isElement($0) && $0.namespace == .html && HTMLAAM.asciiLowercased($0.tag) == "legend"
            }) {
                let text = collectSubtreeText(
                    of: legend,
                    index: index,
                    computedStyle: computedStyle,
                    includeHiddenRoot: false,
                    skippingControl: nil,
                    visited: &visited
                )
                if !text.isEmpty {
                    return ComputationResult(name: text, source: "relatedElement", usedTitle: false)
                }
            }

        case "table":
            if let caption = node.children.first(where: {
                HTMLAAM.isElement($0) && $0.namespace == .html && HTMLAAM.asciiLowercased($0.tag) == "caption"
            }) {
                let text = collectSubtreeText(
                    of: caption,
                    index: index,
                    computedStyle: computedStyle,
                    includeHiddenRoot: false,
                    skippingControl: nil,
                    visited: &visited
                )
                if !text.isEmpty {
                    return ComputationResult(name: text, source: "relatedElement", usedTitle: false)
                }
            }

        case "figure":
            if let figcaption = node.children.first(where: {
                HTMLAAM.isElement($0) && $0.namespace == .html
                    && HTMLAAM.asciiLowercased($0.tag) == "figcaption"
            }) {
                let text = collectSubtreeText(
                    of: figcaption,
                    index: index,
                    computedStyle: computedStyle,
                    includeHiddenRoot: false,
                    skippingControl: nil,
                    visited: &visited
                )
                if !text.isEmpty {
                    return ComputationResult(name: text, source: "relatedElement", usedTitle: false)
                }
            }

        case "optgroup":
            if let label = node["label"] {
                let collapsed = HTMLAAM.collapseASCIIWhitespace(label)
                if !collapsed.isEmpty {
                    return ComputationResult(name: collapsed, source: "attribute", usedTitle: false)
                }
            }

        case "option":
            if let label = node["label"] {
                let collapsed = HTMLAAM.collapseASCIIWhitespace(label)
                if !collapsed.isEmpty {
                    return ComputationResult(name: collapsed, source: "attribute", usedTitle: false)
                }
            }

        default:
            break
        }

        return nil
    }

    private static func collectSubtreeText(
        of root: Node,
        index: LookupIndex,
        computedStyle: ((Node) -> [String: String])?,
        includeHiddenRoot: Bool,
        skippingControl: Node?,
        visited: inout Set<ObjectIdentifier>
    ) -> String {
        var chunks: [String] = []

        func appendChunk(_ text: String) {
            if !text.isEmpty {
                chunks.append(text)
            }
        }

        func visitChildren(of node: Node) {
            for child in node.children {
                if child === skippingControl { continue }

                if child.tag == "#text" {
                    appendChunk(child.data)
                    continue
                }

                guard HTMLAAM.isElement(child) else { continue }
                let tag = HTMLAAM.asciiLowercased(child.tag)

                if child.namespace == .html && tag == "br" {
                    appendChunk(" ")
                    continue
                }

                if child.namespace == .html && HTMLAAM.nonRenderedTags.contains(tag) {
                    continue
                }

                if isHiddenForNameCalculation(child, computedStyle: computedStyle) {
                    continue
                }

                let childID = ObjectIdentifier(child)
                if visited.contains(childID) { continue }

                // AccName 1.2 Step 2E: Embedded form controls contribute their current value when
                // computing another element's (e.g. a label's) accessible name.
                if skippingControl != nil && isEmbeddedValueControl(child) {
                    if let embedded = embeddedControlValue(child) {
                        appendChunk(" ")
                        appendChunk(embedded)
                        appendChunk(" ")
                    }
                    continue
                }

                // Prefer aria-labelledby / aria-label / alt on embedded descendants.
                if let explicit = nameFromLabelledByOrLabel(
                    for: child,
                    index: index,
                    computedStyle: computedStyle,
                    visited: &visited
                ) {
                    let isBlock = HTMLAAM.blockSeparatorTags.contains(tag)
                    if isBlock { appendChunk(" ") }
                    appendChunk(explicit.name)
                    if isBlock { appendChunk(" ") }
                    continue
                }

                if child.namespace == .html && (tag == "img" || tag == "area") {
                    if let alt = child["alt"], !alt.isEmpty {
                        appendChunk(" ")
                        appendChunk(alt)
                        appendChunk(" ")
                    }
                    continue
                }

                if child.namespace == .html && tag == "input" {
                    visited.insert(childID)
                    if let inputLabel = nativeLabelName(
                        for: child,
                        index: index,
                        computedStyle: computedStyle,
                        visited: &visited
                    ) {
                        appendChunk(" ")
                        appendChunk(inputLabel.name)
                        appendChunk(" ")
                    }
                    visited.remove(childID)
                    continue
                }

                let isBlock = child.namespace == .html && HTMLAAM.blockSeparatorTags.contains(tag)
                if isBlock { appendChunk(" ") }
                visited.insert(childID)
                visitChildren(of: child)
                visited.remove(childID)
                if isBlock { appendChunk(" ") }
            }
        }

        if includeHiddenRoot || !isHiddenForNameCalculation(root, computedStyle: computedStyle) {
            visitChildren(of: root)
        }

        return HTMLAAM.collapseASCIIWhitespace(chunks.joined())
    }

    private static func isEmbeddedValueControl(_ node: Node) -> Bool {
        guard node.namespace == .html else { return false }
        switch HTMLAAM.asciiLowercased(node.tag) {
        case "textarea", "select":
            return true
        case "input":
            let type = HTMLAAM.inputType(of: node)
            return ["text", "search", "email", "tel", "url", "number", "range"].contains(type)
        default:
            return false
        }
    }

    private static func embeddedControlValue(_ node: Node) -> String? {
        let tag = HTMLAAM.asciiLowercased(node.tag)
        switch tag {
        case "textarea":
            let text = HTMLAAM.collapseASCIIWhitespace(node.textContent)
            return text.isEmpty ? nil : text
        case "select":
            let selected = HTMLAAM.collectOptions(in: node)
                .filter { HTMLAAM.isOptionSelected($0, in: node) }
                .map(HTMLAAM.optionDisplayText)
                .filter { !$0.isEmpty }
            return selected.isEmpty ? nil : selected.joined(separator: " ")
        case "input":
            if let value = node["value"] {
                let collapsed = HTMLAAM.collapseASCIIWhitespace(value)
                return collapsed.isEmpty ? nil : collapsed
            }
            return nil
        default:
            return nil
        }
    }

    private static func allowsNameFromContents(node: Node, role: String) -> Bool {
        if HTMLAAM.nameFromContentsRoles.contains(role) { return true }
        if node.namespace == .html {
            switch HTMLAAM.asciiLowercased(node.tag) {
            case "summary", "legend", "caption", "figcaption", "label":
                return true
            default:
                break
            }
        }
        return false
    }

    private static func isPlaceholderEligible(node: Node, role: String) -> Bool {
        if role == "textbox" || role == "searchbox" || role == "combobox" || role == "spinbutton" {
            return true
        }
        if node.namespace == .html {
            let tag = HTMLAAM.asciiLowercased(node.tag)
            return tag == "input" || tag == "textarea"
        }
        return false
    }

    private static func isHiddenForNameCalculation(
        _ node: Node,
        computedStyle: ((Node) -> [String: String])?
    ) -> Bool {
        guard HTMLAAM.isElement(node) else { return false }
        if node.ariaValue("aria-hidden").map(HTMLAAM.asciiLowercased) == "true" { return true }
        if node["hidden"] != nil { return true }
        if let style = computedStyle?(node) {
            if HTMLAAM.isDisplayNone(style) { return true }
            if HTMLAAM.resolvedVisibilityHidden(style: style, inheritedHidden: false) {
                return true
            }
        }
        return false
    }

    private static func documentTitle(of document: Node) -> String? {
        func findTitle(_ node: Node) -> String? {
            if HTMLAAM.isElement(node), node.namespace == .html,
                HTMLAAM.asciiLowercased(node.tag) == "title"
            {
                let collapsed = HTMLAAM.collapseASCIIWhitespace(node.textContent)
                return collapsed.isEmpty ? nil : collapsed
            }
            for child in node.children {
                if let found = findTitle(child) { return found }
            }
            return nil
        }
        return findTitle(document)
    }
}
