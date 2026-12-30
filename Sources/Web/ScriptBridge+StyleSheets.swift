import CSS
import DOM
import Foundation
import JavaScript

struct RuleInterfaces {
    private let rule: JSObject
    private let group: JSObject
    private let condition: JSObject
    private let style: JSObject
    private let importRule: JSObject
    private let declarations: JSObject
    private let media: JSObject
    private let container: JSObject
    private let mediaList: JSObject
    private let keyframes: JSObject
    private let keyframe: JSObject
    private let fontFace: JSObject
    private let fontFeatureValues: JSObject
    private let fontFeatureValuesMap: JSObject
    private let counterStyle: JSObject
    private let page: JSObject
    private let margin: JSObject
    private let supports: JSObject
    private let layerBlock: JSObject
    private let layerStatement: JSObject
    private let property: JSObject
    private let scope: JSObject
    private let startingStyle: JSObject
    private let positionTry: JSObject
    private let namespace: JSObject
    let fontFaceDescriptors: JSObject
    let positionTryDescriptors: JSObject
    let ruleList: JSObject
    let styleSheetList: JSObject
    private let mediaSlot = JSHostSlot("media")

    init(_ bridge: ScriptBridge) {
        let context = bridge.context
        let rule = context.makeLazyHostInterface("CSSRule") { interface in
            interface.defineConstants([
                ("STYLE_RULE", .number(1)),
                ("IMPORT_RULE", .number(3)),
                ("MEDIA_RULE", .number(4)),
                ("FONT_FACE_RULE", .number(5)),
                ("PAGE_RULE", .number(6)),
                ("KEYFRAMES_RULE", .number(7)),
                ("KEYFRAME_RULE", .number(8)),
                ("MARGIN_RULE", .number(9)),
                ("NAMESPACE_RULE", .number(10)),
                ("SUPPORTS_RULE", .number(12)),
            ])
            interface.getter("type") { .number(Double(try ruleState($0).kind.type)) }
            // CSSOM §6.4.2: assignment to cssText has no effect.
            interface.accessor("cssText", get: { .string(try ruleState($0).cssText) }, set: { _, _ in })
            interface.getter("parentStyleSheet") {
                try ruleState($0).parentSheet.map(JSValue.object) ?? .null
            }
            interface.getter("parentRule") { try ruleState($0).parentRule.map(JSValue.object) ?? .null }
        }
        self.rule = rule
        func declarationRule(_ name: String, kind: CSSRule.Kind) -> JSObject {
            context.makeLazyHostInterface(name, inheriting: rule) { interface in
                bridge.installStyle(on: interface) { try RuleBinding.from($0, kind: kind).declarations }
            }
        }
        let group = context.makeLazyHostInterface("CSSGroupingRule", inheriting: rule) { interface in
            bridge.installRuleListMembers(on: interface) { _ = try RuleBinding.from($0) }
        }
        style = context.makeLazyHostInterface("CSSStyleRule", inheriting: group) { interface in
            interface.accessor(
                "selectorText",
                get: { .string(try RuleBinding.from($0, kind: .style).rule.selectorText) },
                set: { [weak context] receiver, value in
                    let binding = try RuleBinding.from(receiver, kind: .style)
                    guard let source = try context?.string(value) else { return }
                    let text =
                        binding.isNested
                        ? ElementSelector.serializedNested(source) : ElementSelector.serialized(source)
                    if let text { binding.rule.selectorText = text }
                }
            )
            bridge.installStyle(on: interface) { try RuleBinding.from($0, kind: .style).declarations }
            bridge.installStylePropertyMap("styleMap", on: interface) {
                try RuleBinding.from($0, kind: .style).declarations
            }
        }
        declarations = declarationRule("CSSNestedDeclarations", kind: .nestedDeclarations)
        fontFaceDescriptors = bridge.installFontFaceDescriptors()
        fontFace = declarationRule("CSSFontFaceRule", kind: .fontFace)
        fontFeatureValuesMap = Self.installFontFeatureValuesMap(in: context)
        fontFeatureValues = Self.installFontFeatureValuesRule(
            in: context,
            rule: rule,
            mapPrototype: fontFeatureValuesMap
        )
        counterStyle = Self.installCounterStyleRule(in: context, rule: rule)
        page = context.makeLazyHostInterface("CSSPageRule", inheriting: group) { interface in
            interface.accessor(
                "selectorText",
                get: { .string(try RuleBinding.from($0, kind: .page).rule.selectorText) },
                set: { [weak context] receiver, value in
                    let binding = try RuleBinding.from(receiver, kind: .page)
                    guard let source = try context?.string(value),
                        let text = CSSRule.parsePageSelectors(source)
                    else { return }
                    binding.rule.selectorText = text
                }
            )
            bridge.installStyle(on: interface) { try RuleBinding.from($0, kind: .page).declarations }
        }
        margin = context.makeLazyHostInterface("CSSMarginRule", inheriting: rule) { interface in
            interface.getter("name") {
                .string(try RuleBinding.from($0, kind: .margin).rule.selectorText)
            }
            bridge.installStyle(on: interface) { try RuleBinding.from($0, kind: .margin).declarations }
        }
        layerBlock = context.makeLazyHostInterface("CSSLayerBlockRule", inheriting: group) { interface in
            interface.getter("name") {
                .string(try RuleBinding.from($0, kind: .layerBlock).rule.selectorText)
            }
        }
        scope = context.makeLazyHostInterface("CSSScopeRule", inheriting: group) { interface in
            interface.getter("start") {
                try RuleBinding.from($0, kind: .scope).rule.scopeStart.map(JSValue.string) ?? .null
            }
            interface.getter("end") {
                try RuleBinding.from($0, kind: .scope).rule.scopeEnd.map(JSValue.string) ?? .null
            }
        }
        startingStyle = context.makeLazyHostInterface("CSSStartingStyleRule", inheriting: group) { _ in }
        positionTryDescriptors = bridge.installPositionTryDescriptors()
        positionTry = context.makeLazyHostInterface("CSSPositionTryRule", inheriting: rule) { interface in
            interface.getter("name") {
                .string(try RuleBinding.from($0, kind: .positionTry).rule.selectorText)
            }
            bridge.installStyle(on: interface) { try RuleBinding.from($0, kind: .positionTry).declarations }
        }
        namespace = Self.installNamespaceRule(in: context, rule: rule)
        layerStatement = Self.installLayerStatementRule(in: context, rule: rule)
        property = Self.installPropertyRule(in: context, rule: rule)
        mediaList = Self.installMediaList(in: context)
        let condition = context.makeLazyHostInterface("CSSConditionRule", inheriting: group) { interface in
            interface.getter("conditionText") { receiver in
                let binding = try RuleBinding.from(receiver)
                switch binding.kind {
                case .media, .container, .supports: return .string(binding.rule.conditionText)
                default: throw JSError.type("Expected a CSSConditionRule")
                }
            }
        }
        supports = context.makeLazyHostInterface("CSSSupportsRule", inheriting: condition) { interface in
            interface.getter("matches") {
                let condition = try RuleBinding.from($0, kind: .supports).rule.conditionText
                return .boolean(StyleSheet.supportsCondition(condition) == true)
            }
        }
        media = Self.installMediaRule(in: context, condition: condition, slot: mediaSlot)
        importRule = Self.installImportRule(in: context, rule: rule, slot: mediaSlot)
        container = Self.installContainerRule(in: context, condition: condition)
        keyframe = Self.installKeyframeRule(in: bridge, rule: rule)
        keyframes = Self.installKeyframesRule(in: context, rule: rule)
        self.group = group
        self.condition = condition
        ruleList = Self.installList("CSSRuleList", in: context)
        styleSheetList = Self.installList("StyleSheetList", in: context)
    }

