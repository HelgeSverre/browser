import DOM
import Foundation

/// Internal HTML-AAM 1.0 + WAI-ARIA 1.2 role resolution and visibility helpers.
enum HTMLAAM {
    /// Inherited tree state propagated during accessibility traversal.
    struct InheritedContext: Sendable {
        var ariaHidden = false
        var inert = false
        var hiddenAttribute = false
        var displayNone = false
        var visibilityHidden = false
        var inPreformatted = false
        var inClosedDetailsContent = false
        var insideSectioningScope = false
        var insideGridTable = false
    }

    struct IgnoredReason: Sendable, Equatable {
        let name: String
        let value: JSONValue

        var property: AutomationAXProperty {
            AutomationAXProperty(name: name, type: "boolean", value: value)
        }
    }

    struct RoleResolution: Sendable {
        /// CDP/ARIA role name (`"RootWebArea"`, `"button"`, `"image"`, `"generic"`, etc.).
        let role: String
        /// Whether this node is ignored in the accessibility tree.
        let ignored: Bool
        /// Whether ignored descendants should stay suppressed (vs lifted into the parent).
        let suppressesSubtree: Bool
        /// CDP-style ignored reason properties when `ignored` is true.
        let ignoredReasons: [AutomationAXProperty]
    }

    // MARK: - WAI-ARIA 1.2 Non-Abstract Roles

    /// Non-abstract WAI-ARIA roles indexed by lowercase token.
    /// `"img"` is normalized to CDP's `"image"`.
    static let validRoles: Set<String> = [
        // Widget roles
        "button", "checkbox", "gridcell", "link", "menuitem", "menuitemcheckbox",
        "menuitemradio", "option", "progressbar", "radio", "scrollbar", "searchbox",
        "separator", "slider", "spinbutton", "switch", "tab", "tabpanel", "textbox",
        "treeitem",
        // Composite roles
        "combobox", "grid", "listbox", "menu", "menubar", "radiogroup", "tablist",
        "tree", "treegrid",
        // Document structure roles
        "application", "article", "blockquote", "caption", "cell", "code",
        "columnheader", "definition", "deletion", "directory", "document", "emphasis",
        "feed", "figure", "generic", "group", "heading", "image", "img", "insertion",
        "list", "listitem", "mark", "math", "meter", "none", "note", "paragraph",
        "presentation", "row", "rowgroup", "rowheader", "strong", "subscript",
        "superscript", "table", "term", "time", "toolbar", "tooltip",
        // Landmark roles
        "banner", "complementary", "contentinfo", "form", "main", "navigation",
        "region", "search",
        // Live region roles
        "alert", "log", "marquee", "status", "timer",
        // Window roles
        "alertdialog", "dialog",
    ]

    /// Global ARIA attributes that conflict with `role="none"` / `role="presentation"`.
    /// Excludes `aria-hidden`, which is handled separately as subtree hiding.
    static let globalARIAAttributes: Set<String> = [
        "aria-atomic", "aria-braillelabel", "aria-brailleroledescription", "aria-busy",
        "aria-controls", "aria-current", "aria-describedby", "aria-description",
        "aria-details", "aria-dropeffect", "aria-errormessage", "aria-flowto",
        "aria-grabbed", "aria-haspopup", "aria-invalid", "aria-keyshortcuts",
        "aria-label", "aria-labelledby", "aria-live", "aria-owns", "aria-relevant",
        "aria-roledescription",
    ]

    /// Non-rendered HTML tags always ignored along with their subtrees.
    static let nonRenderedTags: Set<String> = [
        "head", "meta", "link", "title", "script", "style", "noscript",
        "template", "base", "param", "source", "track",
    ]

    /// Elements that scope descendant `<header>` and `<footer>` back to `"generic"`.
    static let sectioningScopeTags: Set<String> = [
        "article", "aside", "main", "nav", "section",
    ]

    static let sectioningScopeRoles: Set<String> = [
        "article", "complementary", "main", "navigation", "region",
    ]

    /// Roles that permit AccName 1.2 "name from contents".
    static let nameFromContentsRoles: Set<String> = [
        "button", "cell", "checkbox", "columnheader", "gridcell", "heading",
        "link", "menuitem", "menuitemcheckbox", "menuitemradio", "option",
        "radio", "row", "rowheader", "switch", "tab", "tooltip", "treeitem",
        "listitem", "caption", "LabelText", "term", "definition", "strong",
        "emphasis", "code", "blockquote", "deletion", "insertion", "mark",
        "subscript", "superscript", "time",
    ]

