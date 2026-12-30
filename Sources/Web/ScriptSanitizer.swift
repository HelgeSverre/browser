import DOM
import Foundation
import JavaScript

/// Namespace-qualified element or attribute name in a `SanitizerConfig`.
struct SanitizerName: Hashable, Sendable {
    static let htmlNamespace = "http://www.w3.org/1999/xhtml"
    static let svgNamespace = "http://www.w3.org/2000/svg"
    static let mathMLNamespace = "http://www.w3.org/1998/Math/MathML"
    static let xlinkNamespace = QualifiedName.xlink

    let name: String
    let namespace: String?

    init(name: String, namespace: String?) {
        self.name = name
        self.namespace = namespace == "" ? nil : namespace
    }

    static func html(_ name: String) -> Self { Self(name: name, namespace: htmlNamespace) }
    static func svg(_ name: String) -> Self { Self(name: name, namespace: svgNamespace) }
    static func mathML(_ name: String) -> Self { Self(name: name, namespace: mathMLNamespace) }
    static func attr(_ name: String, namespace: String? = nil) -> Self {
        Self(name: name, namespace: namespace)
    }
}

/// Per-element attribute policy on an allowlisted element rule.
enum SanitizerAttributeFilter: Equatable, Sendable {
    case allow([SanitizerName])
    case remove([SanitizerName])
}

/// An allowlisted element rule with optional per-element attribute filtering.
struct SanitizerElementRule: Equatable, Sendable {
    let key: SanitizerName
    var attributeFilter: SanitizerAttributeFilter?
}

/// Global element policy: either an explicit allowlist or a removelist.
enum SanitizerElementList: Equatable, Sendable {
    case allow([SanitizerElementRule])
    case remove([SanitizerName])
}

/// Global attribute policy: either an explicit allowlist or a removelist.
enum SanitizerAttributeList: Equatable, Sendable {
    case allow([SanitizerName])
    case remove([SanitizerName])
}

/// Action to take for an element encountered during tree sanitization.
enum SanitizerElementAction: Equatable {
    case keep(SanitizerAttributeFilter?)
    case remove
    case replaceWithChildren
}

/// Canonical W3C Sanitizer API configuration.
struct SanitizerConfiguration: Equatable, Sendable {
    var elementList: SanitizerElementList
    var replaceWithChildrenElements: [SanitizerName]
    var attributeList: SanitizerAttributeList
    var comments: Bool
    /// Present only when `attributeList` is `.allow`.
    var dataAttributes: Bool?
    /// True after `removeUnsafe()` or when executing safe sinks (`setHTML`, `parseHTML`).
    var enforcesSafeBaseline: Bool

    static let defaultPreset: SanitizerConfiguration = SanitizerConfiguration(
        elementList: .allow(defaultElements.map { SanitizerElementRule(key: $0, attributeFilter: nil) }),
        replaceWithChildrenElements: [],
        attributeList: .allow(defaultAttributes),
        comments: false,
        dataAttributes: false,
        enforcesSafeBaseline: true
    )

    /// Built-in default safe HTML element allowlist.
    static let defaultElements: [SanitizerName] = [
        // Document and structural
        "html", "head", "body", "title",
        "div", "span", "p", "br", "wbr", "hr",
        "section", "article", "aside", "header", "footer", "nav", "main", "hgroup", "search", "address",
        "h1", "h2", "h3", "h4", "h5", "h6",
        // Text-level semantics
        "a", "abbr", "b", "bdi", "bdo", "blockquote", "cite", "code", "data", "del", "dfn",
        "em", "i", "ins", "kbd", "mark", "pre", "q", "rp", "rt", "ruby", "s", "samp",
        "small", "strong", "sub", "sup", "time", "u", "var",
        // Lists and tables
        "ul", "ol", "li", "menu", "dl", "dt", "dd",
        "table", "caption", "colgroup", "col", "thead", "tbody", "tfoot", "tr", "th", "td",
        // Media and figures
        "figure", "figcaption", "img", "picture", "source", "audio", "video", "track",
        // Safe interactive and form elements
        "details", "summary", "dialog",
        "form", "label", "input", "button", "select", "datalist", "optgroup", "option",
        "textarea", "output", "progress", "meter", "fieldset", "legend",
        // Templates
        "template",
    ].map(SanitizerName.html)

