import Foundation

extension JSInterpreter {
    /// The property key of an array index, which may exceed the range of array lengths.
    func arrayKey(_ index: Double) -> String {
        index < 1e15 ? String(Int(index)) : JSNumber.string(from: index)
    }

    /// `Set(O, P, V, true)`.
    func setOrThrow(_ object: JSObject, _ key: String, _ value: JSValue) throws {
        guard try set(object, key, value, receiver: .object(object)) else {
            throw JSError.type("cannot assign to read-only property '\(key)'")
        }
    }

    func deleteOrThrow(_ object: JSObject, _ key: String) throws {
        guard try deleteProperty(object, key) else { throw JSError.type("cannot delete property '\(key)'") }
    }

    /// `Set(O, "length", length, true)`. Storing the length that an array already has changes nothing.
    func setLength(_ object: JSObject, _ length: Double) throws {
        if object.kind == .array, !object.isProxy, object.lengthWritable,
            Double(object.arrayLength) == length
        {
            return
        }
        try setOrThrow(object, "length", .number(length))
    }

    /// Stable merge sort with a comparison that may run script and throw.
    private func sorted(_ values: [JSValue], by precedes: (JSValue, JSValue) throws -> Bool) throws
        -> [JSValue]
    {
        guard values.count > 1 else { return values }
        let middle = values.count / 2
        let left = try sorted(Array(values[..<middle]), by: precedes)
        let right = try sorted(Array(values[middle...]), by: precedes)
        var result: [JSValue] = []
        result.reserveCapacity(values.count)
        var (i, j) = (0, 0)
        while i < left.count, j < right.count {
            try step()
            if try precedes(right[j], left[i]) {
                result.append(right[j])
                j += 1
            } else {
                result.append(left[i])
                i += 1
            }
        }
        result.append(contentsOf: left[i...])
        result.append(contentsOf: right[j...])
        return result
    }

    /// `SortIndexedProperties` for a list: `undefined` values sort last, others by the comparator or by
    /// their string values.
    func sortedValues(_ all: [JSValue], comparator: JSValue) throws -> [JSValue] {
        let values = all.filter { if case .undefined = $0 { false } else { true } }
        let ordered = try sortedDefined(values, comparator: comparator)
        return ordered + Array(repeating: JSValue.undefined, count: all.count - values.count)
    }

    private func sortedDefined(_ values: [JSValue], comparator: JSValue) throws -> [JSValue] {
        if case .undefined = comparator {
            let keyed = try values.map { ($0, try toString($0)) }
            let order = try sorted(keyed.indices.map { JSValue.number(Double($0)) }) { a, b in
                guard case .number(let x) = a, case .number(let y) = b else { return false }
                return JSText.precedes(keyed[Int(x)].1, keyed[Int(y)].1)
            }
            return order.compactMap {
                if case .number(let position) = $0 { return keyed[Int(position)].0 }
                return nil
            }
        } else {
            return try sorted(values) { a, b in
                let order = try callBack(comparator, this: .undefined, count: 2) { $0 == 0 ? a : b }
                return try toNumber(order) < 0
            }
        }
    }

    // MARK: Array

