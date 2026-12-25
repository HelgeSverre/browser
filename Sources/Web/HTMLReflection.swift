import DOM
import JavaScript

extension ScriptBridge {
    /// Enumeration restricts the IDL getter. The content attribute retains the
    /// exact spelling supplied to the setter, even for an unknown keyword.
    func reflectKeywords(
        _ name: String,
        _ keywords: Set<String>,
        missing: String = "",
        invalid: String? = nil,
        empty: String? = nil,
        on prototype: JSHostInterface,
        kind: WebInterface
    ) {
        let attribute = name.asciiLowercased
        prototype.accessor(
            name,
            get: { [weak self] receiver in
                guard let self else { return .undefined }
                let node = try wrappedElement(receiver, as: kind)
                guard let raw = node[attribute]?.asciiLowercased else { return .string(missing) }
                if raw.isEmpty, let empty { return .string(empty) }
                return .string(keywords.contains(raw) ? raw : invalid ?? missing)
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                let node = try wrappedElement(receiver, as: kind)
                node.updateAttribute(QualifiedName(attribute), value: try context.domString(value))
                attributeDidChange(attribute, on: node)
            }
        )
    }

    private enum IntegerRule: Equatable {
        case signed, unsigned
        case positive(rejectZero: Bool)
        case clamped(ClosedRange<Int>)

        func read(_ value: Int?, fallback: Int) -> Int {
            guard let value else { return fallback }
            if self != .signed && value < 0 { return fallback }
            if case .clamped(let range) = self { return min(range.upperBound, max(range.lowerBound, value)) }
            if case .positive = self, value == 0 { return fallback }
            return Int32(exactly: value).map(Int.init) ?? fallback
        }

        func write(_ value: Int32, fallback: Int) throws -> Int {
            // Unsigned IDL values above 2^31-1 serialize as the default.
            if self != .signed && value < 0 { return fallback }
            if case .positive(let rejectZero) = self, value == 0 {
                if rejectZero { throw JSHostException("IndexSizeError", "Expected a positive size") }
                return fallback
            }
            return Int(value)
        }
    }

    private func reflectInteger(
        _ name: String,
        defaultValue: Int = 0,
        rule: IntegerRule = .unsigned,
        on prototype: JSHostInterface,
        kind: WebInterface
    ) {
        let attribute = name.asciiLowercased
        prototype.accessor(
            name,
            get: { [weak self] receiver in
                guard let self else { return .undefined }
                let node = try wrappedElement(receiver, as: kind)
                return .number(Double(rule.read(node.htmlInteger(attribute), fallback: defaultValue)))
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                let node = try wrappedElement(receiver, as: kind)
                let n = try rule.write(context.int32(value), fallback: defaultValue)
                node.setAttribute(attribute, value: String(n))
                attributeDidChange(attribute, on: node)
            }
        )
    }

    /// A boolean property over an enumerated attribute whose missing value depends on the element.
    private func reflectState(
        _ name: String,
        on: String,
        off: String,
        kind: WebInterface,
        prototype: JSHostInterface,
        state: @escaping (Node) -> Bool
    ) {
        prototype.accessor(
            name,
            get: { [weak self] receiver in
                guard let self else { return .undefined }
                return .boolean(state(try wrappedElement(receiver, as: kind)))
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                let node = try wrappedElement(receiver, as: kind)
                node.setAttribute(name, value: value.isTruthy ? on : off)
                attributeDidChange(name, on: node)
            }
        )
    }

    func installGlobalAttributes(_ prototype: JSHostInterface) {
        let kind = WebInterface.webHTMLElement
        for name in ["title", "lang", "accessKey"] { reflectString(name, on: prototype, kind: kind) }
        for name in ["inert", "autofocus"] { reflectBoolean(name, on: prototype, kind: kind) }
        installEditingAttributes(on: prototype)
        reflectKeywords("dir", ["ltr", "rtl", "auto"], on: prototype, kind: kind)
        reflectState("translate", on: "yes", off: "no", kind: kind, prototype: prototype) { node in
            for ancestor in sequence(first: node, next: \.parent) {
                switch ancestor["translate"]?.asciiLowercased {
                case "", "yes": return true
                case "no": return false
                default: continue
                }
            }
            return true
        }
        reflectState("spellcheck", on: "true", off: "false", kind: kind, prototype: prototype) { node in
            for ancestor in sequence(first: node, next: \.parent) {
                switch ancestor["spellcheck"]?.asciiLowercased {
                case "", "true": return true
                case "false": return false
                default: continue
                }
            }
            return true
        }
        reflectState("draggable", on: "true", off: "false", kind: kind, prototype: prototype) { node in
            switch node["draggable"]?.asciiLowercased {
            case "true": true
            case "false": false
            default: node.tag == "img" || (node.tag == "a" && node["href"] != nil)
            }
        }
        reflectKeywords(
            "inputMode",
            ["none", "text", "tel", "url", "email", "numeric", "decimal", "search"],
            on: prototype,
            kind: kind
        )
        reflectKeywords(
            "enterKeyHint",
            ["enter", "done", "go", "next", "previous", "search", "send"],
            on: prototype,
            kind: kind
        )
    }