    /// Built-in default safe HTML attribute allowlist.
    static let defaultAttributes: [SanitizerName] = [
        // Global attributes
        "id", "class", "style", "title", "lang", "dir", "hidden", "tabindex", "role", "slot",
        // Links and media
        "href", "rel", "target", "download", "hreflang", "type", "media", "sizes",
        "src", "srcset", "alt", "width", "height", "loading", "decoding", "crossorigin",
        "referrerpolicy", "poster", "preload", "controls", "loop", "muted", "autoplay",
        "playsinline", "kind", "srclang", "label", "default",
        // Tables and lists
        "colspan", "rowspan", "headers", "scope", "span", "abbr", "start", "reversed",
        // Semantics and forms
        "value", "cite", "datetime", "open", "name", "for", "placeholder", "disabled",
        "readonly", "required", "checked", "selected", "multiple", "min", "max", "step",
        "minlength", "maxlength", "pattern", "rows", "cols", "wrap", "autocomplete",
        "inputmode", "action", "method", "enctype", "novalidate", "low", "high", "optimum",
        // ARIA attributes
        "aria-label", "aria-labelledby", "aria-describedby", "aria-hidden", "aria-live",
        "aria-atomic", "aria-expanded", "aria-controls", "aria-current", "aria-disabled",
        "aria-selected", "aria-checked", "aria-pressed", "aria-invalid", "aria-required",
        "aria-haspopup", "aria-modal", "aria-valuenow", "aria-valuemin", "aria-valuemax",
        "aria-valuetext", "aria-role", "aria-roledescription", "aria-owns",
        "aria-activedescendant", "aria-level", "aria-posinset", "aria-setsize", "aria-sort",
        "aria-colcount", "aria-colindex", "aria-colspan", "aria-rowcount", "aria-rowindex",
        "aria-rowspan", "aria-orientation", "aria-multiselectable", "aria-readonly",
        "aria-placeholder", "aria-errormessage", "aria-details", "aria-keyshortcuts",
        "aria-busy", "aria-relevant",
    ].map { SanitizerName.attr($0) }

    /// Baseline XSS-unsafe elements stripped by `removeUnsafe()`.
    static let unsafeElements: [SanitizerName] = [
        .html("script"),
        .html("iframe"),
        .html("object"),
        .html("embed"),
        .html("frame"),
        .html("frameset"),
        .html("base"),
        .html("applet"),
        .html("noembed"),
        .html("noframes"),
        .svg("script"),
        .svg("use"),
        .svg("foreignObject"),
        .svg("set"),
        .svg("animate"),
        .svg("animateMotion"),
        .svg("animateTransform"),
        .svg("handler"),
        .mathML("script"),
    ]

    static let unsafeElementSet = Set(unsafeElements)

    /// Common HTML event handler attributes added to `removeAttributes` by `removeUnsafe()`.
    static let baselineEventHandlers: [SanitizerName] = [
        "onabort", "onanimationend", "onanimationiteration", "onanimationstart",
        "onauxclick", "onbeforeinput", "onbeforetoggle", "onbeforeunload", "onblur",
        "oncancel", "oncanplay", "oncanplaythrough", "onchange", "onclick", "onclose",
        "oncontextmenu", "oncopy", "oncuechange", "oncut", "ondblclick", "ondrag",
        "ondragend", "ondragenter", "ondragleave", "ondragover", "ondragstart", "ondrop",
        "ondurationchange", "onemptied", "onended", "onerror", "onfocus", "onfocusin",
        "onfocusout", "onformdata", "onhashchange", "oninput", "oninvalid", "onkeydown",
        "onkeypress", "onkeyup", "onload", "onloadeddata", "onloadedmetadata", "onloadstart",
        "onmessage", "onmousedown", "onmouseenter", "onmouseleave", "onmousemove",
        "onmouseout", "onmouseover", "onmouseup", "onoffline", "ononline", "onpagehide",
        "onpagereveal", "onpageshow", "onpageswap", "onpaste", "onpause", "onplay", "onplaying",
        "onpointercancel",
        "onpointerdown", "onpointerenter", "onpointerleave", "onpointermove", "onpointerout",
        "onpointerover", "onpointerup", "onpopstate", "onprogress", "onratechange",
        "onreset", "onresize", "onscroll", "onscrollend", "onsecuritypolicyviolation",
        "onseeked", "onseeking", "onselect", "onselectionchange", "onslotchange",
        "onstalled", "onstorage", "onsubmit", "onsuspend", "ontimeupdate", "ontoggle",
        "ontouchcancel", "ontouchend", "ontouchmove", "ontouchstart", "ontransitioncancel",
        "ontransitionend", "ontransitionrun", "ontransitionstart", "onunload",
        "onvolumechange", "onwaiting", "onwheel",
    ].map { SanitizerName.attr($0) }