    // MARK: - Role Resolution

    /// Resolves the explicit `role` attribute to its first valid non-abstract token.
    static func explicitRole(of node: Node) -> String? {
        guard isElement(node) else { return nil }
        // A role attribute without a known token leaves the internals default in place.
        let roles = [node["role"], node.customElementState?.ariaDefaults["role"]?.text].compactMap(\.self)
        for token in roles.flatMap({ splitASCIIWhitespace($0) }) {
            let lowered = asciiLowercased(token)
            if validRoles.contains(lowered) {
                return lowered == "img" ? "image" : lowered
            }
        }
        return nil
    }

    static func isPresentationalRole(_ role: String) -> Bool {
        role == "none" || role == "presentation"
    }

    /// Resolves role, ignored state, and subtree suppression for `node`.
    static func resolve(
        node: Node,
        context: InheritedContext,
        style: [String: String],
        hasAccessibleNameFromLabelOrTitle: () -> Bool
    ) -> RoleResolution {
        if node.tag == "#document" {
            return RoleResolution(
                role: "RootWebArea",
                ignored: false,
                suppressesSubtree: false,
                ignoredReasons: []
            )
        }

        if node.tag == "#comment" || node.tag == "#doctype" {
            return RoleResolution(
                role: "none",
                ignored: true,
                suppressesSubtree: true,
                ignoredReasons: [reason("notRendered")]
            )
        }

        if node.tag == "#text" {
            let rawRole = "StaticText"
            if let hidden = subtreeIgnoredReasons(
                for: node,
                context: context,
                style: style,
                includeSelfVisibility: true
            ) {
                return RoleResolution(
                    role: rawRole,
                    ignored: true,
                    suppressesSubtree: hidden.suppressesSubtree,
                    ignoredReasons: hidden.reasons
                )
            }
            let text = node.data
            let isWhitespaceOnly = text.utf8.allSatisfy(isHTMLSpace)
            if isWhitespaceOnly && !context.inPreformatted && !isPreformattedStyle(style) {
                return RoleResolution(
                    role: rawRole,
                    ignored: true,
                    suppressesSubtree: false,
                    ignoredReasons: [reason("emptyAlt")]
                )
            }
            return RoleResolution(
                role: rawRole,
                ignored: false,
                suppressesSubtree: false,
                ignoredReasons: []
            )
        }

        guard isElement(node) else {
            return RoleResolution(
                role: "none",
                ignored: true,
                suppressesSubtree: true,
                ignoredReasons: [reason("notRendered")]
            )
        }

        let tag = asciiLowercased(node.tag)

        if node.namespace == .html && tag == "br" {
            return RoleResolution(
                role: "LineBreak",
                ignored: true,
                suppressesSubtree: true,
                ignoredReasons: [reason("notRendered")]
            )
        }

        if node.namespace == .html && nonRenderedTags.contains(tag) {
            return RoleResolution(
                role: "none",
                ignored: true,
                suppressesSubtree: true,
                ignoredReasons: [reason("notRendered")]
            )
        }

        if node.namespace == .html && tag == "input" && inputType(of: node) == "hidden" {
            return RoleResolution(
                role: "none",
                ignored: true,
                suppressesSubtree: true,
                ignoredReasons: [reason("notRendered")]
            )
        }

        // Hidden / inert / aria-hidden / CSS display:none / visibility:hidden
        if let hidden = subtreeIgnoredReasons(
            for: node,
            context: context,
            style: style,
            includeSelfVisibility: true
        ) {
            let role = effectiveRole(
                for: node,
                context: context,
                style: style,
                hasAccessibleNameFromLabelOrTitle: hasAccessibleNameFromLabelOrTitle
            )
            return RoleResolution(
                role: role,
                ignored: true,
                suppressesSubtree: hidden.suppressesSubtree,
                ignoredReasons: hidden.reasons
            )
        }

        // Explicit role="none" / "presentation"
        if let explicit = explicitRole(of: node), isPresentationalRole(explicit) {
            let conflicts =
                isFocusable(node, context: context, style: style)
                || hasGlobalARIAAttribute(node)
            if !conflicts {
                return RoleResolution(
                    role: explicit,
                    ignored: true,
                    suppressesSubtree: false,
                    ignoredReasons: [reason("presentationalRole")]
                )
            }
            // Conflict resolution: fall back to the implicit HTML-AAM role.
            let fallback = implicitRole(
                for: node,
                context: context,
                style: style,
                hasAccessibleNameFromLabelOrTitle: hasAccessibleNameFromLabelOrTitle
            )
            return RoleResolution(
                role: fallback,
                ignored: false,
                suppressesSubtree: false,
                ignoredReasons: []
            )
        }

        // Explicit non-presentational role
        if let explicit = explicitRole(of: node) {
            return RoleResolution(
                role: explicit,
                ignored: false,
                suppressesSubtree: false,
                ignoredReasons: []
            )
        }

        // <img alt=""> is ignored/presentational when not focusable and without global ARIA.
        if node.namespace == .html && tag == "img",
            let alt = node["alt"], alt.isEmpty,
            !isFocusable(node, context: context, style: style),
            !hasGlobalARIAAttribute(node)
        {
            return RoleResolution(
                role: "none",
                ignored: true,
                suppressesSubtree: true,
                ignoredReasons: [reason("presentationalRole")]
            )
        }

        // <html> and <body> are transparent structural containers unless explicitly named/focused/roled.
        if node.namespace == .html && (tag == "html" || tag == "body"),
            !hasGlobalARIAAttribute(node),
            !hasAccessibleNameFromLabelOrTitle()
        {
            return RoleResolution(
                role: "none",
                ignored: true,
                suppressesSubtree: false,
                ignoredReasons: [reason("uninteresting")]
            )
        }

        let role = implicitRole(
            for: node,
            context: context,
            style: style,
            hasAccessibleNameFromLabelOrTitle: hasAccessibleNameFromLabelOrTitle
        )
        return RoleResolution(
            role: role,
            ignored: false,
            suppressesSubtree: false,
            ignoredReasons: []
        )
    }

