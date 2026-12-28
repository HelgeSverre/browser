/// The functions and symbols that decide how the methods of arrays create their results, and whether a
/// script has changed them.
final class JSArrayIntrinsics {
    /// `%Array%`.
    private(set) var array: JSObject?
    private var constructor: JSPropertyGuard?
    /// The same for the prototypes of the typed arrays, and `%TypedArray%`.
    private var typedConstructors: [JSTypedElementKind: JSPropertyGuard] = [:]
    private var typedSpecies: JSPropertyGuard?
    private var species: JSPropertyGuard?
    private var spreadable: JSAbsenceGuard?

    /// Notes the functions of a realm before any script runs.
    func install(_ array: JSObject, _ arrayPrototype: JSObject, _ objectPrototype: JSObject) {
        let symbols = JSWellKnownSymbols.shared
        self.array = array
        constructor = JSPropertyGuard(arrayPrototype, ["constructor"])
        species = JSPropertyGuard(array, [.symbol(symbols.species)])
        spreadable = JSAbsenceGuard([arrayPrototype, objectPrototype], .symbol(symbols.isConcatSpreadable))
    }

    func install(
        typed: JSObject,
        _ intrinsics: [JSTypedElementKind: (prototype: JSObject, constructor: JSObject)]
    ) {
        typedSpecies = JSPropertyGuard(typed, [.symbol(JSWellKnownSymbols.shared.species)])
        typedConstructors = intrinsics.mapValues { JSPropertyGuard($0.prototype, ["constructor"]) }
    }

    /// Lets go of everything that the realm owns.
    func release() {
        typedConstructors = [:]
        typedSpecies = nil
        array = nil
        constructor = nil
        species = nil
        spreadable = nil
    }

    /// Whether an array that inherits its constructor makes ordinary arrays.
    @inline(__always)
    var speciesIsIntact: Bool { (constructor?.holds() ?? false) && (species?.holds() ?? false) }

    /// Whether a typed array that inherits its constructor makes typed arrays of its own kind.
    func speciesIsIntact(_ kind: JSTypedElementKind) -> Bool {
        (typedConstructors[kind]?.holds() ?? false) && (typedSpecies?.holds() ?? false)
    }

    /// Whether `concat` spreads an array without symbols of its own.
    @inline(__always)
    var spreadsArrays: Bool { spreadable?.holds() ?? false }
}

extension JSObject {
    /// Whether this is an array with the prototype `arrayPrototype` and no other property than its elements.
    @inline(__always)
    func isUnmodifiedArray(_ arrayPrototype: JSObject) -> Bool {
        kind == .array && prototype === arrayPrototype && !isProxy && shape.isEmptyRoot
    }
}

/// Searches values in place.
enum JSValueSearch {
    /// The index of the first value from `start` up to `end` that is strictly equal to `target`, or nil.
    static func first(
        _ target: UnsafePointer<JSValue>,
        in values: UnsafePointer<JSValue>,
        from start: Int,
        to end: Int
    ) -> Int? {
        if target.isNumber {
            let number = target.number
            for index in start..<max(start, end) {
                let value = values + index
                if value.isNumber, value.number == number { return index }
            }
            return nil
        }
        if target.isObject {
            let words = target.words.pointee
            for index in start..<max(start, end) where (values + index).words.pointee.isSame(as: words) {
                return index
            }
            return nil
        }
        let sought = target.pointee
        let tag = target.words.pointee.tag & JSValueWords.kindMask
        for index in start..<max(start, end)
        where (values + index).words.pointee.tag & JSValueWords.kindMask == tag {
            if JSInterpreter.isStrictlyEqual(values[index], sought) { return index }
        }
        return nil
    }

    /// The index of the last such value before `end`, or nil.
    static func last(_ target: UnsafePointer<JSValue>, in values: UnsafePointer<JSValue>, before end: Int)
        -> Int?
    {
        var index = end - 1
        if target.isNumber {
            let number = target.number
            while index >= 0 {
                if (values + index).isNumber, (values + index).number == number { return index }
                index -= 1
            }
            return nil
        }
        let sought = target.pointee
        while index >= 0 {
            if JSInterpreter.isStrictlyEqual(values[index], sought) { return index }
            index -= 1
        }
        return nil
    }

