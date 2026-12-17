import Foundation

extension JSInterpreter {
    /// `thisSymbolValue`.
    private func symbolValue(_ this: JSValue, _ method: String) throws -> JSSymbol {
        if case .symbol(let symbol) = this { return symbol }
        if case .object(let object) = this, object.kind == .symbol,
            case .symbol(let symbol)? = object.primitive
        {
            return symbol
        }
        throw JSError.type("\(method) requires a Symbol")
    }

    func installSymbol() {
        let constructor = constructor("Symbol", 0, prototype: symbolPrototype) {
            interpreter,
            _,
            arguments,
            newTarget in
            if newTarget != nil { throw JSError.type("Symbol is not a constructor") }
            if case .undefined = arguments.at(0) { return .symbol(JSSymbol(nil)) }
            return .symbol(JSSymbol(try interpreter.toString(arguments.at(0))))
        }
        let wellKnown: [(String, JSSymbol)] = [
            ("iterator", symbols.iterator), ("asyncIterator", symbols.asyncIterator),
            ("dispose", symbols.dispose), ("asyncDispose", symbols.asyncDispose),
            ("hasInstance", symbols.hasInstance), ("toPrimitive", symbols.toPrimitive),
            ("toStringTag", symbols.toStringTag), ("unscopables", symbols.unscopables),
            ("isConcatSpreadable", symbols.isConcatSpreadable), ("species", symbols.species),
            ("match", symbols.match), ("matchAll", symbols.matchAll), ("replace", symbols.replace),
            ("search", symbols.search), ("split", symbols.split),
        ]
        for (name, symbol) in wellKnown { constructor.defineOwn(name, .constant(.symbol(symbol))) }

        method(constructor, "for", 1) { interpreter, _, arguments, _ in
            let key = try interpreter.toString(arguments.at(0))
            if let existing = interpreter.symbolRegistry[key] { return .symbol(existing) }
            let symbol = JSSymbol(key)
            interpreter.symbolRegistry[key] = symbol
            return .symbol(symbol)
        }
        method(constructor, "keyFor", 1) { interpreter, _, arguments, _ in
            guard case .symbol(let symbol) = arguments.at(0) else {
                throw JSError.type("Symbol.keyFor requires a Symbol")
            }
            guard let label = symbol.label, interpreter.symbolRegistry[label] === symbol else {
                return .undefined
            }
            return .string(label)
        }

        method(symbolPrototype, "toString", 0) { interpreter, this, _, _ in
            .string(try interpreter.symbolValue(this, "Symbol.prototype.toString").description)
        }
        method(symbolPrototype, "valueOf", 0) { interpreter, this, _, _ in
            .symbol(try interpreter.symbolValue(this, "Symbol.prototype.valueOf"))
        }
        let description = getter(symbolPrototype, "description") { interpreter, this, _, _ in
            try interpreter.symbolValue(this, "Symbol.prototype.description").label.map(JSValue.string)
                ?? .undefined
        }
        symbolPrototype.defineOwn(
            "description",
            JSProperty(slot: .accessor(getter: description, setter: nil), writable: false, enumerable: false)
        )
        let toPrimitive = makeBuiltin("[Symbol.toPrimitive]", 1) { interpreter, this, _, _ in
            .symbol(try interpreter.symbolValue(this, "Symbol.prototype[Symbol.toPrimitive]"))
        }
        symbolPrototype.defineOwn(
            .symbol(symbols.toPrimitive),
            JSProperty(slot: .data(.object(toPrimitive)), writable: false, enumerable: false)
        )
        defineTag(symbolPrototype, "Symbol")

        let hasInstance = makeBuiltin("[Symbol.hasInstance]", 1) { interpreter, this, arguments, _ in
            guard case .object(let constructor) = this else { return .boolean(false) }
            return .boolean(try interpreter.ordinaryHasInstance(constructor, arguments.at(0)))
        }
        functionPrototype.defineOwn(.symbol(symbols.hasInstance), .constant(.object(hasInstance)))
    }

    /// Defines the `Symbol.toStringTag` of a built-in prototype or namespace object.
    func defineTag(_ object: JSObject, _ tag: String) {
        object.defineOwn(
            .symbol(symbols.toStringTag),
            JSProperty(slot: .data(.string(tag)), writable: false, enumerable: false)
        )
    }
}
