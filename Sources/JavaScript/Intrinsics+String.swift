import Foundation

/// The direct bodies of string methods, for a receiver that is a string and arguments that need no
/// conversion which can run a script.
extension JSDirect {
    @inline(__always)
    static func string(_ value: UnsafePointer<JSValue>) -> JSString? {
        if case .string(let text) = value.pointee { return text }
        return nil
    }

    /// The receiver if it is a string.
    @inline(__always)
    static func receiver(_ arguments: UnsafeRawPointer) -> JSString? {
        string(arguments.assumingMemoryBound(to: JSValue.self) - 1)
    }

    @inline(__always)
    static func string(_ arguments: UnsafeRawPointer, _ index: Int, of count: Int) -> JSString? {
        guard index < count else { return nil }
        return string(arguments.assumingMemoryBound(to: JSValue.self) + index)
    }

    /// The integer part of an argument, limited to `lowest...highest`. `fallback` stands for an argument
    /// that is missing or undefined. Nil for one that is no number.
    @inline(__always)
    static func integer(
        _ arguments: UnsafeRawPointer,
        _ index: Int,
        of count: Int,
        _ lowest: Int,
        _ highest: Int,
        fallback: Int
    ) -> Int? {
        guard index < count else { return fallback }
        switch (arguments.assumingMemoryBound(to: JSValue.self) + index).pointee {
        case .number(let number):
            if number >= Double(highest) { return highest }
            if number <= Double(lowest) { return lowest }
            return number.isNaN ? min(max(0, lowest), highest) : Int(number)
        case .undefined: return fallback
        default: return nil
        }
    }

    /// The same for an index that counts from the end if it is negative.
    @inline(__always)
    static func relativeIndex(
        _ arguments: UnsafeRawPointer,
        _ index: Int,
        of count: Int,
        _ length: Int,
        fallback: Int
    ) -> Int? {
        integer(arguments, index, of: count, -length, length, fallback: fallback).map {
            $0 < 0 ? $0 + length : $0
        }
    }

    /// A search for the first argument, which is a string, from an index.
    @inline(__always)
    static func search(
        _ arguments: UnsafeRawPointer,
        _ count: Int,
        _ result: UnsafeMutableRawPointer,
        _ operation: (JSString, JSString, Int) -> JSValue
    ) -> Bool {
        guard let text = receiver(arguments), let other = string(arguments, 0, of: count),
            let start = integer(arguments, 1, of: count, 0, text.length, fallback: 0)
        else { return false }
        return store(operation(text, other, start), in: result)
    }

    /// A method that ignores its arguments.
    @inline(__always)
    static func transform(
        _ arguments: UnsafeRawPointer,
        _ result: UnsafeMutableRawPointer,
        _ operation: (JSString) -> JSString
    ) -> Bool {
        guard let text = receiver(arguments) else { return false }
        return store(.string(operation(text)), in: result)
    }

    @inline(__always)
    static func pad(
        _ arguments: UnsafeRawPointer,
        _ count: Int,
        _ result: UnsafeMutableRawPointer,
        atStart: Bool
    ) -> Bool {
        // A longer result can be too long, which is an error.
        guard let text = receiver(arguments), let target = number(arguments, 0, of: count),
            target < 0x10_0000,
            let filler = count < 2 ? JSString.space : string(arguments, 1, of: count)
        else { return false }
        let length = target > 0 ? Int(target) : 0
        guard length > text.length, !filler.isEmpty else { return store(.string(text), in: result) }
        return store(.string(text.padded(to: length, with: filler, atStart: atStart)), in: result)
    }

    /// A longer text goes through the general body, which counts the steps that it takes.
    static let longestText = 0x1000