    /// Whether a value from `start` up to `end` is the same as `target`, where NaN is the same as itself.
    static func contains(
        _ target: UnsafePointer<JSValue>,
        in values: UnsafePointer<JSValue>,
        from start: Int,
        to end: Int
    ) -> Bool {
        if target.isNumber, target.number.isNaN {
            for index in start..<max(start, end) {
                if (values + index).isNumber, (values + index).number.isNaN { return true }
            }
            return false
        }
        return first(target, in: values, from: start, to: end) != nil
    }
}

/// The bodies of array methods for a receiver that is an array without holes, and arguments that need no
/// conversion which can run a script.
enum JSArrayDirect {
    @inline(__always)
    private static func values(_ arguments: UnsafeRawPointer) -> UnsafePointer<JSValue> {
        arguments.assumingMemoryBound(to: JSValue.self)
    }

    /// Calls `body` with the interpreter and the receiver.
    @inline(__always)
    private static func withArray(
        _ arguments: UnsafeRawPointer,
        _ interpreter: UnsafeRawPointer,
        _ body: (JSInterpreter, JSObject) -> Bool
    ) -> Bool {
        let receiver = values(arguments) - 1
        guard receiver.isObject else { return false }
        return receiver.knownObject._withUnsafeGuaranteedRef { array in
            guard array.kind == .array, array.elements.isComplete, !array.isProxy else { return false }
            return Unmanaged<JSInterpreter>.fromOpaque(interpreter)._withUnsafeGuaranteedRef {
                body($0, array)
            }
        }
    }

    /// Takes the steps of an operation on `count` elements at once. Returns false if they reach the next poll,
    /// which the general body then carries out.
    @inline(__always)
    static func takeSteps(_ interpreter: UnsafeRawPointer, for count: Int) -> Bool {
        Unmanaged<JSInterpreter>.fromOpaque(interpreter)._withUnsafeGuaranteedRef {
            takeSteps($0, for: count)
        }
    }

    @inline(__always)
    static func takeSteps(_ interpreter: JSInterpreter, for count: Int) -> Bool {
        let steps = max(count, 0) &>> 3
        // The call itself needs two.
        guard interpreter.stepsRemaining & 63 >= steps &+ 2 else { return false }
        interpreter.stepsRemaining &-= steps
        return true
    }

    @inline(__always)
    private static func store(_ array: JSObject, in result: UnsafeMutableRawPointer) -> Bool {
        JSDirect.store(.object(array), in: result)
    }

    /// Whether a method that creates its result with the species of the array gets an ordinary array.
    @inline(__always)
    private static func hasOrdinarySpecies(_ array: JSObject, _ interpreter: JSInterpreter) -> Bool {
        array.isUnmodifiedArray(interpreter.arrayPrototype) && interpreter.arrayIntrinsics.speciesIsIntact
    }

    static let push: JSDirectBody = { arguments, count, result, interpreter in
        withArray(arguments, interpreter) { interpreter, array in
            guard interpreter.appendsPlainly(count, to: array) else { return false }
            if count > 0 {
                if count > 1, !takeSteps(interpreter, for: count) { return false }
                array.appendElements(UnsafeBufferPointer(start: values(arguments), count: count))
            }
            return JSDirect.store(.number(Double(array.arrayLength)), in: result)
        }
    }

    static let pop: JSDirectBody = { arguments, _, result, interpreter in
        withArray(arguments, interpreter) { _, array in
            guard array.isPlainArray else { return false }
            guard let last = array.popElement() else {
                return JSDirect.store(.undefined, in: result)
            }
            return JSDirect.store(last, in: result)
        }
    }

    static let at: JSDirectBody = { arguments, count, result, interpreter in
        withArray(arguments, interpreter) { _, array in
            let length = array.elements.count
            guard let index = JSDirect.integer(arguments, 0, of: count, -length - 1, length, fallback: 0)
            else {
                return false
            }
            let position = index < 0 ? index + length : index
            let result = result.assumingMemoryBound(to: JSValue.self)
            if position >= 0, position < length {
                result.initializeCopy(of: array.elements.storage(at: position))
            } else {
                result.setUndefined()
            }
            return true
        }
    }