    func installReflectedAttributes(on prototype: JSHostInterface, kind: WebInterface) {
        func strings(_ names: String...) {
            for name in names { reflectString(name, on: prototype, kind: kind) }
        }
        func legacyStrings(_ names: String...) {
            for name in names { reflectString(name, nullAsEmpty: true, on: prototype, kind: kind) }
        }
        func flags(_ names: String...) {
            for name in names { reflectBoolean(name, on: prototype, kind: kind) }
        }
        func urls(_ names: String...) {
            for name in names { reflectURL(name, on: prototype, kind: kind) }
        }
        func unsigned(_ names: String...) {
            for name in names { reflectInteger(name, on: prototype, kind: kind) }
        }
        switch kind {
        case .webHTMLHtmlElement: strings("version")
        case .webHTMLBodyElement:
            legacyStrings("text", "link", "vLink", "aLink", "bgColor")
            strings("background")
        case .webHTMLParagraphElement, .webHTMLDivElement, .webHTMLHeadingElement, .webHTMLLegendElement,
            .webHTMLTableCaptionElement:
            strings("align")
        case .webHTMLHRElement:
            strings("align", "color", "size", "width")
            flags("noShade")
        case .webHTMLPreElement: reflectInteger("width", rule: .signed, on: prototype, kind: kind)
        case .webHTMLBRElement: strings("clear")
        case .webHTMLQuoteElement: urls("cite")
        case .webHTMLModElement:
            urls("cite")
            strings("dateTime")
        case .webHTMLTimeElement: strings("dateTime")
        case .webHTMLDataElement: strings("value")
        case .webHTMLOListElement:
            strings("type")
            flags("reversed", "compact")
            reflectInteger("start", defaultValue: 1, rule: .signed, on: prototype, kind: kind)
        case .webHTMLLIElement:
            strings("type")
            reflectInteger("value", rule: .signed, on: prototype, kind: kind)
        case .webHTMLUListElement:
            flags("compact")
            strings("type")
        case .webHTMLDListElement, .webHTMLDirectoryElement, .webHTMLMenuElement: flags("compact")
        case .webHTMLFontElement:
            legacyStrings("color")
            strings("face", "size")
        case .webHTMLMarqueeElement:
            strings("bgColor", "height", "width")
            flags("trueSpeed")
            unsigned("hspace", "vspace")
            reflectInteger("scrollAmount", defaultValue: 6, on: prototype, kind: kind)
            reflectInteger("scrollDelay", defaultValue: 85, on: prototype, kind: kind)
        case .webHTMLTableElement:
            strings("align", "border", "frame", "rules", "summary", "width")
            legacyStrings("bgColor", "cellPadding", "cellSpacing")
        case .webHTMLTableColElement, .webHTMLTableCellElement, .webHTMLTableRowElement,
            .webHTMLTableSectionElement:
            strings("align", "vAlign")
            reflectString("ch", attribute: "char", on: prototype, kind: kind)
            reflectString("chOff", attribute: "charoff", on: prototype, kind: kind)
            if kind == .webHTMLTableRowElement || kind == .webHTMLTableCellElement {
                legacyStrings("bgColor")
            }
            if kind == .webHTMLTableColElement || kind == .webHTMLTableCellElement {
                strings("width")
                reflectInteger(
                    kind == .webHTMLTableColElement ? "span" : "colSpan",
                    defaultValue: 1,
                    rule: .clamped(1...1000),
                    on: prototype,
                    kind: kind
                )
            }
            if kind == .webHTMLTableCellElement {
                strings("headers", "abbr", "axis", "height")
                flags("noWrap")
                reflectInteger(
                    "rowSpan",
                    defaultValue: 1,
                    rule: .clamped(0...65534),
                    on: prototype,
                    kind: kind
                )
                reflectKeywords("scope", ["row", "col", "rowgroup", "colgroup"], on: prototype, kind: kind)
            }
        case .webHTMLAnchorElement, .webHTMLAreaElement:
            strings("target", "download", "ping", "rel", "hreflang", "type", "coords", "shape")
            reflectReferrerPolicy(on: prototype, kind: kind)
            installRelationList(on: prototype, kind: kind, supported: Self.linkRelations)
            if kind == .webHTMLAnchorElement {
                strings("charset", "rev", "name")
            } else {
                strings("alt")
                flags("noHref")
                urls("href")
            }
        case .webHTMLBaseElement:
            strings("target")
            installBaseHref(on: prototype)
        case .webHTMLLinkElement:
            strings("charset", "rev", "target")
            installRelationList(on: prototype, kind: kind, supported: ["alternate", "icon", "stylesheet"])
            installTokenList("sizes", attribute: "sizes", on: prototype) { [weak self] in
                try self?.wrappedElement($0, as: kind)
            }
            installTokenList("blocking", attribute: "blocking", supported: ["render"], on: prototype) {
                [weak self] in try self?.wrappedElement($0, as: kind)
            }
            reflectKeywords(
                "as",
                [
                    "audio", "document", "embed", "fetch", "font", "image", "manifest", "object", "report",
                    "script", "sharedworker", "style", "track", "video", "worker", "xslt",
                ],
                on: prototype,
                kind: kind
            )
        case .webHTMLStyleElement: strings("type", "media")
        case .webHTMLMapElement: strings("name")
        case .webHTMLFrameSetElement: strings("cols", "rows")
        case .webHTMLFrameElement, .webHTMLIFrameElement:
            urls("src", "longDesc")
            strings("name", "scrolling", "frameBorder")
            legacyStrings("marginHeight", "marginWidth")
            if kind == .webHTMLFrameElement {
                flags("noResize")
            } else {
                flags("allowFullscreen")
                strings("width", "height", "align")
                reflectReferrerPolicy(on: prototype, kind: kind)
                reflectKeywords("loading", ["lazy", "eager"], missing: "eager", on: prototype, kind: kind)
            }
        case .webHTMLEmbedElement:
            urls("src")
            strings("type", "width", "height", "align", "name")
        case .webHTMLObjectElement:
            strings("align", "archive", "code", "standby", "codeType")
            flags("declare")
            unsigned("hspace", "vspace")
            urls("codeBase")
            legacyStrings("border")
        case .webHTMLParamElement: strings("name", "value", "type", "valueType")
        case .webHTMLSourceElement:
            urls("src")
            strings("type", "srcset", "sizes", "media")
            unsigned("width", "height")
        case .webHTMLTrackElement:
            urls("src")
            strings("srclang", "label")
            flags("default")
            reflectKeywords(
                "kind",
                ["subtitles", "captions", "descriptions", "chapters", "metadata"],
                missing: "subtitles",
                invalid: "metadata",
                on: prototype,
                kind: kind
            )
        case .webHTMLImageElement:
            strings("alt", "useMap", "name", "align")
            flags("isMap")
            urls("lowsrc", "longDesc")
            legacyStrings("border")
            unsigned("hspace", "vspace")
            reflectCrossOrigin(on: prototype, kind: kind)
            reflectReferrerPolicy(on: prototype, kind: kind)
            reflectKeywords(
                "decoding",
                ["async", "sync", "auto"],
                missing: "auto",
                on: prototype,
                kind: kind
            )
            reflectFetchPriority(on: prototype, kind: kind)
            installImagePlacement(on: prototype)
        case .webHTMLMediaElement:
            reflectKeywords(
                "preload",
                ["none", "metadata", "auto"],
                missing: "metadata",
                empty: "auto",
                on: prototype,
                kind: kind
            )
            reflectKeywords("loading", ["lazy", "eager"], missing: "eager", on: prototype, kind: kind)
        case .webHTMLFormElement:
            reflectKeywords("autocomplete", ["on", "off"], missing: "on", on: prototype, kind: kind)
            installRelationList(on: prototype, kind: kind, supported: Self.linkRelations)
        case .webHTMLInputElement:
            strings("accept", "alt", "dirName", "align", "useMap", "autocomplete")
            flags("switch")
            installSuggestions(on: prototype)
            urls("src")
            unsigned("width", "height")
            reflectInteger(
                "size",
                defaultValue: 20,
                rule: .positive(rejectZero: true),
                on: prototype,
                kind: kind
            )
        case .webHTMLTextAreaElement:
            strings("dirName", "wrap", "autocomplete")
            prototype.getter("textLength") { [weak self] receiver in
                guard let self else { return .undefined }
                let node = try wrappedElement(receiver, as: kind)
                return .number(Double(node.domControlValue.utf16Count))
            }
            reflectInteger(
                "cols",
                defaultValue: 20,
                rule: .positive(rejectZero: false),
                on: prototype,
                kind: kind
            )
            reflectInteger(
                "rows",
                defaultValue: 2,
                rule: .positive(rejectZero: false),
                on: prototype,
                kind: kind
            )
        case .webHTMLSelectElement:
            strings("autocomplete")
            prototype.getter("type") { [weak self] receiver in
                guard let self else { return .undefined }
                let multiple = try wrappedElement(receiver, as: kind)["multiple"] != nil
                return .string(multiple ? "select-multiple" : "select-one")
            }
        case .webHTMLOptionElement:
            prototype.getter("form") { [weak self] receiver in
                guard let self else { return .undefined }
                let option = try wrappedElement(receiver, as: kind)
                let select = option.elementAncestors.dropFirst()
                    .first { $0.namespace == .html && $0.tag == "select" }
                return wrap(select?.formOwner)
            }
        case .webHTMLOptGroupElement: strings("label")
        case .webHTMLProgressElement, .webHTMLMeterElement: installGaugeAttributes(on: prototype, kind: kind)
        default: break
        }
    }
}

