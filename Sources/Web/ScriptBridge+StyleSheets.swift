import CSS
import DOM
import Foundation
import JavaScript

struct RuleInterfaces {
    private let rule: JSObject
    private let style: JSObject
    private let importRule: JSObject
    private let declarations: JSObject
    private let media: JSObject
    private let container: JSObject
    private let mediaList: JSObject
    private let keyframes: JSObject
    private let keyframe: JSObject
    let ruleList: JSObject
    let styleSheetList: JSObject
    private let mediaSlot = JSHostSlot("media")

    init(_ context: JSContext) {
        rule = context.installHostInterface("CSSRule") { interface in
            interface.defineConstants([
                ("STYLE_RULE", .number(1)),
                ("IMPORT_RULE", .number(3)),
                ("MEDIA_RULE", .number(4)),
                ("FONT_FACE_RULE", .number(5)),
                ("PAGE_RULE", .number(6)),
                ("KEYFRAMES_RULE", .number(7)),
                ("KEYFRAME_RULE", .number(8)),
                ("SUPPORTS_RULE", .number(12)),
            ])
        }
        let group = context.installHostInterface("CSSGroupingRule", inheriting: rule)
        style = context.installHostInterface("CSSStyleRule", inheriting: group)
        declarations = context.installHostInterface("CSSNestedDeclarations", inheriting: rule)
        mediaList = Self.installMediaList(in: context)
        let condition = context.installHostInterface("CSSConditionRule", inheriting: group) { interface in
            interface.getter("conditionText") { receiver in
                guard case .object(let object) = receiver else {
                    throw JSError.type("Expected a CSSConditionRule")
                }
                if let binding = object.hostState as? RuleBinding {
                    return .string(binding.rule.conditionText)
                }
                return .string("")
            }
        }
        media = Self.installMediaRule(in: context, condition: condition, slot: mediaSlot)
        importRule = Self.installImportRule(in: context, rule: rule, slot: mediaSlot)
        container = Self.installContainerRule(in: context, condition: condition)
        keyframe = Self.installKeyframeRule(in: context, rule: rule)
        keyframes = Self.installKeyframesRule(in: context, rule: rule)
        ruleList = context.installHostInterface("CSSRuleList") { interface in
            context.installArrayLikeIterator(on: interface.prototype)
        }
        styleSheetList = context.installHostInterface("StyleSheetList") { interface in
            context.installArrayLikeIterator(on: interface.prototype)
        }
    }

    private static func installKeyframeRule(in context: JSContext, rule: JSObject) -> JSObject {
        context.installHostInterface("CSSKeyframeRule", inheriting: rule) { interface in
            interface.accessor(
                "keyText",
                get: { .string(try KeyframeRuleBinding.from($0).rule.keyText) },
                set: { [weak context] receiver, value in
                    guard let context else { return }
                    let binding = try KeyframeRuleBinding.from(receiver)
                    let text = try context.string(value)
                    guard let normalized = CSSKeyframeRule.parseKeyText(text) else {
                        throw JSHostException("SyntaxError", "Invalid keyframe selector")
                    }
                    binding.rule.keyText = normalized
                }
            )
        }
    }

    private static func installKeyframesRule(in context: JSContext, rule: JSObject) -> JSObject {
        context.installHostInterface("CSSKeyframesRule", inheriting: rule) { interface in
            interface.accessor(
                "name",
                get: { .string(try KeyframesRuleBinding.from($0).name) },
                set: { [weak context] receiver, value in
                    guard let context else { return }
                    let binding = try KeyframesRuleBinding.from(receiver)
                    binding.name = try context.string(value)
                    binding.sync()
                }
            )
            interface.getter("cssRules") { receiver in
                let binding = try KeyframesRuleBinding.from(receiver)
                return binding.makeOrReuseCSSRulesList()
            }
            interface.getter("length") { .number(Double(try KeyframesRuleBinding.from($0).frames.count)) }
            interface.method("appendRule", length: 1) { [weak context] receiver, arguments in
                guard let context else { return .undefined }
                let binding = try KeyframesRuleBinding.from(receiver)
                guard let first = arguments.first else { throw JSError.type("Missing keyframe rule") }
                binding.appendRule(try context.string(first))
                return .undefined
            }
            interface.method("deleteRule", length: 1) { [weak context] receiver, arguments in
                guard let context else { return .undefined }
                let binding = try KeyframesRuleBinding.from(receiver)
                guard let first = arguments.first else { throw JSError.type("Missing keyframe selector") }
                binding.deleteRule(try context.string(first))
                return .undefined
            }
            interface.method("findRule", length: 1) { [weak context] receiver, arguments in
                guard let context else { return .undefined }
                let binding = try KeyframesRuleBinding.from(receiver)
                guard let first = arguments.first else { throw JSError.type("Missing keyframe selector") }
                return binding.findRule(try context.string(first)).map(JSValue.object) ?? .null
            }
        }
    }

