import DOM
import Foundation

/// Builds CDP-compatible accessibility trees from a live `DOM.Node` document using
/// HTML-AAM 1.0 role mappings and AccName 1.2 accessible name/description computation.
public struct AccessibilityTreeBuilder: Sendable {
    public init() {}

    /// Builds the full accessibility tree rooted at `document`.
    ///
    /// Every element and document node carries `backendDOMNodeId: registry.id(for: node)` so callers
    /// can map snapshot references back to live DOM nodes.
    public static func buildFullTree(
        document: Node,
        frameId: String,
        registry: NodeRegistry,
        computedStyle: ((Node) -> [String: String])? = nil,
        focusedNode: Node? = nil,
        maxDepth: Int? = nil
    ) -> [AutomationAXNode] {
        let index = AccessibleName.LookupIndex(document: document)
        let styleCache = StyleCache(computedStyle: computedStyle)
        var builder = TreeBuilder(
            frameId: frameId,
            registry: registry,
            index: index,
            styleCache: styleCache,
            focusedNode: focusedNode,
            maxDepth: maxDepth
        )
        builder.build(root: document)
        return builder.nodes
    }

    /// Builds a partial accessibility tree centered on `target`.
    ///
    /// When `fetchRelatives` is true, includes `target`'s ancestor chain, siblings under its
    /// effective parent, and direct children.
    public static func buildPartialTree(
        for target: Node,
        document: Node,
        frameId: String,
        registry: NodeRegistry,
        computedStyle: ((Node) -> [String: String])? = nil,
        focusedNode: Node? = nil,
        fetchRelatives: Bool = true
    ) -> [AutomationAXNode] {
        let full = buildFullTree(
            document: document,
            frameId: frameId,
            registry: registry,
            computedStyle: computedStyle,
            focusedNode: focusedNode,
            maxDepth: nil
        )
        guard let targetBackendID = registry.existingID(for: target) else { return [] }
        let targetID = String(targetBackendID)
        var byID: [String: AutomationAXNode] = [:]
        byID.reserveCapacity(full.count)
        for node in full {
            byID[node.nodeId] = node
        }
        guard let targetNode = byID[targetID] else { return [] }
        guard fetchRelatives else { return [targetNode] }

        var included = Set<String>()
        var result: [AutomationAXNode] = []

        func appendIfNeeded(_ node: AutomationAXNode) {
            if included.insert(node.nodeId).inserted {
                result.append(node)
            }
        }

        // Ancestors from root down to parent.
        var ancestors: [AutomationAXNode] = []
        var cursorParentID = targetNode.parentId
        while let pid = cursorParentID, let ancestor = byID[pid] {
            ancestors.append(ancestor)
            cursorParentID = ancestor.parentId
        }
        for ancestor in ancestors.reversed() {
            appendIfNeeded(ancestor)
        }

        // Siblings (including target) in tree order.
        if let pid = targetNode.parentId, let parent = byID[pid], !parent.childIds.isEmpty {
            for siblingID in parent.childIds {
                if let sibling = byID[siblingID] {
                    appendIfNeeded(sibling)
                }
            }
        }
        appendIfNeeded(targetNode)

        // Direct children.
        for childID in targetNode.childIds {
            if let child = byID[childID] {
                appendIfNeeded(child)
            }
        }

        return result
    }

    /// Queries non-ignored accessibility nodes inside `root`'s subtree matching the optional
    /// `accessibleName` (exact match) and `role` (case-insensitive, `"img"` ≡ `"image"`).
    public static func queryTree(
        root: Node,
        document: Node,
        frameId: String,
        registry: NodeRegistry,
        accessibleName: String?,
        role: String?,
        computedStyle: ((Node) -> [String: String])? = nil,
        focusedNode: Node? = nil
    ) -> [AutomationAXNode] {
        let full = buildFullTree(
            document: document,
            frameId: frameId,
            registry: registry,
            computedStyle: computedStyle,
            focusedNode: focusedNode,
            maxDepth: nil
        )

        var subtreeIDs = Set<Int>()
        func collectSubtree(_ node: Node) {
            if let id = registry.existingID(for: node) {
                subtreeIDs.insert(id)
            }
            for child in node.children {
                collectSubtree(child)
            }
        }
        collectSubtree(root)

        let normalizedRole = role.map { token -> String in
            let lowered = HTMLAAM.asciiLowercased(token)
            return lowered == "img" ? "image" : lowered
        }

        return full.filter { axNode in
            guard !axNode.ignored else { return false }
            guard let backendID = axNode.backendDOMNodeId, subtreeIDs.contains(backendID) else {
                return false
            }
            if let normalizedRole {
                let candidateRole = HTMLAAM.asciiLowercased(axNode.role)
                if candidateRole != normalizedRole { return false }
            }
            if let accessibleName {
                if (axNode.name ?? "") != accessibleName { return false }
            }
            return true
        }
    }
}

