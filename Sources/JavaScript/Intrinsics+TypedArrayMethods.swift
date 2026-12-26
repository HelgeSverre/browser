/// Standard static and prototype methods on `%TypedArray%`.
extension JSInterpreter {
    func validateTypedArray(_ value: JSValue, operation: String) throws -> (JSObject, JSTypedArray) {
        let object = try requireObject(value, operation)
        guard let view = object.typedArray else {
            throw JSError.type("\(operation) requires a typed array")
        }
        try view.requireInBounds()
        return (object, view)
    }

    /// `TypedArrayCreate` with a single length argument.
    func typedArrayCreate(_ constructor: JSObject, length: Int, operation: String) throws -> JSObject {
        let result = try constructObject(constructor, [.number(Double(length))])
        guard let view = result.typedArray, !view.isOutOfBounds, view.length >= length else {
            throw JSError.type("\(operation) requires a typed array of sufficient length")
        }
        return result
    }

    /// `TypedArraySpeciesCreate` with a single length argument.
    func typedArraySpeciesCreate(
        _ exemplar: JSObject,
        source: JSTypedArray,
        length: Int,
        operation: String
    ) throws -> JSObject {
        guard let defaultConstructor = typedArrayIntrinsics[source.elementKind]?.constructor else {
            throw JSError.type("missing typed array constructor")
        }
        let species = try speciesConstructor(exemplar, default: defaultConstructor)
        let result = try typedArrayCreate(species, length: length, operation: operation)
        guard let target = result.typedArray, target.elementKind.isBigInt == source.elementKind.isBigInt
        else {
            throw JSError.type("cannot mix BigInt and Number typed arrays")
        }
        return result
    }

    /// `TypedArrayCreateSameType` with a single length argument. Ignores `Symbol.species` and `constructor`.
    func typedArrayCreateSameType(_ kind: JSTypedElementKind, length: Int) throws -> JSObject {
        guard let prototype = typedArrayIntrinsics[kind]?.prototype else {
            throw JSError.type("missing typed array prototype")
        }
        return try allocateTypedArray(kind, length: length, prototype: prototype)
    }

    func typedArrayOf(_ this: JSValue, _ arguments: [JSValue]) throws -> JSValue {
        guard case .object(let constructor) = this, JSInterpreter.isConstructor(constructor) else {
            throw JSError.type("TypedArray.of requires a constructor")
        }
        let target = try typedArrayCreate(constructor, length: arguments.count, operation: "TypedArray.of")
        for (index, value) in arguments.enumerated() {
            try step()
            _ = try typedArraySet(target, index: index, value: value)
        }
        return .object(target)
    }

    /// Default numeric order for `%TypedArray%.prototype.sort` and `toSorted`:
    /// `-0 < +0`, `NaN` sorts last, and BigInt elements compare numerically.
    private static func compareTypedArrayValues(_ left: JSValue, _ right: JSValue) -> Int {
        switch (left, right) {
        case (.number(let x), .number(let y)):
            if x.isNaN && y.isNaN { return 0 }
            if x.isNaN { return 1 }
            if y.isNaN { return -1 }
            if x < y { return -1 }
            if x > y { return 1 }
            if x == 0 && y == 0 {
                if x.sign == .minus && y.sign == .plus { return -1 }
                if x.sign == .plus && y.sign == .minus { return 1 }
            }
            return 0
        case (.bigInt(let x), .bigInt(let y)):
            if x < y { return -1 }
            if x > y { return 1 }
            return 0
        default:
            return 0
        }
    }

