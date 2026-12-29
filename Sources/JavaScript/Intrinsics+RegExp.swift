import Foundation

/// Literals reuse their immutable pattern. Each evaluation still creates
/// a distinct object with its own lastIndex. compile replaces the pattern.
final class JSRegExpState {
    let source: JSString
    let flags: JSRegExpFlags
    let flagText: JSString
    /// A match updates `RegExp.$1` and its siblings, unless a subclass created the object.
    let recordsLegacyMatch: Bool
    /// Compiled program, or nil for a validated literal awaiting its first execution.
    private(set) var compiledProgram: JSRegExpProgram?

    @inline(__always)
    var isCompiled: Bool { compiledProgram != nil }

    @inline(__always)
    var program: JSRegExpProgram {
        guard let compiledProgram else {
            preconditionFailure("regular expression literal was used before compilation")
        }
        return compiledProgram
    }

    init(source: JSString, program: JSRegExpProgram, recordsLegacyMatch: Bool = true) {
        self.source = source
        self.flags = program.flags
        self.compiledProgram = program
        self.recordsLegacyMatch = recordsLegacyMatch
        self.flagText = JSString(program.flags.text)
    }

    /// Creates a validated literal state whose program is compiled on first execution.
    init(source: JSString, flags: JSRegExpFlags, recordsLegacyMatch: Bool = true) {
        self.source = source
        self.flags = flags
        self.compiledProgram = nil
        self.recordsLegacyMatch = recordsLegacyMatch
        self.flagText = JSString(flags.text)
    }

    @discardableResult
    func resolveProgram(
        using compile: (JSString, JSRegExpFlags) throws -> JSRegExpProgram
    ) rethrows -> JSRegExpProgram {
        if let compiledProgram { return compiledProgram }
        let program = try compile(source, flags)
        compiledProgram = program
        return program
    }