    /// Attributes whose values are parsed as URLs and checked for unsafe schemes in safe mode.
    private static let urlAttributes: Set<SanitizerName> = [
        .attr("href"),
        .attr("src"),
        .attr("action"),
        .attr("formaction"),
        .attr("poster"),
        .attr("data"),
        .attr("href", namespace: SanitizerName.xlinkNamespace),
    ]

    static func isUnsafeElement(_ name: SanitizerName) -> Bool {
        unsafeElementSet.contains(name)
    }

    static func isUnsafeElement(_ node: Node) -> Bool {
        guard node.isElement else { return false }
        return unsafeElementSet.contains(SanitizerName(name: node.tag, namespace: node.namespace.uri))
    }

    static func isEventHandlerAttribute(_ name: SanitizerName) -> Bool {
        guard name.namespace == nil else { return false }
        let lower = name.name.lowercased()
        return lower.count > 2 && lower.hasPrefix("on")
    }

    static func isUnsafeAttribute(_ name: SanitizerName) -> Bool {
        isEventHandlerAttribute(name) || (name.namespace == nil && name.name.lowercased() == "srcdoc")
    }

    static func isDataAttribute(_ name: SanitizerName) -> Bool {
        name.namespace == nil && name.name.hasPrefix("data-")
    }

    static func hasUnsafeURLValue(for name: SanitizerName, value: String) -> Bool {
        guard urlAttributes.contains(name) else { return false }
        // Match WHATWG URL preprocessing: strip C0 controls/spaces at ends and ASCII tabs/newlines.
        var normalized = ""
        normalized.reserveCapacity(16)
        var started = false
        for scalar in value.unicodeScalars {
            let code = scalar.value
            if code == 0x09 || code == 0x0A || code == 0x0D { continue }
            if !started {
                if code <= 0x20 { continue }
                started = true
            }
            if scalar == ":" {
                return normalized == "javascript" || normalized == "vbscript"
            }
            if normalized.count >= 16 { return false }
            normalized.append(Character(scalar).lowercased())
        }
        return false
    }

    // MARK: Mutators

    mutating func allowElement(_ rule: SanitizerElementRule) -> Bool {
        var changed = false
        if let idx = replaceWithChildrenElements.firstIndex(of: rule.key) {
            replaceWithChildrenElements.remove(at: idx)
            changed = true
        }
        switch elementList {
        case .allow(var rules):
            if let idx = rules.firstIndex(where: { $0.key == rule.key }) {
                if rules[idx] != rule {
                    rules[idx] = rule
                    elementList = .allow(rules)
                    return true
                }
                return changed
            }
            rules.append(rule)
            elementList = .allow(rules)
            return true
        case .remove(var names):
            if let idx = names.firstIndex(of: rule.key) {
                names.remove(at: idx)
                elementList = .remove(names)
                return true
            }
            return changed
        }
    }

    mutating func removeElement(_ key: SanitizerName) -> Bool {
        var changed = false
        if let idx = replaceWithChildrenElements.firstIndex(of: key) {
            replaceWithChildrenElements.remove(at: idx)
            changed = true
        }
        switch elementList {
        case .allow(var rules):
            let before = rules.count
            rules.removeAll { $0.key == key }
            if rules.count != before {
                elementList = .allow(rules)
                changed = true
            }
        case .remove(var names):
            if !names.contains(key) {
                names.append(key)
                elementList = .remove(names)
                changed = true
            }
        }
        return changed
    }

    mutating func replaceElementWithChildren(_ key: SanitizerName) -> Bool {
        if replaceWithChildrenElements.contains(key) { return false }
        switch elementList {
        case .allow(var rules):
            rules.removeAll { $0.key == key }
            elementList = .allow(rules)
        case .remove(var names):
            names.removeAll { $0 == key }
            elementList = .remove(names)
        }
        replaceWithChildrenElements.append(key)
        return true
    }

    mutating func allowAttribute(_ name: SanitizerName) -> Bool {
        switch attributeList {
        case .allow(var attrs):
            if attrs.contains(name) { return false }
            attrs.append(name)
            attributeList = .allow(attrs)
            return true
        case .remove(var attrs):
            if let idx = attrs.firstIndex(of: name) {
                attrs.remove(at: idx)
                attributeList = .remove(attrs)
                return true
            }
            return false
        }
    }

