import Foundation

extension JSInterpreter {
    private func key(_ index: Double) -> String {
        index < 1e15 ? String(Int(index)) : JSNumber.string(from: index)
    }

    /// `Set(O, P, V, true)`.
    private func setOrThrow(_ object: JSObject, _ key: String, _ value: JSValue) throws {
        guard try set(object, key, value, receiver: .object(object)) else {
            throw JSError.type("cannot assign to read-only property '\(key)'")
        }
    }

    private func deleteOrThrow(_ object: JSObject, _ key: String) throws {
        guard deleteProperty(object, key) else { throw JSError.type("cannot delete property '\(key)'") }
    }

    private func setLength(_ object: JSObject, _ length: Double) throws {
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

    // MARK: Array

    func installArray() {
        let arrayPrototype = arrayPrototype
        let array = constructor("Array", 1, prototype: arrayPrototype) {
            interpreter, _, arguments, newTarget in
            let result = interpreter.makeArray()
            result.prototype = try interpreter.prototype(forNew: newTarget, default: arrayPrototype)
            if arguments.count == 1, case .number(let length) = arguments[0] {
                guard Double(JSNumber.toUint32(length)) == length else {
                    throw JSError.range("invalid array length")
                }
                result.arrayLength = Int(length)
            } else {
                result.elements = arguments
                result.arrayLength = arguments.count
            }
            return .object(result)
        }
        method(array, "isArray", 1) { _, _, arguments, _ in
            if case .object(let object) = arguments.at(0) { return .boolean(object.kind == .array) }
            return .boolean(false)
        }
        method(array, "of", 0) { interpreter, _, arguments, _ in .object(interpreter.makeArray(arguments)) }

        method(arrayPrototype, "push", 1) { interpreter, this, arguments, _ in
            let object = try interpreter.toObject(this)
            var length = try interpreter.lengthOfArrayLike(object)
            for value in arguments {
                try interpreter.setOrThrow(object, interpreter.key(length), value)
                length += 1
            }
            try interpreter.setLength(object, length)
            return .number(length)
        }
        method(arrayPrototype, "pop", 0) { interpreter, this, _, _ in
            let object = try interpreter.toObject(this)
            let length = try interpreter.lengthOfArrayLike(object)
            guard length > 0 else {
                try interpreter.setLength(object, 0)
                return .undefined
            }
            let last = interpreter.key(length - 1)
            let value = try interpreter.get(object, last)
            try interpreter.deleteOrThrow(object, last)
            try interpreter.setLength(object, length - 1)
            return value
        }
        method(arrayPrototype, "shift", 0) { interpreter, this, _, _ in
            let object = try interpreter.toObject(this)
            let length = try interpreter.lengthOfArrayLike(object)
            guard length > 0 else {
                try interpreter.setLength(object, 0)
                return .undefined
            }
            let first = try interpreter.get(object, "0")
            try interpreter.move(object, from: 1, to: 0, count: length - 1)
            try interpreter.deleteOrThrow(object, interpreter.key(length - 1))
            try interpreter.setLength(object, length - 1)
            return first
        }
        method(arrayPrototype, "unshift", 1) { interpreter, this, arguments, _ in
            let object = try interpreter.toObject(this)
            let length = try interpreter.lengthOfArrayLike(object)
            let inserted = Double(arguments.count)
            if inserted > 0 {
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
            let result = interpreter.makeArray()
            var position = 0
            while index < end {
                try interpreter.step()
                let name = interpreter.key(index)
                if interpreter.hasProperty(object, name) {
                    result.defineOwn(
                        String(position), JSProperty(slot: .data(try interpreter.get(object, name))))
                }
                index += 1
                position += 1
            }
            result.arrayLength = position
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
            let removed = interpreter.makeArray()
            var offset = 0.0
            while offset < deleteCount {
                try interpreter.step()
                let name = interpreter.key(start + offset)
                if interpreter.hasProperty(object, name) {
                    removed.defineOwn(
                        interpreter.key(offset), JSProperty(slot: .data(try interpreter.get(object, name))))
                }
                offset += 1
            }
            removed.arrayLength = Int(deleteCount)
            let inserted = Double(items.count)
            let tail = length - start - deleteCount
            if inserted != deleteCount {
                try interpreter.move(object, from: start + deleteCount, to: start + inserted, count: tail)
                var index = length
                while index > length - deleteCount + inserted {
                    try interpreter.step()
                    try interpreter.deleteOrThrow(object, interpreter.key(index - 1))
                    index -= 1
                }
            }
            for (index, value) in items.enumerated() {
                try interpreter.setOrThrow(object, interpreter.key(start + Double(index)), value)
            }
            try interpreter.setLength(object, length - deleteCount + inserted)
            return .object(removed)
        }
        method(arrayPrototype, "concat", 1) { interpreter, this, arguments, _ in
            let result = interpreter.makeArray()
            var position = 0.0
            for item in [.object(try interpreter.toObject(this))] + arguments {
                guard case .object(let source) = item, source.kind == .array else {
                    result.defineOwn(interpreter.key(position), JSProperty(slot: .data(item)))
                    position += 1
                    continue
                }
                let length = try interpreter.lengthOfArrayLike(source)
                var index = 0.0
                while index < length {
                    try interpreter.step()
                    let name = interpreter.key(index)
                    if interpreter.hasProperty(source, name) {
                        result.defineOwn(
                            interpreter.key(position + index),
                            JSProperty(slot: .data(try interpreter.get(source, name))))
                    }
                    index += 1
                }
                position += length
            }
            guard position <= 4_294_967_295 else { throw JSError.range("invalid array length") }
            result.arrayLength = Int(position)
            return .object(result)
        }
        method(arrayPrototype, "join", 1) { interpreter, this, arguments, _ in
            let object = try interpreter.toObject(this)
            let length = try interpreter.lengthOfArrayLike(object)
            var separator = ","
            if case .undefined = arguments.at(0) {
            } else {
                separator = try interpreter.toString(arguments.at(0))
            }
            var result = ""
            var index = 0.0
            while index < length {
                try interpreter.step()
                if index > 0 { result += separator }
                let element = try interpreter.get(object, interpreter.key(index))
                if !JSInterpreter.isNullish(element) { result += try interpreter.toString(element) }
                guard result.utf8.count <= JSInterpreter.maximumStringLength else {
                    throw JSError.range("invalid string length")
                }
                index += 1
            }
            return .string(result)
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
            var lower = 0.0
            while lower < (length / 2).rounded(.down) {
                try interpreter.step()
                let lowerKey = interpreter.key(lower)
                let upperKey = interpreter.key(length - lower - 1)
                let hasLower = interpreter.hasProperty(object, lowerKey)
                let lowerValue = hasLower ? try interpreter.get(object, lowerKey) : .undefined
                let hasUpper = interpreter.hasProperty(object, upperKey)
                let upperValue = hasUpper ? try interpreter.get(object, upperKey) : .undefined
                if hasUpper {
                    try interpreter.setOrThrow(object, lowerKey, upperValue)
                } else {
                    try interpreter.deleteOrThrow(object, lowerKey)
                }
                if hasLower {
                    try interpreter.setOrThrow(object, upperKey, lowerValue)
                } else {
                    try interpreter.deleteOrThrow(object, upperKey)
                }
                lower += 1
            }
            return .object(object)
        }
        method(arrayPrototype, "indexOf", 1) { interpreter, this, arguments, _ in
            let object = try interpreter.toObject(this)
            let length = try interpreter.lengthOfArrayLike(object)
            var index = try interpreter.relativeIndex(arguments.at(1), length: length, fallback: 0)
            while index < length {
                try interpreter.step()
                let name = interpreter.key(index)
                if interpreter.hasProperty(object, name),
                    JSInterpreter.isStrictlyEqual(try interpreter.get(object, name), arguments.at(0))
                {
                    return .number(index)
                }
                index += 1
            }
            return .number(-1)
        }
        method(arrayPrototype, "lastIndexOf", 1) { interpreter, this, arguments, _ in
            let object = try interpreter.toObject(this)
            let length = try interpreter.lengthOfArrayLike(object)
            var index = length - 1
            if arguments.count > 1 {
                let from = try interpreter.toIntegerOrInfinity(arguments[1])
                index = from < 0 ? length + from : min(from, length - 1)
            }
            while index >= 0 {
                try interpreter.step()
                let name = interpreter.key(index)
                if interpreter.hasProperty(object, name),
                    JSInterpreter.isStrictlyEqual(try interpreter.get(object, name), arguments.at(0))
                {
                    return .number(index)
                }
                index -= 1
            }
            return .number(-1)
        }
        method(arrayPrototype, "includes", 1) { interpreter, this, arguments, _ in
            let object = try interpreter.toObject(this)
            let length = try interpreter.lengthOfArrayLike(object)
            var index = try interpreter.relativeIndex(arguments.at(1), length: length, fallback: 0)
            while index < length {
                try interpreter.step()
                if JSInterpreter.sameValueZero(
                    try interpreter.get(object, interpreter.key(index)), arguments.at(0))
                {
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
                let name = interpreter.key(index)
                if interpreter.hasProperty(object, name) {
                    let value = try interpreter.get(object, name)
                    if case .undefined = value { undefinedCount += 1 } else { values.append(value) }
                }
                index += 1
            }
            let ordered: [JSValue]
            if case .undefined = comparator {
                let keyed = try values.map { ($0, try interpreter.toString($0)) }
                let order = try interpreter.sorted(keyed.indices.map { JSValue.number(Double($0)) }) { a, b in
                    guard case .number(let x) = a, case .number(let y) = b else { return false }
                    return JSText.precedes(keyed[Int(x)].1, keyed[Int(y)].1)
                }
                ordered = order.compactMap {
                    if case .number(let position) = $0 { return keyed[Int(position)].0 }
                    return nil
                }
            } else {
                ordered = try interpreter.sorted(values) { a, b in
                    try interpreter.toNumber(try interpreter.call(comparator, this: .undefined, [a, b])) < 0
                }
            }
            let result = ordered + Array(repeating: JSValue.undefined, count: undefinedCount)
            for (position, value) in result.enumerated() {
                try interpreter.setOrThrow(object, String(position), value)
            }
            var position = Double(result.count)
            while position < length {
                try interpreter.step()
                try interpreter.deleteOrThrow(object, interpreter.key(position))
                position += 1
            }
            return .object(object)
        }
    }

    /// Moves `count` elements between index ranges, preserving holes. Overlapping ranges are handled.
    private func move(_ object: JSObject, from: Double, to: Double, count: Double) throws {
        guard from != to, count > 0 else { return }
        var offset = from > to ? 0.0 : count - 1
        while offset >= 0, offset < count {
            try step()
            let source = key(from + offset)
            let destination = key(to + offset)
            if hasProperty(object, source) {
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
                let output = interpreter.makeArray()
                if kind == .map {
                    guard length <= 4_294_967_295 else { throw JSError.range("invalid array length") }
                    output.arrayLength = Int(length)
                }
                var index = 0.0
                while index < length {
                    try interpreter.step()
                    let key = interpreter.key(index)
                    defer { index += 1 }
                    guard visitsHoles || interpreter.hasProperty(object, key) else { continue }
                    let value = try interpreter.get(object, key)
                    let result = try interpreter.call(
                        callback, this: arguments.at(1), [value, .number(index), .object(object)])
                    let accepted = JSInterpreter.toBoolean(result)
                    switch kind {
                    case .forEach: break
                    case .map: output.defineOwn(key, JSProperty(slot: .data(result)))
                    case .filter:
                        if accepted {
                            output.defineOwn(String(output.arrayLength), JSProperty(slot: .data(value)))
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
                    let key = interpreter.key(index)
                    guard interpreter.hasProperty(object, key) else { continue }
                    let value = try interpreter.get(object, key)
                    if let current = accumulator {
                        accumulator = try interpreter.call(
                            callback, this: .undefined, [current, value, .number(index), .object(object)])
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

    // MARK: String

    private func thisString(_ value: JSValue, _ operation: String) throws -> String {
        if JSInterpreter.isNullish(value) {
            throw JSError.type("\(operation) called on \(value.description)")
        }
        return try toString(value)
    }

    private static func text(_ units: some Sequence<UInt16>) -> JSValue {
        .string(String(decoding: Array(units), as: UTF16.self))
    }

    private static func firstIndex(of needle: [UInt16], in units: [UInt16], from start: Int) -> Int? {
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
            interpreter, _, arguments, newTarget in
            if newTarget == nil, case .symbol(let symbol) = arguments.at(0) {
                return .string(symbol.description)
            }
            let value = JSValue.string(arguments.isEmpty ? "" : try interpreter.toString(arguments[0]))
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
            guard position >= 0, position < Double(text.utf16.count) else { return .string("") }
            return .string(JSText.unit(text, at: Int(position)) ?? "")
        }
        method(stringPrototype, "charCodeAt", 1) { interpreter, this, arguments, _ in
            let units = Array(try interpreter.thisString(this, "String.prototype.charCodeAt").utf16)
            let position = try interpreter.toIntegerOrInfinity(arguments.at(0))
            guard position >= 0, position < Double(units.count) else { return .number(.nan) }
            return .number(Double(units[Int(position)]))
        }
        method(stringPrototype, "indexOf", 1) { interpreter, this, arguments, _ in
            let units = Array(try interpreter.thisString(this, "String.prototype.indexOf").utf16)
            let needle = Array(try interpreter.toString(arguments.at(0)).utf16)
            let start = min(max(try interpreter.toIntegerOrInfinity(arguments.at(1)), 0), Double(units.count))
            return .number(Double(JSInterpreter.firstIndex(of: needle, in: units, from: Int(start)) ?? -1))
        }
        method(stringPrototype, "lastIndexOf", 1) { interpreter, this, arguments, _ in
            let units = Array(try interpreter.thisString(this, "String.prototype.lastIndexOf").utf16)
            let needle = Array(try interpreter.toString(arguments.at(0)).utf16)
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
            let units = Array(try interpreter.thisString(this, "String.prototype.includes").utf16)
            let needle = Array(try interpreter.toString(arguments.at(0)).utf16)
            let start = min(max(try interpreter.toIntegerOrInfinity(arguments.at(1)), 0), Double(units.count))
            return .boolean(JSInterpreter.firstIndex(of: needle, in: units, from: Int(start)) != nil)
        }
        method(stringPrototype, "startsWith", 1) { interpreter, this, arguments, _ in
            let units = Array(try interpreter.thisString(this, "String.prototype.startsWith").utf16)
            let needle = Array(try interpreter.toString(arguments.at(0)).utf16)
            let start = Int(
                min(max(try interpreter.toIntegerOrInfinity(arguments.at(1)), 0), Double(units.count)))
            return .boolean(units[start...].starts(with: needle))
        }
        method(stringPrototype, "endsWith", 1) { interpreter, this, arguments, _ in
            let units = Array(try interpreter.thisString(this, "String.prototype.endsWith").utf16)
            let needle = Array(try interpreter.toString(arguments.at(0)).utf16)
            let count = Double(units.count)
            let end = Int(try interpreter.relativeEnd(arguments.at(1), count: count))
            return .boolean(end >= needle.count && units[(end - needle.count)..<end].elementsEqual(needle))
        }
        method(stringPrototype, "slice", 2) { interpreter, this, arguments, _ in
            let units = Array(try interpreter.thisString(this, "String.prototype.slice").utf16)
            let count = Double(units.count)
            let start = Int(try interpreter.relativeIndex(arguments.at(0), length: count, fallback: 0))
            let end = Int(try interpreter.relativeIndex(arguments.at(1), length: count, fallback: count))
            return start < end ? JSInterpreter.text(units[start..<end]) : .string("")
        }
        method(stringPrototype, "substring", 2) { interpreter, this, arguments, _ in
            let units = Array(try interpreter.thisString(this, "String.prototype.substring").utf16)
            let count = Double(units.count)
            let start = Int(min(max(try interpreter.toIntegerOrInfinity(arguments.at(0)), 0), count))
            let end = Int(try interpreter.relativeEnd(arguments.at(1), count: count))
            return JSInterpreter.text(units[min(start, end)..<max(start, end)])
        }
        method(stringPrototype, "substr", 2) { interpreter, this, arguments, _ in
            let units = Array(try interpreter.thisString(this, "String.prototype.substr").utf16)
            let count = Double(units.count)
            let start = try interpreter.relativeIndex(arguments.at(0), length: count, fallback: 0)
            var length = count - start
            if case .undefined = arguments.at(1) {
            } else {
                length = min(max(try interpreter.toIntegerOrInfinity(arguments.at(1)), 0), count - start)
            }
            return length > 0 ? JSInterpreter.text(units[Int(start)..<Int(start + length)]) : .string("")
        }
        method(stringPrototype, "toLowerCase", 0) { interpreter, this, _, _ in
            .string(try interpreter.thisString(this, "String.prototype.toLowerCase").lowercased())
        }
        method(stringPrototype, "toUpperCase", 0) { interpreter, this, _, _ in
            .string(try interpreter.thisString(this, "String.prototype.toUpperCase").uppercased())
        }
        let trims: [(String, Bool, Bool)] = [
            ("trim", true, true), ("trimStart", true, false), ("trimEnd", false, true),
        ]
        for (name, leading, trailing) in trims {
            method(stringPrototype, name, 0) { interpreter, this, _, _ in
                var scalars = Substring(try interpreter.thisString(this, "String.prototype.\(name)"))
                    .unicodeScalars
                while leading, let first = scalars.first, JSNumber.isWhitespaceOrLineTerminator(first) {
                    scalars.removeFirst()
                }
                while trailing, let last = scalars.last, JSNumber.isWhitespaceOrLineTerminator(last) {
                    scalars.removeLast()
                }
                return .string(String(scalars))
            }
        }
        method(stringPrototype, "concat", 1) { interpreter, this, arguments, _ in
            var result = JSValue.string(try interpreter.thisString(this, "String.prototype.concat"))
            for argument in arguments {
                guard case .string(let text) = result else { break }
                result = try interpreter.concatenate(text, try interpreter.toString(argument))
            }
            return result
        }
        method(stringPrototype, "repeat", 1) { interpreter, this, arguments, _ in
            let text = try interpreter.thisString(this, "String.prototype.repeat")
            let count = try interpreter.toIntegerOrInfinity(arguments.at(0))
            guard count >= 0, count.isFinite else { throw JSError.range("invalid repeat count") }
            guard Double(text.utf8.count) * count <= Double(JSInterpreter.maximumStringLength) else {
                throw JSError.range("invalid string length")
            }
            return .string(String(repeating: text, count: Int(count)))
        }
        method(stringPrototype, "split", 2) { interpreter, this, arguments, _ in
            let text = try interpreter.thisString(this, "String.prototype.split")
            var limit = 4_294_967_295.0
            if case .undefined = arguments.at(1) {
            } else {
                limit = Double(try interpreter.toUint32(arguments.at(1)))
            }
            if limit == 0 { return .object(interpreter.makeArray()) }
            guard case .undefined = arguments.at(0) else {
                let units = Array(text.utf16)
                let separator = Array(try interpreter.toString(arguments.at(0)).utf16)
                var parts: [JSValue] = []
                if separator.isEmpty {
                    for unit in units.prefix(Int(min(limit, Double(units.count)))) {
                        try interpreter.step()
                        parts.append(JSInterpreter.text([unit]))
                    }
                    return .object(interpreter.makeArray(parts))
                }
                var start = 0
                while let match = JSInterpreter.firstIndex(of: separator, in: units, from: start) {
                    try interpreter.step()
                    parts.append(JSInterpreter.text(units[start..<match]))
                    if Double(parts.count) >= limit { return .object(interpreter.makeArray(parts)) }
                    start = match + separator.count
                }
                parts.append(JSInterpreter.text(units[start...]))
                return .object(interpreter.makeArray(parts))
            }
            return .object(interpreter.makeArray([.string(text)]))
        }
        method(stringPrototype, "replace", 2) { interpreter, this, arguments, _ in
            let text = try interpreter.thisString(this, "String.prototype.replace")
            let units = Array(text.utf16)
            let pattern = Array(try interpreter.toString(arguments.at(0)).utf16)
            let replacer = arguments.at(1)
            let template = JSInterpreter.isCallable(replacer) ? "" : try interpreter.toString(replacer)
            guard let match = JSInterpreter.firstIndex(of: pattern, in: units, from: 0) else {
                return .string(text)
            }
            let matched = String(decoding: pattern, as: UTF16.self)
            var replacement: [UInt16]
            if JSInterpreter.isCallable(replacer) {
                let result = try interpreter.call(
                    replacer, this: .undefined, [.string(matched), .number(Double(match)), .string(text)])
                replacement = Array(try interpreter.toString(result).utf16)
            } else {
                replacement = []
                let source = Array(template.utf16)
                var index = 0
                while index < source.count {
                    let unit = source[index]
                    let next = index + 1 < source.count ? source[index + 1] : 0
                    index += 2
                    switch (unit, next) {
                    case (0x24, 0x24): replacement.append(0x24)
                    case (0x24, 0x26): replacement.append(contentsOf: pattern)
                    case (0x24, 0x60): replacement.append(contentsOf: units[..<match])
                    case (0x24, 0x27): replacement.append(contentsOf: units[(match + pattern.count)...])
                    default:
                        replacement.append(unit)
                        index -= 1
                    }
                }
            }
            return JSInterpreter.text(units[..<match] + replacement + units[(match + pattern.count)...])
        }
    }

    /// Clamps an optional end position argument to `0...count`. `undefined` means `count`.
    private func relativeEnd(_ value: JSValue, count: Double) throws -> Double {
        if case .undefined = value { return count }
        return min(max(try toIntegerOrInfinity(value), 0), count)
    }
}