    private static func installMediaList(in context: JSContext) -> JSObject {
        context.installHostInterface("MediaList") { interface in
            interface.accessor(
                "mediaText",
                get: { try .string(RuleBinding.mediaList($0).rule.mediaText) },
                set: { [weak context] receiver, value in
                    guard let context else { return }
                    let binding = try RuleBinding.mediaList(receiver)
                    let text: String
                    if case .null = value { text = "" } else { text = try context.string(value) }
                    binding.rule.mediaQueries = CSSRule.parseMediaQueries(text)
                }
            )
            interface.getter("length") {
                try .number(Double(RuleBinding.mediaList($0).rule.mediaQueries.count))
            }
            interface.method("toString", length: 0) { receiver, _ in
                try .string(RuleBinding.mediaList(receiver).rule.mediaText)
            }
            interface.method("item", length: 1) { [weak context] receiver, arguments in
                let binding = try RuleBinding.mediaList(receiver)
                guard let context, let value = arguments.first else { throw JSError.type("Missing index") }
                let index = Int(UInt32(bitPattern: try context.int32(value)))
                return binding.medium(at: index) ?? .null
            }
            for method in ["appendMedium", "deleteMedium"] {
                interface.method(method, length: 1) { [weak context] receiver, arguments in
                    let binding = try RuleBinding.mediaList(receiver)
                    guard let context, let value = arguments.first else {
                        throw JSError.type("Missing medium")
                    }
                    let parsed = CSSRule.parseMediaQueries(try context.string(value))
                    guard parsed.count == 1, let query = parsed.first else { return .undefined }
                    let contains = binding.rule.mediaQueries.contains(query)
                    if method == "appendMedium" {
                        if !contains { binding.rule.mediaQueries.append(query) }
                    } else {
                        guard contains else { throw JSHostException("NotFoundError", "No such medium") }
                        binding.rule.mediaQueries.removeAll { $0 == query }
                    }
                    return .undefined
                }
            }
            context.installArrayLikeIterator(on: interface.prototype)
        }
    }

    private static func installMediaRule(in context: JSContext, condition: JSObject, slot: JSHostSlot)
        -> JSObject
    {
        context.installHostInterface("CSSMediaRule", inheriting: condition) { interface in
            installMediaAccessor(on: interface, in: context, kind: .media, slot: slot)
        }
    }

    private static func installMediaAccessor(
        on interface: JSHostInterface,
        in context: JSContext,
        kind: CSSRule.Kind,
        slot: JSHostSlot
    ) {
        func list(_ receiver: JSValue) throws -> JSValue {
            guard case .object(let object) = receiver, let list = slot[object],
                (object.hostState as? RuleBinding)?.rule.kind == kind
            else { throw JSError.type("Expected a rule with a media list") }
            return list
        }
        interface.accessor(
            "media",
            get: list,
            set: { [weak context] receiver, value in
                _ = try list(receiver)
                guard let context, case .object(let target) = try context.property("media", of: receiver)
                else { throw JSError.type("Expected a media object") }
                _ = try context.setProperty("mediaText", of: target, to: value)
            }
        )
    }

    private static func installImportRule(in context: JSContext, rule: JSObject, slot: JSHostSlot)
        -> JSObject
    {
        func binding(_ receiver: JSValue) throws -> (RuleBinding, StyleSheetImport) {
            guard case .object(let object) = receiver, let binding = object.hostState as? RuleBinding,
                let rule = binding.rule.importRule
            else { throw JSError.type("Expected a CSSImportRule") }
            return (binding, rule)
        }
        return context.installHostInterface("CSSImportRule", inheriting: rule) { interface in
            installMediaAccessor(on: interface, in: context, kind: .import, slot: slot)
            interface.getter("href") { .string(try binding($0).1.url) }
            interface.getter("layerName") { try binding($0).1.layer.map(JSValue.string) ?? .null }
            interface.getter("supportsText") { try binding($0).1.supportsText.map(JSValue.string) ?? .null }
            interface.getter("styleSheet") { try binding($0).0.importedSheet?().map(JSValue.object) ?? .null }
        }
    }

    private static func installContainerRule(in context: JSContext, condition: JSObject) -> JSObject {
        context.installHostInterface("CSSContainerRule", inheriting: condition) { interface in
            interface.getter("containerName") { receiver in
                guard case .object(let object) = receiver, let binding = object.hostState as? RuleBinding
                else { throw JSError.type("Expected a CSSContainerRule") }
                return .string(binding.rule.containerName)
            }
            interface.getter("containerQuery") { receiver in
                guard case .object(let object) = receiver, let binding = object.hostState as? RuleBinding
                else { throw JSError.type("Expected a CSSContainerRule") }
                return .string(binding.rule.containerQuery)
            }
        }
    }