    static func effectiveRole(
        for node: Node,
        context: InheritedContext,
        style: [String: String],
        hasAccessibleNameFromLabelOrTitle: () -> Bool
    ) -> String {
        if node.tag == "#document" { return "RootWebArea" }
        if node.tag == "#text" { return "StaticText" }
        guard isElement(node) else { return "none" }
        if let explicit = explicitRole(of: node) {
            if isPresentationalRole(explicit) {
                if isFocusable(node, context: context, style: style)
                    || hasGlobalARIAAttribute(node)
                {
                    return implicitRole(
                        for: node,
                        context: context,
                        style: style,
                        hasAccessibleNameFromLabelOrTitle: hasAccessibleNameFromLabelOrTitle
                    )
                }
            }
            return explicit
        }
        return implicitRole(
            for: node,
            context: context,
            style: style,
            hasAccessibleNameFromLabelOrTitle: hasAccessibleNameFromLabelOrTitle
        )
    }

    /// HTML-AAM 1.0 implicit role mapping.
    static func implicitRole(
        for node: Node,
        context: InheritedContext,
        style: [String: String],
        hasAccessibleNameFromLabelOrTitle: () -> Bool
    ) -> String {
        guard isElement(node) else {
            return node.tag == "#document" ? "RootWebArea" : "StaticText"
        }

        let tag = asciiLowercased(node.tag)

        if node.namespace == .svg {
            if tag == "svg" {
                let hasName =
                    hasAccessibleNameFromLabelOrTitle()
                    || node.children.contains {
                        isElement($0) && asciiLowercased($0.tag) == "title"
                            && !collapseASCIIWhitespace($0.textContent).isEmpty
                    }
                return hasName ? "image" : "generic"
            }
            return "generic"
        }

        if node.namespace == .mathML {
            return tag == "math" ? "math" : "generic"
        }

        switch tag {
        // Interactive elements
        case "a", "area":
            return node["href"] != nil ? "link" : "generic"
        case "button", "summary":
            return "button"
        case "input":
            return inputRole(for: node)
        case "textarea":
            return "textbox"
        case "select":
            return (node["multiple"] != nil || selectSize(of: node) > 1) ? "listbox" : "combobox"
        case "option":
            return "option"
        case "optgroup":
            return "group"
        case "dialog":
            return "dialog"
        case "meter":
            return "meter"
        case "progress":
            return "progressbar"
        case "output":
            return "status"
        case "details":
            return "group"

        // Headings
        case "h1", "h2", "h3", "h4", "h5", "h6":
            return "heading"

        // Landmarks & sectioning
        case "nav":
            return "navigation"
        case "main":
            return "main"
        case "aside":
            return "complementary"
        case "search":
            return "search"
        case "header":
            return context.insideSectioningScope ? "generic" : "banner"
        case "footer":
            return context.insideSectioningScope ? "generic" : "contentinfo"
        case "form":
            return hasAccessibleNameFromLabelOrTitle() ? "form" : "generic"
        case "section":
            return hasAccessibleNameFromLabelOrTitle() ? "region" : "generic"
        case "article":
            return "article"

        // Lists
        case "ul", "ol", "menu", "dl":
            return "list"
        case "li":
            return "listitem"
        case "dt":
            return "term"
        case "dd":
            return "definition"

        // Tables
        case "table":
            return "table"
        case "thead", "tbody", "tfoot":
            return "rowgroup"
        case "tr":
            return "row"
        case "th":
            let scope = node["scope"].map(asciiLowercased)
            return (scope == "row" || scope == "rowgroup") ? "rowheader" : "columnheader"
        case "td":
            return context.insideGridTable ? "gridcell" : "cell"
        case "caption":
            return "caption"

        // Media & text semantics
        case "img":
            return "image"
        case "figure":
            return "figure"
        case "fieldset":
            return "group"
        case "address":
            return "group"
        case "hr":
            return "separator"
        case "blockquote":
            return "blockquote"
        case "p":
            return "paragraph"
        case "code":
            return "code"
        case "strong":
            return "strong"
        case "em":
            return "emphasis"
        case "mark":
            return "mark"
        case "del", "s":
            return "deletion"
        case "ins":
            return "insertion"
        case "sub":
            return "subscript"
        case "sup":
            return "superscript"
        case "time":
            return "time"
        case "math":
            return "math"
        case "label":
            return "LabelText"
        case "iframe":
            return "Iframe"
        case "audio":
            return "Audio"
        case "video":
            return "Video"
        case "canvas":
            return hasAccessibleNameFromLabelOrTitle() ? "image" : "generic"
        case "br":
            return "LineBreak"
        default:
            return "generic"
        }
    }