    func installArray() {
        let arrayPrototype = arrayPrototype
        let array = constructor("Array", 1, prototype: arrayPrototype) {
            interpreter,
            _,
            arguments,
            newTarget in
            let result = interpreter.makeArray()
            result.prototype = try interpreter.prototype(forNew: newTarget, default: arrayPrototype)
            if arguments.count == 1, case .number(let length) = arguments[0] {
                guard Double(JSNumber.toUint32(length)) == length else {
                    throw JSError.range("invalid array length")
                }
                result.arrayLength = Int(length)
            } else {
                result.setElements(arguments)
            }
            return .object(result)
        }
        method(array, "isArray", 1) { interpreter, _, arguments, _ in
            .boolean(try interpreter.isArray(arguments.at(0)))
        }
        installArrayAdditions(array)

        method(arrayPrototype, "push", 1) { interpreter, this, arguments, _ in
            let object = try interpreter.toObject(this)
            if interpreter.appendElements(arguments, to: object) {
                return .number(Double(object.arrayLength))
            }
            var length = try interpreter.lengthOfArrayLike(object)
            guard length + Double(arguments.count) <= JSInterpreter.maximumSafeInteger else {
                throw JSError.type("the array is too long")
            }
            for value in arguments {
                try interpreter.setOrThrow(object, interpreter.arrayKey(length), value)
                length += 1
            }
            try interpreter.setLength(object, length)
            return .number(length)
        }
        if case .data(.object(let push))? = arrayPrototype.ownProperty("push")?.slot { arrayPush = push }
        method(arrayPrototype, "pop", 0) { interpreter, this, _, _ in
            let object = try interpreter.toObject(this)
            if object.isPlainArray, let last = object.popElement() { return last }
            let length = try interpreter.lengthOfArrayLike(object)
            guard length > 0 else {
                try interpreter.setLength(object, 0)
                return .undefined
            }
            let last = interpreter.arrayKey(length - 1)
            let value = try interpreter.get(object, last)
            try interpreter.deleteOrThrow(object, last)
            try interpreter.setLength(object, length - 1)
            return value
        }
        method(arrayPrototype, "shift", 0) { interpreter, this, _, _ in
            let object = try interpreter.toObject(this)
            if object.isPlainArray, object.arrayLength > 0 {
                try interpreter.step(count: object.arrayLength - 1)
                return object.removeFirstElement()
            }
            let length = try interpreter.lengthOfArrayLike(object)
            guard length > 0 else {
                try interpreter.setLength(object, 0)
                return .undefined
            }
            let first = try interpreter.get(object, "0")
            try interpreter.move(object, from: 1, to: 0, count: length - 1)
            try interpreter.deleteOrThrow(object, interpreter.arrayKey(length - 1))
            try interpreter.setLength(object, length - 1)
            return first
        }
        method(arrayPrototype, "unshift", 1) { interpreter, this, arguments, _ in
            let object = try interpreter.toObject(this)
            let length = try interpreter.lengthOfArrayLike(object)
            let inserted = Double(arguments.count)
            if inserted > 0,
                try interpreter.replaceElements(
                    of: object,
                    length: length,
                    from: 0,
                    count: 0,
                    with: arguments
                )
            {
                return .number(length + inserted)
            }
            if inserted > 0 {
                guard length + inserted <= JSInterpreter.maximumSafeInteger else {
                    throw JSError.type("the array is too long")
                }
                try interpreter.move(object, from: 0, to: inserted, count: length)
                for (index, value) in arguments.enumerated() {
                    try interpreter.setOrThrow(object, String(index), value)
                }
            }
            try interpreter.setLength(object, length + inserted)
            return .number(length + inserted)
        }
        method(arrayPrototype, "slice", 2) { interpreter, this, arguments, _ in
            let object = try interpreter.toObject(this)
            let length = try interpreter.lengthOfArrayLike(object)
            var index = try interpreter.relativeIndex(arguments.at(0), length: length, fallback: 0)
            let end = try interpreter.relativeIndex(arguments.at(1), length: length, fallback: length)
            let result = try interpreter.arraySpeciesCreate(object, max(end - index, 0))
            var position = 0.0
            if try interpreter.copyElements(of: object, from: index, count: end - index, to: result, at: 0) {
                position = end - index
                index = end
            }
            while index < end {
                try interpreter.step()
                let name = interpreter.arrayKey(index)
                if try interpreter.hasProperty(object, name) {
                    try interpreter.createDataProperty(
                        result,
                        interpreter.arrayKey(position),
                        try interpreter.get(object, name)
                    )
                }
                index += 1
                position += 1
            }
            try interpreter.setLength(result, position)
            return .object(result)
        }
        method(arrayPrototype, "splice", 2) { interpreter, this, arguments, _ in
            let object = try interpreter.toObject(this)
            let length = try interpreter.lengthOfArrayLike(object)
            let start = try interpreter.relativeIndex(arguments.at(0), length: length, fallback: 0)
            let items = Array(arguments.dropFirst(2))
            var deleteCount = 0.0
            if arguments.count == 1 {
                deleteCount = length - start
            } else if arguments.count > 1 {
                deleteCount = min(max(try interpreter.toIntegerOrInfinity(arguments[1]), 0), length - start)
            }
            let inserted = Double(items.count)
            guard length + inserted - deleteCount <= JSInterpreter.maximumSafeInteger else {
                throw JSError.type("the array is too long")
            }
            let removed = try interpreter.arraySpeciesCreate(object, deleteCount)
            var offset = 0.0
            if try interpreter.copyElements(of: object, from: start, count: deleteCount, to: removed, at: 0) {
                offset = deleteCount
            }
            while offset < deleteCount {
                try interpreter.step()
                let name = interpreter.arrayKey(start + offset)
                if try interpreter.hasProperty(object, name) {
                    try interpreter.createDataProperty(
                        removed,
                        interpreter.arrayKey(offset),
                        try interpreter.get(object, name)
                    )
                }
                offset += 1
            }
            try interpreter.setLength(removed, deleteCount)
            if try interpreter.replaceElements(
                of: object,
                length: length,
                from: start,
                count: deleteCount,
                with: items
            ) {
                return .object(removed)
            }
            let tail = length - start - deleteCount
            if inserted != deleteCount {
                try interpreter.move(object, from: start + deleteCount, to: start + inserted, count: tail)
                var index = length
                while index > length - deleteCount + inserted {
                    try interpreter.step()
                    try interpreter.deleteOrThrow(object, interpreter.arrayKey(index - 1))
                    index -= 1
                }
            }
            for (index, value) in items.enumerated() {
                try interpreter.setOrThrow(object, interpreter.arrayKey(start + Double(index)), value)
            }
            try interpreter.setLength(object, length - deleteCount + inserted)
            return .object(removed)
        }
        method(arrayPrototype, "concat", 1) { interpreter, this, arguments, _ in
            let object = try interpreter.toObject(this)
            let result = try interpreter.arraySpeciesCreate(object, 0)
            var position = 0.0
            for item in [.object(object)] + arguments {
                guard let source = try interpreter.isConcatSpreadable(item) else {
                    guard position < JSInterpreter.maximumSafeInteger else {
                        throw JSError.type("the array is too long")
                    }
                    if result.acceptsDenseElements(1, at: position) {
                        result.appendElement(item)
                    } else {
                        try interpreter.createDataProperty(result, interpreter.arrayKey(position), item)
                    }
                    position += 1
                    continue
                }
                let length = try interpreter.lengthOfArrayLike(source)
                guard position + length <= JSInterpreter.maximumSafeInteger else {
                    throw JSError.type("the array is too long")
                }
                if try interpreter.copyElements(of: source, from: 0, count: length, to: result, at: position)
                {
                    position += length
                    continue
                }
                var index = 0.0
                while index < length {
                    try interpreter.step()
                    let name = interpreter.arrayKey(index)
                    if try interpreter.hasProperty(source, name) {
                        try interpreter.createDataProperty(
                            result,
                            interpreter.arrayKey(position + index),
                            try interpreter.get(source, name)
                        )
                    }
                    index += 1
                }
                position += length
            }
            try interpreter.setLength(result, position)
            return .object(result)
        }
        method(arrayPrototype, "join", 1) { interpreter, this, arguments, _ in
            let object = try interpreter.toObject(this)
            let length = try interpreter.lengthOfArrayLike(object)
            var separator: JSString = ","
            if case .undefined = arguments.at(0) {
            } else {
                separator = try interpreter.toJSString(arguments.at(0))
            }
            var result = JSString.Builder()
            var index = 0.0
            while index < length {
                try interpreter.step()
                if index > 0 { result.append(contentsOf: separator) }
                let element = try interpreter.element(of: object, at: index)
                if !JSInterpreter.isNullish(element) {
                    result.append(contentsOf: try interpreter.toJSString(element))
                }
                guard result.byteCount <= JSInterpreter.maximumMaterializedBytes else {
                    throw JSError.range("invalid string length")
                }
                index += 1
            }
            return .string(result.string)
        }
        method(arrayPrototype, "toString", 0) { interpreter, this, _, _ in
            let object = try interpreter.toObject(this)
            let join = try interpreter.get(object, "join")
            guard JSInterpreter.isCallable(join) else { return .string(try interpreter.objectTag(of: this)) }
            return try interpreter.call(join, this: .object(object), [])
        }
        method(arrayPrototype, "reverse", 0) { interpreter, this, _, _ in
            let object = try interpreter.toObject(this)
            let length = try interpreter.lengthOfArrayLike(object)
            if try interpreter.reverseElements(of: object) { return .object(object) }
            var lower = 0.0
            while lower < (length / 2).rounded(.down) {
                try interpreter.step()
                let lowerKey = interpreter.arrayKey(lower)
                let upperKey = interpreter.arrayKey(length - lower - 1)
                let hasLower = try interpreter.hasProperty(object, lowerKey)
                let lowerValue = hasLower ? try interpreter.get(object, lowerKey) : .undefined
                let hasUpper = try interpreter.hasProperty(object, upperKey)
                let upperValue = hasUpper ? try interpreter.get(object, upperKey) : .undefined
                if hasUpper {
                    try interpreter.setOrThrow(object, lowerKey, upperValue)
                } else if hasLower {
                    try interpreter.deleteOrThrow(object, lowerKey)
                }
                if hasLower {
                    try interpreter.setOrThrow(object, upperKey, lowerValue)
                } else if hasUpper {
                    try interpreter.deleteOrThrow(object, upperKey)
                }
                lower += 1
            }
            return .object(object)
        }
        method(arrayPrototype, "indexOf", 1) { interpreter, this, arguments, _ in
            let target = arguments.at(0)
            let object = try interpreter.toObject(this)
            let length = try interpreter.lengthOfArrayLike(object)
            guard length > 0 else { return .number(-1) }
            var index = try interpreter.relativeIndex(arguments.at(1), length: length, fallback: 0)
            while index < length {
                try interpreter.step()
                if let element = try interpreter.elementIfPresent(of: object, at: index),
                    JSInterpreter.isStrictlyEqual(element, target)
                {
                    return .number(index)
                }
                index += 1
            }
            return .number(-1)
        }
        method(arrayPrototype, "lastIndexOf", 1) { interpreter, this, arguments, _ in
            let target = arguments.at(0)
            let object = try interpreter.toObject(this)
            let length = try interpreter.lengthOfArrayLike(object)
            guard length > 0 else { return .number(-1) }
            var index = length - 1
            if arguments.count > 1 {
                let from = try interpreter.toIntegerOrInfinity(arguments[1])
                index = from < 0 ? length + from : min(from, length - 1)
            }
            while index >= 0 {
                try interpreter.step()
                if let element = try interpreter.elementIfPresent(of: object, at: index),
                    JSInterpreter.isStrictlyEqual(element, target)
                {
                    return .number(index)
                }
                index -= 1
            }
            return .number(-1)
        }
        method(arrayPrototype, "includes", 1) { interpreter, this, arguments, _ in
            let target = arguments.at(0)
            let object = try interpreter.toObject(this)
            let length = try interpreter.lengthOfArrayLike(object)
            guard length > 0 else { return .boolean(false) }
            var index = try interpreter.relativeIndex(arguments.at(1), length: length, fallback: 0)
            while index < length {
                try interpreter.step()
                if JSInterpreter.sameValueZero(
                    try interpreter.element(of: object, at: index),
                    target
                ) {
                    return .boolean(true)
                }
                index += 1
            }
            return .boolean(false)
        }
        installArrayIteration(arrayPrototype)
        method(arrayPrototype, "sort", 1) { interpreter, this, arguments, _ in
            let comparator = arguments.at(0)
            if case .undefined = comparator {
            } else {
                _ = try interpreter.requireCallable(comparator, "Array.prototype.sort")
            }
            let object = try interpreter.toObject(this)
            let length = try interpreter.lengthOfArrayLike(object)
            var values: [JSValue] = []
            var undefinedCount = 0
            var index = 0.0
            while index < length {
                try interpreter.step()
                let name = interpreter.arrayKey(index)
                if try interpreter.hasProperty(object, name) {
                    let value = try interpreter.get(object, name)
                    if case .undefined = value { undefinedCount += 1 } else { values.append(value) }
                }
                index += 1
            }
            let ordered = try interpreter.sortedValues(values, comparator: comparator)
            let result = ordered + Array(repeating: JSValue.undefined, count: undefinedCount)
            for (position, value) in result.enumerated() {
                try interpreter.setOrThrow(object, String(position), value)
            }
            var position = Double(result.count)
            while position < length {
                try interpreter.step()
                try interpreter.deleteOrThrow(object, interpreter.arrayKey(position))
                position += 1
            }
            return .object(object)
        }
    }

