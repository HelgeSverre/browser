import Foundation

/// Literals reuse their immutable pattern. Each evaluation still creates
/// a distinct object with its own lastIndex. compile replaces the pattern.
final class JSRegExpState {
    let source: JSString
    let program: JSRegExpProgram
    let flagText: JSString
    /// A match updates `RegExp.$1` and its siblings, unless a subclass created the object.
    let recordsLegacyMatch: Bool

    init(source: JSString, program: JSRegExpProgram, recordsLegacyMatch: Bool = true) {
        self.source = source
        self.program = program
        self.recordsLegacyMatch = recordsLegacyMatch
        self.flagText = JSString(program.flags.text)
    }
}

/// A call can omit a temporary literal only while the entire lookup
/// path is intrinsic. Weak identities must not keep replaced methods alive.
final class JSRegExpIntrinsics {
    /// The flags accessor owns this table. Share it while the accessor
    /// is live instead of loading a separate weak reference for each flag.
    final class FlagGetters {
        struct Entry {
            let name: String
            let key: JSPropertyKey
            let letter: Character
            let function: JSObject
        }

        let entries: [Entry]

        init(_ entries: [Entry]) {
            self.entries = entries
        }

        func unchanged(on prototype: JSObject) -> Bool {
            entries.allSatisfy { entry in
                guard case .accessor(let getter, _) = prototype.storedProperty(entry.key)?.slot else {
                    return false
                }
                return getter === entry.function
            }
        }
    }

    weak var stringMatch: JSObject?
    weak var match: JSObject?
    weak var exec: JSObject?
    weak var flags: JSObject?
    weak var flagGetters: FlagGetters?

    /// The slots of the properties that a match uses, on prototypes of one shape.
    private struct Places {
        var shape: UInt32 = .max
        var match: UInt32 = 0
        var exec: UInt32 = 0
        var flags: UInt32 = 0
        /// In the order of the entries of the table.
        var getters: [UInt32] = []
    }

    private var places = Places()

    func canMatch(_ prototype: JSObject, symbol: JSSymbol) -> Bool {
        guard let flagGetters else { return false }
        if prototype.shapeID != places.shape {
            guard let found = findPlaces(on: prototype, symbol, flagGetters) else { return false }
            places = found
        }
        func holds(_ slot: UInt32, _ function: JSObject?) -> Bool {
            guard case .object(let object) = prototype.cachedValue(at: slot) else { return false }
            return object === function
        }
        guard holds(places.match, match), holds(places.exec, exec), holds(places.flags, flags) else {
            return false
        }
        let entries = flagGetters.entries
        return entries.indices.allSatisfy { holds(places.getters[$0], entries[$0].function) }
    }

    /// Nil if a property is missing or changed between data and accessor.
    private func findPlaces(on prototype: JSObject, _ symbol: JSSymbol, _ getters: FlagGetters) -> Places? {
        func slot(_ key: JSPropertyKey, isAccessor: Bool) -> UInt32? {
            guard let property = prototype.exposedProperty(JSShapeKey(key)),
                isAccessor ? property.attributes.contains(.accessor) : property.attributes.isData
            else { return nil }
            return property.slot
        }
        guard let match = slot(.symbol(symbol), isAccessor: false),
            let exec = slot("exec", isAccessor: false), let flags = slot("flags", isAccessor: true)
        else { return nil }
        let slots = getters.entries.compactMap { slot($0.key, isAccessor: true) }
        guard slots.count == getters.entries.count else { return nil }
        return Places(
            shape: prototype.observedShapeID(absence: false) ?? .max,
            match: match,
            exec: exec,
            flags: flags,
            getters: slots
        )
    }
}

/// The state of a `RegExp String Iterator`.
final class JSRegExpIteration {
    let matcher: JSObject
    let text: JSString
    let isGlobal: Bool
    let isUnicode: Bool
    var isDone = false

    init(matcher: JSObject, text: JSString, isGlobal: Bool, isUnicode: Bool) {
        self.matcher = matcher
        self.text = text
        self.isGlobal = isGlobal
        self.isUnicode = isUnicode
    }
}

private final class JSObjectBox {
    weak var object: JSObject?
}

extension JSInterpreter {
    // MARK: Abstract operations

    static func compileRegExp(
        _ source: JSString,
        _ flagText: String,
        limits: JSExecutionLimits = JSExecutionLimits()
    ) throws -> JSRegExpProgram {
        guard let flags = JSRegExpFlags(parsing: flagText) else {
            throw JSSyntaxFailure("invalid regular expression flags '\(flagText)'")
        }
        return try JSRegExpProgram(source: source, flags: flags, limits: limits)
    }

    /// `RegExpInitialize`.
    private func initializeRegExp(
        _ object: JSObject,
        _ pattern: JSValue,
        _ flags: JSValue,
        recordsLegacyMatch: Bool = true
    ) throws {
        var source: JSString = ""
        if case .undefined = pattern {} else { source = try toJSString(pattern) }
        var flagText = ""
        if case .undefined = flags {} else { flagText = try toString(flags) }
        do {
            let program = try JSInterpreter.compileRegExp(source, flagText, limits: limits)
            object.regExp = JSRegExpState(
                source: source,
                program: program,
                recordsLegacyMatch: recordsLegacyMatch
            )
        } catch let failure as JSSyntaxFailure {
            throw JSError.syntax(failure.message)
        }
        try setOrThrow(object, "lastIndex", .number(0))
    }