    func prototype(named name: String) -> JSObject? {
        switch name {
        case "CSSRule": rule
        case "CSSGroupingRule": group
        case "CSSStyleRule": style
        case "CSSNestedDeclarations": declarations
        case "CSSFontFaceDescriptors": fontFaceDescriptors
        case "CSSFontFaceRule": fontFace
        case "CSSFontFeatureValuesMap": fontFeatureValuesMap
        case "CSSFontFeatureValuesRule": fontFeatureValues
        case "CSSCounterStyleRule": counterStyle
        case "CSSPageRule": page
        case "CSSMarginRule": margin
        case "CSSLayerBlockRule": layerBlock
        case "CSSScopeRule": scope
        case "CSSStartingStyleRule": startingStyle
        case "CSSPositionTryDescriptors": positionTryDescriptors
        case "CSSPositionTryRule": positionTry
        case "CSSNamespaceRule": namespace
        case "CSSLayerStatementRule": layerStatement
        case "CSSPropertyRule": property
        case "MediaList": mediaList
        case "CSSConditionRule": condition
        case "CSSSupportsRule": supports
        case "CSSMediaRule": media
        case "CSSImportRule": importRule
        case "CSSContainerRule": container
        case "CSSKeyframeRule": keyframe
        case "CSSKeyframesRule": keyframes
        case "CSSRuleList": ruleList
        case "StyleSheetList": styleSheetList
        default: nil
        }
    }

    /// CSS Namespaces 3 / CSSOM §6.4.8.
    private static func installNamespaceRule(in context: JSContext, rule: JSObject) -> JSObject {
        func value(_ receiver: JSValue) throws -> CSSNamespaceRuleValue {
            guard let rule = try RuleBinding.from(receiver, kind: .namespace).rule.namespaceRule else {
                throw JSError.type("Expected a CSSNamespaceRule")
            }
            return rule
        }
        return context.makeLazyHostInterface("CSSNamespaceRule", inheriting: rule) { interface in
            interface.getter("namespaceURI") { .string(try value($0).namespaceURI) }
            interface.getter("prefix") { .string(try value($0).prefix) }
        }
    }

    /// CSS Cascade 5 §7.2.
    private static func installLayerStatementRule(in context: JSContext, rule: JSObject) -> JSObject {
        let names = JSHostSlot("nameList")
        let freeze = context.objectFreeze()
        return context.makeLazyHostInterface("CSSLayerStatementRule", inheriting: rule) { interface in
            interface.getter("nameList") { [weak context] receiver in
                let binding = try RuleBinding.from(receiver, kind: .layerStatement)
                guard let context, case .object(let object) = receiver else { return .undefined }
                if let list = names[object] { return list }
                let list = try context.invoke(
                    freeze.get(),
                    arguments: [context.makeArray(binding.rule.layerNames.map(JSValue.string))]
                )
                names[object] = list
                return list
            }
        }
    }

