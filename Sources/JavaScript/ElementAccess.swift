extension JSInterpreter {
    @inline(__always)
    func readElement(_ base: JSValue, _ key: JSValue) throws -> JSValue {
        if case .number(let number) = key, case .object(let object) = base, object.kind == .array,
            let index = Int(exactly: number), index >= 0, index < object.elements.count
        {
            return object.elements[index]
        }
        return try readElementSlowly(base, key)
    }

    @inline(never)
    private func readElementSlowly(_ base: JSValue, _ key: JSValue) throws -> JSValue {
        if case .symbol(let symbol) = key, case .object(let object) = base {
            return try readSymbol(object, symbol, receiver: base)
        }
        if let value = try fastGetElement(base, key) { return value }
        return try getValue(base, try propertyKey(key, of: base))
    }

    /// Reads an element of an object that the caller keeps alive in a variable.
    @inline(__always)
    func readElement(of object: JSObject, _ number: Double) throws -> JSValue {
        if object.kind == .array, let index = Int(exactly: number), index >= 0, index < object.elements.count
        {
            return object.elements[index]
        }
        // A getter can replace the variable, so the lookup holds the object itself.
        return try readElementSlowly(.object(object), .number(number))
    }

    /// Writes an element of an object that the caller keeps alive in a variable.
    @inline(__always)
    func writeElement(of object: JSObject, _ number: Double, _ value: JSValue) throws {
        if object.kind == .array, let index = Int(exactly: number), index >= 0,
            object.replaceElement(at: index, with: value)
        {
            return
        }
        try writeElementSlowly(.object(object), .number(number), value)
    }

    @inline(__always)
    func writeElement(_ base: JSValue, _ key: JSValue, _ value: JSValue) throws {
        if case .number(let number) = key, case .object(let object) = base, object.kind == .array,
            let index = Int(exactly: number), index >= 0, object.replaceElement(at: index, with: value)
        {
            return
        }
        try writeElementSlowly(base, key, value)
    }

    @inline(never)
    private func writeElementSlowly(_ base: JSValue, _ key: JSValue, _ value: JSValue) throws {
        if try fastPutElement(base, key, value) != nil { return }
        try put(base, try propertyKey(key, of: base), value, origin: .data)
    }
}
