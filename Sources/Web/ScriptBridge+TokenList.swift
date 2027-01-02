import DOM
import JavaScript

/// DOM §7.1. A list exposes the raw attribute as its value and an ordered set for its indexed
/// properties. Only mutating operations serialize that set.
private final class TokenList {
    let node: Node
    let attribute: String
    let supported: Set<String>?
    private weak var bridge: ScriptBridge?

    init(_ node: Node, attribute: String, supported: Set<String>?, bridge: ScriptBridge) {
        self.node = node
        self.attribute = attribute
        self.supported = supported
        self.bridge = bridge
    }

    static func from(_ receiver: JSValue) throws -> TokenList {
        guard case .object(let object) = receiver, let list = object.hostState as? TokenList else {
            throw JSError.type("Expected a DOMTokenList")
        }
        return list
    }

    var value: String { node[attribute] ?? "" }

    var tokens: [String] {
        var seen = Set<String>()
        return classTokens(value).filter { seen.insert($0).inserted }
    }

    func write(_ value: String) {
        let previous = node[attribute]
        let changesGeometry = previous != value
        node.setAttribute(attribute, value: value)
        if changesGeometry {
            if node.affectsStyleSheets(attribute: attribute),
                bridge?.isInRenderedDocument(node) == true
            {
                bridge?.authorSheets(for: node).invalidate()
            }
            bridge?.invalidateLayout(
                rendering: node,
                reason: attribute == "class" ? "style-attribute" : "dom",
                selectorMutation: attribute == "class"
                    ? .classes(
                        target: node,
                        names: Set(classTokens(previous ?? "")).symmetricDifference(Set(classTokens(value)))
                    )
                    : nil
            )
        }
    }

    func update(_ values: [String]) {
        guard !values.isEmpty || node[attribute] != nil else { return }
        write(values.joined(separator: " "))
    }

    func replace(_ old: String, with new: String) -> Bool {
        var values = tokens
        guard let index = values.firstIndex(of: old) else { return false }
        if let other = values.firstIndex(of: new), other != index {
            values.remove(at: max(index, other))
            values[min(index, other)] = new
        } else {
            values[index] = new
        }
        update(values)
        return true
    }
}

extension ScriptBridge {
    func installClassList(on prototype: JSHostInterface) {
        installTokenList("classList", attribute: "class", on: prototype) { [weak self] receiver in
            try self?.wrappedElement(from: receiver)
        }
    }

    /// An attribute that returns the same live list for each element and forwards writes to its value.
    func installTokenList(
        _ name: String,
        attribute: String,
        supported: Set<String>? = nil,
        on interface: JSHostInterface,
        node: @escaping (JSValue) throws -> Node?
    ) {
        let cache = JSHostSlot(name)
        interface.accessor(
            name,
            get: { [weak self] receiver in
                guard let self, let node = try node(receiver), case .object(let object) = receiver else {
                    return .undefined
                }
                if let list = cache[object] { return list }
                let list = JSValue.object(tokenList(for: node, attribute: attribute, supported: supported))
                cache[object] = list
                return list
            },
            set: { [weak self] receiver, value in
                guard let self, let node = try node(receiver) else { return }
                // Conversion can run user code, including a re-entrant class
                // write. Read the previous value after it has completed.
                let text = try context.string(value)
                let previous = node[attribute]
                node.setAttribute(attribute, value: text)
                if node.affectsStyleSheets(attribute: attribute), isInRenderedDocument(node) {
                    authorSheets(for: node).invalidate()
                }
                invalidateLayout(
                    rendering: node,
                    reason: attribute == "class" ? "style-attribute" : "dom",
                    selectorMutation: attribute == "class"
                        ? .classes(
                            target: node,
                            names: Set(classTokens(previous ?? "")).symmetricDifference(
                                Set(classTokens(node[attribute] ?? ""))
                            )
                        )
                        : nil
                )
            }
        )
    }

    private func tokenList(for node: Node, attribute: String, supported: Set<String>?) -> JSObject {
        let list = context.makeHostObject(prototype: tokenListPrototype)
        let state = TokenList(node, attribute: attribute, supported: supported, bridge: self)
        list.hostState = state
        list.defineLiveProperties(
            indexed: true,
            keys: { state.tokens.indices.map(String.init) },
            value: { index in
                guard let position = Int(index), position >= 0, String(position) == index else { return nil }
                let values = state.tokens
                return values.indices.contains(position) ? .string(values[position]) : nil
            }
        )
        return list
    }