    @inline(__always)
    static func replace(
        _ arguments: UnsafeRawPointer,
        _ count: Int,
        _ result: UnsafeMutableRawPointer,
        all: Bool
    ) -> Bool {
        guard let text = receiver(arguments), text.length <= longestText,
            let search = string(arguments, 0, of: count), let template = string(arguments, 1, of: count),
            let replaced = text.replacing(search, all: all, with: template)
        else { return false }
        return store(.string(replaced), in: result)
    }
}

extension JSInterpreter {
    func thisString(_ value: JSValue, _ operation: @autoclosure () -> String) throws -> JSString {
        if case .string(let text) = value { return text }
        if JSInterpreter.isNullish(value) {
            throw JSError.type("String.prototype.\(operation()) called on \(value.description)")
        }
        return try toJSString(value)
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
        string.asFunction?.native?.direct = { arguments, count, result, _ in
            if let number = JSDirect.number(arguments, 0, of: count) {
                return JSDirect.store(.string(JSNumber.text(from: number)), in: result)
            }
            if let text = JSDirect.string(arguments, 0, of: count) {
                return JSDirect.store(.string(text), in: result)
            }
            return count > 0
                && JSDirect.storeText(of: arguments.assumingMemoryBound(to: JSValue.self), in: result)
        }
        installStringConstructors(string)
        installStringAccess()
        installStringSearch()
        installStringParts()
        installStringChanges()
    }

    private func installStringConstructors(_ string: JSObject) {
        let fromCharCode: JSDirectBody = { arguments, count, result, _ in
            guard count == 1, let number = JSDirect.number(arguments, 0, of: count) else { return false }
            let unit = UInt16(truncatingIfNeeded: JSNumber.toUint32(number))
            return JSDirect.store(.string(JSString(unit: unit)), in: result)
        }
        method(string, "fromCharCode", 1, direct: fromCharCode) { interpreter, _, arguments, _ in
            let units = try arguments.map { UInt16(truncatingIfNeeded: try interpreter.toUint32($0)) }
            return .string(JSString(utf16: units))
        }
        method(string, "fromCodePoint", 1) { interpreter, _, arguments, _ in
            return try JSTextBuffer.build { result in
                for argument in arguments {
                    let number = try interpreter.toNumber(argument)
                    guard number >= 0, number <= 0x10FFFF, number == number.rounded(.towardZero) else {
                        throw JSError.range("invalid code point")
                    }
                    result.appendCodePoint(UInt32(number))
                }
                return .string(result.string)
            }
        }
        method(string, "raw", 1) { interpreter, _, arguments, _ in
            let cooked = try interpreter.toObject(arguments.at(0))
            let raw = try interpreter.toObject(try interpreter.get(cooked, "raw"))
            let count = try interpreter.lengthOfArrayLike(raw)
            return try JSTextBuffer.build { result in
                var index = 0.0
                while index < count {
                    try interpreter.step()
                    result.append(
                        contentsOf: try interpreter.toJSString(try interpreter.get(raw, String(Int(index))))
                    )
                    guard result.byteCount <= JSInterpreter.maximumMaterializedBytes else {
                        throw JSError.range("invalid string length")
                    }
                    index += 1
                    if index < count, Int(index) < arguments.count {
                        result.append(contentsOf: try interpreter.toJSString(arguments[Int(index)]))
                        guard result.byteCount <= JSInterpreter.maximumMaterializedBytes else {
                            throw JSError.range("invalid string length")
                        }
                    }
                }
                return .string(result.string)
            }
        }
    }