    static let indexOf: JSDirectBody = { arguments, count, result, interpreter in
        withArray(arguments, interpreter) { interpreter, array in
            let length = array.elements.count
            guard count > 0, let start = JSDirect.relativeIndex(arguments, 1, of: count, length, fallback: 0),
                takeSteps(interpreter, for: length)
            else { return false }
            var index: Int?
            if let first = array.elements.buffer.baseAddress {
                index = JSValueSearch.first(values(arguments), in: first, from: start, to: length)
            }
            return JSDirect.store(.number(Double(index ?? -1)), in: result)
        }
    }

    static let lastIndexOf: JSDirectBody = { arguments, count, result, interpreter in
        withArray(arguments, interpreter) { interpreter, array in
            let length = array.elements.count
            guard count == 1, takeSteps(interpreter, for: length) else { return false }
            var index: Int?
            if let first = array.elements.buffer.baseAddress {
                index = JSValueSearch.last(values(arguments), in: first, before: length)
            }
            return JSDirect.store(.number(Double(index ?? -1)), in: result)
        }
    }

    static let includes: JSDirectBody = { arguments, count, result, interpreter in
        withArray(arguments, interpreter) { interpreter, array in
            let length = array.elements.count
            guard count > 0, let start = JSDirect.relativeIndex(arguments, 1, of: count, length, fallback: 0),
                takeSteps(interpreter, for: length)
            else { return false }
            var isFound = false
            if let first = array.elements.buffer.baseAddress {
                isFound = JSValueSearch.contains(values(arguments), in: first, from: start, to: length)
            }
            return JSDirect.store(.boolean(isFound), in: result)
        }
    }

    static let slice: JSDirectBody = { arguments, count, result, interpreter in
        withArray(arguments, interpreter) { interpreter, array in
            let length = array.elements.count
            guard let start = JSDirect.relativeIndex(arguments, 0, of: count, length, fallback: 0),
                let end = JSDirect.relativeIndex(arguments, 1, of: count, length, fallback: length),
                hasOrdinarySpecies(array, interpreter), takeSteps(interpreter, for: end - start)
            else { return false }
            let copy = interpreter.makeArray()
            if end > start { copy.appendElements(of: array, from: start, count: end - start) }
            return store(copy, in: result)
        }
    }

    static let concat: JSDirectBody = { arguments, count, result, interpreter in
        withArray(arguments, interpreter) { interpreter, array in
            guard hasOrdinarySpecies(array, interpreter), interpreter.arrayIntrinsics.spreadsArrays else {
                return false
            }
            let items = values(arguments)
            var total = array.elements.count
            for index in 0..<count {
                guard (items + index).isObject else {
                    total += 1
                    continue
                }
                let isKnown = (items + index).knownObject._withUnsafeGuaranteedRef { item in
                    guard item.isUnmodifiedArray(interpreter.arrayPrototype), item.elements.isComplete else {
                        return false
                    }
                    total += item.elements.count
                    return true
                }
                guard isKnown else { return false }
            }
            guard total <= Int(UInt32.max), takeSteps(interpreter, for: total) else { return false }
            let joined = interpreter.makeArray()
            joined.reserveElements(total)
            joined.appendElements(of: array, from: 0, count: array.elements.count)
            for index in 0..<count {
                if (items + index).isObject {
                    (items + index).knownObject._withUnsafeGuaranteedRef {
                        joined.appendElements(of: $0, from: 0, count: $0.elements.count)
                    }
                } else {
                    joined.appendElement(items[index])
                }
            }
            return store(joined, in: result)
        }
    }

    static let splice: JSDirectBody = { arguments, count, result, interpreter in
        withArray(arguments, interpreter) { interpreter, array in
            let length = array.elements.count
            guard count > 0, array.isPlainArray, hasOrdinarySpecies(array, interpreter),
                let start = JSDirect.relativeIndex(arguments, 0, of: count, length, fallback: 0),
                let removed = count == 1
                    ? length - start
                    : JSDirect.integer(arguments, 1, of: count, 0, length - start, fallback: 0)
            else { return false }
            let added = max(count - 2, 0)
            guard added <= removed || interpreter.appendsPlainly(added - removed, to: array),
                takeSteps(interpreter, for: length - start)
            else { return false }
            let taken = interpreter.makeArray()
            array.replaceElements(
                start..<(start + removed),
                with: UnsafeBufferPointer(start: values(arguments) + 2, count: added),
                movingTo: taken
            )
            return store(taken, in: result)
        }
    }