    mutating func removeAttribute(_ name: SanitizerName) -> Bool {
        var changed = false
        switch attributeList {
        case .allow(var attrs):
            let before = attrs.count
            attrs.removeAll { $0 == name }
            if attrs.count != before {
                attributeList = .allow(attrs)
                changed = true
            }
        case .remove(var attrs):
            if !attrs.contains(name) {
                attrs.append(name)
                attributeList = .remove(attrs)
                changed = true
            }
        }
        if case .allow(var rules) = elementList {
            for i in rules.indices {
                if case .allow(var perAllow) = rules[i].attributeFilter {
                    let before = perAllow.count
                    perAllow.removeAll { $0 == name }
                    if perAllow.count != before {
                        rules[i].attributeFilter = .allow(perAllow)
                        changed = true
                    }
                }
            }
            if changed { elementList = .allow(rules) }
        }
        return changed
    }

    mutating func setComments(_ allow: Bool) -> Bool {
        guard comments != allow else { return false }
        comments = allow
        return true
    }

    mutating func setDataAttributes(_ allow: Bool) -> Bool {
        guard case .allow = attributeList else { return false }
        let current = dataAttributes ?? false
        guard current != allow else { return false }
        dataAttributes = allow
        return true
    }

    @discardableResult
    mutating func removeUnsafe() -> Bool {
        var changed = false
        for element in Self.unsafeElements {
            if removeElement(element) { changed = true }
        }
        switch attributeList {
        case .allow(var attrs):
            let before = attrs.count
            attrs.removeAll { Self.isUnsafeAttribute($0) }
            if attrs.count != before {
                attributeList = .allow(attrs)
                changed = true
            }
        case .remove(var attrs):
            for handler in Self.baselineEventHandlers where !attrs.contains(handler) {
                attrs.append(handler)
                changed = true
            }
            let srcdoc = SanitizerName.attr("srcdoc")
            if !attrs.contains(srcdoc) {
                attrs.append(srcdoc)
                changed = true
            }
            attributeList = .remove(attrs)
        }
        if case .allow(var rules) = elementList {
            var rulesChanged = false
            for i in rules.indices {
                if case .allow(var perAllow) = rules[i].attributeFilter {
                    let before = perAllow.count
                    perAllow.removeAll { Self.isUnsafeAttribute($0) }
                    if perAllow.count != before {
                        rules[i].attributeFilter = .allow(perAllow)
                        rulesChanged = true
                    }
                }
            }
            if rulesChanged {
                elementList = .allow(rules)
                changed = true
            }
        }
        enforcesSafeBaseline = true
        return changed
    }

    // MARK: Evaluation

    func elementAction(for node: Node) -> SanitizerElementAction {
        let key = SanitizerName(name: node.tag, namespace: node.namespace.uri)
        if enforcesSafeBaseline && Self.isUnsafeElement(key) { return .remove }
        if replaceWithChildrenElements.contains(key) { return .replaceWithChildren }
        switch elementList {
        case .allow(let rules):
            guard let match = rules.first(where: { $0.key == key }) else { return .remove }
            return .keep(match.attributeFilter)
        case .remove(let removed):
            return removed.contains(key) ? .remove : .keep(nil)
        }
    }

    func allowsAttribute(
        _ attr: SanitizerName,
        value: String,
        elementFilter: SanitizerAttributeFilter?
    ) -> Bool {
        if enforcesSafeBaseline {
            if Self.isUnsafeAttribute(attr) { return false }
            if Self.hasUnsafeURLValue(for: attr, value: value) { return false }
        }
        if case .remove(let perRemove) = elementFilter, perRemove.contains(attr) {
            return false
        }
        switch attributeList {
        case .allow(let globalAllow):
            if globalAllow.contains(attr) { return true }
            if dataAttributes == true && Self.isDataAttribute(attr) { return true }
            if case .allow(let perAllow) = elementFilter, perAllow.contains(attr) { return true }
            return false
        case .remove(let globalRemove):
            if globalRemove.contains(attr) { return false }
            if case .allow(let perAllow) = elementFilter {
                return perAllow.contains(attr)
            }
            return true
        }
    }
}

/// Host state for a `window.Sanitizer` instance.
final class ScriptSanitizer {
    var configuration: SanitizerConfiguration

    init(configuration: SanitizerConfiguration) {
        self.configuration = configuration
    }