    /// Methods that read characters or the whole value.
    private func installStringAccess() {
        let value: JSDirectBody = { arguments, _, result, _ in JSDirect.transform(arguments, result) { $0 } }
        for name in ["toString", "valueOf"] {
            method(stringPrototype, name, 0, direct: value) { _, this, _, _ in
                if case .string = this { return this }
                if case .object(let object) = this, object.kind == .string, let value = object.primitive {
                    return value
                }
                throw JSError.type("String.prototype.\(name) requires a string")
            }
        }
        let character: JSDirectBody = { arguments, count, result, _ in
            guard let text = JSDirect.receiver(arguments),
                let index = JSDirect.integer(arguments, 0, of: count, -1, text.length, fallback: 0)
            else { return false }
            return JSDirect.store(.string(text.character(at: index) ?? .empty), in: result)
        }
        method(stringPrototype, "charAt", 1, direct: character) { interpreter, this, arguments, _ in
            let text = try interpreter.thisString(this, "charAt")
            let position = try interpreter.toIntegerOrInfinity(arguments.at(0))
            guard let index = Int(exactly: position), let character = text.character(at: index) else {
                return .string("")
            }
            return .string(character)
        }
        let codeUnit: JSDirectBody = { arguments, count, result, _ in
            guard let text = JSDirect.receiver(arguments),
                let index = JSDirect.integer(arguments, 0, of: count, -1, text.length, fallback: 0)
            else { return false }
            return JSDirect.store(.number(text.codeUnit(at: index).map(Double.init) ?? .nan), in: result)
        }
        method(stringPrototype, "charCodeAt", 1, direct: codeUnit) { interpreter, this, arguments, _ in
            let text = try interpreter.thisString(this, "charCodeAt")
            let position = try interpreter.toIntegerOrInfinity(arguments.at(0))
            guard let index = Int(exactly: position), let unit = text.codeUnit(at: index) else {
                return .number(.nan)
            }
            return .number(Double(unit))
        }
        let codePoint: JSDirectBody = { arguments, count, result, _ in
            guard let text = JSDirect.receiver(arguments),
                let index = JSDirect.integer(arguments, 0, of: count, -1, text.length, fallback: 0)
            else { return false }
            return JSDirect.store(
                text.codePoint(at: index).map { .number(Double($0)) } ?? .undefined,
                in: result
            )
        }
        method(stringPrototype, "codePointAt", 1, direct: codePoint) { interpreter, this, arguments, _ in
            let text = try interpreter.thisString(this, "codePointAt")
            let position = try interpreter.toIntegerOrInfinity(arguments.at(0))
            guard let index = Int(exactly: position), let value = text.codePoint(at: index) else {
                return .undefined
            }
            return .number(Double(value))
        }
        let relative: JSDirectBody = { arguments, count, result, _ in
            // An index before the start stays outside of the text.
            guard let text = JSDirect.receiver(arguments), let limit = Optional(text.length + 1),
                let index = JSDirect.integer(arguments, 0, of: count, -limit, limit, fallback: 0)
            else { return false }
            let character = text.character(at: index < 0 ? index + limit - 1 : index)
            return JSDirect.store(character.map(JSValue.string) ?? .undefined, in: result)
        }
        method(stringPrototype, "at", 1, direct: relative) { interpreter, this, arguments, _ in
            let text = try interpreter.thisString(this, "at")
            let count = Double(text.length)
            let relative = try interpreter.toIntegerOrInfinity(arguments.at(0))
            let position = relative >= 0 ? relative : count + relative
            guard position >= 0, position < count else { return .undefined }
            return .string(text.character(at: Int(position)) ?? .empty)
        }
        method(stringPrototype, "isWellFormed", 0) { interpreter, this, _, _ in
            .boolean(try interpreter.thisString(this, "isWellFormed").isWellFormed)
        }
        method(stringPrototype, "toWellFormed", 0) { interpreter, this, _, _ in
            let text = try interpreter.thisString(this, "toWellFormed")
            return .string(text.isWellFormed ? text : JSString(text.text))
        }
    }