// MARK: - Internal Tree Construction

private final class StyleCache {
    private let provider: ((Node) -> [String: String])?
    private var cache: [ObjectIdentifier: [String: String]] = [:]

    init(computedStyle: ((Node) -> [String: String])?) {
        self.provider = computedStyle
    }

    func style(for node: Node) -> [String: String] {
        guard let provider, HTMLAAM.isElement(node) else { return [:] }
        let key = ObjectIdentifier(node)
        if let existing = cache[key] { return existing }
        let value = provider(node)
        cache[key] = value
        return value
    }

    var rawClosure: ((Node) -> [String: String])? {
        guard provider != nil else { return nil }
        return { [weak self] node in
            self?.style(for: node) ?? [:]
        }
    }
}

private struct TreeBuilder {
    let frameId: String
    let registry: NodeRegistry
    let index: AccessibleName.LookupIndex
    let styleCache: StyleCache
    let focusedNode: Node?
    let maxDepth: Int?

    var nodes: [AutomationAXNode] = []

    mutating func build(root: Node) {
        _ = visit(
            node: root,
            context: HTMLAAM.InheritedContext(),
            parentID: nil,
            depth: 0
        )
    }

    /// Visits `node`, appends its `AutomationAXNode` to `nodes`, and returns the IDs of
    /// non-ignored nodes that should be attached to the nearest non-ignored ancestor's `childIds`.
    private mutating func visit(
        node: Node,
        context: HTMLAAM.InheritedContext,
        parentID: String?,
        depth: Int
    ) -> [String] {
        let style = styleCache.style(for: node)
        let styleClosure = styleCache.rawClosure

        let resolution = HTMLAAM.resolve(
            node: node,
            context: context,
            style: style,
            hasAccessibleNameFromLabelOrTitle: {
                AccessibleName.hasExplicitLabelOrTitle(
                    for: node,
                    index: index,
                    computedStyle: styleClosure
                )
            }
        )

        let backendID = registry.id(for: node)
        let nodeID = String(backendID)

        // Compute name / description / value / properties for non-ignored nodes (and ignored elements
        // still keep accurate role & backendDOMNodeId).
        var name: String?
        var nameSource: String?
        var description: String?
        var value: String?
        var properties: [AutomationAXProperty] = []

        if !resolution.ignored {
            if let nameResult = AccessibleName.computeDetailed(
                for: node,
                role: resolution.role,
                index: index,
                computedStyle: styleClosure,
                inPreformatted: context.inPreformatted || HTMLAAM.isPreformattedStyle(style)
            ) {
                name = nameResult.name
                nameSource = nameResult.source
                description = AccessibleName.computeDescription(
                    for: node,
                    usedTitleAsName: nameResult.usedTitle,
                    index: index,
                    computedStyle: styleClosure
                )
            } else {
                description = AccessibleName.computeDescription(
                    for: node,
                    usedTitleAsName: false,
                    index: index,
                    computedStyle: styleClosure
                )
            }

            if HTMLAAM.isElement(node) {
                value = computeValue(for: node, role: resolution.role)
                properties = computeProperties(
                    for: node,
                    role: resolution.role,
                    context: context,
                    style: style
                )
            }
        }

        // Reserve a slot in document order so parent precedes descendants.
        let slotIndex = nodes.count
        nodes.append(
            AutomationAXNode(
                nodeId: nodeID,
                ignored: resolution.ignored,
                ignoredReasons: resolution.ignoredReasons,
                role: resolution.role,
                name: name,
                nameSource: nameSource,
                description: description,
                value: value,
                properties: properties,
                parentId: parentID,
                childIds: [],
                backendDOMNodeId: backendID,
                frameId: frameId
            )
        )

        // Depth limit check (only non-ignored nodes advance depth so lifted wrappers don't consume depth).
        let childDepth = resolution.ignored ? depth : depth + 1
        let canRecurse = maxDepth.map { childDepth <= $0 } ?? true
        let childParentID = resolution.ignored ? parentID : nodeID

        var liftedChildIDs: [String] = []

        if canRecurse && !resolution.suppressesSubtree {
            let baseChildContext = HTMLAAM.childContext(
                from: context,
                node: node,
                style: style,
                resolvedRole: resolution.ignored ? nil : resolution.role
            )
            for child in node.children {
                var nextContext = baseChildContext
                if HTMLAAM.isClosedDetailsHiddenChild(child, of: node) {
                    nextContext.inClosedDetailsContent = true
                }
                let emitted = visit(
                    node: child,
                    context: nextContext,
                    parentID: childParentID,
                    depth: childDepth
                )
                liftedChildIDs.append(contentsOf: emitted)
            }
        }

        if !resolution.ignored {
            nodes[slotIndex] = AutomationAXNode(
                nodeId: nodeID,
                ignored: false,
                ignoredReasons: [],
                role: resolution.role,
                name: name,
                nameSource: nameSource,
                description: description,
                value: value,
                properties: properties,
                parentId: parentID,
                childIds: liftedChildIDs,
                backendDOMNodeId: backendID,
                frameId: frameId
            )
            return [nodeID]
        }

        // Ignored transparent/presentational node lifts non-ignored descendants to its parent.
        return resolution.suppressesSubtree ? [] : liftedChildIDs
    }