    static func install(in bridge: ScriptBridge) {
        let context = bridge.context
        let interface = context.installHostInterface("Sanitizer", length: 0) {
            [weak context] object, arguments in
            guard let context else { throw JSError.host("Sanitizer realm closed") }
            let config = try Self.parseConstructorConfiguration(arguments.first, in: context)
            object.hostState = ScriptSanitizer(configuration: config)
        }
        interface.method("get", length: 0) { [weak context] receiver, _ in
            guard let context else { throw JSError.host("Sanitizer realm closed") }
            let sanitizer = try Self.require(receiver)
            return try Self.serializeConfiguration(sanitizer.configuration, in: context)
        }
        interface.method("allowElement", length: 1) { [weak context] receiver, arguments in
            guard let context else { throw JSError.host("Sanitizer realm closed") }
            let sanitizer = try Self.require(receiver)
            let rule = try Self.parseElementRule(
                try Self.requiredArgument(arguments, 0, "allowElement"),
                in: context
            )
            return .boolean(sanitizer.configuration.allowElement(rule))
        }
        interface.method("removeElement", length: 1) { [weak context] receiver, arguments in
            guard let context else { throw JSError.host("Sanitizer realm closed") }
            let sanitizer = try Self.require(receiver)
            let key = try Self.parseElementName(
                try Self.requiredArgument(arguments, 0, "removeElement"),
                in: context
            )
            return .boolean(sanitizer.configuration.removeElement(key))
        }
        interface.method("replaceElementWithChildren", length: 1) { [weak context] receiver, arguments in
            guard let context else { throw JSError.host("Sanitizer realm closed") }
            let sanitizer = try Self.require(receiver)
            let key = try Self.parseElementName(
                try Self.requiredArgument(arguments, 0, "replaceElementWithChildren"),
                in: context
            )
            return .boolean(sanitizer.configuration.replaceElementWithChildren(key))
        }
        interface.method("allowAttribute", length: 1) { [weak context] receiver, arguments in
            guard let context else { throw JSError.host("Sanitizer realm closed") }
            let sanitizer = try Self.require(receiver)
            let attr = try Self.parseAttributeName(
                try Self.requiredArgument(arguments, 0, "allowAttribute"),
                in: context
            )
            return .boolean(sanitizer.configuration.allowAttribute(attr))
        }
        interface.method("removeAttribute", length: 1) { [weak context] receiver, arguments in
            guard let context else { throw JSError.host("Sanitizer realm closed") }
            let sanitizer = try Self.require(receiver)
            let attr = try Self.parseAttributeName(
                try Self.requiredArgument(arguments, 0, "removeAttribute"),
                in: context
            )
            return .boolean(sanitizer.configuration.removeAttribute(attr))
        }
        interface.method("setComments", length: 1) { receiver, arguments in
            let sanitizer = try Self.require(receiver)
            let allow = try Self.requiredArgument(arguments, 0, "setComments").isTruthy
            return .boolean(sanitizer.configuration.setComments(allow))
        }
        interface.method("setDataAttributes", length: 1) { receiver, arguments in
            let sanitizer = try Self.require(receiver)
            let allow = try Self.requiredArgument(arguments, 0, "setDataAttributes").isTruthy
            return .boolean(sanitizer.configuration.setDataAttributes(allow))
        }
        interface.method("removeUnsafe", length: 0) { receiver, _ in
            let sanitizer = try Self.require(receiver)
            return .boolean(sanitizer.configuration.removeUnsafe())
        }
    }

    private static func require(_ receiver: JSValue) throws -> ScriptSanitizer {
        guard case .object(let object) = receiver, let sanitizer = object.hostState as? ScriptSanitizer else {
            throw JSError.type("Expected a Sanitizer receiver")
        }
        return sanitizer
    }

    private static func requiredArgument(_ arguments: [JSValue], _ index: Int, _ method: String) throws
        -> JSValue
    {
        guard arguments.indices.contains(index) else {
            throw JSError.type("Sanitizer.\(method) requires at least \(index + 1) argument")
        }
        return arguments[index]
    }

    // MARK: SetHTMLOptions & Config Parsing