    /// `RegExpAlloc`.
    private func allocateRegExp(prototype: JSObject) -> JSObject {
        let object = makeObject(prototype: prototype, kind: .regExp)
        object.initializeStored(realm.shapes.regExp, CollectionOfOne(.number(0)))
        return object
    }

    /// `RegExpCreate`. Also creates the object of a regular expression literal.
    func makeRegExp(_ pattern: JSValue, _ flags: JSValue) throws -> JSObject {
        let object = allocateRegExp(prototype: regExpPrototype)
        try initializeRegExp(object, pattern, flags)
        return object
    }

    func makeRegExp(_ pattern: JSRegExpState) -> JSObject {
        let object = allocateRegExp(prototype: regExpPrototype)
        object.regExp = pattern
        return object
    }

    /// `IsRegExp`.
    func isRegExp(_ value: JSValue) throws -> Bool {
        guard case .object(let object) = value else { return false }
        let matcher = try get(object, .symbol(symbols.match))
        if case .undefined = matcher { return object.regExp != nil }
        return JSInterpreter.toBoolean(matcher)
    }

    /// `SpeciesConstructor`.
    func speciesConstructor(_ object: JSObject, default fallback: JSObject) throws -> JSObject {
        let constructor = try get(object, "constructor")
        if case .undefined = constructor { return fallback }
        guard case .object(let constructorObject) = constructor else {
            throw JSError.type("the 'constructor' property is not an object")
        }
        let species = try get(constructorObject, .symbol(symbols.species))
        if JSInterpreter.isNullish(species) { return fallback }
        guard case .object(let speciesObject) = species, JSInterpreter.isConstructor(speciesObject) else {
            throw JSError.type("Symbol.species is not a constructor")
        }
        return speciesObject
    }

    static func advanceStringIndex(_ units: [UInt16], _ index: Int, unicode: Bool) -> Int {
        guard unicode, index + 1 < units.count, UTF16.isLeadSurrogate(units[index]),
            UTF16.isTrailSurrogate(units[index + 1])
        else { return index + 1 }
        return index + 2
    }

    /// `ToLength` of a `lastIndex` value, as a position that may lie past the end of any string.
    private func lastIndex(of object: JSObject) throws -> Int {
        Int(min(try toLength(try get(object, "lastIndex")), Double(Int32.max)))
    }

    /// Moves `lastIndex` past an empty match. The index may lie beyond the string.
    private func advanceLastIndex(of object: JSObject, in units: [UInt16], unicode: Bool) throws {
        let index = try toLength(try get(object, "lastIndex"))
        var next = index + 1
        if index < Double(units.count) {
            next = Double(JSInterpreter.advanceStringIndex(units, Int(index), unicode: unicode))
        }
        try setOrThrow(object, "lastIndex", .number(next))
    }

    /// `RegExpBuiltinExec`.
    private func builtinExec(_ object: JSObject, _ state: JSRegExpState, _ text: JSString) throws -> JSValue {
        try search(state.program, text, from: lastIndex(of: object), updating: object)
    }

    /// The receiver is already a primitive and the literal cannot escape
    /// through any user code. Its initial lastIndex is zero.
    func matchLiteral(_ function: JSValue, _ receiver: JSValue, _ argument: JSExpression) throws -> JSValue? {
        guard case .regExp(let pattern) = argument, case .string(let text) = receiver,
            case .object(let method) = function, method === regExpIntrinsics.stringMatch,
            !pattern.program.flags.contains(.global),
            regExpIntrinsics.canMatch(regExpPrototype, symbol: symbols.match)
        else { return nil }
        try step()  // evaluation of the literal
        try checkStack()
        return try search(pattern.program, text, from: 0, updating: nil)
    }

    private func search(
        _ program: JSRegExpProgram,
        _ text: JSString,
        from index: Int,
        updating object: JSObject?
    ) throws -> JSValue {
        if var ascii = text.asciiText {
            return try ascii.withUTF8 { bytes in
                try executePattern(object, program, text, .ascii(bytes), index)
            }
        }
        return try executePattern(object, program, text, .utf16(text.utf16), index)
    }