    // MARK: - Control Values

    private func computeValue(for node: Node, role: String) -> String? {
        guard node.namespace == .html else { return nil }
        let tag = HTMLAAM.asciiLowercased(node.tag)

        switch tag {
        case "input":
            let type = HTMLAAM.inputType(of: node)
            switch type {
            case "password":
                // Do not expose password values (or length) through the accessibility tree.
                return nil
            case "range":
                let minVal = HTMLAAM.parseHTMLDouble(node["min"]) ?? 0
                let maxVal = max(minVal, HTMLAAM.parseHTMLDouble(node["max"]) ?? 100)
                let liveValue = node.controlValue
                if let current = HTMLAAM.parseHTMLDouble(liveValue.isEmpty ? node["value"] : liveValue) {
                    return formatNumber(min(max(current, minVal), maxVal))
                }
                return formatNumber((minVal + maxVal) / 2)
            case "text", "search", "email", "tel", "url", "number", "date", "month", "week",
                "time", "datetime-local", "color":
                let liveValue = node.controlValue
                if !liveValue.isEmpty { return liveValue }
                return node["value"]
            default:
                return nil
            }

        case "textarea":
            let liveValue = node.controlValue
            let raw = (liveValue.isEmpty ? node.textContent : liveValue)
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
            return raw.isEmpty ? nil : raw

        case "select":
            let selected = HTMLAAM.collectOptions(in: node)
                .filter { HTMLAAM.isOptionSelected($0, in: node) }
                .map(HTMLAAM.optionDisplayText)
                .filter { !$0.isEmpty }
            return selected.isEmpty ? nil : selected.joined(separator: ", ")

        case "progress":
            guard let raw = HTMLAAM.parseHTMLDouble(node["value"]) else { return nil }
            let maxVal = max(0, HTMLAAM.parseHTMLDouble(node["max"]) ?? 1)
            return formatNumber(min(max(raw, 0), maxVal))

        case "meter":
            let minVal = HTMLAAM.parseHTMLDouble(node["min"]) ?? 0
            let maxVal = max(minVal, HTMLAAM.parseHTMLDouble(node["max"]) ?? 1)
            let raw = HTMLAAM.parseHTMLDouble(node["value"]) ?? 0
            return formatNumber(min(max(raw, minVal), maxVal))

        default:
            return nil
        }
    }