    /// Resolves `SetHTMLOptions` into a safe `SanitizerConfiguration` (never mutates a passed `Sanitizer`).
    static func safeConfiguration(from options: JSValue?, in context: JSContext) throws
        -> SanitizerConfiguration
    {
        var config: SanitizerConfiguration
        switch options {
        case nil, .undefined, .null:
            config = .defaultPreset
        case .object:
            let rawSanitizer = try context.property("sanitizer", of: options!)
            switch rawSanitizer {
            case .undefined:
                config = .defaultPreset
            case .string(let preset):
                config = try parsePreset(preset.text)
            case .object(let obj):
                if let instance = obj.hostState as? ScriptSanitizer {
                    config = instance.configuration
                } else {
                    config = try parseConfigDictionary(rawSanitizer, in: context)
                }
            default:
                throw JSError.type(
                    "SetHTMLOptions.sanitizer must be a Sanitizer, SanitizerConfig, or 'default'"
                )
            }
        default:
            throw JSError.type("SetHTMLOptions must be an object")
        }
        config.removeUnsafe()
        return config
    }

    private static func parseConstructorConfiguration(
        _ value: JSValue?,
        in context: JSContext
    ) throws -> SanitizerConfiguration {
        switch value {
        case nil, .undefined:
            return .defaultPreset
        case .string(let preset):
            return try parsePreset(preset.text)
        case .object:
            return try parseConfigDictionary(value!, in: context)
        default:
            throw JSError.type("Sanitizer configuration must be a SanitizerConfig dictionary or 'default'")
        }
    }

    private static func parsePreset(_ preset: String) throws -> SanitizerConfiguration {
        guard preset == "default" else {
            throw JSError.type("'\(preset)' is not a valid SanitizerPresets value")
        }
        return .defaultPreset
    }

    private static func parseConfigDictionary(
        _ dictionary: JSValue,
        in context: JSContext
    ) throws -> SanitizerConfiguration {
        let rawElements = try optionalProperty("elements", of: dictionary, in: context)
        let rawRemoveElements = try optionalProperty("removeElements", of: dictionary, in: context)
        let rawReplace = try optionalProperty("replaceWithChildrenElements", of: dictionary, in: context)
        let rawAttributes = try optionalProperty("attributes", of: dictionary, in: context)
        let rawRemoveAttributes = try optionalProperty("removeAttributes", of: dictionary, in: context)
        let rawComments = try optionalProperty("comments", of: dictionary, in: context)
        let rawDataAttributes = try optionalProperty("dataAttributes", of: dictionary, in: context)

        if rawElements != nil && rawRemoveElements != nil {
            throw JSError.type("SanitizerConfig cannot specify both 'elements' and 'removeElements'")
        }
        if rawAttributes != nil && rawRemoveAttributes != nil {
            throw JSError.type("SanitizerConfig cannot specify both 'attributes' and 'removeAttributes'")
        }
        if rawDataAttributes != nil && rawAttributes == nil {
            throw JSError.type("SanitizerConfig 'dataAttributes' requires an 'attributes' allowlist")
        }

        let replaceList = try rawReplace.map { try parseElementNameList($0, in: context) } ?? []
        let replaceSet = Set(replaceList)

        let elementList: SanitizerElementList
        if let rawElements {
            let rules = try parseElementRuleList(rawElements, in: context)
            for rule in rules where replaceSet.contains(rule.key) {
                throw JSError.type(
                    "Element '\(rule.key.name)' cannot appear in both 'elements' and 'replaceWithChildrenElements'"
                )
            }
            elementList = .allow(rules)
        } else if let rawRemoveElements {
            let removed = try parseElementNameList(rawRemoveElements, in: context)
            for key in removed where replaceSet.contains(key) {
                throw JSError.type(
                    "Element '\(key.name)' cannot appear in both 'removeElements' and 'replaceWithChildrenElements'"
                )
            }
            elementList = .remove(removed)
        } else {
            elementList = .remove([])
        }

        let attributeList: SanitizerAttributeList
        let dataAttributes: Bool?
        if let rawAttributes {
            attributeList = .allow(try parseAttributeNameList(rawAttributes, in: context))
            dataAttributes = rawDataAttributes?.isTruthy ?? false
        } else if let rawRemoveAttributes {
            attributeList = .remove(try parseAttributeNameList(rawRemoveAttributes, in: context))
            dataAttributes = nil
        } else {
            attributeList = .remove([])
            dataAttributes = nil
        }

        let comments = rawComments?.isTruthy ?? false
        return SanitizerConfiguration(
            elementList: elementList,
            replaceWithChildrenElements: replaceList,
            attributeList: attributeList,
            comments: comments,
            dataAttributes: dataAttributes,
            enforcesSafeBaseline: false
        )
    }

    private static func optionalProperty(
        _ name: String,
        of object: JSValue,
        in context: JSContext
    ) throws -> JSValue? {
        let value = try context.property(name, of: object)
        if case .undefined = value { return nil }
        return value
    }