    static func inputRole(for node: Node) -> String {
        let type = inputType(of: node)
        let hasList = node["list"] != nil
        switch type {
        case "button", "submit", "reset", "image", "file":
            return "button"
        case "checkbox":
            return "checkbox"
        case "radio":
            return "radio"
        case "range":
            return "slider"
        case "number":
            return "spinbutton"
        case "search":
            return hasList ? "combobox" : "searchbox"
        case "hidden":
            return "none"
        default:
            return hasList ? "combobox" : "textbox"
        }
    }

    // MARK: - Hidden / Ignored Detection

    struct HiddenCheck {
        let reasons: [AutomationAXProperty]
        let suppressesSubtree: Bool
    }

    static func subtreeIgnoredReasons(
        for node: Node,
        context: InheritedContext,
        style: [String: String],
        includeSelfVisibility: Bool
    ) -> HiddenCheck? {
        if context.ariaHidden {
            return HiddenCheck(reasons: [reason("ariaHiddenSubtree")], suppressesSubtree: true)
        }
        if isElement(node), node.ariaValue("aria-hidden").map(asciiLowercased) == "true" {
            return HiddenCheck(reasons: [reason("ariaHiddenElement")], suppressesSubtree: true)
        }
        if context.inert {
            return HiddenCheck(reasons: [reason("inertSubtree")], suppressesSubtree: true)
        }
        if isElement(node), node["inert"] != nil {
            return HiddenCheck(reasons: [reason("inertElement")], suppressesSubtree: true)
        }
        if context.hiddenAttribute {
            return HiddenCheck(reasons: [reason("hiddenAttribute")], suppressesSubtree: true)
        }
        if isElement(node), node["hidden"] != nil {
            return HiddenCheck(reasons: [reason("hiddenAttribute")], suppressesSubtree: true)
        }
        if context.inClosedDetailsContent {
            return HiddenCheck(reasons: [reason("notVisible")], suppressesSubtree: true)
        }
        if context.displayNone {
            return HiddenCheck(reasons: [reason("styleHidden")], suppressesSubtree: true)
        }
        if includeSelfVisibility && isDisplayNone(style) {
            return HiddenCheck(reasons: [reason("styleHidden")], suppressesSubtree: true)
        }
        if includeSelfVisibility {
            let effectiveVisibilityHidden = resolvedVisibilityHidden(
                style: style,
                inheritedHidden: context.visibilityHidden
            )
            if effectiveVisibilityHidden {
                // `visibility: hidden` descendants may override with `visibility: visible`.
                return HiddenCheck(reasons: [reason("styleHidden")], suppressesSubtree: false)
            }
        }
        return nil
    }

