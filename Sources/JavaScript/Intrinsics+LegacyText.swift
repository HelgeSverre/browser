/// Annex B HTML methods of strings and the static match properties of `RegExp`.

/// What the last successful match leaves behind for `RegExp.$1` and its siblings.
struct JSRegExpLegacyMatch {
    /// What script has assigned to `RegExp.input` since the match.
    private var assignedInput: JSString?
    private(set) var text: JSString = ""
    /// UTF-16 offsets in `text`, two for each group. A group that took no part has -1.
    private(set) var captures = [0, 0]
    /// Cleared by a match of a subclass, whose results the constructor must not expose.
    private(set) var isAvailable = true

    var input: JSString {
        get { assignedInput ?? text }
        set { assignedInput = newValue }
    }

    /// Remembers a match of `text` with `count` offsets.
    mutating func record(_ text: JSString, _ offsets: UnsafePointer<Int>, count: Int, isAvailable: Bool) {
        if !self.text.isCopy(of: text) { self.text = text }
        if assignedInput != nil { assignedInput = nil }
        self.isAvailable = isAvailable
        if captures.count != count { captures = [Int](repeating: 0, count: count) }
        captures.withUnsafeMutableBufferPointer { captures in
            for index in 0..<count { captures[index] = offsets[index] }
        }
    }

    func group(_ index: Int) -> JSString {
        guard index * 2 + 1 < captures.count, captures[index * 2] >= 0, captures[index * 2 + 1] >= 0 else {
            return ""
        }
        return slice(captures[index * 2], captures[index * 2 + 1])
    }

    func slice(_ start: Int, _ end: Int) -> JSString {
        let units = text.utf16
        return JSString(utf16: units[min(start, units.count)..<min(end, units.count)])
    }
}

extension JSInterpreter {
    func installLegacyStringMethods() {
        let methods: [(name: String, tag: String, attribute: String?)] = [
            ("anchor", "a", "name"), ("big", "big", nil), ("blink", "blink", nil), ("bold", "b", nil),
            ("fixed", "tt", nil), ("fontcolor", "font", "color"), ("fontsize", "font", "size"),
            ("italics", "i", nil), ("link", "a", "href"), ("small", "small", nil),
            ("strike", "strike", nil), ("sub", "sub", nil), ("sup", "sup", nil),
        ]
        for (name, tag, attribute) in methods {
            // `CreateHTML`.
            method(stringPrototype, name, attribute == nil ? 0 : 1) { interpreter, this, arguments, _ in
                let content = try interpreter.thisString(this, "String.prototype.\(name)")
                var open = JSString("<" + tag)
                if let attribute {
                    let quote = UInt16(0x22)
                    let units = try interpreter.toJSString(arguments.at(0)).utf16
                    let escaped =
                        units.contains(quote)
                        ? units.flatMap { $0 == quote ? Array("&quot;".utf16) : [$0] } : units
                    open = open + JSString(" \(attribute)=\"") + JSString(utf16: escaped) + JSString("\"")
                }
                let start = open + JSString(">")
                guard case .string(let text) = try interpreter.concatenate(start, content) else {
                    return .undefined
                }
                return try interpreter.concatenate(text, JSString("</\(tag)>"))
            }
        }
        // The old names hold the same function objects.
        for (alias, name) in [("trimLeft", "trimStart"), ("trimRight", "trimEnd")] {
            guard let property = stringPrototype.ownProperty(.string(name)) else { continue }
            stringPrototype.defineOwn(alias, property)
        }
    }

    func installRegExpLegacyStatics() {
        guard case .data(.object(let constructor)) = regExpPrototype.ownProperty("constructor")?.slot else {
            return
        }
        // Subclasses inherit the accessors, which accept only the constructor itself.
        func check(_ this: JSValue, _ name: String, _ interpreter: JSInterpreter) throws {
            guard case .object(let object) = this, object === interpreter.regExpConstructor else {
                throw JSError.type("RegExp.\(name) requires the RegExp constructor")
            }
        }
        func define(_ names: [String], _ value: @escaping (JSRegExpLegacyMatch) -> JSString) {
            for name in names {
                let getter = getter(constructor, name) { interpreter, this, _, _ in
                    try check(this, name, interpreter)
                    let match = interpreter.legacyMatch
                    guard match.isAvailable else {
                        throw JSError.type("RegExp.\(name) is not available after a match of a subclass")
                    }
                    return .string(value(match))
                }
                var setter: JSObject?
                if name == "input" || name == "$_" {
                    setter = makeBuiltin("set \(name)", 1) { interpreter, this, arguments, _ in
                        try check(this, name, interpreter)
                        interpreter.legacyMatch.input = try interpreter.toJSString(arguments.at(0))
                        return .undefined
                    }
                }
                constructor.defineOwn(
                    name,
                    JSProperty(
                        slot: .accessor(getter: getter, setter: setter),
                        writable: false,
                        enumerable: false
                    )
                )
            }
        }
        regExpConstructor = constructor
        define(["input", "$_"], \.input)
        define(["lastMatch", "$&"]) { $0.group(0) }
        define(["lastParen", "$+"]) { $0.captures.count > 2 ? $0.group($0.captures.count / 2 - 1) : "" }
        define(["leftContext", "$`"]) { $0.slice(0, $0.captures[0]) }
        define(["rightContext", "$'"]) { $0.slice($0.captures[1], .max) }
        for index in 1...9 { define(["$\(index)"]) { $0.group(index) } }
    }
}
