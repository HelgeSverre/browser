import CSS
import DOM
import JavaScript

struct RuleInterfaces {
    private let rule: JSObject
    private let style: JSObject
    private let declarations: JSObject

    init(_ context: JSContext) {
        rule = context.installHostInterface("CSSRule")
        let group = context.installHostInterface("CSSGroupingRule", inheriting: rule)
        style = context.installHostInterface("CSSStyleRule", inheriting: group)
        declarations = context.installHostInterface("CSSNestedDeclarations", inheriting: rule)
    }

    func prototype(for kind: CSSRule.Kind) -> JSObject {
        switch kind {
        case .style: style
        case .nestedDeclarations: declarations
        default: rule
        }
    }
}

/// A retained rule keeps working after removal, without updating the sheet.
private final class RuleBinding {
    weak var list: RuleListBinding?
    var rule: CSSRule {
        didSet { list?.changed() }
    }

    init(_ rule: CSSRule, list: RuleListBinding) {
        self.rule = rule
        self.list = list
    }
}

/// Sheets and style rules both own a live list. A child edit updates each
/// containing rule before the sheet reserializes the author cascade.
private final class RuleListBinding {
    weak var object: JSObject?
    let parent: RuleBinding?
    let depth: Int
    var rules: [(binding: RuleBinding, object: JSObject)] = []
    let apply: ([CSSRule]) -> Void

    init(object: JSObject, parent: RuleBinding?, apply: @escaping ([CSSRule]) -> Void) {
        self.object = object
        self.parent = parent
        depth = (parent?.list?.depth ?? -1) + 1
        self.apply = apply
    }

    var sheet: JSObject? {
        if let parent { return parent.list?.sheet }
        return object
    }

    func changed() {
        apply(rules.map(\.binding.rule))
    }
}

extension ScriptBridge {
    /// The document collection is live and contains every associated inline or
    /// linked sheet whose load completed successfully.
    func installStyleSheets(on documentObject: JSObject) {
        let css = JSObject()
        css.defineHostFunction("supports") { arguments in
            guard let first = arguments.first else { throw JSError.type("Missing CSS condition") }
            if arguments.count == 1 { return .boolean(StyleSheet.supports(first.description)) }
            return .boolean(StyleSheet.propertyValue(arguments[1].description, for: first.description) != nil)
        }
        window["CSS"] = .object(css)

        let list = makeRuleList(
            count: { [weak self] in self?.authorSheets.current.sheets.count ?? 0 },
            item: { [weak self] index in
                guard let self else { return .null }
                return styleSheet(for: authorSheets.current.sheets[index].node)
            }
        )
        documentObject.defineAccessor("styleSheets", getter: { list })
    }

    func installStyleSheet(on object: JSObject, node: Node) {
        object.defineAccessor(
            "sheet",
            getter: { [weak self, weak node] in
                guard let self, let node, authorSheets.current.sheet(for: node) != nil else {
                    return .null
                }
                return styleSheet(for: node)
            }
        )
    }

    private func styleSheet(for node: Node) -> JSValue {
        let identifier = ObjectIdentifier(node)
        guard let sheet = authorSheets.current.sheet(for: node) else { return .null }
        let source = sheet.source
        let href = sheet.href?.absoluteString
        if let cached = styleSheetObjects[identifier], cached.source == source, cached.href == href,
            cached.originClean == sheet.originClean
        {
            return .object(cached.object)
        }

        let object = JSObject()
        styleSheetObjects[identifier] = (source, href, sheet.originClean, object)
        let rules = StyleSheet.cssRules(in: source, viewportWidth: viewportWidth)
        installRules(rules, on: object, originClean: sheet.originClean) {
            [weak self, weak node, weak object] rules in
            guard let self, let node, let object, styleSheetObjects[identifier]?.object === object,
                authorSheets.current.sheet(for: node)?.source == source
            else { return }
            let text = rules.map(\.cssText).joined(separator: "\n")
            authorSheets.replaceRules(in: node, source: source, with: text)
            needsLayout = true
        }
        object.defineAccessor(
            "ownerNode",
            getter: { [weak self, weak node] in
                self?.wrap(node) ?? .null
            }
        )
        object.defineAccessor("href", getter: { href.map(JSValue.string) ?? .null })
        object.defineAccessor("disabled", getter: { .boolean(false) })
        return .object(object)
    }

    private func installRules(
        _ rules: [CSSRule],
        on object: JSObject,
        parent: RuleBinding? = nil,
        originClean: Bool,
        apply: @escaping ([CSSRule]) -> Void
    ) {
        guard originClean else {
            object.defineThrowingAccessor("cssRules") {
                throw JSHostException("SecurityError", "CSS rules are not origin-clean")
            }
            if parent == nil {
                object.defineThrowingAccessor("rules") {
                    throw JSHostException("SecurityError", "CSS rules are not origin-clean")
                }
            }
            for name in ["insertRule", "deleteRule"] {
                object.defineHostFunction(name) { _ in
                    throw JSHostException("SecurityError", "CSS rules are not origin-clean")
                }
            }
            return
        }
        let collection = RuleListBinding(object: object, parent: parent, apply: apply)
        collection.rules = rules.map { makeRule($0, in: collection) }
        let list = makeRuleList(
            count: { collection.rules.count },
            item: { .object(collection.rules[$0].object) }
        )
        object.defineHostFunction("insertRule") { [weak self] arguments in
            guard let self, let first = arguments.first else { throw JSError.type("Missing rule") }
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
            collection.rules.insert(makeRule(rule, in: collection), at: index)
            collection.changed()
            return .number(Double(index))
        }
        object.defineHostFunction("deleteRule") { [weak self] arguments in
            guard let self, let value = arguments.first else { throw JSError.type("Missing index") }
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
    }

    private func makeRule(_ rule: CSSRule, in list: RuleListBinding) -> (RuleBinding, JSObject) {
        let binding = RuleBinding(rule, list: list)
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
        if rule.kind == .style {
            installRules(rule.children, on: object, parent: binding, originClean: true) {
                binding.rule.children = $0
            }
            let nested = list.parent != nil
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

    private func makeRuleList(count: @escaping () -> Int, item: @escaping (Int) -> JSValue) -> JSValue {
        let list = JSObject()
        list.defineAccessor("length", getter: { .number(Double(count())) })
        list.defineLiveProperties(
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