    static func resolvedVisibilityHidden(style: [String: String], inheritedHidden: Bool) -> Bool {
        if let raw = styleValue(style, key: "visibility") {
            let value = asciiLowercased(collapseASCIIWhitespace(raw))
            if value == "hidden" || value == "collapse" { return true }
            if value == "visible" { return false }
        }
        return inheritedHidden
    }

    static func isDisplayNone(_ style: [String: String]) -> Bool {
        guard let raw = styleValue(style, key: "display") else { return false }
        return asciiLowercased(collapseASCIIWhitespace(raw)) == "none"
    }

    static func isPreformattedStyle(_ style: [String: String]) -> Bool {
        guard let raw = styleValue(style, key: "white-space") else { return false }
        let value = asciiLowercased(collapseASCIIWhitespace(raw))
        return value.hasPrefix("pre") || value == "break-spaces"
    }

    static func childContext(
        from parent: InheritedContext,
        node: Node,
        style: [String: String],
        resolvedRole: String?
    ) -> InheritedContext {
        var next = parent
        if isElement(node) {
            let tag = asciiLowercased(node.tag)
            if node.ariaValue("aria-hidden").map(asciiLowercased) == "true" { next.ariaHidden = true }
            if node["inert"] != nil { next.inert = true }
            if node["hidden"] != nil { next.hiddenAttribute = true }
            if isDisplayNone(style) { next.displayNone = true }
            next.visibilityHidden = resolvedVisibilityHidden(
                style: style,
                inheritedHidden: parent.visibilityHidden
            )
            if (node.namespace == .html && tag == "pre") || isPreformattedStyle(style) {
                next.inPreformatted = true
            }
            if node.namespace == .html {
                if sectioningScopeTags.contains(tag) {
                    next.insideSectioningScope = true
                }
                if tag == "table" {
                    let role = resolvedRole ?? explicitRole(of: node) ?? "table"
                    next.insideGridTable = (role == "grid" || role == "treegrid")
                }
            }
            if let role = resolvedRole, sectioningScopeRoles.contains(role) {
                next.insideSectioningScope = true
            }
        }
        return next
    }

    /// Returns true if `child` is hidden because its parent `<details>` element is closed.
    static func isClosedDetailsHiddenChild(_ child: Node, of parent: Node) -> Bool {
        guard parent.namespace == .html, asciiLowercased(parent.tag) == "details",
            parent["open"] == nil
        else { return false }
        let firstSummary = parent.children.first {
            isElement($0) && $0.namespace == .html && asciiLowercased($0.tag) == "summary"
        }
        return child !== firstSummary
    }

    // MARK: - Focusability & States

    static func isFocusable(
        _ node: Node,
        context: InheritedContext,
        style: [String: String]
    ) -> Bool {
        guard isElement(node) else { return false }
        if context.ariaHidden || context.inert || context.hiddenAttribute || context.displayNone
            || context.inClosedDetailsContent
        {
            return false
        }
        if node["inert"] != nil || node["hidden"] != nil || isDisplayNone(style)
            || resolvedVisibilityHidden(style: style, inheritedHidden: context.visibilityHidden)
        {
            return false
        }
        if node.namespace == .html && asciiLowercased(node.tag) == "input"
            && inputType(of: node) == "hidden"
        {
            return false
        }
        if isDisabledFormControl(node) { return false }
        if parsedTabIndex(of: node) != nil { return true }
        return isNaturallyFocusable(node)
    }