    private func executePattern(
        _ object: JSObject?,
        _ program: JSRegExpProgram,
        _ text: JSString,
        _ units: JSRegExpProgram.Input,
        _ lastIndex: Int
    ) throws -> JSValue {
        let flags = program.flags
        let isGlobal = flags.contains(.global)
        let isSticky = flags.contains(.sticky)
        let index = isGlobal || isSticky ? lastIndex : 0
        let captures = try program.firstMatch(in: units, from: index) { try self.step() }
        guard let captures else {
            if let object, isGlobal || isSticky { try setOrThrow(object, "lastIndex", .number(0)) }
            return .null
        }
        if let object, isGlobal || isSticky {
            try setOrThrow(object, "lastIndex", .number(Double(captures[1])))
        }
        if object == nil || object?.realm === realm {
            legacyMatch = JSRegExpLegacyMatch(
                input: text,
                text: text,
                captures: captures,
                isAvailable: object?.regExp?.recordsLegacyMatch ?? true
            )
        }

        func range(_ group: Int) -> Range<Int>? {
            captures[group * 2] >= 0 && captures[group * 2 + 1] >= 0
                ? captures[group * 2]..<captures[group * 2 + 1] : nil
        }
        var values: [JSValue] = []
        values.reserveCapacity(program.groupCount + 1)
        var pairs: [JSValue] = []
        for group in 0...program.groupCount {
            if let range = range(group) {
                values.append(.string(units.substring(range)))
                if flags.contains(.hasIndices) {
                    pairs.append(
                        .object(
                            makeArray([.number(Double(range.lowerBound)), .number(Double(range.upperBound))])
                        )
                    )
                }
            } else {
                values.append(.undefined)
                if flags.contains(.hasIndices) { pairs.append(.undefined) }
            }
        }
        // A name that several groups share stands for the one that took part in the match.
        func namedGroups(_ source: [JSValue]) throws -> JSValue {
            var groups: JSObject?
            var defined: Set<String> = []
            for (index, name) in program.groupNames.enumerated() {
                guard let name else { continue }
                if case .undefined = source[index], defined.contains(name) { continue }
                let object = groups ?? makeObject(prototype: nil)
                try createDataProperty(object, name, source[index])
                groups = object
                defined.insert(name)
            }
            return groups.map(JSValue.object) ?? .undefined
        }
        let result = makeArray(values)
        result.initializeStored(
            realm.shapes.matchResult,
            [
                .number(Double(captures[0])), .string(text),
                program.groupCount > 0 ? try namedGroups(values) : .undefined,
            ]
        )
        if flags.contains(.hasIndices) {
            let indices = makeArray(pairs)
            try createDataProperty(indices, "groups", try namedGroups(pairs))
            try createDataProperty(result, "indices", .object(indices))
        }
        return .object(result)
    }

    /// `RegExpExec`.
    func regExpExec(_ object: JSObject, _ text: JSString) throws -> JSValue {
        let exec = try get(object, "exec")
        if case .object(let function) = exec, function === regExpIntrinsics.exec, let state = object.regExp {
            try checkStack()
            return try builtinExec(object, state, text)
        }
        if JSInterpreter.isCallable(exec) {
            let result = try call(exec, this: .object(object), [.string(text)])
            switch result {
            case .object, .null: return result
            default: throw JSError.type("the result of a regular expression's exec must be an object or null")
            }
        }
        guard let state = object.regExp else { throw JSError.type("exec requires a regular expression") }
        return try builtinExec(object, state, text)
    }

    /// `GetSubstitution`.
    func substitution(
        matched: [UInt16],
        text: [UInt16],
        position: Int,
        captures: [JSValue],
        namedCaptures: JSValue,
        template: [UInt16]
    ) throws -> [UInt16] {
        var result: [UInt16] = []
        var index = 0
        let tail = min(position + matched.count, text.count)
        while index < template.count {
            try step()
            let unit = template[index]
            guard unit == 0x24, index + 1 < template.count else {
                result.append(unit)
                index += 1
                continue
            }
            let next = template[index + 1]
            switch next {
            case 0x24:
                result.append(0x24)
                index += 2
            case 0x26:
                result += matched
                index += 2
            case 0x60:
                result += text[..<position]
                index += 2
            case 0x27:
                result += text[tail...]
                index += 2
            case 0x30...0x39:
                var digits = 1
                var number = Int(next - 0x30)
                if index + 2 < template.count, (0x30...0x39).contains(template[index + 2]) {
                    let two = number * 10 + Int(template[index + 2] - 0x30)
                    if two >= 1, two <= captures.count {
                        number = two
                        digits = 2
                    }
                }
                guard number >= 1, number <= captures.count else {
                    result.append(unit)
                    index += 1
                    continue
                }
                if case .string(let capture) = captures[number - 1] { result += capture.utf16 }
                index += 1 + digits
            case 0x3C:
                guard case .object(let groups) = namedCaptures,
                    let close = template[(index + 2)...].firstIndex(of: 0x3E)
                else {
                    result.append(unit)
                    index += 1
                    continue
                }
                let name = JSString(utf16: template[(index + 2)..<close])
                let capture = try get(groups, .string(name))
                if case .undefined = capture {} else { result += try toJSString(capture).utf16 }
                index = close + 1
            default:
                result.append(unit)
                index += 1
            }
        }
        return result
    }

    // MARK: RegExp