    fileprivate func installMedia(on object: JSObject, in context: JSContext, binding: RuleBinding) {
        object.hostState = binding
        let list = context.makeHostObject(prototype: mediaList)
        list.hostState = binding
        list.defineLiveProperties(
            indexed: true,
            keys: { binding.rule.mediaQueries.indices.map(String.init) },
            value: { key in
                guard let index = Int(key), String(index) == key else { return nil }
                return binding.medium(at: index)
            }
        )
        mediaSlot[object] = .object(list)
    }

    func prototype(for kind: CSSRule.Kind) -> JSObject {
        switch kind {
        case .style: style
        case .import: importRule
        case .media: media
        case .container: container
        case .keyframes: keyframes
        case .keyframe: keyframe
        case .nestedDeclarations: declarations
        default: rule
        }
    }
}

private final class KeyframeRuleBinding {
    weak var parent: KeyframesRuleBinding?
    var rule: CSSKeyframeRule {
        didSet { parent?.sync() }
    }

    init(_ rule: CSSKeyframeRule, parent: KeyframesRuleBinding) {
        self.rule = rule
        self.parent = parent
    }

    static func from(_ receiver: JSValue) throws -> KeyframeRuleBinding {
        guard case .object(let object) = receiver, let binding = object.hostState as? KeyframeRuleBinding
        else { throw JSError.type("Expected a CSSKeyframeRule") }
        return binding
    }
}

private final class KeyframesRuleListBinding: JSReferenceHolder {
    var owner: JSObject?

    init(owner: JSObject) {
        self.owner = owner
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        graph.visit(owner.map(JSValue.object))
    }

    func releaseReferences() {
        owner = nil
    }
}

private final class KeyframesRuleBinding: JSReferenceHolder {
    let ruleBinding: RuleBinding
    weak var object: JSObject?
    weak var bridge: ScriptBridge?
    var name: String
    var frames: [(binding: KeyframeRuleBinding, object: JSObject)] = []
    var cssRulesListObject: JSObject?

    init(ruleBinding: RuleBinding, object: JSObject, bridge: ScriptBridge, initial: CSSKeyframesRule) {
        self.ruleBinding = ruleBinding
        self.object = object
        self.bridge = bridge
        self.name = initial.name
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        frames.claimStorage()
        graph.visit(cssRulesListObject.map(JSValue.object))
        for frame in frames { graph.visit(.object(frame.object)) }
    }

    func releaseReferences() {
        for frame in frames { frame.binding.parent = nil }
        frames.removeAll()
        cssRulesListObject = nil
    }

    func makeOrReuseCSSRulesList() -> JSValue {
        if let existing = cssRulesListObject { return .object(existing) }
        guard let bridge, let object else { return .undefined }
        let list = bridge.makeKeyframesRuleList(for: self, owner: object)
        cssRulesListObject = list
        return .object(list)
    }

    static func from(_ receiver: JSValue) throws -> KeyframesRuleBinding {
        guard case .object(let object) = receiver, let binding = object.hostState as? KeyframesRuleBinding
        else { throw JSError.type("Expected a CSSKeyframesRule") }
        return binding
    }

    func sync() {
        ruleBinding.rule.keyframesRule = CSSKeyframesRule(
            name: name,
            cssRules: frames.map(\.binding.rule)
        )
    }

    func appendRule(_ text: String) {
        guard let parsed = CSSKeyframeRule(parsing: text), let bridge else { return }
        frames.append(bridge.makeKeyframeRule(parsed, in: self))
        sync()
    }

    func deleteRule(_ select: String) {
        guard let normalized = CSSKeyframeRule.parseKeyText(select),
            let index = frames.lastIndex(where: { $0.binding.rule.keyText == normalized })
        else { return }
        frames.remove(at: index).binding.parent = nil
        sync()
    }

    func findRule(_ select: String) -> JSObject? {
        guard let normalized = CSSKeyframeRule.parseKeyText(select) else { return nil }
        return frames.last(where: { $0.binding.rule.keyText == normalized })?.object
    }
}

/// A retained rule keeps working after removal, without updating the sheet.
private final class RuleBinding {
    weak var list: RuleListBinding?
    var rule: CSSRule {
        didSet { list?.changed() }
    }
    /// The loaded sheet of an import.
    let imported: SheetUse?
    /// Returns the object for the imported sheet, which exists from its first use.
    var importedSheet: (() -> JSObject?)?

    init(_ rule: CSSRule, list: RuleListBinding, imported: SheetUse? = nil) {
        self.rule = rule
        self.list = list
        self.imported = imported
    }

    static func mediaList(_ receiver: JSValue) throws -> RuleBinding {
        guard case .object(let object) = receiver, let binding = object.hostState as? RuleBinding else {
            throw JSError.type("Expected a MediaList")
        }
        return binding
    }