    /// The pattern as the constructor of the realm copies it.
    var recordingLegacyMatch: JSRegExpState {
        if recordsLegacyMatch { return self }
        if let compiledProgram { return JSRegExpState(source: source, program: compiledProgram) }
        return JSRegExpState(source: source, flags: flags)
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

    static func validateRegExpLiteral(_ source: JSString, _ flagText: String) throws -> JSRegExpFlags {
        guard let flags = JSRegExpFlags(parsing: flagText) else {
            throw JSSyntaxFailure("invalid regular expression flags '\(flagText)'")
        }
        _ = try JSRegExpParser.parse(
            source,
            flags: flags,
            maximumSourceLength: .max,
            maximumGroups: .max
        )
        return flags
    }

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

    func compileRegExp(_ source: JSString, _ flagText: String) throws -> JSRegExpProgram {
        guard let flags = JSRegExpFlags(parsing: flagText) else {
            throw JSSyntaxFailure("invalid regular expression flags '\(flagText)'")
        }
        return try regExpIntrinsics.compile(source, flags: flags, limits: limits)
    }

    @inline(never)
    func compileRegExpLiteral(_ state: JSRegExpState) throws {
        do {
            try state.resolveProgram { source, flags in
                try regExpIntrinsics.compile(source, flags: flags, limits: limits)
            }
        } catch let failure as JSSyntaxFailure {
            throw JSError.syntax(failure.message)
        }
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
            let program = try compileRegExp(source, flagText)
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

    /// Moves `lastIndex` past an empty match. The index may lie beyond the string.
    private func advanceLastIndex(of object: JSObject, in units: [UInt16], unicode: Bool) throws {
        let index = try toLength(try get(object, "lastIndex"))
        var next = index + 1
        if index < Double(units.count) {
            next = Double(JSInterpreter.advanceStringIndex(units, Int(index), unicode: unicode))
        }
        try setOrThrow(object, "lastIndex", .number(next))
    }

    /// `RegExpExec`.
    func regExpExec(_ object: JSObject, _ text: JSString) throws -> JSValue {
        if let state = plainPattern(object), regExpIntrinsics.execIsIntact {
            return try builtinExec(object, state, text)
        }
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
        func accessor(_ name: String, _ body: @escaping JSBuiltinBody) {
            let function = getter(prototype, name, body)
            prototype.defineOwn(
                name,
                JSProperty(
                    slot: .accessor(getter: function, setter: nil),
                    writable: false,
                    enumerable: false
                )
            )
        }
        func symbolMethod(
            _ symbol: JSSymbol,
            _ name: String,
            _ length: Int,
            _ body: @escaping JSBuiltinBody
        ) {
            let function = makeBuiltin("[Symbol.\(name)]", length, body)
            prototype.defineOwn(.symbol(symbol), .hidden(.object(function)))
        }

        method(prototype, "exec", 1) { interpreter, this, arguments, _ in
            guard case .object(let object) = this, let state = object.regExp else {
                throw JSError.type("RegExp.prototype.exec requires a regular expression")
            }
            return try interpreter.builtinExec(object, state, try interpreter.toJSString(arguments.at(0)))
        }
        method(prototype, "test", 1) { interpreter, this, arguments, _ in
            let object = try regExp(this, "test")
            let text = try interpreter.toJSString(arguments.at(0))
            if let isMatch = try interpreter.builtinTest(object, text) { return .boolean(isMatch) }
            let result = try interpreter.regExpExec(object, text)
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
        for (name, (_, flag)) in zip(flagNames, JSRegExpFlags.letters) {
            accessor(name) { _, this, _, _ in
                let object = try regExp(this, name)
                if let state = object.regExp { return .boolean(state.program.flags.contains(flag)) }
                if object === prototype { return .undefined }
                throw JSError.type("RegExp.prototype.\(name) requires a regular expression")
            }
        }
        accessor("flags") { interpreter, this, _, _ in
            if let state = interpreter.intactPattern(this) { return .string(state.flagText) }
            let object = try regExp(this, "flags")
            var text = ""
            for (name, (letter, _)) in zip(flagNames, JSRegExpFlags.letters)
            where JSInterpreter.toBoolean(try interpreter.get(object, name)) {
                text.append(letter)
            }
            return .string(text)
        }
        accessor("source") { _, this, _, _ in
            let object = try regExp(this, "source")
            if let state = object.regExp { return .string(JSInterpreter.escapedSource(state.source)) }
            if object === prototype { return .string("(?:)") }
            throw JSError.type("RegExp.prototype.source requires a regular expression")
        }

        symbolMethod(symbols.match, "match", 1) { interpreter, this, arguments, _ in
            let object = try regExp(this, "[Symbol.match]")
            let text = try interpreter.toJSString(arguments.at(0))
            if let state = interpreter.intactPattern(this) {
                return try interpreter.match(object, state, text)
            }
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
            if let pattern = interpreter.plainPattern(state.matcher),
                interpreter.regExpIntrinsics.execIsIntact
            {
                let step = try interpreter.nextMatch(state, pattern)
                let result: JSValue? =
                    switch step {
                    case .done: nil
                    case .value(let value): value
                    case .reused: preconditionFailure("unused reuse")
                    }
                state.isDone = result == nil || !state.isGlobal
                return interpreter.iteratorResult(result ?? .undefined, done: result == nil)
            }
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
        if case .data(.object(let nextFn)) = iteratorPrototype.ownProperty("next")?.slot {
            regExpIntrinsics.setIterator(prototype: iteratorPrototype, next: nextFn)
        }

        symbolMethod(symbols.matchAll, "matchAll", 1) { interpreter, this, arguments, _ in
            let object = try regExp(this, "[Symbol.matchAll]")
            let text = try interpreter.toJSString(arguments.at(0))
            if let state = interpreter.intactPattern(this, needsSpecies: true) {
                return .object(interpreter.matchAll(object, state, text, iteratorPrototype))
            }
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
            var replaceValue = arguments.at(1)
            let isFunctional = JSInterpreter.isCallable(replaceValue)
            if !isFunctional { replaceValue = .string(try interpreter.toJSString(replaceValue)) }
            if let state = interpreter.intactPattern(this) {
                return try interpreter.replace(object, state, text, with: replaceValue)
            }
            let units = text.utf16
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
            if let state = interpreter.intactPattern(this) { return try interpreter.search(state, text) }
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
            if let state = interpreter.intactPattern(this, needsSpecies: true) {
                let limit = try interpreter.splitLimit(arguments.at(1))
                return try interpreter.split(state, text, limit: limit)
            }
            let units = text.utf16
            let species = try interpreter.speciesConstructor(object, default: constructor)
            let flags = try interpreter.toString(try interpreter.get(object, "flags"))
            let isUnicode = flags.contains("u") || flags.contains("v")
            let newFlags = flags.contains("y") ? flags : flags + "y"
            guard case .object(let splitter) = try interpreter.construct(species, [this, .string(newFlags)])
            else { throw JSError.type("the species constructor did not return an object") }
            let limit = Double(try interpreter.splitLimit(arguments.at(1)))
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

        let stringMatch = installStringPatternMethods()
        regExpIntrinsics.install(
            prototype: prototype,
            constructor: constructor,
            stringMatch: stringMatch,
            realm
        )
    }

    private static func isStringOrCallable(_ value: JSValue) -> Bool {
        if case .string = value { return true }
        return isCallable(value)
    }

    /// The limit of `split`, which is as large as it can be without the argument.
    private func splitLimit(_ value: JSValue) throws -> UInt32 {
        if case .undefined = value { return .max }
        return try toUint32(value)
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

    /// Returns the function of `match`.
    private func installStringPatternMethods() -> JSObject {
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
            if case .string(let text) = this, let state = interpreter.intactPattern(arguments.at(0)),
                case .object(let object) = arguments.at(0)
            {
                return try interpreter.match(object, state, text)
            }
            try coercible(this, "match")
            if let matcher = try patternMethod(arguments.at(0), interpreter.symbols.match) {
                return try interpreter.call(matcher, this: arguments.at(0), [this])
            }
            let text = try interpreter.toJSString(this)
            let pattern = try interpreter.makeRegExp(arguments.at(0), .undefined)
            return try invoke(pattern, interpreter.symbols.match, [.string(text)])
        }
        stringPrototype.defineOwn("match", .hidden(.object(match)))
        method(stringPrototype, "matchAll", 1) { interpreter, this, arguments, _ in
            if case .string(let text) = this,
                let state = interpreter.intactPattern(arguments.at(0), needsSpecies: true),
                case .object(let object) = arguments.at(0),
                let iteratorProto = interpreter.regExpIntrinsics.iteratorPrototype
            {
                guard state.flags.contains(.global) else {
                    throw JSError.type("String.prototype.matchAll called with a non-global RegExp argument")
                }
                return .object(interpreter.matchAll(object, state, text, iteratorProto))
            }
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
            if case .string(let text) = this, let state = interpreter.intactPattern(arguments.at(0)) {
                return try interpreter.search(state, text)
            }
            try coercible(this, "search")
            if let searcher = try patternMethod(arguments.at(0), interpreter.symbols.search) {
                return try interpreter.call(searcher, this: arguments.at(0), [this])
            }
            let text = try interpreter.toJSString(this)
            let pattern = try interpreter.makeRegExp(arguments.at(0), .undefined)
            return try invoke(pattern, interpreter.symbols.search, [.string(text)])
        }

        func replace(_ name: String, all: Bool, _ direct: @escaping JSDirectBody) {
            method(stringPrototype, name, 2, direct: direct) { interpreter, this, arguments, _ in
                let searchValue = arguments.at(0)
                let replaceValue = arguments.at(1)
                if case .string(let text) = this, let state = interpreter.intactPattern(searchValue),
                    case .object(let object) = searchValue,
                    !all || state.program.flags.contains(.global),
                    JSInterpreter.isStringOrCallable(replaceValue)
                {
                    return try interpreter.replace(object, state, text, with: replaceValue)
                }
                try coercible(this, name)
                if !JSInterpreter.isNullish(searchValue) {
                    if all { try requireGlobal(searchValue, name) }
                    if let replacer = try patternMethod(searchValue, interpreter.symbols.replace) {
                        return try interpreter.call(replacer, this: searchValue, [this, replaceValue])
                    }
                }
                let text = try interpreter.toJSString(this)
                let search = try interpreter.toJSString(searchValue)
                if JSInterpreter.isCallable(replaceValue) {
                    return try interpreter.replace(search, in: text, all: all, by: replaceValue)
                }
                let template = try interpreter.toJSString(replaceValue)
                try interpreter.step(count: text.length)
                guard let result = text.replacing(search, all: all, with: template) else {
                    throw JSError.range("invalid string length")
                }
                return .string(result)
            }
        }
        replace("replace", all: false) { arguments, count, result, _ in
            JSDirect.replace(arguments, count, result, all: false)
        }
        replace("replaceAll", all: true) { arguments, count, result, _ in
            JSDirect.replace(arguments, count, result, all: true)
        }

        let split: JSDirectBody = { arguments, count, result, interpreter in
            // Longer texts are split where the steps can be counted.
            guard count == 1, let text = JSDirect.receiver(arguments), text.length <= JSDirect.longestText,
                let separator = JSDirect.string(arguments, 0, of: count)
            else { return false }
            let array = Unmanaged<JSInterpreter>.fromOpaque(interpreter)._withUnsafeGuaranteedRef {
                $0.split(text, separator, limit: .max)
            }
            return JSDirect.store(.object(array), in: result)
        }
        method(stringPrototype, "split", 2, direct: split) { interpreter, this, arguments, _ in
            if case .string(let text) = this,
                let state = interpreter.intactPattern(arguments.at(0), needsSpecies: true)
            {
                let limit = try interpreter.splitLimit(arguments.at(1))
                return try interpreter.split(state, text, limit: limit)
            }
            try coercible(this, "split")
            if let splitter = try patternMethod(arguments.at(0), interpreter.symbols.split) {
                return try interpreter.call(splitter, this: arguments.at(0), [this, arguments.at(1)])
            }
            let text = try interpreter.toJSString(this)
            let limit = try interpreter.splitLimit(arguments.at(1))
            let separator = try interpreter.toJSString(arguments.at(0))
            if limit == 0 { return .object(interpreter.makeArray()) }
            if case .undefined = arguments.at(0) { return .object(interpreter.makeArray([.string(text)])) }
            try interpreter.step(count: min(text.length, Int(limit)))
            return .object(interpreter.split(text, separator, limit: limit))
        }
        return match
    }
}