    static let reverse: JSDirectBody = { arguments, _, result, interpreter in
        withArray(arguments, interpreter) { interpreter, array in
            guard array.isPlainArray, takeSteps(interpreter, for: array.elements.count) else { return false }
            array.reverseElements()
            return store(array, in: result)
        }
    }

    static let fill: JSDirectBody = { arguments, count, result, interpreter in
        withArray(arguments, interpreter) { interpreter, array in
            let length = array.elements.count
            guard count > 0, let start = JSDirect.relativeIndex(arguments, 1, of: count, length, fallback: 0),
                let end = JSDirect.relativeIndex(arguments, 2, of: count, length, fallback: length),
                takeSteps(interpreter, for: end - start)
            else { return false }
            let value = values(arguments).pointee
            for index in start..<max(start, end) { _ = array.replaceElement(at: index, with: value) }
            return store(array, in: result)
        }
    }

    static let copyWithin: JSDirectBody = { arguments, count, result, interpreter in
        withArray(arguments, interpreter) { interpreter, array in
            let length = array.elements.count
            guard let target = JSDirect.relativeIndex(arguments, 0, of: count, length, fallback: 0),
                let start = JSDirect.relativeIndex(arguments, 1, of: count, length, fallback: 0),
                let end = JSDirect.relativeIndex(arguments, 2, of: count, length, fallback: length),
                takeSteps(interpreter, for: end - start)
            else { return false }
            array.copyElements(from: start, to: target, count: min(end - start, length - target))
            return store(array, in: result)
        }
    }

    static let toReversed: JSDirectBody = { arguments, _, result, interpreter in
        withArray(arguments, interpreter) { interpreter, array in
            let length = array.elements.count
            guard takeSteps(interpreter, for: length) else { return false }
            let copy = interpreter.makeArray()
            copy.appendElements(of: array, from: 0, count: length)
            copy.reverseElements()
            return store(copy, in: result)
        }
    }

    static let with: JSDirectBody = { arguments, count, result, interpreter in
        withArray(arguments, interpreter) { interpreter, array in
            let length = array.elements.count
            guard count > 1, length > 0,
                let index = JSDirect.integer(arguments, 0, of: count, -length - 1, length, fallback: 0),
                index >= -length, index < length, takeSteps(interpreter, for: length)
            else { return false }
            let copy = interpreter.makeArray()
            copy.appendElements(of: array, from: 0, count: length)
            _ = copy.replaceElement(at: index < 0 ? index + length : index, with: values(arguments)[1])
            return store(copy, in: result)
        }
    }

    static let toSpliced: JSDirectBody = { arguments, count, result, interpreter in
        withArray(arguments, interpreter) { interpreter, array in
            let length = array.elements.count
            guard count > 0,
                let start = JSDirect.relativeIndex(arguments, 0, of: count, length, fallback: 0),
                let skipped = count == 1
                    ? length - start
                    : JSDirect.integer(arguments, 1, of: count, 0, length - start, fallback: 0),
                takeSteps(interpreter, for: length)
            else { return false }
            let added = max(count - 2, 0)
            let copy = interpreter.makeArray()
            copy.reserveElements(length - skipped + added)
            copy.appendElements(of: array, from: 0, count: start)
            copy.addElements(added) { values(arguments)[2 + $0] }
            copy.appendElements(of: array, from: start + skipped, count: length - start - skipped)
            return store(copy, in: result)
        }
    }