    static func isNaturallyFocusable(_ node: Node) -> Bool {
        guard isElement(node) else { return false }
        let tag = asciiLowercased(node.tag)
        if node.namespace == .html {
            switch tag {
            case "a", "area":
                return node["href"] != nil
            case "button", "select", "textarea", "iframe":
                return true
            case "input":
                return inputType(of: node) != "hidden"
            case "audio", "video":
                return node["controls"] != nil
            case "summary":
                guard let parent = node.parent, parent.namespace == .html,
                    asciiLowercased(parent.tag) == "details"
                else { return false }
                let firstSummary = parent.children.first {
                    isElement($0) && $0.namespace == .html && asciiLowercased($0.tag) == "summary"
                }
                return firstSummary === node
            default:
                break
            }
        }
        return isContentEditable(node)
    }

    static func isContentEditable(_ node: Node) -> Bool {
        guard let raw = node["contenteditable"] else { return false }
        let value = asciiLowercased(raw)
        return value.isEmpty || value == "true" || value == "plaintext-only"
    }

    static func isDisabledFormControl(_ node: Node) -> Bool {
        guard isElement(node), node.namespace == .html else { return false }
        let tag = asciiLowercased(node.tag)
        guard
            ["button", "input", "select", "textarea", "option", "optgroup"].contains(tag)
                || node.isFormAssociatedCustomElement
        else {
            return false
        }
        if node["disabled"] != nil { return true }
        if tag == "option" {
            var ancestor = node.parent
            while let current = ancestor {
                if current.namespace == .html, asciiLowercased(current.tag) == "optgroup",
                    current["disabled"] != nil
                {
                    return true
                }
                if current.namespace == .html, asciiLowercased(current.tag) == "select" {
                    break
                }
                ancestor = current.parent
            }
        }
        var child = node
        while let parent = child.parent {
            if parent.namespace == .html, asciiLowercased(parent.tag) == "fieldset",
                parent["disabled"] != nil
            {
                let firstLegend = parent.children.first {
                    isElement($0) && $0.namespace == .html && asciiLowercased($0.tag) == "legend"
                }
                if firstLegend !== child {
                    return true
                }
            }
            child = parent
        }
        return false
    }

    static func hasGlobalARIAAttribute(_ node: Node) -> Bool {
        guard isElement(node) else { return false }
        for (name, value) in node.attributes {
            let lowered = asciiLowercased(name)
            if globalARIAAttributes.contains(lowered) {
                if (lowered == "aria-label" || lowered == "aria-labelledby")
                    && collapseASCIIWhitespace(value).isEmpty
                    && node.ariaReferenceOverride(lowered)?.isEmpty != false
                {
                    continue
                }
                return true
            }
        }
        guard node.customElementState != nil else { return false }
        return globalARIAAttributes.contains { name in
            node.ariaValue(name).map { !collapseASCIIWhitespace($0).isEmpty }
                ?? (node.ariaReferenceOverride(name)?.isEmpty == false)
        }
    }

    static func isLabelable(_ node: Node) -> Bool {
        guard isElement(node), node.namespace == .html else { return false }
        switch asciiLowercased(node.tag) {
        case "button", "meter", "output", "progress", "select", "textarea":
            return true
        case "input":
            return inputType(of: node) != "hidden"
        default:
            return node.isFormAssociatedCustomElement
        }
    }

    static func inputType(of node: Node) -> String {
        let type = node["type"].map(asciiLowercased) ?? ""
        switch type {
        case "hidden", "search", "tel", "url", "email", "password", "date", "month", "week",
            "time", "datetime-local", "number", "range", "color", "checkbox", "radio", "file",
            "submit", "image", "reset", "button":
            return type
        default:
            return "text"
        }
    }

    static func selectSize(of node: Node) -> Int {
        guard let raw = node["size"] else { return 0 }
        return parseHTMLInteger(raw) ?? 0
    }

    static func headingLevel(of node: Node) -> Int? {
        guard isElement(node), node.namespace == .html else { return nil }
        switch asciiLowercased(node.tag) {
        case "h1": return 1
        case "h2": return 2
        case "h3": return 3
        case "h4": return 4
        case "h5": return 5
        case "h6": return 6
        default: return nil
        }
    }

    static func isOptionSelected(_ option: Node, in select: Node?) -> Bool {
        if let aria = option.ariaValue("aria-selected").map(asciiLowercased) {
            if aria == "true" { return true }
            if aria == "false" { return false }
        }
        if option.optionSelected { return true }
        guard let select, select["multiple"] == nil, selectSize(of: select) <= 1 else {
            return false
        }
        let allOptions = collectOptions(in: select)
        // If any option carries an explicit selected state, honor it rather than defaulting to first.
        if allOptions.contains(where: { $0.optionSelected }) {
            return false
        }
        // Otherwise, HTML selects the first non-disabled option by default.
        return allOptions.first { !isDisabledFormControl($0) } === option
    }