extension ScriptBridge {
    func installDocumentReflection(on prototype: JSHostInterface) {
        for (name, attribute) in [
            ("dir", "dir"), ("fgColor", "text"), ("bgColor", "bgcolor"), ("alinkColor", "alink"),
            ("vlinkColor", "vlink"), ("linkColor", "link"),
        ] {
            func target(_ bridge: ScriptBridge, _ receiver: JSValue) throws -> Node? {
                let root = try bridge.wrappedParent(receiver, as: .document).firstElementChild
                guard root?.htmlInterface == .webHTMLHtmlElement else { return nil }
                return name == "dir" ? root : root?.children.first { $0.htmlInterface == .webHTMLBodyElement }
            }
            prototype.accessor(
                name,
                get: { [weak self] receiver in
                    guard let self else { return .undefined }
                    let node = try target(self, receiver)
                    if name == "dir" {
                        let dir = node?["dir"]?.asciiLowercased ?? ""
                        return .string(["ltr", "rtl", "auto"].contains(dir) ? dir : "")
                    }
                    return .domString(node?.attributeList[dom: QualifiedName(attribute)] ?? "")
                },
                set: { [weak self] receiver, value in
                    guard let self, let node = try target(self, receiver) else { return }
                    let text: DOMString
                    if case .null = value, name != "dir" {
                        text = ""
                    } else {
                        text = try context.domString(value)
                    }
                    node.updateAttribute(QualifiedName(attribute), value: text)
                    attributeDidChange(attribute, on: node)
                }
            )
        }
    }