    private static func parseElementRuleList(
        _ value: JSValue,
        in context: JSContext
    ) throws -> [SanitizerElementRule] {
        var seen = Set<SanitizerName>()
        var result: [SanitizerElementRule] = []
        for item in try context.iterate(value) {
            let rule = try parseElementRule(item, in: context)
            guard seen.insert(rule.key).inserted else {
                throw JSError.type("Duplicate element '\(rule.key.name)' in SanitizerConfig")
            }
            result.append(rule)
        }
        return result
    }

    private static func parseElementNameList(
        _ value: JSValue,
        in context: JSContext
    ) throws -> [SanitizerName] {
        var seen = Set<SanitizerName>()
        var result: [SanitizerName] = []
        for item in try context.iterate(value) {
            let key = try parseElementName(item, in: context)
            guard seen.insert(key).inserted else {
                throw JSError.type("Duplicate element '\(key.name)' in SanitizerConfig")
            }
            result.append(key)
        }
        return result
    }

    private static func parseAttributeNameList(
        _ value: JSValue,
        in context: JSContext
    ) throws -> [SanitizerName] {
        var seen = Set<SanitizerName>()
        var result: [SanitizerName] = []
        for item in try context.iterate(value) {
            let key = try parseAttributeName(item, in: context)
            guard seen.insert(key).inserted else {
                throw JSError.type("Duplicate attribute '\(key.name)' in SanitizerConfig")
            }
            result.append(key)
        }
        return result
    }

    private static func parseElementRule(
        _ value: JSValue,
        in context: JSContext
    ) throws -> SanitizerElementRule {
        if case .string(let name) = value {
            return SanitizerElementRule(key: .html(name.text), attributeFilter: nil)
        }
        guard case .object = value else {
            throw JSError.type("Sanitizer element entry must be a string or dictionary")
        }
        let key = try parseElementName(value, in: context)
        let rawAttrs = try optionalProperty("attributes", of: value, in: context)
        let rawRemoveAttrs = try optionalProperty("removeAttributes", of: value, in: context)
        if rawAttrs != nil && rawRemoveAttrs != nil {
            throw JSError.type(
                "Element rule '\(key.name)' cannot specify both 'attributes' and 'removeAttributes'"
            )
        }
        let filter: SanitizerAttributeFilter?
        if let rawAttrs {
            filter = .allow(try parseAttributeNameList(rawAttrs, in: context))
        } else if let rawRemoveAttrs {
            filter = .remove(try parseAttributeNameList(rawRemoveAttrs, in: context))
        } else {
            filter = nil
        }
        return SanitizerElementRule(key: key, attributeFilter: filter)
    }

    private static func parseElementName(_ value: JSValue, in context: JSContext) throws -> SanitizerName {
        if case .string(let name) = value { return .html(name.text) }
        guard case .object = value else {
            throw JSError.type("Sanitizer element entry must be a string or dictionary")
        }
        guard let rawName = try optionalProperty("name", of: value, in: context) else {
            throw JSError.type("SanitizerElementNamespace.name is required")
        }
        let name = try context.string(rawName)
        let namespace: String?
        if let rawNS = try optionalProperty("namespace", of: value, in: context) {
            if case .null = rawNS {
                namespace = nil
            } else {
                let ns = try context.string(rawNS)
                namespace = ns.isEmpty ? nil : ns
            }
        } else {
            namespace = SanitizerName.htmlNamespace
        }
        return SanitizerName(name: name, namespace: namespace)
    }

    private static func parseAttributeName(_ value: JSValue, in context: JSContext) throws -> SanitizerName {
        if case .string(let name) = value { return .attr(name.text) }
        guard case .object = value else {
            throw JSError.type("Sanitizer attribute entry must be a string or dictionary")
        }
        guard let rawName = try optionalProperty("name", of: value, in: context) else {
            throw JSError.type("SanitizerAttributeNamespace.name is required")
        }
        let name = try context.string(rawName)
        let namespace: String?
        if let rawNS = try optionalProperty("namespace", of: value, in: context) {
            if case .null = rawNS {
                namespace = nil
            } else {
                let ns = try context.string(rawNS)
                namespace = ns.isEmpty ? nil : ns
            }
        } else {
            namespace = nil
        }
        return SanitizerName(name: name, namespace: namespace)
    }

    // MARK: Serialization (`Sanitizer.prototype.get()`)