    func medium(at index: Int) -> JSValue? {
        rule.mediaQueries.indices.contains(index) ? .string(rule.mediaQueries[index]) : nil
    }
}

/// One use of a loaded sheet. Imports of the same sheet share what was loaded, but each has its own
/// rules in CSSOM, so the first change copies the sheet.
private final class SheetUse {
    final class Owner {
        var graph: StyleSheetGraph
        init(_ graph: StyleSheetGraph) { self.graph = graph }
    }

    private let owner: Owner
    private(set) var number: Int
    /// The current text, for the owner's own sheet too.
    private(set) var css: String
    private var isCopy = false
    /// The addresses of this sheet and of those that import it.
    private let enclosing: Set<Int>

    /// The sheet that starts the graph.
    init(_ graph: StyleSheetGraph, css: String) {
        owner = Owner(graph)
        number = graph.root
        self.css = css
        enclosing = graph.addresses(of: graph.root)
    }

    /// Nil for a sheet that did not load or that is already being applied.
    private init?(_ number: Int, in parent: SheetUse) {
        let addresses = parent.owner.graph.addresses(of: number)
        guard let sheet = parent.owner.graph[number], parent.enclosing.isDisjoint(with: addresses) else {
            return nil
        }
        owner = parent.owner
        self.number = number
        css = sheet.css
        enclosing = parent.enclosing.union(addresses)
    }

    var sheet: ExternalStyleSheet? { owner.graph[number] }

    /// The sheet for each import.
    func imported() -> [SheetUse?] {
        owner.graph.targets(of: number).map { $0.flatMap { SheetUse($0, in: self) } }
    }

    func update(css: String?, imports: [SheetUse?]) {
        if !isCopy { number = owner.graph.duplicate(number) }
        isCopy = true
        owner.graph.update(number, css: css, targets: imports.map { $0?.number })
        if let css { self.css = css }
    }

    /// Nil also when the task is cancelled, which ends the document.
    var imports: ImportedStyleSheets? { try? owner.graph.imports(of: number) }
}

/// Sheets and style rules both own a live list. A child edit updates each
/// containing rule before the sheet reserializes the author cascade.
private final class RuleListBinding {
    var replacing = false
    weak var object: JSObject?
    let parent: RuleBinding?
    /// The sheet with these rules, except for a constructed sheet or the rules inside another rule.
    let use: SheetUse?
    let depth: Int
    var rules: [(binding: RuleBinding, object: JSObject)] = []
    let apply: ([CSSRule]) -> Void

    init(object: JSObject, parent: RuleBinding?, use: SheetUse?, apply: @escaping ([CSSRule]) -> Void) {
        self.object = object
        self.parent = parent
        self.use = use
        // Grouping rules inherit the surrounding selector's nesting context.
        depth = (parent?.list?.depth ?? 0) + (parent?.rule.kind == .style ? 1 : 0)
        self.apply = apply
    }

    var sheet: JSObject? {
        if let parent { return parent.list?.sheet }
        return object
    }

    func changed() {
        let current = rules.map(\.binding.rule)
        use?.update(css: current.cssText, imports: imports)
        apply(current)
    }

    /// The rules stay as they are when an imported sheet changes.
    func importChanged() {
        use?.update(css: nil, imports: imports)
        apply(rules.map(\.binding.rule))
    }

    private var imports: [SheetUse?] {
        rules.lazy.filter { $0.binding.rule.kind == .import }.map(\.binding.imported)
    }
}

extension [CSSRule] {
    fileprivate var cssText: String { map(\.cssText).joined(separator: "\n") }
}

private final class SheetBinding {
    let constructed: DocumentStyleSheets.Constructed?
    let list: RuleListBinding?

    init(constructed: DocumentStyleSheets.Constructed? = nil, list: RuleListBinding? = nil) {
        self.constructed = constructed
        self.list = list
    }

    static func from(_ value: JSValue) throws -> SheetBinding {
        guard case .object(let object) = value, let binding = object.hostState as? SheetBinding else {
            throw JSError.type("Expected a CSSStyleSheet")
        }
        return binding
    }
}