    /// Methods that find or compare text.
    private func installStringSearch() {
        let indexOf: JSDirectBody = { arguments, count, result, _ in
            JSDirect.search(arguments, count, result) { text, other, start in
                .number(Double(text.firstIndex(of: other, from: start) ?? -1))
            }
        }
        method(stringPrototype, "indexOf", 1, direct: indexOf) { interpreter, this, arguments, _ in
            let text = try interpreter.thisString(this, "indexOf")
            let other = try interpreter.toJSString(arguments.at(0))
            let start = try interpreter.clampedIndex(arguments.at(1), text.length, fallback: 0)
            return .number(Double(text.firstIndex(of: other, from: start) ?? -1))
        }
        let lastIndexOf: JSDirectBody = { arguments, count, result, _ in
            guard count == 1, let text = JSDirect.receiver(arguments),
                let other = JSDirect.string(arguments, 0, of: count)
            else { return false }
            return JSDirect.store(.number(Double(text.lastIndex(of: other, from: .max) ?? -1)), in: result)
        }
        method(stringPrototype, "lastIndexOf", 1, direct: lastIndexOf) { interpreter, this, arguments, _ in
            let text = try interpreter.thisString(this, "lastIndexOf")
            let other = try interpreter.toJSString(arguments.at(0))
            let number = try interpreter.toNumber(arguments.at(1))
            let limit = number.isNaN ? Double.infinity : JSNumber.toIntegerOrInfinity(number)
            let start = Int(min(max(limit, 0), Double(text.length)))
            return .number(Double(text.lastIndex(of: other, from: start) ?? -1))
        }
        let includes: JSDirectBody = { arguments, count, result, _ in
            JSDirect.search(arguments, count, result) { text, other, start in
                .boolean(text.firstIndex(of: other, from: start) != nil)
            }
        }
        method(stringPrototype, "includes", 1, direct: includes) { interpreter, this, arguments, _ in
            let text = try interpreter.thisString(this, "includes")
            let other = try interpreter.searchString(arguments.at(0), "includes")
            let start = try interpreter.clampedIndex(arguments.at(1), text.length, fallback: 0)
            return .boolean(text.firstIndex(of: other, from: start) != nil)
        }
        let startsWith: JSDirectBody = { arguments, count, result, _ in
            JSDirect.search(arguments, count, result) { text, other, start in
                .boolean(text.contains(other, at: start))
            }
        }
        method(stringPrototype, "startsWith", 1, direct: startsWith) { interpreter, this, arguments, _ in
            let text = try interpreter.thisString(this, "startsWith")
            let other = try interpreter.searchString(arguments.at(0), "startsWith")
            let start = try interpreter.clampedIndex(arguments.at(1), text.length, fallback: 0)
            return .boolean(text.contains(other, at: start))
        }
        let endsWith: JSDirectBody = { arguments, count, result, _ in
            guard count == 1, let text = JSDirect.receiver(arguments),
                let other = JSDirect.string(arguments, 0, of: count)
            else { return false }
            return JSDirect.store(.boolean(text.contains(other, at: text.length - other.length)), in: result)
        }
        method(stringPrototype, "endsWith", 1, direct: endsWith) { interpreter, this, arguments, _ in
            let text = try interpreter.thisString(this, "endsWith")
            let other = try interpreter.searchString(arguments.at(0), "endsWith")
            let end = try interpreter.clampedIndex(arguments.at(1), text.length, fallback: text.length)
            return .boolean(text.contains(other, at: end - other.length))
        }
        let compare: JSDirectBody = { arguments, count, result, interpreter in
            guard count == 1, let text = JSDirect.receiver(arguments),
                let other = JSDirect.string(arguments, 0, of: count)
            else { return false }
            let order = Unmanaged<JSInterpreter>.fromOpaque(interpreter)._withUnsafeGuaranteedRef {
                $0.defaultCollator?.compare(text, other)
            }
            // The first call makes the collator, which can fail.
            guard let order else { return false }
            return JSDirect.store(.number(order), in: result)
        }
        method(stringPrototype, "localeCompare", 1, direct: compare) { interpreter, this, arguments, _ in
            let text = try interpreter.thisString(this, "localeCompare")
            let other = try interpreter.toJSString(arguments.at(0))
            return .number(try interpreter.localeCompare(text, other, arguments.at(1), arguments.at(2)))
        }
    }