    // MARK: - CDP AX Properties

    private func computeProperties(
        for node: Node,
        role: String,
        context: HTMLAAM.InheritedContext,
        style: [String: String]
    ) -> [AutomationAXProperty] {
        var props: [AutomationAXProperty] = []
        let tag = HTMLAAM.asciiLowercased(node.tag)
        let isHTML = node.namespace == .html

        // focusable & focused
        let focusable = HTMLAAM.isFocusable(node, context: context, style: style)
        if focusable {
            props.append(AutomationAXProperty(name: "focusable", type: "boolean", value: .bool(true)))
        }
        if let focusedNode, focusedNode === node {
            props.append(AutomationAXProperty(name: "focused", type: "boolean", value: .bool(true)))
        }

        // disabled
        if HTMLAAM.isDisabledFormControl(node)
            || node.ariaValue("aria-disabled").map(HTMLAAM.asciiLowercased) == "true"
        {
            props.append(AutomationAXProperty(name: "disabled", type: "boolean", value: .bool(true)))
        }

        // readonly
        let isReadOnly: Bool = {
            if let aria = node.ariaValue("aria-readonly").map(HTMLAAM.asciiLowercased) {
                if aria == "true" { return true }
                if aria == "false" { return false }
            }
            if isHTML && (tag == "input" || tag == "textarea") && node["readonly"] != nil {
                return true
            }
            return false
        }()
        if isReadOnly {
            props.append(AutomationAXProperty(name: "readonly", type: "boolean", value: .bool(true)))
        }

        // editable
        let isDisabled =
            HTMLAAM.isDisabledFormControl(node)
            || node.ariaValue("aria-disabled").map(HTMLAAM.asciiLowercased) == "true"
        if !isDisabled && !isReadOnly {
            if HTMLAAM.isContentEditable(node) {
                props.append(
                    AutomationAXProperty(name: "editable", type: "token", value: .string("richtext"))
                )
            } else if isHTML && tag == "textarea" {
                props.append(
                    AutomationAXProperty(name: "editable", type: "token", value: .string("plaintext"))
                )
            } else if isHTML && tag == "input" {
                let type = HTMLAAM.inputType(of: node)
                if [
                    "text", "search", "email", "tel", "url", "password", "number",
                    "date", "month", "week", "time", "datetime-local",
                ].contains(type) {
                    props.append(
                        AutomationAXProperty(
                            name: "editable",
                            type: "token",
                            value: .string("plaintext")
                        )
                    )
                }
            }
        }

        // required
        let isRequired: Bool = {
            if let aria = node.ariaValue("aria-required").map(HTMLAAM.asciiLowercased) {
                if aria == "true" { return true }
                if aria == "false" { return false }
            }
            if isHTML && (tag == "input" || tag == "textarea" || tag == "select")
                && node["required"] != nil
            {
                return true
            }
            return false
        }()
        if isRequired {
            props.append(AutomationAXProperty(name: "required", type: "boolean", value: .bool(true)))
        }

        // checked (checkbox, radio, switch, menuitemcheckbox, menuitemradio, or explicit aria-checked)
        if let checked = checkedState(for: node, role: role) {
            props.append(
                AutomationAXProperty(name: "checked", type: "tristate", value: .string(checked))
            )
        }

        // selected
        if isHTML && tag == "option" {
            let selected = HTMLAAM.isOptionSelected(node, in: HTMLAAM.enclosingSelect(for: node))
            props.append(
                AutomationAXProperty(name: "selected", type: "boolean", value: .bool(selected))
            )
        } else if let ariaSelected = node.ariaValue("aria-selected").map(HTMLAAM.asciiLowercased),
            ariaSelected == "true" || ariaSelected == "false"
        {
            props.append(
                AutomationAXProperty(
                    name: "selected",
                    type: "boolean",
                    value: .bool(ariaSelected == "true")
                )
            )
        }

        // expanded
        if let ariaExpanded = node.ariaValue("aria-expanded").map(HTMLAAM.asciiLowercased),
            ariaExpanded == "true" || ariaExpanded == "false"
        {
            props.append(
                AutomationAXProperty(
                    name: "expanded",
                    type: "boolean",
                    value: .bool(ariaExpanded == "true")
                )
            )
        } else if isHTML && tag == "summary",
            let parent = node.parent, parent.namespace == .html,
            HTMLAAM.asciiLowercased(parent.tag) == "details"
        {
            props.append(
                AutomationAXProperty(
                    name: "expanded",
                    type: "boolean",
                    value: .bool(parent["open"] != nil)
                )
            )
        }

        // pressed
        if let ariaPressed = node.ariaValue("aria-pressed").map(HTMLAAM.asciiLowercased),
            ariaPressed == "true" || ariaPressed == "false" || ariaPressed == "mixed"
        {
            props.append(
                AutomationAXProperty(name: "pressed", type: "tristate", value: .string(ariaPressed))
            )
        }

        // level
        if let ariaLevel = node.ariaValue("aria-level").flatMap(HTMLAAM.parseHTMLInteger), ariaLevel > 0 {
            props.append(
                AutomationAXProperty(name: "level", type: "integer", value: .int(ariaLevel))
            )
        } else if role == "heading", let level = HTMLAAM.headingLevel(of: node) {
            props.append(AutomationAXProperty(name: "level", type: "integer", value: .int(level)))
        }

        // multiline
        if node.ariaValue("aria-multiline").map(HTMLAAM.asciiLowercased) == "true"
            || (isHTML && tag == "textarea"
                && node.ariaValue("aria-multiline").map(HTMLAAM.asciiLowercased) != "false")
        {
            props.append(
                AutomationAXProperty(name: "multiline", type: "boolean", value: .bool(true))
            )
        }

        // multiselectable
        if node.ariaValue("aria-multiselectable").map(HTMLAAM.asciiLowercased) == "true"
            || (isHTML && tag == "select" && node["multiple"] != nil
                && node.ariaValue("aria-multiselectable").map(HTMLAAM.asciiLowercased) != "false")
        {
            props.append(
                AutomationAXProperty(
                    name: "multiselectable",
                    type: "boolean",
                    value: .bool(true)
                )
            )
        }

        // invalid
        if let rawInvalid = node.ariaValue("aria-invalid") {
            let value = HTMLAAM.asciiLowercased(HTMLAAM.collapseASCIIWhitespace(rawInvalid))
            if !value.isEmpty {
                props.append(
                    AutomationAXProperty(name: "invalid", type: "token", value: .string(value))
                )
            }
        }

        // modal
        if node.ariaValue("aria-modal").map(HTMLAAM.asciiLowercased) == "true" {
            props.append(AutomationAXProperty(name: "modal", type: "boolean", value: .bool(true)))
        }

        // range values (valuemin, valuemax, valuenow, valuetext)
        appendRangeProperties(for: node, role: role, into: &props)

        // url (for links)
        if isHTML && (tag == "a" || tag == "area"), let href = node["href"] {
            props.append(AutomationAXProperty(name: "url", type: "string", value: .string(href)))
        }

        // haspopup
        if let rawHasPopup = node.ariaValue("aria-haspopup") {
            let value = HTMLAAM.asciiLowercased(HTMLAAM.collapseASCIIWhitespace(rawHasPopup))
            if !value.isEmpty && value != "false" {
                props.append(
                    AutomationAXProperty(name: "haspopup", type: "token", value: .string(value))
                )
            }
        }

        // autocomplete
        if let rawAutocomplete = node.ariaValue("aria-autocomplete") ?? (isHTML ? node["autocomplete"] : nil)
        {
            let value = HTMLAAM.asciiLowercased(HTMLAAM.collapseASCIIWhitespace(rawAutocomplete))
            if !value.isEmpty {
                props.append(
                    AutomationAXProperty(
                        name: "autocomplete",
                        type: "token",
                        value: .string(value)
                    )
                )
            }
        }

        return props
    }

