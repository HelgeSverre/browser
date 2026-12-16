import CSS
import DOM
import JavaScript

/// The rule survives removal when a script keeps a reference to it. Only
/// attached rules propagate edits to the document's author cascade.
private final class RuleBinding {
    weak var sheet: SheetBinding?
    var rule: CSSRule {
        didSet { sheet?.changed() }
    }

    init(_ rule: CSSRule, sheet: SheetBinding) {
        self.rule = rule
        self.sheet = sheet
    }
}

private final class SheetBinding {
    weak var object: JSObject?
    var rules: [(binding: RuleBinding, object: JSObject)] = []
    let apply: (String) -> Void

    init(object: JSObject, apply: @escaping (String) -> Void) {
        self.object = object
        self.apply = apply
    }

    func changed() {
        apply(rules.map { $0.binding.rule.cssText }.joined(separator: "\n"))
    }
}

extension ScriptBridge {
    /// Only inline sheets are exposed until the origin of linked sheets is tracked.
    func installStyleSheets(on documentObject: JSObject) {
        let css = JSObject()
        css.defineHostFunction("supports") { arguments in
            guard let first = arguments.first else { throw JSError.type("Missing CSS condition") }
            if arguments.count == 1 { return .boolean(StyleSheet.supports(first.description)) }
            return .boolean(StyleSheet.propertyValue(arguments[1].description, for: first.description) != nil)
        }
        window["CSS"] = .object(css)

        let list = makeRuleList(
            count: { [weak self] in self?.authorSheets.current.inline.count ?? 0 },
            item: { [weak self] index in
                guard let self else { return .null }
                return styleSheet(for: authorSheets.current.inline[index])
            }
        )
        documentObject.defineAccessor("styleSheets", getter: { list })
    }

    func installStyleSheet(on object: JSObject, node: Node) {
        object.defineAccessor(
            "sheet",
            getter: { [weak self, weak node] in
                guard let self, let node, authorSheets.current.inline.contains(where: { $0 === node }) else {
                    return .null
                }
                return styleSheet(for: node)
            }
        )
    }

    private func styleSheet(for node: Node) -> JSValue {
        let identifier = ObjectIdentifier(node)
        let source = node.textContent
        if let cached = styleSheetObjects[identifier], cached.source == source {
            return .object(cached.object)
        }

        let object = JSObject()
        styleSheetObjects[identifier] = (source, object)
        let sheet = SheetBinding(object: object) { [weak self, weak node, weak object] text in
            guard let self, let node, let object, styleSheetObjects[identifier]?.object === object,
                node.textContent == source
            else { return }
            authorSheets.replaceRules(in: node, source: source, with: text)
            needsLayout = true
        }
        sheet.rules = StyleSheet.cssRules(in: source, viewportWidth: viewportWidth).map {
            makeRule($0, in: sheet)
        }
        let list = makeRuleList(count: { sheet.rules.count }, item: { .object(sheet.rules[$0].object) })
        object.defineHostFunction("insertRule") { [weak self] arguments in
            guard let self, let first = arguments.first else { throw JSError.type("Missing rule") }
            let index = try arguments.dropFirst().first.map { Int(try context.int32($0)) } ?? 0
            guard (0...sheet.rules.count).contains(index) else {
                throw JSHostException("IndexSizeError", "Rule index exceeds the stylesheet length")
            }
            guard let rule = StyleSheet.cssRule(first.description, viewportWidth: viewportWidth) else {
                throw JSHostException("SyntaxError", "Expected a single CSS rule")
            }
            sheet.rules.insert(makeRule(rule, in: sheet), at: index)
            sheet.changed()
            return .number(Double(index))
        }
        object.defineHostFunction("deleteRule") { [weak self] arguments in
            guard let self, let value = arguments.first else { throw JSError.type("Missing index") }
            let index = Int(try context.int32(value))
            guard sheet.rules.indices.contains(index) else {
                throw JSHostException("IndexSizeError", "Rule index is outside the stylesheet")
            }
            sheet.rules.remove(at: index).binding.sheet = nil
            sheet.changed()
            return .undefined
        }
        object.defineAccessor("cssRules", getter: { list })
        object.defineAccessor("rules", getter: { list })
        object.defineAccessor(
            "ownerNode",
            getter: { [weak self, weak node] in
                self?.wrap(node) ?? .null
            }
        )
        object.defineAccessor("href", getter: { .null })
        object.defineAccessor("disabled", getter: { .boolean(false) })
        return .object(object)
    }

    private func makeRule(_ rule: CSSRule, in sheet: SheetBinding) -> (RuleBinding, JSObject) {
        let binding = RuleBinding(rule, sheet: sheet)
        let object = JSObject()
        object.defineAccessor("type", getter: { .number(Double(binding.rule.kind.rawValue)) })
        object.defineAccessor("cssText", getter: { .string(binding.rule.cssText) })
        object.defineAccessor(
            "parentStyleSheet",
            getter: { binding.sheet?.object.map(JSValue.object) ?? .null }
        )
        if rule.kind == .style {
            object.defineAccessor(
                "selectorText",
                getter: { .string(binding.rule.selectorText) },
                setter: { value in
                    guard let text = ElementSelector.serialized(value.description) else { return }
                    binding.rule.selectorText = text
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