    /// Methods that return a part of the text.
    private func installStringParts() {
        let slice: JSDirectBody = { arguments, count, result, _ in
            guard let text = JSDirect.receiver(arguments), let length = Optional(text.length),
                let start = JSDirect.relativeIndex(arguments, 0, of: count, length, fallback: 0),
                let end = JSDirect.relativeIndex(arguments, 1, of: count, length, fallback: length)
            else { return false }
            return JSDirect.store(.string(text.substring(start, max(start, end))), in: result)
        }
        method(stringPrototype, "slice", 2, direct: slice) { interpreter, this, arguments, _ in
            let text = try interpreter.thisString(this, "slice")
            let count = Double(text.length)
            let start = Int(try interpreter.relativeIndex(arguments.at(0), length: count, fallback: 0))
            let end = Int(try interpreter.relativeIndex(arguments.at(1), length: count, fallback: count))
            return .string(text.substring(start, max(start, end)))
        }
        let substring: JSDirectBody = { arguments, count, result, _ in
            guard let text = JSDirect.receiver(arguments), let length = Optional(text.length),
                let start = JSDirect.integer(arguments, 0, of: count, 0, length, fallback: 0),
                let end = JSDirect.integer(arguments, 1, of: count, 0, length, fallback: length)
            else { return false }
            return JSDirect.store(.string(text.substring(min(start, end), max(start, end))), in: result)
        }
        method(stringPrototype, "substring", 2, direct: substring) { interpreter, this, arguments, _ in
            let text = try interpreter.thisString(this, "substring")
            let start = try interpreter.clampedIndex(arguments.at(0), text.length, fallback: 0)
            let end = try interpreter.clampedIndex(arguments.at(1), text.length, fallback: text.length)
            return .string(text.substring(min(start, end), max(start, end)))
        }
        let substr: JSDirectBody = { arguments, count, result, _ in
            guard let text = JSDirect.receiver(arguments), let length = Optional(text.length),
                let start = JSDirect.relativeIndex(arguments, 0, of: count, length, fallback: 0),
                let size = JSDirect.integer(
                    arguments,
                    1,
                    of: count,
                    0,
                    length - start,
                    fallback: length - start
                )
            else { return false }
            return JSDirect.store(.string(text.substring(start, start + size)), in: result)
        }
        method(stringPrototype, "substr", 2, direct: substr) { interpreter, this, arguments, _ in
            let text = try interpreter.thisString(this, "substr")
            let count = Double(text.length)
            let start = Int(try interpreter.relativeIndex(arguments.at(0), length: count, fallback: 0))
            let rest = text.length - start
            let size = try interpreter.clampedIndex(arguments.at(1), rest, fallback: rest)
            return .string(text.substring(start, start + size))
        }
        func trim(_ name: String, _ leading: Bool, _ trailing: Bool, _ direct: @escaping JSDirectBody) {
            method(stringPrototype, name, 0, direct: direct) { interpreter, this, _, _ in
                let text = try interpreter.thisString(this, name)
                return .string(text.trimmed(leading: leading, trailing: trailing))
            }
        }
        trim("trim", true, true) { arguments, _, result, _ in
            JSDirect.transform(arguments, result) { $0.trimmed(leading: true, trailing: true) }
        }
        trim("trimStart", true, false) { arguments, _, result, _ in
            JSDirect.transform(arguments, result) { $0.trimmed(leading: true, trailing: false) }
        }
        trim("trimEnd", false, true) { arguments, _, result, _ in
            JSDirect.transform(arguments, result) { $0.trimmed(leading: false, trailing: true) }
        }
    }