    private func checkedState(for node: Node, role: String) -> String? {
        if let aria = node.ariaValue("aria-checked").map(HTMLAAM.asciiLowercased),
            aria == "true" || aria == "false" || aria == "mixed"
        {
            return aria
        }
        if node.namespace == .html, HTMLAAM.asciiLowercased(node.tag) == "input" {
            let type = HTMLAAM.inputType(of: node)
            if type == "checkbox" && node.inputIndeterminate {
                return "mixed"
            }
            if type == "checkbox" || type == "radio" {
                return node.inputChecked ? "true" : "false"
            }
        }
        if ["checkbox", "radio", "switch", "menuitemcheckbox", "menuitemradio"].contains(role) {
            return "false"
        }
        return nil
    }

    private func appendRangeProperties(
        for node: Node,
        role: String,
        into props: inout [AutomationAXProperty]
    ) {
        let tag = HTMLAAM.asciiLowercased(node.tag)
        let isHTML = node.namespace == .html

        var minVal = HTMLAAM.parseHTMLDouble(node.ariaValue("aria-valuemin"))
        var maxVal = HTMLAAM.parseHTMLDouble(node.ariaValue("aria-valuemax"))
        var nowVal = HTMLAAM.parseHTMLDouble(node.ariaValue("aria-valuenow"))

        if isHTML && tag == "input" && HTMLAAM.inputType(of: node) == "range" {
            let resolvedMin = minVal ?? HTMLAAM.parseHTMLDouble(node["min"]) ?? 0
            let resolvedMax = max(resolvedMin, maxVal ?? HTMLAAM.parseHTMLDouble(node["max"]) ?? 100)
            let resolvedNow =
                nowVal
                ?? HTMLAAM.parseHTMLDouble(node["value"]).map { min(max($0, resolvedMin), resolvedMax) }
                ?? (resolvedMin + resolvedMax) / 2
            minVal = resolvedMin
            maxVal = resolvedMax
            nowVal = resolvedNow
        } else if isHTML && tag == "input" && HTMLAAM.inputType(of: node) == "number" {
            minVal = minVal ?? HTMLAAM.parseHTMLDouble(node["min"])
            maxVal = maxVal ?? HTMLAAM.parseHTMLDouble(node["max"])
            nowVal = nowVal ?? HTMLAAM.parseHTMLDouble(node["value"])
        } else if isHTML && tag == "progress" {
            let resolvedMin = minVal ?? 0
            let resolvedMax = max(0, maxVal ?? HTMLAAM.parseHTMLDouble(node["max"]) ?? 1)
            minVal = resolvedMin
            maxVal = resolvedMax
            if nowVal == nil, let raw = HTMLAAM.parseHTMLDouble(node["value"]) {
                nowVal = min(max(raw, resolvedMin), resolvedMax)
            }
        } else if isHTML && tag == "meter" {
            let resolvedMin = minVal ?? HTMLAAM.parseHTMLDouble(node["min"]) ?? 0
            let resolvedMax = max(resolvedMin, maxVal ?? HTMLAAM.parseHTMLDouble(node["max"]) ?? 1)
            minVal = resolvedMin
            maxVal = resolvedMax
            let raw = HTMLAAM.parseHTMLDouble(node["value"]) ?? 0
            nowVal = nowVal ?? min(max(raw, resolvedMin), resolvedMax)
        }

        if let minVal {
            props.append(
                AutomationAXProperty(name: "valuemin", type: "number", value: .double(minVal))
            )
        }
        if let maxVal {
            props.append(
                AutomationAXProperty(name: "valuemax", type: "number", value: .double(maxVal))
            )
        }
        if let nowVal {
            props.append(
                AutomationAXProperty(name: "valuenow", type: "number", value: .double(nowVal))
            )
        }
        if let valueText = node.ariaValue("aria-valuetext") {
            let collapsed = HTMLAAM.collapseASCIIWhitespace(valueText)
            if !collapsed.isEmpty {
                props.append(
                    AutomationAXProperty(
                        name: "valuetext",
                        type: "string",
                        value: .string(collapsed)
                    )
                )
            }
        }
    }

    private func formatNumber(_ value: Double) -> String {
        if value.isFinite && value.rounded() == value && abs(value) < Double(Int.max) {
            return String(Int(value))
        }
        return String(value)
    }
}