    /// Stable merge sort passing `(left, right)` in original index order.
    private func stableSortTypedArray(
        _ values: [JSValue],
        compare: (JSValue, JSValue) throws -> Double
    ) throws -> [JSValue] {
        guard values.count > 1 else { return values }
        let middle = values.count / 2
        let left = try stableSortTypedArray(Array(values[..<middle]), compare: compare)
        let right = try stableSortTypedArray(Array(values[middle...]), compare: compare)
        var result: [JSValue] = []
        result.reserveCapacity(values.count)
        var i = 0
        var j = 0
        while i < left.count, j < right.count {
            try step()
            if try compare(left[i], right[j]) > 0 {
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

    private func sortedTypedArrayValues(
        _ view: JSTypedArray,
        comparator: JSValue
    ) throws -> [JSValue] {
        var values: [JSValue] = []
        values.reserveCapacity(view.length)
        for index in 0..<view.length {
            try step()
            values.append(try view.element(at: index) ?? .undefined)
        }
        if case .undefined = comparator {
            return try stableSortTypedArray(values) { left, right in
                Double(Self.compareTypedArrayValues(left, right))
            }
        }
        return try stableSortTypedArray(values) { left, right in
            let result = try toNumber(try call(comparator, this: .undefined, [left, right]))
            return result.isNaN ? 0 : result
        }
    }

    private static func reversedElementBytes(
        _ bytes: [UInt8],
        width: Int,
        step: () throws -> Void
    ) throws -> [UInt8] {
        let count = bytes.count / width
        guard count > 1 else { return bytes }
        var output = bytes
        for lower in 0..<(count / 2) {
            try step()
            let upper = count - 1 - lower
            let lowerOffset = lower * width
            let upperOffset = upper * width
            for byte in 0..<width {
                output.swapAt(lowerOffset + byte, upperOffset + byte)
            }
        }
        return output
    }

    private enum TypedArrayCallbackKind {
        case forEach
        case every
        case some
        case find
        case findIndex
        case findLast
        case findLastIndex
    }

    func installTypedArrayMethods(_ typedArrayPrototype: JSObject) {
        // Iteration & search callbacks.
        let callbackMethods: [(String, TypedArrayCallbackKind)] = [
            ("forEach", .forEach),
            ("every", .every),
            ("some", .some),
            ("find", .find),
            ("findIndex", .findIndex),
            ("findLast", .findLast),
            ("findLastIndex", .findLastIndex),
        ]
        for (name, kind) in callbackMethods {
            method(typedArrayPrototype, name, 1) { interpreter, this, arguments, _ in
                let operation = "TypedArray.prototype.\(name)"
                let (object, view) = try interpreter.validateTypedArray(this, operation: operation)
                let length = view.length
                let callback = try interpreter.requireCallable(arguments.at(0), operation)
                let thisArg = arguments.at(1)
                let reverse = kind == .findLast || kind == .findLastIndex
                var index = reverse ? length - 1 : 0
                while reverse ? index >= 0 : index < length {
                    try interpreter.step()
                    let element = try view.element(at: index) ?? .undefined
                    let result = try interpreter.call(
                        callback,
                        this: thisArg,
                        [element, .number(Double(index)), .object(object)]
                    )
                    let accepted = JSInterpreter.toBoolean(result)
                    switch kind {
                    case .forEach: break
                    case .every: if !accepted { return .boolean(false) }
                    case .some: if accepted { return .boolean(true) }
                    case .find, .findLast: if accepted { return element }
                    case .findIndex, .findLastIndex: if accepted { return .number(Double(index)) }
                    }
                    index += reverse ? -1 : 1
                }
                switch kind {
                case .forEach, .find, .findLast: return .undefined
                case .every: return .boolean(true)
                case .some: return .boolean(false)
                case .findIndex, .findLastIndex: return .number(-1)
                }
            }
        }

        method(typedArrayPrototype, "map", 1) { interpreter, this, arguments, _ in
            let operation = "TypedArray.prototype.map"
            let (object, view) = try interpreter.validateTypedArray(this, operation: operation)
            let length = view.length
            let callback = try interpreter.requireCallable(arguments.at(0), operation)
            let thisArg = arguments.at(1)
            let output = try interpreter.typedArraySpeciesCreate(
                object,
                source: view,
                length: length,
                operation: operation
            )
            for index in 0..<length {
                try interpreter.step()
                let element = try view.element(at: index) ?? .undefined
                let mapped = try interpreter.call(
                    callback,
                    this: thisArg,
                    [element, .number(Double(index)), .object(object)]
                )
                _ = try interpreter.typedArraySet(output, index: index, value: mapped)
            }
            return .object(output)
        }

        method(typedArrayPrototype, "filter", 1) { interpreter, this, arguments, _ in
            let operation = "TypedArray.prototype.filter"
            let (object, view) = try interpreter.validateTypedArray(this, operation: operation)
            let length = view.length
            let callback = try interpreter.requireCallable(arguments.at(0), operation)
            let thisArg = arguments.at(1)
            var kept: [JSValue] = []
            for index in 0..<length {
                try interpreter.step()
                let element = try view.element(at: index) ?? .undefined
                let selected = try interpreter.call(
                    callback,
                    this: thisArg,
                    [element, .number(Double(index)), .object(object)]
                )
                if JSInterpreter.toBoolean(selected) { kept.append(element) }
            }
            let output = try interpreter.typedArraySpeciesCreate(
                object,
                source: view,
                length: kept.count,
                operation: operation
            )
            for (index, element) in kept.enumerated() {
                try interpreter.step()
                _ = try interpreter.typedArraySet(output, index: index, value: element)
            }
            return .object(output)
        }

        for (name, fromRight) in [("reduce", false), ("reduceRight", true)] {
            method(typedArrayPrototype, name, 1) { interpreter, this, arguments, _ in
                let operation = "TypedArray.prototype.\(name)"
                let (object, view) = try interpreter.validateTypedArray(this, operation: operation)
                let length = view.length
                let callback = try interpreter.requireCallable(arguments.at(0), operation)
                let hasInitial = arguments.count > 1
                if length == 0 && !hasInitial {
                    throw JSError.type("reduce of an empty typed array with no initial value")
                }
                var accumulator: JSValue
                var index: Int
                if hasInitial {
                    accumulator = arguments[1]
                    index = fromRight ? length - 1 : 0
                } else {
                    let first = fromRight ? length - 1 : 0
                    accumulator = try view.element(at: first) ?? .undefined
                    index = fromRight ? length - 2 : 1
                }
                while fromRight ? index >= 0 : index < length {
                    try interpreter.step()
                    let element = try view.element(at: index) ?? .undefined
                    accumulator = try interpreter.call(
                        callback,
                        this: .undefined,
                        [accumulator, element, .number(Double(index)), .object(object)]
                    )
                    index += fromRight ? -1 : 1
                }
                return accumulator
            }
        }

        // Search & indexing.
        method(typedArrayPrototype, "indexOf", 1) { interpreter, this, arguments, _ in
            let (_, view) = try interpreter.validateTypedArray(
                this,
                operation: "TypedArray.prototype.indexOf"
            )
            let length = view.length
            guard length > 0 else { return .number(-1) }
            let start = try interpreter.relativeIndex(arguments.at(1), length: Double(length), fallback: 0)
            guard start < Double(length) else { return .number(-1) }
            let searchElement = arguments.at(0)
            for index in Int(start)..<length {
                try interpreter.step()
                if let element = try view.element(at: index),
                    JSInterpreter.isStrictlyEqual(element, searchElement)
                {
                    return .number(Double(index))
                }
            }
            return .number(-1)
        }

        method(typedArrayPrototype, "lastIndexOf", 1) { interpreter, this, arguments, _ in
            let (_, view) = try interpreter.validateTypedArray(
                this,
                operation: "TypedArray.prototype.lastIndexOf"
            )
            let length = view.length
            guard length > 0 else { return .number(-1) }
            var index = length - 1
            if arguments.count > 1 {
                let from = try interpreter.toIntegerOrInfinity(arguments[1])
                if from == -.infinity { return .number(-1) }
                if from >= 0 {
                    index = Int(min(from, Double(length - 1)))
                } else {
                    let adjusted = Double(length) + from
                    guard adjusted >= 0 else { return .number(-1) }
                    index = Int(adjusted)
                }
            }
            let searchElement = arguments.at(0)
            while index >= 0 {
                try interpreter.step()
                if let element = try view.element(at: index),
                    JSInterpreter.isStrictlyEqual(element, searchElement)
                {
                    return .number(Double(index))
                }
                index -= 1
            }
            return .number(-1)
        }

        method(typedArrayPrototype, "includes", 1) { interpreter, this, arguments, _ in
            let (_, view) = try interpreter.validateTypedArray(
                this,
                operation: "TypedArray.prototype.includes"
            )
            let length = view.length
            guard length > 0 else { return .boolean(false) }
            let start = try interpreter.relativeIndex(arguments.at(1), length: Double(length), fallback: 0)
            guard start < Double(length) else { return .boolean(false) }
            let searchElement = arguments.at(0)
            for index in Int(start)..<length {
                try interpreter.step()
                let element = try view.element(at: index) ?? .undefined
                if JSInterpreter.sameValueZero(element, searchElement) {
                    return .boolean(true)
                }
            }
            return .boolean(false)
        }

        method(typedArrayPrototype, "at", 1) { interpreter, this, arguments, _ in
            let (_, view) = try interpreter.validateTypedArray(this, operation: "TypedArray.prototype.at")
            let length = Double(view.length)
            let relative = try interpreter.toIntegerOrInfinity(arguments.at(0))
            let index = relative >= 0 ? relative : length + relative
            guard index >= 0, index < length else { return .undefined }
            return try view.element(at: Int(index)) ?? .undefined
        }

        // Keys & entries iterators.
        for (name, kind) in [("keys", JSIterationState.Kind.keys), ("entries", .entries)] {
            method(typedArrayPrototype, name, 0) { interpreter, this, _, _ in
                let (target, _) = try interpreter.validateTypedArray(
                    this,
                    operation: "TypedArray.prototype.\(name)"
                )
                let iterator = interpreter.makeObject(prototype: interpreter.arrayIteratorPrototypeObject)
                iterator.iteration = JSIterationState(target: target, kind: kind)
                return .object(iterator)
            }
        }

        // Stringification.
        method(typedArrayPrototype, "join", 1) { interpreter, this, arguments, _ in
            let (_, view) = try interpreter.validateTypedArray(this, operation: "TypedArray.prototype.join")
            let length = view.length
            var separator: JSString = ","
            if case .undefined = arguments.at(0) {
            } else {
                separator = try interpreter.toJSString(arguments.at(0))
            }
            return try JSTextBuffer.build { result in
                for index in 0..<length {
                    try interpreter.step()
                    if index > 0 { result.append(contentsOf: separator) }
                    let element = try view.element(at: index) ?? .undefined
                    if !JSInterpreter.isNullish(element) {
                        result.append(contentsOf: try interpreter.toJSString(element))
                    }
                    guard result.byteCount <= JSInterpreter.maximumMaterializedBytes else {
                        throw JSError.range("invalid string length")
                    }
                }
                return .string(result.string)
            }
        }

        // ECMA-262 §23.2.3.32: `%TypedArray%.prototype.toString` is the same function object as
        // `Array.prototype.toString`.
        if let arrayToString = arrayPrototype.ownProperty("toString") {
            typedArrayPrototype.defineOwn("toString", arrayToString)
        }

        method(typedArrayPrototype, "toLocaleString", 0) { interpreter, this, arguments, _ in
            let (_, view) = try interpreter.validateTypedArray(
                this,
                operation: "TypedArray.prototype.toLocaleString"
            )
            let length = view.length
            return try JSTextBuffer.build { result in
                for index in 0..<length {
                    try interpreter.step()
                    if index > 0 { result.append(contentsOf: ",") }
                    let element = try view.element(at: index) ?? .undefined
                    if !JSInterpreter.isNullish(element) {
                        let convert = try interpreter.getValue(element, "toLocaleString")
                        let formatted = try interpreter.call(convert, this: element, arguments)
                        result.append(contentsOf: try interpreter.toJSString(formatted))
                    }
                    guard result.byteCount <= JSInterpreter.maximumMaterializedBytes else {
                        throw JSError.range("invalid string length")
                    }
                }
                return .string(result.string)
            }
        }

        // In-place mutation.
        method(typedArrayPrototype, "reverse", 0) { interpreter, this, _, _ in
            let (object, view) = try interpreter.validateTypedArray(
                this,
                operation: "TypedArray.prototype.reverse"
            )
            if view.length > 1 {
                let range = view.byteOffset..<(view.byteOffset + view.byteLength)
                let bytes = try view.buffer.copiedBytes(in: range)
                let reversed = try JSInterpreter.reversedElementBytes(
                    bytes,
                    width: view.elementKind.byteWidth
                ) {
                    try interpreter.step()
                }
                try view.buffer.replaceBytes(reversed, at: view.byteOffset)
            }
            return .object(object)
        }

        method(typedArrayPrototype, "copyWithin", 2) { interpreter, this, arguments, _ in
            let (object, view) = try interpreter.validateTypedArray(
                this,
                operation: "TypedArray.prototype.copyWithin"
            )
            let length = Double(view.length)
            let target = Int(try interpreter.relativeIndex(arguments.at(0), length: length, fallback: 0))
            let start = Int(try interpreter.relativeIndex(arguments.at(1), length: length, fallback: 0))
            let end = Int(try interpreter.relativeIndex(arguments.at(2), length: length, fallback: length))
            if min(end - start, Int(length) - target) > 0 {
                // Argument conversion can shrink the view. Copy the part that remains.
                try view.requireInBounds()
                let count = max(min(end - start, view.length - start, view.length - target), 0)
                let width = view.elementKind.byteWidth
                let fromByte = view.byteOffset + start * width
                let toByte = view.byteOffset + target * width
                let bytes = try view.buffer.copiedBytes(in: fromByte..<(fromByte + count * width))
                try view.buffer.replaceBytes(bytes, at: toByte)
            }
            return .object(object)
        }

        method(typedArrayPrototype, "sort", 1) { interpreter, this, arguments, _ in
            let comparator = arguments.at(0)
            if case .undefined = comparator {
            } else {
                _ = try interpreter.requireCallable(comparator, "TypedArray.prototype.sort")
            }
            let (object, view) = try interpreter.validateTypedArray(
                this,
                operation: "TypedArray.prototype.sort"
            )
            let sorted = try interpreter.sortedTypedArrayValues(
                view,
                comparator: comparator
            )
            // The comparator can detach or shrink the view. Writes past its end have no effect.
            for (index, value) in sorted.enumerated() {
                try interpreter.step()
                try view.setElement(at: index, to: value)
            }
            return .object(object)
        }

        // ES2023 change-by-copy methods (use TypedArrayCreateSameType, ignoring Symbol.species).
        method(typedArrayPrototype, "toReversed", 0) { interpreter, this, _, _ in
            let (_, view) = try interpreter.validateTypedArray(
                this,
                operation: "TypedArray.prototype.toReversed"
            )
            let result = try interpreter.typedArrayCreateSameType(view.elementKind, length: view.length)
            if view.length > 0, let target = result.typedArray {
                let range = view.byteOffset..<(view.byteOffset + view.byteLength)
                let bytes = try view.buffer.copiedBytes(in: range)
                let reversed = try JSInterpreter.reversedElementBytes(
                    bytes,
                    width: view.elementKind.byteWidth
                ) {
                    try interpreter.step()
                }
                try target.buffer.replaceBytes(reversed, at: target.byteOffset)
            }
            return .object(result)
        }

        method(typedArrayPrototype, "toSorted", 1) { interpreter, this, arguments, _ in
            let comparator = arguments.at(0)
            if case .undefined = comparator {
            } else {
                _ = try interpreter.requireCallable(comparator, "TypedArray.prototype.toSorted")
            }
            let (_, view) = try interpreter.validateTypedArray(
                this,
                operation: "TypedArray.prototype.toSorted"
            )
            let result = try interpreter.typedArrayCreateSameType(view.elementKind, length: view.length)
            let sorted = try interpreter.sortedTypedArrayValues(
                view,
                comparator: comparator
            )
            if let target = result.typedArray {
                for (index, value) in sorted.enumerated() {
                    try interpreter.step()
                    try target.setElement(at: index, to: value)
                }
            }
            return .object(result)
        }

        method(typedArrayPrototype, "with", 2) { interpreter, this, arguments, _ in
            let (_, view) = try interpreter.validateTypedArray(this, operation: "TypedArray.prototype.with")
            let length = view.length
            let relative = try interpreter.toIntegerOrInfinity(arguments.at(0))
            let actual = relative >= 0 ? relative : Double(length) + relative
            let numericValue = try view.elementKind.convert(arguments.at(1), in: interpreter)
            guard actual >= 0, actual < Double(view.length), !view.isOutOfBounds else {
                throw JSError.range("invalid typed array index")
            }
            let result = try interpreter.typedArrayCreateSameType(view.elementKind, length: length)
            if let target = result.typedArray {
                let count = min(length, view.length) * view.elementKind.byteWidth
                let range = view.byteOffset..<(view.byteOffset + count)
                try target.buffer.replaceBytes(try view.buffer.copiedBytes(in: range), at: target.byteOffset)
                // Elements that a conversion removed read as undefined.
                for index in stride(from: view.length, to: length, by: 1) {
                    _ = try interpreter.typedArraySet(result, index: index, value: .undefined)
                }
                if actual < Double(length) { try target.setElement(at: Int(actual), to: numericValue) }
            }
            return .object(result)
        }
    }
}