    func installTokenListPrototype(staged: Bool = false) -> JSObject {
        let context = self.context
        let configure: (JSHostInterface) -> Void = { interface in
            func argument(_ index: Int, of arguments: [JSValue], in context: JSContext) throws -> String {
                guard arguments.indices.contains(index) else { throw JSError.type("Missing token") }
                return try context.string(arguments[index])
            }
            interface.getter("length") { .number(Double(try TokenList.from($0).tokens.count)) }
            interface.method("item", length: 1) { [weak context] receiver, arguments in
                let values = try TokenList.from(receiver).tokens
                guard let value = arguments.first else { throw JSError.type("Missing token index") }
                guard let context else { return .null }
                let position = Int(try context.int32(value))
                return values.indices.contains(position) ? .string(values[position]) : .null
            }
            interface.method("contains", length: 1) { [weak context] receiver, arguments in
                let list = try TokenList.from(receiver)
                guard let context else { return .undefined }
                return .boolean(list.tokens.contains(try argument(0, of: arguments, in: context)))
            }
            for method in ["add", "remove"] {
                interface.method(method, length: 0) { [weak context] receiver, arguments in
                    let list = try TokenList.from(receiver)
                    guard let context else { return .undefined }
                    let input = try arguments.map(context.string)
                    for token in input { try validateToken(token) }
                    var values = list.tokens
                    if method == "add" {
                        var seen = Set(values)
                        values.append(contentsOf: input.filter { seen.insert($0).inserted })
                    } else {
                        let removed = Set(input)
                        values.removeAll(where: removed.contains)
                    }
                    list.update(values)
                    return .undefined
                }
            }
            interface.method("toggle", length: 1) { [weak context] receiver, arguments in
                let list = try TokenList.from(receiver)
                guard let context else { return .undefined }
                let token = try argument(0, of: arguments, in: context)
                try validateToken(token)
                var values = list.tokens
                let index = values.firstIndex(of: token)
                let present: Bool
                switch arguments.dropFirst().first {
                case nil, .undefined: present = index == nil
                case let force?: present = force.isTruthy
                }
                if let index, !present {
                    values.remove(at: index)
                    list.update(values)
                } else if index == nil, present {
                    values.append(token)
                    list.update(values)
                }
                return .boolean(present)
            }
            interface.method("replace", length: 2) { [weak context] receiver, arguments in
                let list = try TokenList.from(receiver)
                guard let context else { return .undefined }
                let old = try argument(0, of: arguments, in: context)
                let new = try argument(1, of: arguments, in: context)
                if old.isEmpty || new.isEmpty { throw JSHostException("SyntaxError", "Empty token") }
                try validateToken(old)
                try validateToken(new)
                return .boolean(list.replace(old, with: new))
            }
            interface.method("supports", length: 1) { [weak context] receiver, arguments in
                let list = try TokenList.from(receiver)
                guard let supported = list.supported else {
                    throw JSError.type("The \(list.attribute) attribute has no supported tokens")
                }
                guard let context else { return .undefined }
                let token = try argument(0, of: arguments, in: context)
                return .boolean(supported.contains(token.asciiLowercased))
            }
            interface.accessor(
                "value",
                get: { .string(try TokenList.from($0).value) },
                set: { [weak context] receiver, value in
                    let list = try TokenList.from(receiver)
                    if let context { list.write(try context.string(value)) }
                }
            )
            interface.method("toString", length: 0) { receiver, _ in
                .string(try TokenList.from(receiver).value)
            }
            context.installValueIterable(on: interface.prototype)
        }
        return staged
            ? context.makeLazyHostInterface("DOMTokenList", configure: configure)
            : context.installHostInterface("DOMTokenList", configure: configure)
    }
}

func classTokens(_ source: String) -> [String] {
    source.unicodeScalars.split(whereSeparator: isTokenSeparator).map(String.init)
}

private func isTokenSeparator(_ scalar: Unicode.Scalar) -> Bool {
    switch scalar.value {
    case 9, 10, 12, 13, 32: true
    default: false
    }
}

private func validateToken(_ token: String) throws {
    if token.isEmpty { throw JSHostException("SyntaxError", "Empty token") }
    if token.unicodeScalars.contains(where: isTokenSeparator) {
        throw JSHostException("InvalidCharacterError", "Token contains ASCII whitespace")
    }
}