    /// CSS Fonts 4 §6.9.
    private static func installFontFeatureValuesMap(in context: JSContext) -> JSObject {
        func mapState(_ receiver: JSValue) throws -> FontFeatureValuesMapState {
            guard case .object(let object) = receiver,
                let state = object.hostState as? FontFeatureValuesMapState
            else { throw JSError.type("Expected a CSSFontFeatureValuesMap") }
            return state
        }
        func parseUnsignedLong(_ value: JSValue, in context: JSContext) throws -> UInt32 {
            let number = try context.number(value)
            if number.isNaN || number.isInfinite || number.rounded(.towardZero) != number {
                throw JSError.type("Font feature values must be integers")
            }
            guard number >= 0 else {
                throw JSHostException(
                    "InvalidAccessError",
                    "Font feature values must be non-negative integers"
                )
            }
            guard number <= Double(UInt32.max) else {
                throw JSHostException(
                    "InvalidAccessError",
                    "Font feature value exceeds unsigned long range"
                )
            }
            return UInt32(number)
        }
        func arrayValue(_ values: [UInt32], in context: JSContext) -> JSValue? {
            try? context.makeArray(values.map { .number(Double($0)) })
        }
        return context.makeLazyHostInterface("CSSFontFeatureValuesMap") { interface in
            interface.getter("size") { receiver in
                let state = try mapState(receiver)
                let count = state.binding.rule.fontFeatureValuesRule?.entries(in: state.block).count ?? 0
                return .number(Double(count))
            }
            interface.method("get", length: 1) { [weak context] receiver, arguments in
                guard let context else { return .undefined }
                let state = try mapState(receiver)
                guard let first = arguments.first else {
                    throw JSError.type("Missing feature value name")
                }
                let name = try context.string(first)
                guard
                    let values = state.binding.rule.fontFeatureValuesRule?.values(for: name, in: state.block)
                else { return .undefined }
                return try context.makeArray(values.map { .number(Double($0)) })
            }
            interface.method("has", length: 1) { [weak context] receiver, arguments in
                guard let context else { return .undefined }
                let state = try mapState(receiver)
                guard let first = arguments.first else {
                    throw JSError.type("Missing feature value name")
                }
                let name = try context.string(first)
                return .boolean(
                    state.binding.rule.fontFeatureValuesRule?.contains(name, in: state.block) ?? false
                )
            }
            interface.method("set", length: 2) { [weak context] receiver, arguments in
                guard let context else { return .undefined }
                let state = try mapState(receiver)
                guard arguments.count >= 2 else {
                    throw JSError.type("Expected feature value name and value(s)")
                }
                let name = try context.string(arguments[0])
                let valuesArg = arguments[1]
                var values: [UInt32] = []
                if case .object = valuesArg {
                    let iterable = try context.forEachIterable(valuesArg) { item in
                        values.append(try parseUnsignedLong(item, in: context))
                    }
                    if !iterable {
                        values.append(try parseUnsignedLong(valuesArg, in: context))
                    }
                } else {
                    values.append(try parseUnsignedLong(valuesArg, in: context))
                }
                guard !values.isEmpty else {
                    throw JSHostException(
                        "InvalidAccessError",
                        "Expected at least 1 value for \(state.block.atKeyword)"
                    )
                }
                if let max = state.block.maxValueCount, values.count > max {
                    throw JSHostException(
                        "InvalidAccessError",
                        "Expected at most \(max) value(s) for \(state.block.atKeyword)"
                    )
                }
                state.binding.rule.fontFeatureValuesRule?.set(name, values: values, in: state.block)
                return .undefined
            }
            interface.method("delete", length: 1) { [weak context] receiver, arguments in
                guard let context else { return .undefined }
                let state = try mapState(receiver)
                guard let first = arguments.first else {
                    throw JSError.type("Missing feature value name")
                }
                let name = try context.string(first)
                guard state.binding.rule.fontFeatureValuesRule?.contains(name, in: state.block) == true else {
                    return .boolean(false)
                }
                return .boolean(
                    state.binding.rule.fontFeatureValuesRule?.delete(name, from: state.block) ?? false
                )
            }
            interface.method("clear", length: 0) { receiver, _ in
                let state = try mapState(receiver)
                guard state.binding.rule.fontFeatureValuesRule?.entries(in: state.block).isEmpty == false
                else { return .undefined }
                state.binding.rule.fontFeatureValuesRule?.clear(state.block)
                return .undefined
            }
            context.installPairIteration(
                "CSSFontFeatureValuesMap",
                on: interface,
                require: mapState,
                snapshot: { state in
                    state.binding.rule.fontFeatureValuesRule?.entries(in: state.block) ?? []
                }
            ) { [weak context] _, entries, index in
                guard let context, entries.indices.contains(index) else { return nil }
                let entry = entries[index]
                guard let array = arrayValue(entry.values, in: context) else { return nil }
                return (entry.name, array)
            }
        }
    }

    /// CSS Fonts 4 §6.9.
    private static func installFontFeatureValuesRule(
        in context: JSContext,
        rule: JSObject,
        mapPrototype: JSObject
    ) -> JSObject {
        let slots = Dictionary(
            uniqueKeysWithValues: CSSFontFeatureValueBlock.allCases.map {
                ($0, JSHostSlot("fontFeatureValues.\($0.propertyName)"))
            }
        )
        return context.makeLazyHostInterface("CSSFontFeatureValuesRule", inheriting: rule) { interface in
            interface.accessor(
                "fontFamily",
                get: { receiver in
                    let binding = try RuleBinding.from(receiver, kind: .fontFeatureValues)
                    return .string(binding.rule.fontFeatureValuesRule?.fontFamily ?? "")
                },
                set: { [weak context] receiver, value in
                    guard let context else { return }
                    let binding = try RuleBinding.from(receiver, kind: .fontFeatureValues)
                    let source = try context.string(value)
                    guard let family = CSSFontFeatureValuesRuleValue.parseFamilyList(source) else { return }
                    binding.rule.fontFeatureValuesRule?.fontFamily = family
                }
            )
            for block in CSSFontFeatureValueBlock.allCases {
                interface.getter(block.propertyName) { [weak context] receiver in
                    let binding = try RuleBinding.from(receiver, kind: .fontFeatureValues)
                    guard let context, case .object(let object) = receiver, let slot = slots[block] else {
                        return .undefined
                    }
                    if let existing = slot[object] { return existing }
                    let map = context.makeHostObject(prototype: mapPrototype)
                    map.hostState = FontFeatureValuesMapState(binding: binding, block: block)
                    let value = JSValue.object(map)
                    slot[object] = value
                    return value
                }
            }
        }
    }