    /// Moves `count` elements between index ranges, preserving holes. Overlapping ranges are handled.
    func move(_ object: JSObject, from: Double, to: Double, count: Double) throws {
        guard from != to, count > 0 else { return }
        var offset = from > to ? 0.0 : count - 1
        while offset >= 0, offset < count {
            try step()
            let source = arrayKey(from + offset)
            let destination = arrayKey(to + offset)
            if try hasProperty(object, source) {
                try setOrThrow(object, destination, try get(object, source))
            } else {
                try deleteOrThrow(object, destination)
            }
            offset += from > to ? 1 : -1
        }
    }

    private enum IterationKind {
        case forEach, map, filter, some, every, find, findIndex
    }

    private func installArrayIteration(_ arrayPrototype: JSObject) {
        let kinds: [(String, IterationKind)] = [
            ("forEach", .forEach), ("map", .map), ("filter", .filter), ("some", .some), ("every", .every),
            ("find", .find), ("findIndex", .findIndex),
        ]
        for (name, kind) in kinds {
            method(arrayPrototype, name, 1) { interpreter, this, arguments, _ in
                let object = try interpreter.toObject(this)
                let length = try interpreter.lengthOfArrayLike(object)
                let callback = try interpreter.requireCallable(arguments.at(0), "Array.prototype.\(name)")
                let visitsHoles = kind == .find || kind == .findIndex
                var output = object
                if kind == .map || kind == .filter {
                    output = try interpreter.arraySpeciesCreate(object, kind == .map ? length : 0)
                }
                var kept = 0.0
                var index = 0.0
                while index < length {
                    try interpreter.step()
                    defer { index += 1 }
                    let value: JSValue
                    if object.hasDenseElements(upTo: index + 1) {
                        value = object.elements[Int(index)]
                    } else {
                        let key = interpreter.arrayKey(index)
                        guard try visitsHoles || interpreter.hasProperty(object, key) else { continue }
                        value = try interpreter.get(object, key)
                    }
                    let result = try interpreter.callBack(
                        callback,
                        this: arguments.at(1),
                        value,
                        index,
                        object
                    )
                    let accepted = JSInterpreter.toBoolean(result)
                    switch kind {
                    case .forEach: break
                    case .map: try interpreter.createElement(index, of: output, result)
                    case .filter:
                        if accepted {
                            try interpreter.createElement(kept, of: output, value)
                            kept += 1
                        }
                    case .some: if accepted { return .boolean(true) }
                    case .every: if !accepted { return .boolean(false) }
                    case .find: if accepted { return value }
                    case .findIndex: if accepted { return .number(index) }
                    }
                }
                switch kind {
                case .forEach, .find: return .undefined
                case .map, .filter: return .object(output)
                case .some: return .boolean(false)
                case .every: return .boolean(true)
                case .findIndex: return .number(-1)
                }
            }
        }
        for (name, fromRight) in [("reduce", false), ("reduceRight", true)] {
            method(arrayPrototype, name, 1) { interpreter, this, arguments, _ in
                let object = try interpreter.toObject(this)
                let length = try interpreter.lengthOfArrayLike(object)
                let callback = try interpreter.requireCallable(arguments.at(0), "Array.prototype.\(name)")
                var accumulator: JSValue? = arguments.count > 1 ? arguments[1] : nil
                var offset = 0.0
                while offset < length {
                    try interpreter.step()
                    let index = fromRight ? length - 1 - offset : offset
                    offset += 1
                    let value: JSValue
                    if object.hasDenseElements(upTo: index + 1) {
                        value = object.elements[Int(index)]
                    } else {
                        let key = interpreter.arrayKey(index)
                        guard try interpreter.hasProperty(object, key) else { continue }
                        value = try interpreter.get(object, key)
                    }
                    if let current = accumulator {
                        accumulator = try interpreter.callBack(callback, this: .undefined, count: 4) {
                            switch $0 {
                            case 0: current
                            case 1: value
                            case 2: .number(index)
                            default: .object(object)
                            }
                        }
                    } else {
                        accumulator = value
                    }
                }
                guard let accumulator else {
                    throw JSError.type("reduce of an empty array with no initial value")
                }
                return accumulator
            }
        }
    }