    private static func serializeConfiguration(
        _ config: SanitizerConfiguration,
        in context: JSContext
    ) throws -> JSValue {
        let result = try context.makeObject()
        switch config.elementList {
        case .allow(let rules):
            let serialized = try rules.map { try serializeElementRule($0, in: context) }
            result["elements"] = try context.makeArray(serialized)
        case .remove(let removed):
            let serialized = try removed.map { try serializeName($0, in: context) }
            result["removeElements"] = try context.makeArray(serialized)
        }
        if !config.replaceWithChildrenElements.isEmpty {
            let serialized = try config.replaceWithChildrenElements.map { try serializeName($0, in: context) }
            result["replaceWithChildrenElements"] = try context.makeArray(serialized)
        }
        switch config.attributeList {
        case .allow(let attrs):
            let serialized = try attrs.map { try serializeName($0, in: context) }
            result["attributes"] = try context.makeArray(serialized)
            result["dataAttributes"] = .boolean(config.dataAttributes ?? false)
        case .remove(let attrs):
            let serialized = try attrs.map { try serializeName($0, in: context) }
            result["removeAttributes"] = try context.makeArray(serialized)
        }
        result["comments"] = .boolean(config.comments)
        return .object(result)
    }

    private static func serializeElementRule(
        _ rule: SanitizerElementRule,
        in context: JSContext
    ) throws -> JSValue {
        let obj = try context.makeObject()
        obj["name"] = .string(rule.key.name)
        obj["namespace"] = rule.key.namespace.map(JSValue.string) ?? .null
        switch rule.attributeFilter {
        case .allow(let attrs):
            obj["attributes"] = try context.makeArray(attrs.map { try serializeName($0, in: context) })
        case .remove(let attrs):
            obj["removeAttributes"] = try context.makeArray(attrs.map { try serializeName($0, in: context) })
        case nil:
            break
        }
        return .object(obj)
    }

    private static func serializeName(_ key: SanitizerName, in context: JSContext) throws -> JSValue {
        let obj = try context.makeObject()
        obj["name"] = .string(key.name)
        obj["namespace"] = key.namespace.map(JSValue.string) ?? .null
        return .object(obj)
    }

    // MARK: Iterative Tree Sanitization

    /// Iteratively sanitizes all descendants of `root` in place without recursion.
    static func sanitizeSubtree(of root: Node, using config: SanitizerConfiguration) {
        var stack: [(parent: Node, nextIndex: Int)] = [(root, 0)]

        while !stack.isEmpty {
            let top = stack.count - 1
            let parent = stack[top].parent
            let index = stack[top].nextIndex

            guard index < parent.children.count else {
                stack.removeLast()
                continue
            }

            let child = parent.children[index]

            if child.tag == "#comment" {
                if !config.comments {
                    parent.remove(child)
                } else {
                    stack[top].nextIndex = index + 1
                }
                continue
            }

            guard child.isElement else {
                stack[top].nextIndex = index + 1
                continue
            }

            switch config.elementAction(for: child) {
            case .remove:
                parent.remove(child)

            case .replaceWithChildren:
                let lifted = child.children
                if !lifted.isEmpty {
                    if parent.tag == "#document" {
                        for grandChild in lifted {
                            _ = try? parent.insertChildren([grandChild], at: .before(child))
                        }
                    } else {
                        _ = try? parent.insertChildren(lifted, at: .before(child))
                    }
                }
                parent.remove(child)

            case .keep(let elementFilter):
                sanitizeAttributes(of: child, using: config, elementFilter: elementFilter)
                stack[top].nextIndex = index + 1
                if let shadow = child.shadowRoot {
                    stack.append((shadow, 0))
                }
                if let templateContents = child.templateContents {
                    stack.append((templateContents, 0))
                }
                if !child.children.isEmpty {
                    stack.append((child, 0))
                }
            }
        }
    }

    private static func sanitizeAttributes(
        of element: Node,
        using config: SanitizerConfiguration,
        elementFilter: SanitizerAttributeFilter?
    ) {
        guard !element.attributeList.entries.isEmpty else { return }
        var removed: [QualifiedName] = []
        for entry in element.attributeList.entries {
            let key = SanitizerName(name: entry.name.localName, namespace: entry.name.namespace)
            if !config.allowsAttribute(key, value: entry.value, elementFilter: elementFilter) {
                removed.append(entry.name)
            }
        }
        for name in removed {
            element.attributeList[dom: name] = nil
        }
    }
}