extension ScriptBridge {
    func installStyleSheets() -> JSObject {
        let css = context.installHostNamespace("CSS")
        css["supports"] = .object(
            context.makeHostFunction("supports", length: 1) { [weak self] arguments in
                guard let self else { throw JSError.host("Context closed") }
                guard let first = arguments.first else { throw JSError.type("Missing CSS condition") }
                if arguments.count == 1 {
                    return .boolean(StyleSheet.supports(try self.context.string(first)))
                }
                let property = try self.context.string(first)
                let value = try self.context.string(arguments[1])
                return .boolean(StyleSheet.propertyValue(value, for: property) != nil)
            }
        )
        css["escape"] = .object(
            context.makeHostFunction("escape", length: 1) { [weak self] arguments in
                guard let self else { throw JSError.host("Context closed") }
                guard let argument = arguments.first else { throw JSError.type("Missing identifier") }
                let identifier = try self.context.javaScriptString(argument)
                return .string(serializedCSSIdentifier(identifier))
            }
        )

        let base = context.installHostInterface("StyleSheet")
        let sheet = context.installHostInterface("CSSStyleSheet", length: 0, inheriting: base) {
            [weak self] object, arguments in
            try self?.constructStyleSheet(object, options: arguments.first ?? .undefined)
        }
        sheet.method("replaceSync", length: 1) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let (list, source) = try replacement(receiver, arguments)
            replaceRules(list, with: source)
            return .undefined
        }
        sheet.method("replace", length: 1) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let promise = try context.makePromise()
            do {
                let (list, source) = try replacement(receiver, arguments)
                try context.enqueueMicrotask { [weak self] in
                    guard let self else { return }
                    replaceRules(list, with: source)
                    list.replacing = false
                    try context.resolve(promise, with: receiver)
                }
                list.replacing = true
            } catch {
                try context.reject(promise, because: error)
            }
            return promise.value
        }
        return sheet.prototype
    }

    private func constructStyleSheet(_ object: JSObject, options: JSValue) throws {
        let sheet = DocumentStyleSheets.Constructed()
        var base = baseURL(for: document)
        switch options {
        case .null, .undefined: break
        case .object:
            switch try context.property("baseURL", of: options) {
            case .null, .undefined: break
            case let value:
                guard let url = try URLRecord.parse(context.string(value), base: base) else {
                    throw JSHostException("NotAllowedError", "Invalid stylesheet base URL")
                }
                base = url
            }
            sheet.disabled = try context.property("disabled", of: options).isTruthy
            let media = try context.property("media", of: options)
            if case .undefined = media {} else { sheet.media = try context.string(media) }
        default: throw JSError.type("Expected CSSStyleSheetInit")
        }
        let url = base.flatMap { URL(string: $0.href) }
        let list = installRules([], on: object) { [weak self] rules in
            let css = rules.cssText
            if let url {
                sheet.text = Page.rebaseStyleSheet(css, at: url)
            } else {
                sheet.text = css
            }
            self?.needsLayout = true
        }
        object.hostState = SheetBinding(constructed: sheet, list: list)
        for name in ["ownerNode", "ownerRule", "parentStyleSheet", "href", "title"] {
            object.defineAccessor(name) { .null }
        }
        object.defineAccessor("type") { .string("text/css") }
        object.defineAccessor(
            "disabled",
            getter: { .boolean(sheet.disabled) },
            setter: { [weak self] value in
                sheet.disabled = value.isTruthy
                self?.needsLayout = true
            }
        )
    }

    private func replacement(_ receiver: JSValue, _ arguments: [JSValue]) throws -> (RuleListBinding, String)
    {
        let binding = try SheetBinding.from(receiver)
        guard let value = arguments.first else { throw JSError.type("Missing stylesheet text") }
        let source = try context.string(value)
        guard let list = binding.list, !list.replacing else {
            throw JSHostException("NotAllowedError", "Only idle constructed sheets may be replaced")
        }
        return (list, source)
    }

    private func replaceRules(_ list: RuleListBinding, with source: String) {
        for entry in list.rules { entry.binding.list = nil }
        // Constructed sheets ignore imports.
        list.rules = StyleSheet.cssRules(in: source, viewportWidth: viewportWidth)
            .filter { $0.kind != .import }.map { makeRule($0, in: list) }
        list.changed()
    }

    func installStyleSheetLists(on prototype: JSHostInterface, shadow: Bool) {
        let associated = JSHostSlot("styleSheets")
        let adopted = JSHostSlot("adoptedStyleSheets")
        func root(_ receiver: JSValue) throws -> (JSObject, Node) {
            guard case .object(let object) = receiver, let node = object.hostState as? Node,
                shadow ? node.shadowOptions != nil : node.tag == "#document"
            else {
                throw JSError.type("Expected a document or shadow root")
            }
            return (object, node)
        }
        prototype.getter("styleSheets") { [weak self] receiver in
            guard let self else { return .undefined }
            let (object, node) = try root(receiver)
            if let list = associated[object] { return list }
            let list = makeRuleList(
                prototype: ruleInterfaces.styleSheetList,
                count: { [weak self] in self?.authorSheets(for: node).snapshot(for: node).sheets.count ?? 0 },
                item: { [weak self] index in
                    guard let self else { return .null }
                    return styleSheet(for: authorSheets(for: node).snapshot(for: node).sheets[index].node)
                }
            )
            associated[object] = list
            return list
        }
        let get: (JSValue) throws -> JSValue = { [weak self] receiver in
            guard let self else { return .undefined }
            let (object, node) = try root(receiver)
            if let list = adopted[object] { return list }
            let list = try context.makeObservableArray(
                set: { [weak self] index, value in
                    guard let self else { return }
                    guard let sheet = try SheetBinding.from(value).constructed, node.nodeDocument === document
                    else {
                        throw JSHostException(
                            "NotAllowedError",
                            "Expected a sheet constructed in this document"
                        )
                    }
                    authorSheets.adopt(sheet, at: index, in: node)
                    needsLayout = true
                },
                truncate: { [weak self] count in
                    self?.authorSheets.truncate(to: count, in: node)
                    self?.needsLayout = true
                }
            )
            adopted[object] = list
            return list
        }
        prototype.accessor(
            "adoptedStyleSheets",
            get: get,
            set: { [weak self] receiver, value in
                guard let self else { return }
                let list = try get(receiver)
                guard case .object = value else { throw JSError.type("Expected a sequence of sheets") }
                let values = try context.iterate(value)
                for value in values { _ = try SheetBinding.from(value) }
                try context.replaceObservableArray(list, with: values)
            }
        )
    }

    func installStyleSheet(on object: JSObject, node: Node) {
        object.defineAccessor(
            "sheet",
            getter: { [weak self, weak node] in
                guard let self, let node else {
                    return .null
                }
                return styleSheet(for: node)
            }
        )
    }

    private func styleSheet(for node: Node) -> JSValue {
        let identifier = ObjectIdentifier(node)
        let root = node.root(composed: false)
        guard root.tag == "#document" || root.shadowOptions != nil,
            let sheet = authorSheets(for: root).snapshot(for: root).sheet(for: node)
        else { return .null }
        let source = sheet.source
        let href = sheet.href?.absoluteString
        if let cached = styleSheetObjects[identifier], cached.source == source, cached.href == href,
            cached.originClean == sheet.originClean
        {
            return .object(cached.object)
        }

        let object = context.makeHostObject(prototype: sheetPrototype)
        styleSheetObjects[identifier] = (source, href, sheet.originClean, object)
        let css = node.tag == "style" ? authorSheets(for: node).styleText(source) : source
        let use = SheetUse(sheet.graph ?? StyleSheetGraph(css: css), css: css)
        install(use, on: object, href: href, originClean: sheet.originClean) {
            [weak self, weak node, weak object] in
            guard let self, let node, let object, styleSheetObjects[identifier]?.object === object
            else { return }
            let sheets = authorSheets(for: node)
            guard sheets.snapshot(for: node.root(composed: false)).sheet(for: node)?.source == source
            else { return }
            sheets.replaceRules(in: node, source: source, with: use.css, imports: use.imports)
            invalidateLayout(rendering: node)
        }
        object.defineAccessor(
            "ownerNode",
            getter: { [weak self, weak node] in
                self?.wrap(node) ?? .null
            }
        )
        for name in ["ownerRule", "parentStyleSheet"] { object.defineAccessor(name) { .null } }
        return .object(object)
    }

    /// Exposes the rules of a loaded sheet, or errors if the document must not read them.
    private func install(
        _ use: SheetUse,
        on object: JSObject,
        href: String?,
        originClean: Bool,
        apply: @escaping () -> Void
    ) {
        object.hostState = SheetBinding()
        if originClean {
            let rules = StyleSheet.cssRules(in: use.css, viewportWidth: viewportWidth)
            installRules(rules, on: object, use: use) { _ in apply() }
        } else {
            let denied = JSHostException("SecurityError", "CSS rules are not origin-clean")
            for name in ["cssRules", "rules"] {
                object.defineThrowingAccessor(name) { throw denied }
            }
            for name in ["insertRule", "deleteRule"] {
                object.defineHostFunction(name) { _ in throw denied }
            }
        }
        object.defineAccessor("href", getter: { href.map(JSValue.string) ?? .null })
        object.defineAccessor("disabled", getter: { .boolean(false) })
    }

    /// The sheet of an import. A removed rule keeps it, but the two no longer refer to the document.
    private func makeImportedSheet(_ use: SheetUse, binding: RuleBinding, rule: JSObject) -> JSObject? {
        guard let sheet = use.sheet else { return nil }
        let object = context.makeHostObject(prototype: sheetPrototype)
        install(use, on: object, href: sheet.href.absoluteString, originClean: sheet.originClean) {
            [weak binding] in binding?.list?.importChanged()
        }
        object.defineAccessor("ownerNode") { .null }
        object.defineAccessor("ownerRule") { [weak binding, weak rule] in
            guard binding?.list != nil, let rule else { return .null }
            return .object(rule)
        }
        object.defineAccessor("parentStyleSheet") { [weak binding] in
            binding?.list?.sheet.map(JSValue.object) ?? .null
        }
        return object
    }

    @discardableResult
    private func installRules(
        _ rules: [CSSRule],
        on object: JSObject,
        parent: RuleBinding? = nil,
        use: SheetUse? = nil,
        apply: @escaping ([CSSRule]) -> Void
    ) -> RuleListBinding {
        let collection = RuleListBinding(object: object, parent: parent, use: use, apply: apply)
        var imports = (use?.imported() ?? []).makeIterator()
        collection.rules = rules.map { rule in
            makeRule(rule, in: collection, imported: rule.kind == .import ? imports.next() ?? nil : nil)
        }
        let list = makeRuleList(
            count: { collection.rules.count },
            item: { .object(collection.rules[$0].object) }
        )
        object.defineHostFunction("insertRule") { [weak self] arguments in
            guard let self, let first = arguments.first else { throw JSError.type("Missing rule") }
            guard !collection.replacing else {
                throw JSHostException("NotAllowedError", "Replacement pending")
            }
            let index = try arguments.dropFirst().first.map { Int(try context.int32($0)) } ?? 0
            guard (0...collection.rules.count).contains(index) else {
                throw JSHostException("IndexSizeError", "Rule index exceeds the stylesheet length")
            }
            guard
                let rule = StyleSheet.cssRule(
                    first.description,
                    viewportWidth: viewportWidth,
                    nestingDepth: collection.depth
                )
            else {
                throw JSHostException("SyntaxError", "Expected a single CSS rule")
            }
            if rule.kind == .import, parent == nil, collection.use == nil {
                throw JSHostException("SyntaxError", "A constructed stylesheet cannot import another")
            }
            var order = collection.rules.map(\.binding.rule)
            order.insert(rule, at: index)
            guard parent == nil ? CSSRule.canContainImports(order) : rule.kind != .import else {
                throw JSHostException("HierarchyRequestError", "Imports precede all other rules")
            }
            collection.rules.insert(makeRule(rule, in: collection), at: index)
            collection.changed()
            return .number(Double(index))
        }
        object.defineHostFunction("deleteRule") { [weak self] arguments in
            guard let self, let value = arguments.first else { throw JSError.type("Missing index") }
            guard !collection.replacing else {
                throw JSHostException("NotAllowedError", "Replacement pending")
            }
            let index = Int(try context.int32(value))
            guard collection.rules.indices.contains(index) else {
                throw JSHostException("IndexSizeError", "Rule index is outside the stylesheet")
            }
            collection.rules.remove(at: index).binding.list = nil
            collection.changed()
            return .undefined
        }
        object.defineAccessor("cssRules", getter: { list })
        if parent == nil { object.defineAccessor("rules", getter: { list }) }
        return collection
    }

    private func makeRule(_ rule: CSSRule, in list: RuleListBinding, imported: SheetUse? = nil)
        -> (RuleBinding, JSObject)
    {
        let binding = RuleBinding(rule, list: list, imported: imported)
        let object = context.makeHostObject(prototype: ruleInterfaces.prototype(for: rule.kind))
        object.defineAccessor("type", getter: { .number(Double(binding.rule.kind.type)) })
        object.defineAccessor("cssText", getter: { .string(binding.rule.cssText) })
        object.defineAccessor(
            "parentStyleSheet",
            getter: { binding.list?.sheet.map(JSValue.object) ?? .null }
        )
        object.defineAccessor("parentRule") {
            guard let list = binding.list, list.parent != nil, let object = list.object else { return .null }
            return .object(object)
        }
        if rule.kind == .style || rule.kind == .media || rule.kind == .container {
            installRules(rule.children, on: object, parent: binding) {
                binding.rule.children = $0
            }
        }
        if let imported {
            var sheet: JSObject?
            binding.importedSheet = { [weak self, weak binding, weak object] in
                if sheet == nil, let self, let binding, let object {
                    sheet = makeImportedSheet(imported, binding: binding, rule: object)
                }
                return sheet
            }
        }
        if rule.kind == .media || rule.kind == .import {
            ruleInterfaces.installMedia(on: object, in: context, binding: binding)
        }
        if rule.kind == .container {
            object.hostState = binding
        }
        if rule.kind == .keyframes {
            let initial = rule.keyframesRule ?? CSSKeyframesRule(name: "", cssRules: [])
            let kfBinding = KeyframesRuleBinding(
                ruleBinding: binding,
                object: object,
                bridge: self,
                initial: initial
            )
            kfBinding.frames = initial.cssRules.map { makeKeyframeRule($0, in: kfBinding) }
            object.hostState = kfBinding
            object.defineLiveProperties(
                indexed: true,
                keys: { [weak kfBinding] in kfBinding?.frames.indices.map(String.init) ?? [] },
                value: { [weak kfBinding] key in
                    guard let kfBinding, let index = Int(key), String(index) == key,
                        kfBinding.frames.indices.contains(index)
                    else { return nil }
                    return .object(kfBinding.frames[index].object)
                }
            )
        }
        if rule.kind == .style {
            let nested = list.depth > 0
            object.defineAccessor(
                "selectorText",
                getter: { .string(binding.rule.selectorText) },
                setter: { value in
                    let text =
                        nested
                        ? ElementSelector.serializedNested(value.description)
                        : ElementSelector.serialized(value.description)
                    if let text { binding.rule.selectorText = text }
                }
            )
        }
        if let style = rule.style {
            installStyle(
                on: object,
                binding: StyleDeclarationBinding(
                    kind: rule.kind,
                    read: { binding.rule.style ?? style },
                    write: { binding.rule.style = $0 }
                )
            )
        }
        return (binding, object)
    }

    fileprivate func makeKeyframeRule(
        _ rule: CSSKeyframeRule,
        in parent: KeyframesRuleBinding
    ) -> (KeyframeRuleBinding, JSObject) {
        let binding = KeyframeRuleBinding(rule, parent: parent)
        let object = context.makeHostObject(prototype: ruleInterfaces.prototype(for: .keyframe))
        object.hostState = binding
        object.defineAccessor("type", getter: { .number(Double(CSSRule.Kind.keyframe.type)) })
        object.defineAccessor("cssText", getter: { .string(binding.rule.cssText) })
        object.defineAccessor(
            "parentStyleSheet",
            getter: { binding.parent?.ruleBinding.list?.sheet.map(JSValue.object) ?? .null }
        )
        object.defineAccessor("parentRule") {
            binding.parent?.object.map(JSValue.object) ?? .null
        }
        installStyle(
            on: object,
            binding: StyleDeclarationBinding(
                kind: .keyframe,
                read: { binding.rule.style },
                write: { binding.rule.style = $0 }
            )
        )
        return (binding, object)
    }

    fileprivate func makeKeyframesRuleList(
        for binding: KeyframesRuleBinding,
        owner: JSObject
    ) -> JSObject {
        let holder = KeyframesRuleListBinding(owner: owner)
        let listValue = makeRuleList(
            count: { [weak binding] in binding?.frames.count ?? 0 },
            item: { [weak binding] index in
                guard let binding, binding.frames.indices.contains(index) else { return .null }
                return .object(binding.frames[index].object)
            }
        )
        guard case .object(let list) = listValue else {
            return context.makeHostObject(prototype: ruleInterfaces.ruleList)
        }
        list.hostState = holder
        return list
    }

    private func makeRuleList(
        prototype: JSObject? = nil,
        count: @escaping () -> Int,
        item: @escaping (Int) -> JSValue
    ) -> JSValue {
        let list = context.makeHostObject(prototype: prototype ?? ruleInterfaces.ruleList)
        list.defineAccessor("length", getter: { .number(Double(count())) })
        list.defineLiveProperties(
            indexed: true,
            keys: { (0..<count()).map(String.init) },
            value: { key in
                guard let index = Int(key), String(index) == key, (0..<count()).contains(index) else {
                    return nil
                }
                return item(index)
            }
        )
        list.defineHostFunction("item") { [weak self] arguments in
            guard let value = arguments.first else { throw JSError.type("Missing index") }
            guard let self else { return .null }
            let index = Int(try context.int32(value))
            return (0..<count()).contains(index) ? item(index) : .null
        }
        return .object(list)
    }
}