    func installRegExp() {
        let prototype = regExpPrototype
        let box = JSObjectBox()
        let constructor = constructor("RegExp", 2, prototype: prototype) {
            interpreter,
            _,
            arguments,
            newTarget in
            let pattern = arguments.at(0)
            let flags = arguments.at(1)
            let patternIsRegExp = try interpreter.isRegExp(pattern)
            if newTarget == nil, patternIsRegExp, case .undefined = flags, case .object(let object) = pattern,
                case .object(let other) = try interpreter.get(object, "constructor"), other === box.object
            {
                return pattern
            }
            var source = pattern
            var flagValue = flags
            if case .object(let object) = pattern, let state = object.regExp {
                source = .string(state.source)
                if case .undefined = flags { flagValue = .string(state.flagText) }
            } else if patternIsRegExp, case .object(let object) = pattern {
                source = try interpreter.get(object, "source")
                if case .undefined = flags { flagValue = try interpreter.get(object, "flags") }
            }
            let target = newTarget ?? box.object
            let object = interpreter.allocateRegExp(
                prototype: try interpreter.prototype(forNew: target, default: prototype)
            )
            try interpreter.initializeRegExp(
                object,
                source,
                flagValue,
                recordsLegacyMatch: target === box.object
            )
            return .object(object)
        }
        box.object = constructor
        defineSpeciesGetter(on: constructor)
        method(constructor, "escape", 1) { _, _, arguments, _ in
            guard case .string(let text) = arguments.at(0) else {
                throw JSError.type("RegExp.escape requires a string")
            }
            return .string(try JSInterpreter.regExpEscape(text))
        }

        func regExp(_ this: JSValue, _ name: String) throws -> JSObject {
            guard case .object(let object) = this else {
                throw JSError.type("RegExp.prototype.\(name) requires an object")
            }
            return object
        }
        @discardableResult
        func accessor(_ name: String, _ body: @escaping JSBuiltinBody) -> JSObject {
            let function = getter(prototype, name, body)
            prototype.defineOwn(
                name,
                JSProperty(
                    slot: .accessor(getter: function, setter: nil),
                    writable: false,
                    enumerable: false
                )
            )
            return function
        }
        @discardableResult
        func symbolMethod(_ symbol: JSSymbol, _ name: String, _ length: Int, _ body: @escaping JSBuiltinBody)
            -> JSObject
        {
            let function = makeBuiltin("[Symbol.\(name)]", length, body)
            prototype.defineOwn(.symbol(symbol), .hidden(.object(function)))
            return function
        }

        let exec = makeBuiltin("exec", 1) { interpreter, this, arguments, _ in
            guard case .object(let object) = this, let state = object.regExp else {
                throw JSError.type("RegExp.prototype.exec requires a regular expression")
            }
            return try interpreter.builtinExec(object, state, try interpreter.toJSString(arguments.at(0)))
        }
        prototype.defineOwn("exec", .hidden(.object(exec)))
        regExpIntrinsics.exec = exec
        method(prototype, "test", 1) { interpreter, this, arguments, _ in
            let object = try regExp(this, "test")
            let result = try interpreter.regExpExec(object, try interpreter.toJSString(arguments.at(0)))
            if case .null = result { return .boolean(false) }
            return .boolean(true)
        }
        method(prototype, "toString", 0) { interpreter, this, _, _ in
            let object = try regExp(this, "toString")
            let source = try interpreter.toJSString(try interpreter.get(object, "source"))
            let flags = try interpreter.toJSString(try interpreter.get(object, "flags"))
            return .string("/" + source + "/" + flags)
        }
        method(prototype, "compile", 2) { interpreter, this, arguments, _ in
            guard case .object(let object) = this, let current = object.regExp else {
                throw JSError.type("RegExp.prototype.compile requires a regular expression")
            }
            var source = arguments.at(0)
            var flags = arguments.at(1)
            if case .object(let other) = source, let state = other.regExp {
                guard case .undefined = flags else {
                    throw JSError.type("flags cannot be given when compiling from a regular expression")
                }
                source = .string(state.source)
                flags = .string(state.flagText)
            }
            try interpreter.initializeRegExp(
                object,
                source,
                flags,
                recordsLegacyMatch: current.recordsLegacyMatch
            )
            return this
        }

        let flagNames = [
            "hasIndices", "global", "ignoreCase", "multiline", "dotAll", "unicode", "unicodeSets", "sticky",
        ]
        let getters = JSRegExpIntrinsics.FlagGetters(
            zip(flagNames, JSRegExpFlags.letters).map { name, entry in
                let (letter, flag) = entry
                let function = getter(prototype, name) { _, this, _, _ in
                    let object = try regExp(this, name)
                    if let state = object.regExp { return .boolean(state.program.flags.contains(flag)) }
                    if object === prototype { return .undefined }
                    throw JSError.type("RegExp.prototype.\(name) requires a regular expression")
                }
                return .init(name: name, key: .string(name), letter: letter, function: function)
            }
        )
        regExpIntrinsics.flagGetters = getters
        regExpIntrinsics.flags = accessor("flags") { interpreter, this, _, _ in
            let object = try regExp(this, "flags")
            // Without another own property, unchanged intrinsic getters can read the flags together.
            if let state = object.regExp, object.prototype === prototype,
                object.shape === interpreter.realm.shapes.regExp,
                getters.unchanged(on: prototype)
            {
                return .string(state.flagText)
            }
            var text = ""
            for entry in getters.entries
            where JSInterpreter.toBoolean(try interpreter.get(object, entry.name)) {
                text.append(entry.letter)
            }
            return .string(text)
        }
        for entry in getters.entries {
            prototype.defineOwn(
                entry.name,
                JSProperty(
                    slot: .accessor(getter: entry.function, setter: nil),
                    writable: false,
                    enumerable: false
                )
            )
        }
        accessor("source") { _, this, _, _ in
            let object = try regExp(this, "source")
            if let state = object.regExp { return .string(JSInterpreter.escapedSource(state.source)) }
            if object === prototype { return .string("(?:)") }
            throw JSError.type("RegExp.prototype.source requires a regular expression")
        }

        regExpIntrinsics.match = symbolMethod(symbols.match, "match", 1) { interpreter, this, arguments, _ in
            let object = try regExp(this, "[Symbol.match]")
            let text = try interpreter.toJSString(arguments.at(0))
            let flags = try interpreter.toString(try interpreter.get(object, "flags"))
            guard flags.contains("g") else { return try interpreter.regExpExec(object, text) }
            let isUnicode = flags.contains("u") || flags.contains("v")
            try interpreter.setOrThrow(object, "lastIndex", .number(0))
            let units = text.utf16
            var matches: [JSValue] = []
            while case .object(let result) = try interpreter.regExpExec(object, text) {
                try interpreter.step()
                let matched = try interpreter.toJSString(try interpreter.get(result, "0"))
                matches.append(.string(matched))
                if matched.isEmpty {
                    try interpreter.advanceLastIndex(of: object, in: units, unicode: isUnicode)
                }
            }
            return matches.isEmpty ? .null : .object(interpreter.makeArray(matches))
        }

        let iteratorPrototype = makeObject(
            prototype: self.prototype(of: arrayIteratorPrototypeObject) ?? objectPrototype
        )
        method(iteratorPrototype, "next", 0) { interpreter, this, _, _ in
            guard case .object(let object) = this, let state = object.regExpIteration else {
                throw JSError.type("next requires a RegExp String Iterator")
            }
            if state.isDone { return interpreter.iteratorResult(.undefined, done: true) }
            guard case .object(let result) = try interpreter.regExpExec(state.matcher, state.text) else {
                state.isDone = true
                return interpreter.iteratorResult(.undefined, done: true)
            }
            guard state.isGlobal else {
                state.isDone = true
                return interpreter.iteratorResult(.object(result), done: false)
            }
            if try interpreter.toJSString(try interpreter.get(result, "0")).isEmpty {
                try interpreter.advanceLastIndex(
                    of: state.matcher,
                    in: state.text.utf16,
                    unicode: state.isUnicode
                )
            }
            return interpreter.iteratorResult(.object(result), done: false)
        }
        defineTag(iteratorPrototype, "RegExp String Iterator")

        symbolMethod(symbols.matchAll, "matchAll", 1) { interpreter, this, arguments, _ in
            let object = try regExp(this, "[Symbol.matchAll]")
            let text = try interpreter.toJSString(arguments.at(0))
            let species = try interpreter.speciesConstructor(object, default: constructor)
            let flags = try interpreter.toString(try interpreter.get(object, "flags"))
            guard case .object(let matcher) = try interpreter.construct(species, [this, .string(flags)])
            else {
                throw JSError.type("the species constructor did not return an object")
            }
            let index = try interpreter.toLength(try interpreter.get(object, "lastIndex"))
            try interpreter.setOrThrow(matcher, "lastIndex", .number(index))
            let iterator = interpreter.makeObject(prototype: iteratorPrototype)
            iterator.regExpIteration = JSRegExpIteration(
                matcher: matcher,
                text: text,
                isGlobal: flags.contains("g"),
                isUnicode: flags.contains("u") || flags.contains("v")
            )
            return .object(iterator)
        }

        symbolMethod(symbols.replace, "replace", 2) { interpreter, this, arguments, _ in
            let object = try regExp(this, "[Symbol.replace]")
            let text = try interpreter.toJSString(arguments.at(0))
            let units = text.utf16
            var replaceValue = arguments.at(1)
            let isFunctional = JSInterpreter.isCallable(replaceValue)
            if !isFunctional { replaceValue = .string(try interpreter.toJSString(replaceValue)) }
            let flags = try interpreter.toString(try interpreter.get(object, "flags"))
            let isGlobal = flags.contains("g")
            let isUnicode = flags.contains("u") || flags.contains("v")
            if isGlobal { try interpreter.setOrThrow(object, "lastIndex", .number(0)) }
            var results: [JSObject] = []
            while case .object(let result) = try interpreter.regExpExec(object, text) {
                try interpreter.step()
                results.append(result)
                guard isGlobal else { break }
                if try interpreter.toJSString(try interpreter.get(result, "0")).isEmpty {
                    try interpreter.advanceLastIndex(of: object, in: units, unicode: isUnicode)
                }
            }
            var accumulated: [UInt16] = []
            var nextPosition = 0
            for result in results {
                let count = max(try interpreter.lengthOfArrayLike(result) - 1, 0)
                let matched = try interpreter.toJSString(try interpreter.get(result, "0")).utf16
                let rawPosition = try interpreter.toIntegerOrInfinity(try interpreter.get(result, "index"))
                let position = Int(max(min(rawPosition, Double(units.count)), 0))
                var captures: [JSValue] = []
                for group in stride(from: 1.0, through: count, by: 1) {
                    try interpreter.step()
                    let capture = try interpreter.get(result, JSNumber.string(from: group))
                    if case .undefined = capture {
                        captures.append(.undefined)
                    } else {
                        captures.append(.string(try interpreter.toJSString(capture)))
                    }
                }
                var namedCaptures = try interpreter.get(result, "groups")
                let replacement: [UInt16]
                if isFunctional {
                    var callArguments = [JSValue.string(JSString(utf16: matched))] + captures
                    callArguments += [.number(Double(position)), .string(text)]
                    if case .undefined = namedCaptures {} else { callArguments.append(namedCaptures) }
                    let value = try interpreter.call(replaceValue, this: .undefined, callArguments)
                    replacement = try interpreter.toJSString(value).utf16
                } else {
                    if case .undefined = namedCaptures {
                    } else {
                        namedCaptures = .object(try interpreter.toObject(namedCaptures))
                    }
                    guard case .string(let template) = replaceValue else { continue }
                    replacement = try interpreter.substitution(
                        matched: matched,
                        text: units,
                        position: position,
                        captures: captures,
                        namedCaptures: namedCaptures,
                        template: template.utf16
                    )
                }
                if position >= nextPosition {
                    accumulated += units[nextPosition..<position]
                    accumulated += replacement
                    nextPosition = position + matched.count
                }
            }
            if nextPosition < units.count { accumulated += units[nextPosition...] }
            return .string(JSString(utf16: accumulated))
        }

        symbolMethod(symbols.search, "search", 1) { interpreter, this, arguments, _ in
            let object = try regExp(this, "[Symbol.search]")
            let text = try interpreter.toJSString(arguments.at(0))
            let previous = try interpreter.get(object, "lastIndex")
            if !JSInterpreter.sameValue(previous, .number(0)) {
                try interpreter.setOrThrow(object, "lastIndex", .number(0))
            }
            let result = try interpreter.regExpExec(object, text)
            let current = try interpreter.get(object, "lastIndex")
            if !JSInterpreter.sameValue(current, previous) {
                try interpreter.setOrThrow(object, "lastIndex", previous)
            }
            guard case .object(let match) = result else { return .number(-1) }
            return try interpreter.get(match, "index")
        }

        symbolMethod(symbols.split, "split", 2) { interpreter, this, arguments, _ in
            let object = try regExp(this, "[Symbol.split]")
            let text = try interpreter.toJSString(arguments.at(0))
            let units = text.utf16
            let species = try interpreter.speciesConstructor(object, default: constructor)
            let flags = try interpreter.toString(try interpreter.get(object, "flags"))
            let isUnicode = flags.contains("u") || flags.contains("v")
            let newFlags = flags.contains("y") ? flags : flags + "y"
            guard case .object(let splitter) = try interpreter.construct(species, [this, .string(newFlags)])
            else { throw JSError.type("the species constructor did not return an object") }
            var limit = 4_294_967_295.0
            if case .undefined = arguments.at(1) {
            } else {
                limit = Double(try interpreter.toUint32(arguments.at(1)))
            }
            if limit == 0 { return .object(interpreter.makeArray()) }
            if units.isEmpty {
                if case .null = try interpreter.regExpExec(splitter, text) {
                    return .object(interpreter.makeArray([.string(text)]))
                }
                return .object(interpreter.makeArray())
            }
            var parts: [JSValue] = []
            var start = 0
            var cursor = 0
            while cursor < units.count {
                try interpreter.step()
                try interpreter.setOrThrow(splitter, "lastIndex", .number(Double(cursor)))
                guard case .object(let match) = try interpreter.regExpExec(splitter, text) else {
                    cursor = JSInterpreter.advanceStringIndex(units, cursor, unicode: isUnicode)
                    continue
                }
                let end = min(try interpreter.lastIndex(of: splitter), units.count)
                if end == start {
                    cursor = JSInterpreter.advanceStringIndex(units, cursor, unicode: isUnicode)
                    continue
                }
                parts.append(.string(JSString(utf16: units[start..<cursor])))
                if Double(parts.count) == limit { return .object(interpreter.makeArray(parts)) }
                start = end
                let count = max(try interpreter.lengthOfArrayLike(match) - 1, 0)
                for group in stride(from: 1.0, through: count, by: 1) {
                    parts.append(try interpreter.get(match, JSNumber.string(from: group)))
                    if Double(parts.count) == limit { return .object(interpreter.makeArray(parts)) }
                }
                cursor = start
            }
            parts.append(.string(JSString(utf16: units[start...])))
            return .object(interpreter.makeArray(parts))
        }

        installStringPatternMethods()
    }