    private func installBaseHref(on prototype: JSHostInterface) {
        prototype.accessor(
            "href",
            get: { [weak self] receiver in
                guard let self else { return .undefined }
                let node = try wrappedElement(receiver, as: .webHTMLBaseElement)
                let raw = node["href"] ?? ""
                let base = fallbackBaseURL(for: node.ownerDocument)
                return .string(
                    URLRecord.parse(raw, base: base, encoding: .document(node.ownerDocument))?.href ?? raw
                )
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                let node = try wrappedElement(receiver, as: .webHTMLBaseElement)
                node.setAttribute("href", value: try context.string(value))
                attributeDidChange("href", on: node)
            }
        )
    }

    private func installGaugeAttributes(on prototype: JSHostInterface, kind: WebInterface) {
        let progress = kind == .webHTMLProgressElement
        for name in progress ? ["value", "max"] : ["value", "min", "max", "low", "high", "optimum"] {
            prototype.accessor(
                name,
                get: { [weak self] receiver in
                    guard let self else { return .undefined }
                    let node = try wrappedElement(receiver, as: kind)
                    return .number(node.gaugeValue(name, progress: progress))
                },
                set: { [weak self] receiver, value in
                    guard let self else { return }
                    let node = try wrappedElement(receiver, as: kind)
                    let n = try context.number(value)
                    guard n.isFinite else { throw JSError.type("Expected a finite number") }
                    if progress && name == "max" && n <= 0 { return }
                    node.setAttribute(name, value: try context.string(.number(n)))
                    attributeDidChange(name, on: node)
                }
            )
        }
    }
}

extension Node {
    private func gaugeNumber(_ name: String) -> Double? {
        // Parse the longest HTML floating-point prefix, including an exponent
        // only when it has digits. Trailing non-numeric text is ignored.
        guard
            let match = self[name]?.prefixMatch(
                of: /[\x09\x0a\x0c\x0d\x20]*([+-]?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?)/
            ), let n = Double(match.1), n.isFinite
        else { return nil }
        return n
    }
    fileprivate func gaugeValue(_ name: String, progress: Bool) -> Double {
        let minimum = progress ? 0 : gaugeNumber("min") ?? 0
        let upper = gaugeNumber("max") ?? 1
        let maximum = progress && upper <= 0 ? 1 : max(minimum, upper)
        func bounded(_ value: Double) -> Double { min(maximum, max(minimum, value)) }
        switch name {
        case "min": return minimum
        case "max": return maximum
        case "value": return bounded(gaugeNumber(name) ?? 0)
        case "optimum": return bounded(gaugeNumber(name) ?? (minimum / 2 + maximum / 2))
        default:
            let low = bounded(gaugeNumber("low") ?? minimum)
            return name == "low" ? low : max(low, bounded(gaugeNumber("high") ?? maximum))
        }
    }
}