    static func collectOptions(in select: Node) -> [Node] {
        var result: [Node] = []
        func visit(_ node: Node, inGroup: Bool) {
            guard isElement(node) else { return }
            let tag = asciiLowercased(node.tag)
            if node.namespace == .html && tag == "option" {
                result.append(node)
                return
            }
            if node.namespace == .html {
                switch tag {
                case "optgroup":
                    if inGroup { return }
                    for child in node.children { visit(child, inGroup: true) }
                    return
                case "select", "hr", "datalist":
                    return
                default:
                    break
                }
            }
            for child in node.children { visit(child, inGroup: inGroup) }
        }
        for child in select.children { visit(child, inGroup: false) }
        return result
    }

    static func enclosingSelect(for option: Node) -> Node? {
        var ancestor = option.parent
        while let current = ancestor {
            if isElement(current), current.namespace == .html {
                let tag = asciiLowercased(current.tag)
                if tag == "select" { return current }
                if tag == "datalist" { return nil }
            }
            ancestor = current.parent
        }
        return nil
    }

    static func optionDisplayText(_ option: Node) -> String {
        if let label = option["label"], !collapseASCIIWhitespace(label).isEmpty {
            return collapseASCIIWhitespace(label)
        }
        return collapseASCIIWhitespace(option.textContent)
    }

    // MARK: - Utilities

    static func isElement(_ node: Node) -> Bool {
        !node.tag.hasPrefix("#")
    }

    static func isHTMLSpace(_ byte: UInt8) -> Bool {
        switch byte {
        case 9, 10, 12, 13, 32: true
        default: false
        }
    }

    static func asciiLowercased(_ text: String) -> String {
        guard text.utf8.contains(where: { (65...90).contains($0) }) else { return text }
        return String(decoding: text.utf8.map { (65...90).contains($0) ? $0 + 32 : $0 }, as: UTF8.self)
    }

    static func splitASCIIWhitespace(_ text: String) -> [String] {
        text.utf8.split(whereSeparator: isHTMLSpace).map { String(decoding: $0, as: UTF8.self) }
    }

    static func collapseASCIIWhitespace(_ text: String) -> String {
        splitASCIIWhitespace(text).joined(separator: " ")
    }

    static func parsedTabIndex(of node: Node) -> Int? {
        guard let raw = node["tabindex"] else { return nil }
        return parseHTMLInteger(raw)
    }

    static func parseHTMLInteger(_ raw: String) -> Int? {
        var input = raw.utf8.drop(while: isHTMLSpace)
        let sign = input.first == 45 ? -1 : 1
        if input.first == 43 || input.first == 45 { input = input.dropFirst() }
        guard let first = input.first, (48...57).contains(first) else { return nil }
        var value = 0
        for digit in input {
            guard (48...57).contains(digit) else { break }
            value = min(Int(Int32.max), value * 10 + Int(digit - 48))
        }
        return sign * value
    }

    static func parseHTMLDouble(_ raw: String?) -> Double? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let value = Double(trimmed), value.isFinite else { return nil }
        return value
    }

    static func styleValue(_ style: [String: String], key: String) -> String? {
        if let exact = style[key] { return exact }
        for (k, v) in style where asciiLowercased(k) == key {
            return v
        }
        return nil
    }

    static func reason(_ name: String) -> AutomationAXProperty {
        AutomationAXProperty(name: name, type: "boolean", value: .bool(true))
    }

    /// Block-level HTML tags that should separate adjacent text runs with a space during name calculation.
    static let blockSeparatorTags: Set<String> = [
        "address", "article", "aside", "blockquote", "br", "caption", "dd", "details",
        "dialog", "div", "dl", "dt", "fieldset", "figcaption", "figure", "footer",
        "form", "h1", "h2", "h3", "h4", "h5", "h6", "header", "hr", "li", "main",
        "nav", "ol", "p", "pre", "search", "section", "summary", "table", "tbody",
        "td", "tfoot", "th", "thead", "tr", "ul",
    ]
}