    /// CSS Counter Styles 3 §5.1.
    private static func installCounterStyleRule(in context: JSContext, rule: JSObject) -> JSObject {
        context.makeLazyHostInterface("CSSCounterStyleRule", inheriting: rule) { interface in
            for descriptor in CSSCounterStyleRuleValue.Descriptor.allCases {
                interface.accessor(
                    descriptor.rawValue,
                    get: { receiver in
                        let binding = try RuleBinding.from(receiver, kind: .counterStyle)
                        guard let value = binding.rule.counterStyleRule else {
                            throw JSError.type("Expected a CSSCounterStyleRule")
                        }
                        return .string(value[descriptor])
                    },
                    set: { [weak context] receiver, newValue in
                        let binding = try RuleBinding.from(receiver, kind: .counterStyle)
                        guard let text = try context?.string(newValue) else { return }
                        binding.rule.counterStyleRule?.set(descriptor, to: text)
                    }
                )
            }
        }
    }

    /// CSS Properties and Values 1 §6.1.
    private static func installPropertyRule(in context: JSContext, rule: JSObject) -> JSObject {
        func definition(_ receiver: JSValue) throws -> CSSPropertyRuleValue {
            guard let value = try RuleBinding.from(receiver, kind: .property).rule.propertyRule else {
                throw JSError.type("Expected a CSSPropertyRule")
            }
            return value
        }
        return context.makeLazyHostInterface("CSSPropertyRule", inheriting: rule) { interface in
            interface.getter("name") { .string(try definition($0).name) }
            interface.getter("syntax") { .string(try definition($0).syntax) }
            interface.getter("inherits") { .boolean(try definition($0).inherits) }
            interface.getter("initialValue") {
                try definition($0).initialValue.map(JSValue.string) ?? .null
            }
        }
    }

    private static func installList(_ name: String, in context: JSContext) -> JSObject {
        context.makeLazyHostInterface(name) { interface in
            interface.getter("length") { .number(Double(try ObjectList.from($0).count())) }
            interface.method("item", length: 1) { [weak context] receiver, arguments in
                let list = try ObjectList.from(receiver)
                guard let value = arguments.first else { throw JSError.type("Missing index") }
                guard let context else { return .null }
                let index = Int(try context.int32(value))
                return (0..<list.count()).contains(index) ? list.item(index) : .null
            }
            context.installArrayLikeIterator(on: interface.prototype)
        }
    }