    /// Methods that return other text.
    private func installStringChanges() {
        method(stringPrototype, "concat", 1) { interpreter, this, arguments, _ in
            var result = JSValue.string(try interpreter.thisString(this, "concat"))
            for argument in arguments {
                guard case .string(let text) = result else { break }
                result = try interpreter.concatenate(text, try interpreter.toJSString(argument))
            }
            return result
        }
        method(stringPrototype, "repeat", 1) { interpreter, this, arguments, _ in
            let text = try interpreter.thisString(this, "repeat")
            let count = try interpreter.toIntegerOrInfinity(arguments.at(0))
            guard count >= 0, count.isFinite else { throw JSError.range("invalid repeat count") }
            guard !text.isEmpty, count > 0 else { return .string("") }
            guard let count = Int(exactly: count),
                count <= JSInterpreter.maximumMaterializedBytes / text.byteCount
            else {
                throw JSError.range("invalid string length")
            }
            return .string(text.repeated(count))
        }
        func pad(_ name: String, atStart: Bool, _ direct: @escaping JSDirectBody) {
            method(stringPrototype, name, 1, direct: direct) { interpreter, this, arguments, _ in
                let text = try interpreter.thisString(this, name)
                let target = try interpreter.toLength(arguments.at(0))
                guard target > Double(text.length) else { return .string(text) }
                var filler: JSString = " "
                if case .undefined = arguments.at(1) {
                } else {
                    filler = try interpreter.toJSString(arguments[1])
                }
                guard !filler.isEmpty else { return .string(text) }
                guard Int(target) <= JSInterpreter.maximumMaterializedBytes / MemoryLayout<UInt16>.stride
                else {
                    throw JSError.range("invalid string length")
                }
                return .string(text.padded(to: Int(target), with: filler, atStart: atStart))
            }
        }
        pad("padStart", atStart: true) { arguments, count, result, _ in
            JSDirect.pad(arguments, count, result, atStart: true)
        }
        pad("padEnd", atStart: false) { arguments, count, result, _ in
            JSDirect.pad(arguments, count, result, atStart: false)
        }
        method(stringPrototype, "normalize", 0) { interpreter, this, arguments, _ in
            let text = try interpreter.thisString(this, "normalize")
            if case .undefined = arguments.at(0) { return .string(text.normalized(.composed)) }
            let name = try interpreter.toString(arguments[0])
            guard let form = JSString.NormalizationForm(rawValue: name) else {
                throw JSError.range("invalid normalization form '\(name)'")
            }
            return .string(text.normalized(form))
        }
        // Locale-specific case mappings need locale data, so these use the root mappings.
        let toLower: JSDirectBody = { arguments, _, result, _ in
            JSDirect.transform(arguments, result) { $0.converted(toLower: true) }
        }
        let toUpper: JSDirectBody = { arguments, _, result, _ in
            JSDirect.transform(arguments, result) { $0.converted(toLower: false) }
        }
        for (name, isLower) in [
            ("toLowerCase", true), ("toLocaleLowerCase", true),
            ("toUpperCase", false), ("toLocaleUpperCase", false),
        ] {
            method(stringPrototype, name, 0, direct: isLower ? toLower : toUpper) { interpreter, this, _, _ in
                .string(try interpreter.thisString(this, name).converted(toLower: isLower))
            }
        }
    }

    /// The argument of a method that takes text and no regular expression.
    private func searchString(_ value: JSValue, _ name: String) throws -> JSString {
        guard try !isRegExp(value) else {
            throw JSError.type("String.prototype.\(name) does not accept a regular expression")
        }
        return try toJSString(value)
    }

    /// The integer part of an optional argument, limited to `0...count`.
    private func clampedIndex(_ value: JSValue, _ count: Int, fallback: Int) throws -> Int {
        if case .undefined = value { return fallback }
        return Int(min(max(try toIntegerOrInfinity(value), 0), Double(count)))
    }