    /// `CreateDataProperty` for an index.
    private func createElement(_ index: Double, of object: JSObject, _ value: JSValue) throws {
        if object.acceptsDenseElements(1, at: index) { return object.appendElement(value) }
        try createDataProperty(object, arrayKey(index), value)
    }

    // MARK: String

    func thisString(_ value: JSValue, _ operation: String) throws -> JSString {
        if JSInterpreter.isNullish(value) {
            throw JSError.type("\(operation) called on \(value.description)")
        }
        return try toJSString(value)
    }

    static func text(_ units: some Sequence<UInt16>) -> JSValue {
        .string(JSString(utf16: Array(units)))
    }

    static func firstIndex(of needle: [UInt16], in units: [UInt16], from start: Int) -> Int? {
        guard start >= 0, start + needle.count <= units.count else { return nil }
        if needle.isEmpty { return start }
        var index = start
        while index + needle.count <= units.count {
            if units[index] == needle[0], units[index..<(index + needle.count)].elementsEqual(needle) {
                return index
            }
            index += 1
        }
        return nil
    }

    func installString() {
        let stringPrototype = stringPrototype
        let string = constructor("String", 1, prototype: stringPrototype) {
            interpreter,
            _,
            arguments,
            newTarget in
            if newTarget == nil, case .symbol(let symbol) = arguments.at(0) {
                return .string(symbol.description)
            }
            let value = JSValue.string(
                arguments.isEmpty ? JSString("") : try interpreter.toJSString(arguments[0])
            )
            guard let newTarget else { return value }
            let prototype = try interpreter.prototype(forNew: newTarget, default: stringPrototype)
            return .object(interpreter.makeWrapper(value, prototype: prototype, kind: .string))
        }
        method(string, "fromCharCode", 1) { interpreter, _, arguments, _ in
            let units = try arguments.map { UInt16(truncatingIfNeeded: try interpreter.toUint32($0)) }
            return JSInterpreter.text(units)
        }

        for name in ["toString", "valueOf"] {
            method(stringPrototype, name, 0) { _, this, _, _ in
                if case .string = this { return this }
                if case .object(let object) = this, object.kind == .string, let value = object.primitive {
                    return value
                }
                throw JSError.type("String.prototype.\(name) requires a string")
            }
        }
        method(stringPrototype, "charAt", 1) { interpreter, this, arguments, _ in
            let text = try interpreter.thisString(this, "String.prototype.charAt")
            let position = try interpreter.toIntegerOrInfinity(arguments.at(0))
            guard let index = Int(exactly: position),
                let character = text.character(at: index, cache: &interpreter.codeUnits)
            else { return .string("") }
            return .string(character)
        }
        let codeUnit: JSDirectBody = { arguments, count, result, interpreter in
            guard let unit = JSDirect.codeUnit(arguments, count, interpreter) else { return false }
            return JSDirect.store(.number(Double(unit)), in: result)
        }
        method(stringPrototype, "charCodeAt", 1, direct: codeUnit) { interpreter, this, arguments, _ in
            let text = try interpreter.thisString(this, "String.prototype.charCodeAt")
            let position = try interpreter.toIntegerOrInfinity(arguments.at(0))
            guard let index = Int(exactly: position),
                let unit = text.codeUnit(at: index, cache: &interpreter.codeUnits)
            else { return .number(.nan) }
            return .number(Double(unit))
        }
        method(stringPrototype, "indexOf", 1) { interpreter, this, arguments, _ in
            let units = try interpreter.thisString(this, "String.prototype.indexOf").utf16
            let needle = try interpreter.toJSString(arguments.at(0)).utf16
            let start = min(max(try interpreter.toIntegerOrInfinity(arguments.at(1)), 0), Double(units.count))
            return .number(Double(JSInterpreter.firstIndex(of: needle, in: units, from: Int(start)) ?? -1))
        }
        method(stringPrototype, "lastIndexOf", 1) { interpreter, this, arguments, _ in
            let units = try interpreter.thisString(this, "String.prototype.lastIndexOf").utf16
            let needle = try interpreter.toJSString(arguments.at(0)).utf16
            let number = try interpreter.toNumber(arguments.at(1))
            let limit = number.isNaN ? Double.infinity : JSNumber.toIntegerOrInfinity(number)
            var index = Int(min(max(limit, 0), Double(units.count - needle.count)))
            while index >= 0 {
                if units[index..<(index + needle.count)].elementsEqual(needle) {
                    return .number(Double(index))
                }
                index -= 1
            }
            return .number(-1)
        }
        method(stringPrototype, "includes", 1) { interpreter, this, arguments, _ in
            let units = try interpreter.thisString(this, "String.prototype.includes").utf16
            guard try !interpreter.isRegExp(arguments.at(0)) else {
                throw JSError.type("String.prototype.includes does not accept a regular expression")
            }
            let needle = try interpreter.toJSString(arguments.at(0)).utf16
            let start = min(max(try interpreter.toIntegerOrInfinity(arguments.at(1)), 0), Double(units.count))
            return .boolean(JSInterpreter.firstIndex(of: needle, in: units, from: Int(start)) != nil)
        }
        method(stringPrototype, "startsWith", 1) { interpreter, this, arguments, _ in
            let units = try interpreter.thisString(this, "String.prototype.startsWith").utf16
            guard try !interpreter.isRegExp(arguments.at(0)) else {
                throw JSError.type("String.prototype.startsWith does not accept a regular expression")
            }
            let needle = try interpreter.toJSString(arguments.at(0)).utf16
            let start = Int(
                min(max(try interpreter.toIntegerOrInfinity(arguments.at(1)), 0), Double(units.count))
            )
            return .boolean(units[start...].starts(with: needle))
        }
        method(stringPrototype, "endsWith", 1) { interpreter, this, arguments, _ in
            let units = try interpreter.thisString(this, "String.prototype.endsWith").utf16
            guard try !interpreter.isRegExp(arguments.at(0)) else {
                throw JSError.type("String.prototype.endsWith does not accept a regular expression")
            }
            let needle = try interpreter.toJSString(arguments.at(0)).utf16
            let count = Double(units.count)
            let end = Int(try interpreter.relativeEnd(arguments.at(1), count: count))
            return .boolean(end >= needle.count && units[(end - needle.count)..<end].elementsEqual(needle))
        }
        method(stringPrototype, "slice", 2) { interpreter, this, arguments, _ in
            let units = try interpreter.thisString(this, "String.prototype.slice").utf16
            let count = Double(units.count)
            let start = Int(try interpreter.relativeIndex(arguments.at(0), length: count, fallback: 0))
            let end = Int(try interpreter.relativeIndex(arguments.at(1), length: count, fallback: count))
            return start < end ? JSInterpreter.text(units[start..<end]) : .string("")
        }
        method(stringPrototype, "substring", 2) { interpreter, this, arguments, _ in
            let units = try interpreter.thisString(this, "String.prototype.substring").utf16
            let count = Double(units.count)
            let start = Int(min(max(try interpreter.toIntegerOrInfinity(arguments.at(0)), 0), count))
            let end = Int(try interpreter.relativeEnd(arguments.at(1), count: count))
            return JSInterpreter.text(units[min(start, end)..<max(start, end)])
        }
        method(stringPrototype, "substr", 2) { interpreter, this, arguments, _ in
            let units = try interpreter.thisString(this, "String.prototype.substr").utf16
            let count = Double(units.count)
            let start = try interpreter.relativeIndex(arguments.at(0), length: count, fallback: 0)
            var length = count - start
            if case .undefined = arguments.at(1) {
            } else {
                length = min(max(try interpreter.toIntegerOrInfinity(arguments.at(1)), 0), count - start)
            }
            return length > 0 ? JSInterpreter.text(units[Int(start)..<Int(start + length)]) : .string("")
        }
        let trims: [(String, Bool, Bool)] = [
            ("trim", true, true), ("trimStart", true, false), ("trimEnd", false, true),
        ]
        for (name, leading, trailing) in trims {
            method(stringPrototype, name, 0) { interpreter, this, _, _ in
                let value = try interpreter.thisString(this, "String.prototype.\(name)")
                var units = value.utf16[...]
                while leading, let first = units.first, let scalar = Unicode.Scalar(first),
                    JSNumber.isWhitespaceOrLineTerminator(scalar)
                { units = units.dropFirst() }
                while trailing, let last = units.last, let scalar = Unicode.Scalar(last),
                    JSNumber.isWhitespaceOrLineTerminator(scalar)
                { units = units.dropLast() }
                return units.count == value.length ? .string(value) : JSInterpreter.text(units)
            }
        }
        method(stringPrototype, "concat", 1) { interpreter, this, arguments, _ in
            var result = JSValue.string(try interpreter.thisString(this, "String.prototype.concat"))
            for argument in arguments {
                guard case .string(let text) = result else { break }
                result = try interpreter.concatenate(text, try interpreter.toJSString(argument))
            }
            return result
        }
        method(stringPrototype, "repeat", 1) { interpreter, this, arguments, _ in
            let text = try interpreter.thisString(this, "String.prototype.repeat")
            let count = try interpreter.toIntegerOrInfinity(arguments.at(0))
            guard count >= 0, count.isFinite else { throw JSError.range("invalid repeat count") }
            guard !text.isEmpty, count > 0 else { return .string("") }
            guard let count = Int(exactly: count),
                count <= JSInterpreter.maximumMaterializedBytes / text.byteCount
            else {
                throw JSError.range("invalid string length")
            }
            if text.isWellFormed { return .string(String(repeating: text.text, count: count)) }
            return JSInterpreter.text(repeatElement(text.utf16, count: count).joined())
        }
        installStringText(string)
    }

    /// Clamps an optional end position argument to `0...count`. `undefined` means `count`.
    private func relativeEnd(_ value: JSValue, count: Double) throws -> Double {
        if case .undefined = value { return count }
        return min(max(try toIntegerOrInfinity(value), 0), count)
    }
}