    private static func installKeyframeRule(in bridge: ScriptBridge, rule: JSObject) -> JSObject {
        let context = bridge.context
        return context.makeLazyHostInterface("CSSKeyframeRule", inheriting: rule) { interface in
            bridge.installStyle(on: interface) { receiver in
                let binding = try KeyframeRuleBinding.from(receiver)
                return StyleDeclarationBinding(
                    kind: .keyframe,
                    read: { binding.rule.style },
                    write: { binding.rule.style = $0 }
                )
            }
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
        context.makeLazyHostInterface("CSSKeyframesRule", inheriting: rule) { interface in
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
        context.makeLazyHostInterface("MediaList") { interface in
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
        context.makeLazyHostInterface("CSSMediaRule", inheriting: condition) { interface in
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
        return context.makeLazyHostInterface("CSSImportRule", inheriting: rule) { interface in
            installMediaAccessor(on: interface, in: context, kind: .import, slot: slot)
            interface.getter("href") { .string(try binding($0).1.url) }
            interface.getter("layerName") { try binding($0).1.layer.map(JSValue.string) ?? .null }
            interface.getter("supportsText") { try binding($0).1.supportsText.map(JSValue.string) ?? .null }
            interface.getter("styleSheet") { try binding($0).0.importedSheet?().map(JSValue.object) ?? .null }
        }
    }

    private static func installContainerRule(in context: JSContext, condition: JSObject) -> JSObject {
        context.makeLazyHostInterface("CSSContainerRule", inheriting: condition) { interface in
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
        let list = context.makeHostObject(prototype: mediaList)
        list.hostState = MediaListState(binding)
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
        case .fontFace: fontFace
        case .fontFeatureValues: fontFeatureValues
        case .counterStyle: counterStyle
        case .page: page
        case .margin: margin
        case .supports: supports
        case .layerBlock: layerBlock
        case .layerStatement: layerStatement
        case .property: property
        case .scope: scope
        case .startingStyle: startingStyle
        case .positionTry: positionTry
        case .namespace: namespace
        }
    }
}

/// What every rule object answers, whichever binding holds its state.
private protocol RuleState: AnyObject {
    var kind: CSSRule.Kind { get }
    var cssText: String { get }
    var parentSheet: JSObject? { get }
    var parentRule: JSObject? { get }
}

private func ruleState(_ receiver: JSValue) throws -> any RuleState {
    guard case .object(let object) = receiver, let state = object.hostState as? any RuleState else {
        throw JSError.type("Expected a CSSRule")
    }
    return state
}

private final class MediaListState {
    let binding: RuleBinding

    init(_ binding: RuleBinding) {
        self.binding = binding
    }
}

private final class FontFeatureValuesMapState {
    let binding: RuleBinding
    let block: CSSFontFeatureValueBlock

    init(binding: RuleBinding, block: CSSFontFeatureValueBlock) {
        self.binding = binding
        self.block = block
    }
}

/// A live list of rules or sheets.
private final class ObjectList: JSReferenceHolder {
    let count: () -> Int
    let item: (Int) -> JSValue
    /// The rules that `insertRule` and `deleteRule` change through this list.
    let rules: RuleListBinding?
    private var owner: JSObject?

    init(
        owner: JSObject? = nil,
        rules: RuleListBinding? = nil,
        count: @escaping () -> Int,
        item: @escaping (Int) -> JSValue
    ) {
        self.owner = owner
        self.rules = rules
        self.count = count
        self.item = item
    }

    static func from(_ receiver: JSValue) throws -> ObjectList {
        guard case .object(let object) = receiver, let list = object.hostState as? ObjectList else {
            throw JSError.type("Expected a list of rules or sheets")
        }
        return list
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        graph.visit(owner.map(JSValue.object))
    }

    func releaseReferences() {
        owner = nil
    }
}

private final class KeyframeRuleBinding: RuleState {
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

    var kind: CSSRule.Kind { .keyframe }
    var cssText: String { rule.cssText }
    var parentSheet: JSObject? { parent?.parentSheet }
    var parentRule: JSObject? { parent?.object }
}

private final class KeyframesRuleBinding: JSReferenceHolder, RuleState {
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

    var kind: CSSRule.Kind { ruleBinding.kind }
    var cssText: String { ruleBinding.cssText }
    var parentSheet: JSObject? { ruleBinding.parentSheet }
    var parentRule: JSObject? { ruleBinding.parentRule }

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
private final class RuleBinding: RuleState {
    weak var list: RuleListBinding?
    var rule: CSSRule {
        didSet { list?.changed() }
    }
    /// Whether the rule was created inside a style rule, which allows relative selectors.
    let isNested: Bool
    /// The loaded sheet of an import.
    let imported: SheetUse?
    /// Returns the object for the imported sheet, which exists from its first use.
    var importedSheet: (() -> JSObject?)?

    init(_ rule: CSSRule, list: RuleListBinding, imported: SheetUse? = nil) {
        self.rule = rule
        self.list = list
        self.imported = imported
        isNested = list.depth > 0
    }

    static func mediaList(_ receiver: JSValue) throws -> RuleBinding {
        guard case .object(let object) = receiver, let state = object.hostState as? MediaListState else {
            throw JSError.type("Expected a MediaList")
        }
        return state.binding
    }

    static func from(_ receiver: JSValue, kind: CSSRule.Kind? = nil) throws -> RuleBinding {
        guard case .object(let object) = receiver, let binding = object.hostState as? RuleBinding,
            kind == nil || binding.kind == kind
        else { throw JSError.type("Expected another kind of CSS rule") }
        return binding
    }

    var kind: CSSRule.Kind { rule.kind }
    var cssText: String { rule.cssText }
    var parentSheet: JSObject? { list?.sheet }
    var parentRule: JSObject? { list?.parent == nil ? nil : list?.object }

    var declarations: StyleDeclarationBinding {
        StyleDeclarationBinding(
            kind: rule.kind,
            read: { self.rule.style ?? StyleSheet.inlineStyle("") },
            write: { self.rule.style = $0 }
        )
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
    /// The imports to restore when a disabled sheet is enabled again.
    private var disabledTargets: [Int?]?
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
        copy()
        if let css { self.css = css }
        let targets = imports.map { $0?.number }
        if disabledTargets != nil {
            disabledTargets = targets
        } else {
            owner.graph.update(number, css: css, targets: targets)
        }
    }

    private func copy() {
        if !isCopy { number = owner.graph.duplicate(number) }
        isCopy = true
    }

    /// A disabled sheet keeps its place in the graph but adds nothing to the cascade.
    func setDisabled(_ disabled: Bool) {
        guard disabled != (disabledTargets != nil) else { return }
        copy()
        if let targets = disabledTargets {
            disabledTargets = nil
            owner.graph.update(number, css: css, targets: targets)
        } else {
            disabledTargets = owner.graph.targets(of: number)
            owner.graph.update(number, css: "", targets: [])
        }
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
    /// Defers CSSOM rule parsing and wrapper allocation after `replaceSync()` / `replace()`
    /// until scripts inspect or edit `cssRules`.
    var pendingMaterialize: (() -> [(binding: RuleBinding, object: JSObject)])?
    var applyReplacedText: ((String) -> Void)?
    let apply: ([CSSRule]) -> Void

    init(object: JSObject, parent: RuleBinding?, use: SheetUse?, apply: @escaping ([CSSRule]) -> Void) {
        self.object = object
        self.parent = parent
        self.use = use
        // Grouping rules inherit the surrounding selector's nesting context.
        depth = (parent?.list?.depth ?? 0) + (parent?.rule.kind == .style ? 1 : 0)
        self.apply = apply
    }

    func materializeIfNeeded() {
        guard let build = pendingMaterialize else { return }
        pendingMaterialize = nil
        rules = build()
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
    let href: String?
    /// The element that a sheet belongs to. Constructed and imported sheets have none.
    weak var ownerNode: Node?
    /// The import that loaded the sheet.
    private weak var ownerRule: JSObject?
    /// The disabled flag, and what makes a change of it reach the cascade.
    var disabled = false
    var applyDisabled: ((Bool) -> Void)?
    private weak var importing: RuleBinding?

    init(
        constructed: DocumentStyleSheets.Constructed? = nil,
        list: RuleListBinding? = nil,
        href: String? = nil
    ) {
        self.constructed = constructed
        self.list = list
        self.href = href
    }

    func setDisabled(_ value: Bool) {
        guard disabled != value else { return }
        disabled = value
        applyDisabled?(value)
    }

    func setOwner(_ rule: JSObject, binding: RuleBinding) {
        ownerRule = rule
        importing = binding
    }

    /// A removed import keeps its sheet, which then has no owner.
    var owner: (rule: JSObject?, sheet: JSObject?) {
        guard let list = importing?.list else { return (nil, nil) }
        return (ownerRule, list.sheet)
    }

    static func from(_ value: JSValue) throws -> SheetBinding {
        guard case .object(let object) = value, let binding = object.hostState as? SheetBinding else {
            throw JSError.type("Expected a CSSStyleSheet")
        }
        return binding
    }
}

extension ScriptBridge {
    func installCSSNamespaceObject() -> JSObject {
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
        css["registerProperty"] = .object(
            context.makeHostFunction("registerProperty", length: 1) { [weak self] arguments in
                guard let self else { throw JSError.host("Context closed") }
                guard let definition = arguments.first, case .object = definition else {
                    throw JSError.type("CSS.registerProperty requires a PropertyDefinition object")
                }
                let rawInherits = try self.context.property("inherits", of: definition)
                if case .undefined = rawInherits {
                    throw JSError.type("PropertyDefinition.inherits is required")
                }
                let inherits = rawInherits.isTruthy

                let rawInitial = try self.context.property("initialValue", of: definition)
                let initialValue: String?
                if case .undefined = rawInitial {
                    initialValue = nil
                } else {
                    initialValue = try self.context.string(rawInitial)
                }

                let rawName = try self.context.property("name", of: definition)
                if case .undefined = rawName {
                    throw JSError.type("PropertyDefinition.name is required")
                }
                let name = try self.context.string(rawName)

                let rawSyntax = try self.context.property("syntax", of: definition)
                let syntaxString: String
                if case .undefined = rawSyntax {
                    syntaxString = "*"
                } else {
                    syntaxString = try self.context.string(rawSyntax)
                }

                guard PropertyRegistration.isValidCustomPropertyName(name) else {
                    throw JSHostException(
                        "SyntaxError",
                        "'\(name)' is not a valid custom property name"
                    )
                }
                guard self.registeredProperties[name] == nil else {
                    throw JSHostException(
                        "InvalidModificationError",
                        "The custom property '\(name)' is already registered"
                    )
                }
                guard let syntax = PropertySyntax(unquoted: syntaxString) else {
                    throw JSHostException(
                        "SyntaxError",
                        "'\(syntaxString)' is not a valid syntax definition"
                    )
                }
                if syntax == .universal {
                    if let initialValue, !PropertyRegistration.hasValidUniversalValue(initialValue) {
                        throw JSHostException(
                            "SyntaxError",
                            "'\(initialValue)' is not a valid initialValue for universal syntax"
                        )
                    }
                } else {
                    guard initialValue != nil else {
                        throw JSHostException(
                            "SyntaxError",
                            "initialValue is required for non-universal syntax '\(syntaxString)'"
                        )
                    }
                }
                guard
                    let registration = PropertyRegistration(
                        unquotedSyntax: syntaxString,
                        inherits: inherits,
                        initialValue: initialValue
                    )
                else {
                    throw JSHostException(
                        "SyntaxError",
                        "Invalid initialValue for syntax '\(syntaxString)'"
                    )
                }
                self.registeredProperties[name] = registration
                self.registeredPropertiesDidChange?()
                return .undefined
            }
        )
        typedOM.installFactories(on: css)
        return css
    }

    func installStyleSheetBase(staged: Bool = false) -> JSObject {
        let configure: (JSHostInterface) -> Void = { interface in
            interface.getter("type") { receiver in
                _ = try SheetBinding.from(receiver)
                return .string("text/css")
            }
            interface.getter("href") { try SheetBinding.from($0).href.map(JSValue.string) ?? .null }
            interface.getter("ownerNode") { [weak self] in
                self?.wrap(try SheetBinding.from($0).ownerNode) ?? .null
            }
            interface.getter("parentStyleSheet") {
                try SheetBinding.from($0).owner.sheet.map(JSValue.object) ?? .null
            }
            interface.getter("title") { receiver in
                let title = try SheetBinding.from(receiver).ownerNode?["title"] ?? ""
                return title.isEmpty ? .null : .string(title)
            }
            interface.accessor(
                "disabled",
                get: { .boolean(try SheetBinding.from($0).disabled) },
                set: { receiver, value in
                    try SheetBinding.from(receiver).setDisabled(value.isTruthy)
                }
            )
        }
        return staged
            ? context.makeLazyHostInterface("StyleSheet", configure: configure)
            : context.installHostInterface("StyleSheet", configure: configure)
    }

    func installStyleSheets(staged: Bool = false) -> JSObject {
        let base = staged ? styleSheetBasePrototype : installStyleSheetBase(staged: false)
        let initSheet: (JSObject, [JSValue]) throws -> Void = { [weak self] object, arguments in
            try self?.constructStyleSheet(object, options: arguments.first ?? .undefined)
        }
        let sheet =
            staged
            ? context.makeLazyHostInterface(
                "CSSStyleSheet",
                length: 0,
                inheriting: base,
                initialize: initSheet
            )
            : context.installHostInterface(
                "CSSStyleSheet",
                length: 0,
                inheriting: base,
                initialize: initSheet
            )
        sheet.getter("ownerRule") { try SheetBinding.from($0).owner.rule.map(JSValue.object) ?? .null }
        installRuleListMembers(on: sheet, legacyRules: true) { _ = try SheetBinding.from($0) }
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
        let applyText: (String) -> Void = { [weak self] css in
            if let url {
                sheet.text = Page.rebaseStyleSheet(css, at: url)
            } else {
                sheet.text = css
            }
            if sheet.adoptionCount > 0 {
                self?.authorSheets.invalidate()
                self?.needsLayout = true
            }
        }
        let list = installRules([], on: object) { rules in
            applyText(rules.cssText)
        }
        list.applyReplacedText = applyText
        let binding = SheetBinding(constructed: sheet, list: list)
        binding.disabled = sheet.disabled
        binding.applyDisabled = { [weak self] in
            sheet.disabled = $0
            if sheet.adoptionCount > 0 {
                self?.authorSheets.invalidate()
                self?.needsLayout = true
            }
        }
        object.hostState = binding
    }

    private func replacement(_ receiver: JSValue, _ arguments: [JSValue]) throws -> (RuleListBinding, String)
    {
        let binding = try SheetBinding.from(receiver)
        guard let value = arguments.first else { throw JSError.type("Missing stylesheet text") }
        let source = try context.string(value)
        guard binding.constructed != nil, let list = binding.list, !list.replacing else {
            throw JSHostException("NotAllowedError", "Only idle constructed sheets may be replaced")
        }
        return (list, source)
    }

    private func replaceRules(_ list: RuleListBinding, with source: String) {
        for entry in list.rules { entry.binding.list = nil }
        list.rules.removeAll(keepingCapacity: false)
        // Constructed sheets ignore @import rules. When none are present, keep
        // the source for the author cascade and defer CSSOM rule wrapper
        // creation until scripts inspect or edit `cssRules`.
        if let applyReplacedText = list.applyReplacedText, !ImportPrelude.hasImports(in: source) {
            let width = viewportWidth
            list.pendingMaterialize = { [weak self, weak list] in
                guard let self, let list else { return [] }
                return StyleSheet.cssRules(in: source, viewportWidth: width)
                    .filter { $0.kind != .import }.map { self.makeRule($0, in: list) }
            }
            applyReplacedText(source)
            return
        }
        list.pendingMaterialize = nil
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
            let sheets = ObjectList(
                count: { [weak self] in self?.authorSheets(for: node).snapshot(for: node).sheets.count ?? 0 },
                item: { [weak self] index in
                    guard let self else { return .null }
                    return styleSheet(for: authorSheets(for: node).snapshot(for: node).sheets[index].node)
                }
            )
            let list = JSValue.object(
                makeListObject(sheets, prototype: ruleInterfaces.styleSheetList)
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

    /// The `sheet` of an element that owns one.
    func installOwnedStyleSheet(on interface: JSHostInterface) {
        interface.getter("sheet") { [weak self] receiver in
            guard let self else { return .null }
            let node = try wrappedElement(from: receiver)
            guard node.isStyleSheetOwner else { throw JSError.type("Expected a style or link element") }
            return styleSheet(for: node)
        }
    }

    /// HTML §4.2.6. The attribute passes through to the element's sheet and does nothing without one.
    func installStyleElement(on interface: JSHostInterface) {
        installOwnedStyleSheet(on: interface)
        func sheet(_ bridge: ScriptBridge, _ receiver: JSValue) throws -> JSValue? {
            let node = try bridge.wrappedElement(from: receiver)
            guard node.tag == "style", node.namespace == .html else {
                throw JSError.type("Expected a style element")
            }
            let sheet = bridge.styleSheet(for: node)
            if case .null = sheet { return nil }
            return sheet
        }
        interface.accessor(
            "disabled",
            get: { [weak self] receiver in
                guard let self, let sheet = try sheet(self, receiver) else { return .boolean(false) }
                return .boolean(try SheetBinding.from(sheet).disabled)
            },
            set: { [weak self] receiver, value in
                guard let self, let sheet = try sheet(self, receiver) else { return }
                try SheetBinding.from(sheet).setDisabled(value.isTruthy)
            }
        )
    }

    private func styleSheet(for node: Node) -> JSValue {
        let identifier = ObjectIdentifier(node)
        guard let sheet = authorSheets(for: node).sheet(of: node) else { return .null }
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
        let binding = install(use, on: object, href: href, originClean: sheet.originClean) {
            [weak self, weak node, weak object] in
            guard let self, let node, let object, styleSheetObjects[identifier]?.object === object
            else { return }
            let sheets = authorSheets(for: node)
            guard sheets.sheet(of: node)?.source == source else { return }
            sheets.replaceRules(in: node, source: source, with: use.css, imports: use.imports)
            invalidateLayout(rendering: node)
        }
        binding.ownerNode = node
        binding.disabled = authorSheets(for: node).isDisabled(node, source: source)
        binding.applyDisabled = { [weak self, weak node, weak object] disabled in
            guard let self, let node, let object, styleSheetObjects[identifier]?.object === object
            else { return }
            authorSheets(for: node).setDisabled(disabled, node: node, source: source)
            invalidateLayout(rendering: node)
        }
        return .object(object)
    }

    /// Exposes the rules of a loaded sheet, or errors if the document must not read them.
    private func install(
        _ use: SheetUse,
        on object: JSObject,
        href: String?,
        originClean: Bool,
        apply: @escaping () -> Void
    ) -> SheetBinding {
        var list: RuleListBinding?
        if originClean {
            let rules = StyleSheet.cssRules(in: use.css, viewportWidth: viewportWidth)
            list = installRules(rules, on: object, use: use) { _ in apply() }
        }
        let binding = SheetBinding(list: list, href: href)
        object.hostState = binding
        return binding
    }

    /// The sheet of an import. A removed rule keeps it, but the two no longer refer to the document.
    private func makeImportedSheet(_ use: SheetUse, binding: RuleBinding, rule: JSObject) -> JSObject? {
        guard let sheet = use.sheet else { return nil }
        let object = context.makeHostObject(prototype: sheetPrototype)
        let imported = install(
            use,
            on: object,
            href: sheet.href.absoluteString,
            originClean: sheet.originClean
        ) { [weak binding] in binding?.list?.importChanged() }
        imported.setOwner(rule, binding: binding)
        imported.applyDisabled = { [weak binding] in
            use.setDisabled($0)
            binding?.list?.importChanged()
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
        let list = makeListObject(
            ObjectList(
                rules: collection,
                count: {
                    collection.materializeIfNeeded()
                    return collection.rules.count
                },
                item: {
                    collection.materializeIfNeeded()
                    return .object(collection.rules[$0].object)
                }
            ),
            prototype: ruleInterfaces.ruleList
        )
        ruleListSlot[object] = .object(list)
        return collection
    }

    /// CSSOM §6.1.2 and §6.4.5: sheets and grouping rules change their rules in the same way.
    /// `require` rejects a receiver of another interface.
    func installRuleListMembers(
        on interface: JSHostInterface,
        legacyRules: Bool = false,
        require: @escaping (JSValue) throws -> Void
    ) {
        func list(_ receiver: JSValue) throws -> JSValue {
            try require(receiver)
            guard case .object(let object) = receiver, let list = ruleListSlot[object] else {
                throw JSHostException("SecurityError", "CSS rules are not origin-clean")
            }
            return list
        }
        func rules(_ receiver: JSValue) throws -> RuleListBinding {
            guard let rules = try ObjectList.from(list(receiver)).rules else {
                throw JSError.type("Expected a list of rules")
            }
            guard !rules.replacing else {
                throw JSHostException("NotAllowedError", "Replacement pending")
            }
            return rules
        }
        for name in legacyRules ? ["cssRules", "rules"] : ["cssRules"] {
            interface.getter(name, list)
        }
        interface.method("insertRule", length: 1) { [weak self] receiver, arguments in
            let collection = try rules(receiver)
            guard let self, let first = arguments.first else { throw JSError.type("Missing rule") }
            let index = try arguments.dropFirst().first.map { Int(try context.int32($0)) } ?? 0
            try insertRule(context.string(first), into: collection, at: index)
            return .number(Double(index))
        }
        interface.method("deleteRule", length: 1) { [weak self] receiver, arguments in
            let collection = try rules(receiver)
            guard let self, let value = arguments.first else { throw JSError.type("Missing index") }
            let index = Int(try context.int32(value))
            collection.materializeIfNeeded()
            guard collection.rules.indices.contains(index) else {
                throw JSHostException("IndexSizeError", "Rule index is outside the stylesheet")
            }
            collection.rules.remove(at: index).binding.list = nil
            collection.changed()
            return .undefined
        }
    }

    private func insertRule(_ text: String, into collection: RuleListBinding, at index: Int) throws {
        collection.materializeIfNeeded()
        guard (0...collection.rules.count).contains(index) else {
            throw JSHostException("IndexSizeError", "Rule index exceeds the stylesheet length")
        }
        let isSheet = collection.parent == nil
        var namespaces = NamespaceMap()
        if isSheet {
            for item in collection.rules {
                if let ns = item.binding.rule.namespaceRule { namespaces.register(ns) }
            }
        }
        guard
            let rule = StyleSheet.cssRule(
                text,
                viewportWidth: viewportWidth,
                nestingDepth: collection.depth,
                namespaces: namespaces,
                inScope: collection.parent?.kind == .scope,
                inPage: collection.parent?.kind == .page
            )
        else {
            throw JSHostException("SyntaxError", "Expected a single CSS rule")
        }
        if rule.kind == .import, isSheet, collection.use == nil {
            throw JSHostException("SyntaxError", "A constructed stylesheet cannot import another")
        }
        var order = collection.rules.map(\.binding.rule)
        order.insert(rule, at: index)
        guard isSheet ? CSSRule.hasValidRuleOrder(order) : (rule.kind != .import && rule.kind != .namespace)
        else {
            throw JSHostException("HierarchyRequestError", "Invalid rule position in stylesheet")
        }
        collection.rules.insert(makeRule(rule, in: collection), at: index)
        collection.changed()
    }

    private func makeRule(_ rule: CSSRule, in list: RuleListBinding, imported: SheetUse? = nil)
        -> (RuleBinding, JSObject)
    {
        let binding = RuleBinding(rule, list: list, imported: imported)
        let object = context.makeHostObject(prototype: ruleInterfaces.prototype(for: rule.kind))
        object.hostState = binding
        if rule.kind == .style || rule.kind == .page || rule.kind.isGroup {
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
        return (binding, object)
    }

    fileprivate func makeKeyframeRule(
        _ rule: CSSKeyframeRule,
        in parent: KeyframesRuleBinding
    ) -> (KeyframeRuleBinding, JSObject) {
        let binding = KeyframeRuleBinding(rule, parent: parent)
        let object = context.makeHostObject(prototype: ruleInterfaces.prototype(for: .keyframe))
        object.hostState = binding
        return (binding, object)
    }

    fileprivate func makeKeyframesRuleList(
        for binding: KeyframesRuleBinding,
        owner: JSObject
    ) -> JSObject {
        makeListObject(
            ObjectList(
                owner: owner,
                count: { [weak binding] in binding?.frames.count ?? 0 },
                item: { [weak binding] index in
                    guard let binding, binding.frames.indices.contains(index) else { return .null }
                    return .object(binding.frames[index].object)
                }
            ),
            prototype: ruleInterfaces.ruleList
        )
    }

    private func makeListObject(_ state: ObjectList, prototype: JSObject) -> JSObject {
        let list = context.makeHostObject(prototype: prototype)
        list.hostState = state
        list.defineLiveProperties(
            indexed: true,
            keys: { [weak state] in (0..<(state?.count() ?? 0)).map(String.init) },
            value: { [weak state] key in
                guard let state, let index = Int(key), String(index) == key,
                    (0..<state.count()).contains(index)
                else { return nil }
                return state.item(index)
            }
        )
        return list
    }
}

/// The rule list of a sheet or grouping rule. A sheet that the document must not read has none.
private let ruleListSlot = JSHostSlot("cssRules")

/// CSSOM §2.1: serialize a CSS identifier. Work on UTF-16 code units so
/// surrogate pairs and lone surrogates survive unchanged.
func serializedCSSIdentifier(_ value: JSString) -> JSString {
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