    /// `RegExp.escape` / `EncodeForRegExpEscape`.
    static func regExpEscape(_ text: JSString) throws -> JSString {
        var result = ""
        result.reserveCapacity(text.length)
        var isFirst = true
        for codePoint in text.codePoints {
            if isFirst {
                isFirst = false
                if (0x30...0x39).contains(codePoint) || (0x41...0x5A).contains(codePoint)
                    || (0x61...0x7A).contains(codePoint)
                {
                    result += "\\x" + String(codePoint, radix: 16)
                    continue
                }
            }
            switch codePoint {
            // SyntaxCharacter and SOLIDUS (/).
            case 0x5E, 0x24, 0x5C, 0x2E, 0x2A, 0x2B, 0x3F, 0x28, 0x29, 0x5B, 0x5D, 0x7B, 0x7D, 0x7C, 0x2F:
                result.append("\\")
                result.unicodeScalars.append(Unicode.Scalar(codePoint)!)
            // ControlEscape.
            case 0x09: result += "\\t"
            case 0x0A: result += "\\n"
            case 0x0B: result += "\\v"
            case 0x0C: result += "\\f"
            case 0x0D: result += "\\r"
            // Other ASCII punctuators: , - = < > # & ! % : ; @ ~ ' ` "
            case 0x2C, 0x2D, 0x3D, 0x3C, 0x3E, 0x23, 0x26, 0x21, 0x25, 0x3A, 0x3B, 0x40, 0x7E, 0x27, 0x60,
                0x22:
                result += "\\x" + String(codePoint, radix: 16)
            // Lone surrogates.
            case 0xD800...0xDFFF:
                result += "\\u" + String(codePoint, radix: 16)
            default:
                if let scalar = Unicode.Scalar(codePoint) {
                    if JSNumber.isWhitespaceOrLineTerminator(scalar) {
                        if codePoint <= 0xFF {
                            let hex = String(codePoint, radix: 16)
                            result += hex.count < 2 ? "\\x0" + hex : "\\x" + hex
                        } else {
                            for unit in scalar.utf16 {
                                result += "\\u" + String(UInt32(unit) + 0x10000, radix: 16).dropFirst()
                            }
                        }
                    } else {
                        result.unicodeScalars.append(scalar)
                    }
                }
            }
            guard result.utf8.count <= JSInterpreter.maximumMaterializedBytes else {
                throw JSError.range("invalid string length")
            }
        }
        return JSString(result)
    }