/// CSSOM §2.1: serialize a CSS identifier. Work on UTF-16 code units so
/// surrogate pairs and lone surrogates survive unchanged.
private func serializedCSSIdentifier(_ value: JSString) -> JSString {
    let units = value.utf16
    var output: [UInt16] = []
    output.reserveCapacity(units.count)

    func appendCodePointEscape(_ codePoint: UInt16) {
        output.append(0x5C)
        output.append(contentsOf: String(codePoint, radix: 16).utf16)
        output.append(0x20)
    }

    for (index, unit) in units.enumerated() {
        switch unit {
        case 0:
            output.append(0xFFFD)
        case 1...0x1F, 0x7F:
            appendCodePointEscape(unit)
        default:
            let isDigit = (0x30...0x39).contains(unit)
            if index == 0, isDigit {
                appendCodePointEscape(unit)
            } else if index == 1, units[0] == 0x2D, isDigit {
                appendCodePointEscape(unit)
            } else if index == 0, unit == 0x2D, units.count == 1 {
                output.append(contentsOf: [0x5C, 0x2D])
            } else if isDigit || unit == 0x2D || unit == 0x5F
                || (0x41...0x5A).contains(unit) || (0x61...0x7A).contains(unit) || unit >= 0x80
            {
                output.append(unit)
            } else {
                output.append(contentsOf: [0x5C, unit])
            }
        }
    }
    return JSString(utf16: output)
}