    /// The parts of a text between the places where `separator` stands, at most `limit` of them.
    func split(_ text: JSString, _ separator: JSString, limit: UInt32) -> JSObject {
        let limit = Int(limit)
        return text.withViews(separator) { view, separator in
            if separator.count == 0 {
                return makeArray(count: min(limit, view.count)) { .string(JSString(unit: UInt16(view[$0]))) }
            }
            if separator.count == 1, let bytes = view.narrow, let sepBytes = separator.narrow {
                let target = sepBytes[0]
                return withUnsafeTemporaryAllocation(of: Int.self, capacity: 64) { places in
                    func part(_ index: Int, of count: Int) -> JSValue {
                        let start = index == 0 ? 0 : places[index - 1] + 1
                        let end = index < count ? places[index] : view.count
                        return .string(
                            JSString(ascii: UnsafeBufferPointer(start: bytes + start, count: end - start))
                        )
                    }
                    let room = min(limit, places.count)
                    var count = 0
                    var end = 0
                    while count < room, end < view.count {
                        if bytes[end] == target {
                            places[count] = end
                            count += 1
                        }
                        end += 1
                    }
                    if count < room {
                        return makeArray(count: count + 1) { part($0, of: count) }
                    }
                    var parts = (0..<count).map { part($0, of: count) }
                    var start = end
                    while parts.count < limit {
                        var found = -1
                        var cursor = start
                        while cursor < view.count {
                            if bytes[cursor] == target {
                                found = cursor
                                break
                            }
                            cursor += 1
                        }
                        if found < 0 {
                            parts.append(
                                .string(
                                    JSString(
                                        ascii: UnsafeBufferPointer(
                                            start: bytes + start,
                                            count: view.count - start
                                        )
                                    )
                                )
                            )
                            break
                        }
                        parts.append(
                            .string(
                                JSString(
                                    ascii: UnsafeBufferPointer(start: bytes + start, count: found - start)
                                )
                            )
                        )
                        start = found + 1
                    }
                    return makeArray(parts)
                }
            }
            return withUnsafeTemporaryAllocation(of: Int.self, capacity: 64) { places in
                func part(_ index: Int, of count: Int) -> JSValue {
                    let start = index == 0 ? 0 : places[index - 1] + separator.count
                    return .string(view.substring(start, index < count ? places[index] : view.count))
                }
                let room = min(limit, places.count)
                var count = 0
                var end = 0
                while count < room, let place = view.firstIndex(of: separator, from: end) {
                    places[count] = place
                    count += 1
                    end = place + separator.count
                }
                if count < room { return makeArray(count: count + 1) { part($0, of: count) } }
                var parts = (0..<count).map { part($0, of: count) }
                while parts.count < limit {
                    guard let place = view.firstIndex(of: separator, from: end) else {
                        parts.append(.string(view.substring(end, view.count)))
                        break
                    }
                    parts.append(.string(view.substring(end, place)))
                    end = place + separator.count
                }
                return makeArray(parts)
            }
        }
    }

    /// `replace` and `replaceAll` for a string and a function, which runs after all places are found.
    func replace(_ search: JSString, in text: JSString, all: Bool, by function: JSValue) throws -> JSValue {
        var places: [Int] = []
        text.withViews(search) { view, search in
            var start = 0
            while let place = view.firstIndex(of: search, from: start) {
                places.append(place)
                guard all else { break }
                start = place + max(search.count, 1)
            }
        }
        if places.isEmpty { return .string(text) }
        return try JSTextBuffer.build { result in
            var end = 0
            for place in places {
                try step()
                let value = try callBack(function, this: .undefined, count: 3) { index in
                    switch index {
                    case 0: .string(search)
                    case 1: .number(Double(place))
                    default: .string(text)
                    }
                }
                let replacement = try toJSString(value)
                text.withView { result.append($0, from: end, to: place) }
                result.append(contentsOf: replacement)
                guard result.byteCount <= Self.maximumMaterializedBytes else {
                    throw JSError.range("invalid string length")
                }
                end = place + search.length
            }
            text.withView { result.append($0, from: end, to: $0.count) }
            return .string(result.string)
        }
    }
}