    static let flat: JSDirectBody = { arguments, count, result, interpreter in
        withArray(arguments, interpreter) { interpreter, array in
            // Deeper arrays go through the general body, which limits the nesting.
            let depth: Int
            if count == 0 {
                depth = 1
            } else {
                guard let parsed = JSDirect.integer(arguments, 0, of: count, 0, 32, fallback: 1),
                    parsed < 32
                else { return false }
                depth = parsed
            }
            guard hasOrdinarySpecies(array, interpreter) else { return false }
            if depth == 1 {
                let elements = array.elements.buffer
                let outerCount = elements.count
                if outerCount == 0 {
                    return store(interpreter.makeArray(), in: result)
                }
                guard let base = elements.baseAddress else { return false }
                if outerCount == 1 {
                    if base.isObject {
                        let status = base.knownObject._withUnsafeGuaranteedRef { inner -> Int in
                            if inner.isProxy { return -1 }
                            if inner.kind == .array {
                                return inner.elements.isComplete ? inner.elements.count : -1
                            }
                            return -2
                        }
                        if status == -1 { return false }
                        if status >= 0 {
                            guard status <= 254, takeSteps(interpreter, for: status + 2) else { return false }
                            let flattened = interpreter.makeArray()
                            if status > 0 {
                                base.knownObject._withUnsafeGuaranteedRef { inner in
                                    flattened.appendElements(of: inner, from: 0, count: status)
                                }
                            }
                            return store(flattened, in: result)
                        }
                    }
                    let flattened = interpreter.makeArray()
                    flattened.appendElements(UnsafeBufferPointer(start: base, count: 1))
                    return store(flattened, in: result)
                }
                var total = 0
                var visits = 256 - outerCount - 1
                var hasNestedArray = false
                for index in 0..<outerCount {
                    let element = base + index
                    if element.isObject {
                        let innerCount = element.knownObject._withUnsafeGuaranteedRef { inner -> Int in
                            if inner.isProxy { return -1 }
                            if inner.kind == .array {
                                guard inner.elements.isComplete else { return -1 }
                                return inner.elements.count
                            }
                            return -2
                        }
                        if innerCount == -1 { return false }
                        if innerCount >= 0 {
                            hasNestedArray = true
                            visits -= innerCount + 1
                            total += innerCount
                            if visits < 0 { return false }
                            continue
                        }
                    }
                    total += 1
                }
                guard visits >= 0, takeSteps(interpreter, for: 256 - visits) else { return false }
                let flattened = interpreter.makeArray()
                if total > 0 {
                    if !hasNestedArray {
                        flattened.appendElements(of: array, from: 0, count: outerCount)
                    } else {
                        flattened.reserveElements(total)
                        for index in 0..<outerCount {
                            let element = base + index
                            if element.isObject {
                                let copied = element.knownObject._withUnsafeGuaranteedRef { inner -> Bool in
                                    guard inner.kind == .array else { return false }
                                    let innerCount = inner.elements.count
                                    if innerCount > 0 {
                                        flattened.appendElements(of: inner, from: 0, count: innerCount)
                                    }
                                    return true
                                }
                                if copied { continue }
                            }
                            flattened.appendElement(element.pointee)
                        }
                    }
                }
                return store(flattened, in: result)
            }
            let flattened = interpreter.makeArray()
            var visits = 256
            guard append(array, to: flattened, depth: depth, &visits),
                takeSteps(interpreter, for: 256 - visits)
            else { return false }
            return store(flattened, in: result)
        }
    }

    /// Adds the elements of an array and of the arrays in it. Returns false if one has a hole or is a proxy,
    /// or if there are more elements and arrays than `visits`.
    private static func append(_ array: JSObject, to target: JSObject, depth: Int, _ visits: inout Int)
        -> Bool
    {
        let elements = array.elements.buffer
        visits -= elements.count + 1
        guard array.elements.isComplete, visits >= 0 else { return false }
        for index in 0..<elements.count {
            let element = elements.baseAddress.unsafelyUnwrapped + index
            if depth > 0, element.isObject {
                let isDone = element.knownObject._withUnsafeGuaranteedRef { inner -> Bool? in
                    if inner.isProxy { return false }
                    return inner.kind == .array ? append(inner, to: target, depth: depth - 1, &visits) : nil
                }
                if let isDone {
                    guard isDone else { return false }
                    continue
                }
            }
            target.appendElement(element.pointee)
        }
        return true
    }
}
