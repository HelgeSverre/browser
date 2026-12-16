import DOM
import JavaScript

extension ScriptBridge {
    /// A DOMTokenList exposes the raw attribute as its value and an ordered set
    /// for its indexed properties. Only mutating operations serialize that set.
    func installClassList(on element: JSObject, node: Node) {
        func tokens() -> [String] {
            var seen = Set<String>()
            return classTokens(node["class"] ?? "").filter { seen.insert($0).inserted }
        }
        let write: (String) -> Void = { [weak self] value in
            node.setAttribute("class", value: value)
            self?.needsLayout = true
        }
        func update(_ values: [String]) {
            guard !values.isEmpty || node["class"] != nil else { return }
            write(values.joined(separator: " "))
        }
        let rawValue = { JSValue.string(node["class"] ?? "") }
        let setValue: (JSValue) -> Void = { write($0.description) }
        let list = JSObject()
        element.defineAccessor("classList", getter: { .object(list) }, setter: setValue)
        list.defineAccessor("value", getter: rawValue, setter: setValue)
        list.defineHostFunction("toString") { _ in rawValue() }
        list.defineAccessor("length", getter: { .number(Double(tokens().count)) })
        context.installArrayLikeIterator(on: list)
        list.defineLiveProperties(
            keys: { tokens().indices.map(String.init) },
            value: { index in
                guard let position = Int(index), position >= 0, String(position) == index else { return nil }
                let values = tokens()
                return values.indices.contains(position) ? .string(values[position]) : nil
            }
        )
        list.defineHostFunction("item") { [weak self] arguments in
            guard let value = arguments.first else { throw JSError.type("Missing token index") }
            guard let self else { return .null }
            let position = Int(try self.context.int32(value))
            let values = tokens()
            return values.indices.contains(position) ? .string(values[position]) : .null
        }
        list.defineHostFunction("contains") { [weak self] arguments in
            guard let self, let token = arguments.first else { throw JSError.type("Missing token") }
            return .boolean(tokens().contains(try context.string(token)))
        }
        for method in ["add", "remove"] {
            list.defineHostFunction(method) { [weak self] arguments in
                guard let self else { return .undefined }
                let input = try arguments.map(context.string)
                for token in input { try validateToken(token) }
                var values = tokens()
                if method == "add" {
                    var seen = Set(values)
                    values.append(contentsOf: input.filter { seen.insert($0).inserted })
                } else {
                    let removed = Set(input)
                    values.removeAll(where: removed.contains)
                }
                update(values)
                return .undefined
            }
        }
        list.defineHostFunction("toggle") { [weak self] arguments in
            guard let self, let argument = arguments.first else { throw JSError.type("Missing token") }
            let token = try context.string(argument)
            try validateToken(token)
            var values = tokens()
            let index = values.firstIndex(of: token)
            let present: Bool
            switch arguments.dropFirst().first {
            case nil, .undefined: present = index == nil
            case let force?: present = force.isTruthy
            }
            if let index, !present {
                values.remove(at: index)
                update(values)
            } else if index == nil, present {
                values.append(token)
                update(values)
            }
            return .boolean(present)
        }
        list.defineHostFunction("replace") { [weak self] arguments in
            guard let self, arguments.count >= 2 else { throw JSError.type("Expected two tokens") }
            let old = try context.string(arguments[0])
            let new = try context.string(arguments[1])
            if old.isEmpty || new.isEmpty { throw JSHostException("SyntaxError", "Empty token") }
            try validateToken(old)
            try validateToken(new)
            var values = tokens()
            guard let index = values.firstIndex(of: old) else { return .boolean(false) }
            if let other = values.firstIndex(of: new), other != index {
                values.remove(at: max(index, other))
                values[min(index, other)] = new
            } else {
                values[index] = new
            }
            update(values)
            return .boolean(true)
        }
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