    /// `EscapeRegExpPattern`: a source that reads back as the same pattern between slashes.
    static func escapedSource(_ source: JSString) -> JSString {
        guard !source.isEmpty else { return "(?:)" }
        var result: [UInt16] = []
        var inClass = false
        var isEscaped = false
        for unit in source.utf16 {
            switch unit {
            case 0x0A, 0x0D, 0x2028, 0x2029:
                if !isEscaped { result.append(0x5C) }
                switch unit {
                case 0x0A: result.append(0x6E)
                case 0x0D: result.append(0x72)
                case 0x2028: result.append(contentsOf: "u2028".utf16)
                default: result.append(contentsOf: "u2029".utf16)
                }
            default:
                if !isEscaped {
                    if unit == 0x5B { inClass = true }
                    if unit == 0x5D { inClass = false }
                    if unit == 0x2F && !inClass { result.append(0x5C) }
                }
                result.append(unit)
            }
            isEscaped = unit == 0x5C && !isEscaped
        }
        return JSString(utf16: result)
    }

    // MARK: String methods that take a pattern

    private func installStringPatternMethods() {
        let stringPrototype = stringPrototype

        func coercible(_ this: JSValue, _ name: String) throws {
            if JSInterpreter.isNullish(this) {
                throw JSError.type("String.prototype.\(name) called on \(this.description)")
            }
        }
        /// The method of a pattern argument for a well-known symbol, if the argument is an object.
        func patternMethod(_ pattern: JSValue, _ symbol: JSSymbol) throws -> JSValue? {
            guard case .object(let object) = pattern else { return nil }
            let method = try self.get(object, .symbol(symbol))
            if JSInterpreter.isNullish(method) { return nil }
            guard JSInterpreter.isCallable(method) else {
                throw JSError.type("the pattern method is not a function")
            }
            return method
        }
        func invoke(_ object: JSObject, _ symbol: JSSymbol, _ arguments: [JSValue]) throws -> JSValue {
            try self.call(try self.get(object, .symbol(symbol)), this: .object(object), arguments)
        }
        /// Rejects a regular expression without the `g` flag.
        func requireGlobal(_ pattern: JSValue, _ name: String) throws {
            guard try self.isRegExp(pattern), case .object(let object) = pattern else { return }
            let flags = try self.get(object, "flags")
            if JSInterpreter.isNullish(flags) {
                throw JSError.type("String.prototype.\(name) requires flags")
            }
            guard try self.toString(flags).contains("g") else {
                throw JSError.type("String.prototype.\(name) requires a global regular expression")
            }
        }

        let match = makeBuiltin("match", 1) { interpreter, this, arguments, _ in
            try coercible(this, "match")
            if let matcher = try patternMethod(arguments.at(0), interpreter.symbols.match) {
                return try interpreter.call(matcher, this: arguments.at(0), [this])
            }
            let text = try interpreter.toJSString(this)
            let pattern = try interpreter.makeRegExp(arguments.at(0), .undefined)
            return try invoke(pattern, interpreter.symbols.match, [.string(text)])
        }
        stringPrototype.defineOwn("match", .hidden(.object(match)))
        regExpIntrinsics.stringMatch = match
        method(stringPrototype, "matchAll", 1) { interpreter, this, arguments, _ in
            try coercible(this, "matchAll")
            if !JSInterpreter.isNullish(arguments.at(0)) {
                try requireGlobal(arguments.at(0), "matchAll")
                if let matcher = try patternMethod(arguments.at(0), interpreter.symbols.matchAll) {
                    return try interpreter.call(matcher, this: arguments.at(0), [this])
                }
            }
            let text = try interpreter.toJSString(this)
            let pattern = try interpreter.makeRegExp(arguments.at(0), .string("g"))
            return try invoke(pattern, interpreter.symbols.matchAll, [.string(text)])
        }
        method(stringPrototype, "search", 1) { interpreter, this, arguments, _ in
            try coercible(this, "search")
            if let searcher = try patternMethod(arguments.at(0), interpreter.symbols.search) {
                return try interpreter.call(searcher, this: arguments.at(0), [this])
            }
            let text = try interpreter.toJSString(this)
            let pattern = try interpreter.makeRegExp(arguments.at(0), .undefined)
            return try invoke(pattern, interpreter.symbols.search, [.string(text)])
        }

        func replace(_ name: String, all: Bool) {
            method(stringPrototype, name, 2) { interpreter, this, arguments, _ in
                try coercible(this, name)
                let searchValue = arguments.at(0)
                var replaceValue = arguments.at(1)
                if !JSInterpreter.isNullish(searchValue) {
                    if all { try requireGlobal(searchValue, name) }
                    if let replacer = try patternMethod(searchValue, interpreter.symbols.replace) {
                        return try interpreter.call(replacer, this: searchValue, [this, replaceValue])
                    }
                }
                let text = try interpreter.toJSString(this)
                let units = text.utf16
                let search = try interpreter.toJSString(searchValue).utf16
                let isFunctional = JSInterpreter.isCallable(replaceValue)
                if !isFunctional { replaceValue = .string(try interpreter.toJSString(replaceValue)) }
                var positions: [Int] = []
                var from = 0
                while let found = JSInterpreter.firstIndex(of: search, in: units, from: from) {
                    try interpreter.step()
                    positions.append(found)
                    guard all else { break }
                    from = found + max(search.count, 1)
                }
                var result: [UInt16] = []
                var end = 0
                for position in positions {
                    let replacement: [UInt16]
                    if isFunctional {
                        let value = try interpreter.call(
                            replaceValue,
                            this: .undefined,
                            [
                                .string(JSString(utf16: search)), .number(Double(position)),
                                .string(text),
                            ]
                        )
                        replacement = try interpreter.toJSString(value).utf16
                    } else {
                        guard case .string(let template) = replaceValue else { continue }
                        replacement = try interpreter.substitution(
                            matched: search,
                            text: units,
                            position: position,
                            captures: [],
                            namedCaptures: .undefined,
                            template: template.utf16
                        )
                    }
                    result += units[end..<position]
                    result += replacement
                    end = position + search.count
                }
                result += units[end...]
                return .string(JSString(utf16: result))
            }
        }
        replace("replace", all: false)
        replace("replaceAll", all: true)

        method(stringPrototype, "split", 2) { interpreter, this, arguments, _ in
            try coercible(this, "split")
            if let splitter = try patternMethod(arguments.at(0), interpreter.symbols.split) {
                return try interpreter.call(splitter, this: arguments.at(0), [this, arguments.at(1)])
            }
            let text = try interpreter.toJSString(this)
            var limit = 4_294_967_295.0
            if case .undefined = arguments.at(1) {
            } else {
                limit = Double(try interpreter.toUint32(arguments.at(1)))
            }
            let separator = try interpreter.toJSString(arguments.at(0)).utf16
            if limit == 0 { return .object(interpreter.makeArray()) }
            if case .undefined = arguments.at(0) { return .object(interpreter.makeArray([.string(text)])) }
            let units = text.utf16
            var parts: [JSValue] = []
            if separator.isEmpty {
                for unit in units.prefix(Int(min(limit, Double(units.count)))) {
                    try interpreter.step()
                    parts.append(.string(JSString(utf16: [unit])))
                }
                return .object(interpreter.makeArray(parts))
            }
            var start = 0
            while let match = JSInterpreter.firstIndex(of: separator, in: units, from: start) {
                try interpreter.step()
                parts.append(.string(JSString(utf16: units[start..<match])))
                if Double(parts.count) >= limit { return .object(interpreter.makeArray(parts)) }
                start = match + separator.count
            }
            parts.append(.string(JSString(utf16: units[start...])))
            return .object(interpreter.makeArray(parts))
        }
    }
}
