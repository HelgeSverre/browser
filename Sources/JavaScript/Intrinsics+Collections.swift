import Foundation

extension JSInterpreter {
    /// The property key of an array index, which may exceed the range of array lengths.
    func arrayKey(_ index: Double) -> JSPropertyKey { .string(JSNumber.text(from: index)) }

    /// `Set(O, P, V, true)`.
    func setOrThrow(_ object: JSObject, _ key: JSPropertyKey, _ value: JSValue) throws {
        guard try set(object, key, value, receiver: .object(object)) else {
            throw JSError.type("cannot assign to read-only property '\(key)'")
        }
    }

    func deleteOrThrow(_ object: JSObject, _ key: JSPropertyKey) throws {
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
                result.appendElements(arguments)
            }
            return .object(result)
        }
        method(array, "isArray", 1) { interpreter, _, arguments, _ in
            .boolean(try interpreter.isArray(arguments.at(0)))
        }
        installArrayAdditions(array)

        method(arrayPrototype, "push", 1, direct: JSArrayDirect.push) { interpreter, this, arguments, _ in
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
        method(arrayPrototype, "pop", 0, direct: JSArrayDirect.pop) { interpreter, this, _, _ in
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
                    try interpreter.setOrThrow(object, interpreter.arrayKey(Double(index)), value)
                }
            }
            try interpreter.setLength(object, length + inserted)
            return .number(length + inserted)
        }
        method(arrayPrototype, "slice", 2, direct: JSArrayDirect.slice) { interpreter, this, arguments, _ in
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
        method(arrayPrototype, "splice", 2, direct: JSArrayDirect.splice) { interpreter, this, arguments, _ in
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
        method(arrayPrototype, "concat", 1, direct: JSArrayDirect.concat) { interpreter, this, arguments, _ in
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
        let join: JSDirectBody = { arguments, count, result, _ in
            let values = arguments.assumingMemoryBound(to: JSValue.self)
            guard case .object(let array) = (values - 1).pointee, array.isPlainArray else { return false }
            var separator: JSString = ","
            if count > 0 {
                switch values.pointee {
                case .string(let text): separator = text
                case .undefined: break
                default: return false
                }
            }
            guard let text = array.elements.joined(by: separator) else { return false }
            return JSDirect.store(.string(text), in: result)
        }
        method(arrayPrototype, "join", 1, direct: join) { interpreter, this, arguments, _ in
            let object = try interpreter.toObject(this)
            let length = try interpreter.lengthOfArrayLike(object)
            var separator: JSString = ","
            if case .undefined = arguments.at(0) {
            } else {
                separator = try interpreter.toJSString(arguments.at(0))
            }
            return try JSTextBuffer.build { result in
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
        }
        method(arrayPrototype, "toString", 0) { interpreter, this, _, _ in
            let object = try interpreter.toObject(this)
            let join = try interpreter.get(object, "join")
            guard JSInterpreter.isCallable(join) else { return .string(try interpreter.objectTag(of: this)) }
            return try interpreter.call(join, this: .object(object), [])
        }
        method(arrayPrototype, "reverse", 0, direct: JSArrayDirect.reverse) { interpreter, this, _, _ in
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
        method(arrayPrototype, "indexOf", 1, direct: JSArrayDirect.indexOf) {
            interpreter,
            this,
            arguments,
            _ in
            let target = arguments.at(0)
            let object = try interpreter.toObject(this)
            let length = try interpreter.lengthOfArrayLike(object)
            guard length > 0 else { return .number(-1) }
            var index = try interpreter.relativeIndex(arguments.at(1), length: length, fallback: 0)
            if object.hasDenseElements(upTo: length) {
                try interpreter.step(count: Int(length - index))
                let found = withUnsafePointer(to: target) {
                    JSValueSearch.first(
                        $0,
                        in: object.elements.storage(at: 0),
                        from: Int(index),
                        to: Int(length)
                    )
                }
                return .number(Double(found ?? -1))
            }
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
        method(arrayPrototype, "lastIndexOf", 1, direct: JSArrayDirect.lastIndexOf) {
            interpreter,
            this,
            arguments,
            _ in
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
        method(arrayPrototype, "includes", 1, direct: JSArrayDirect.includes) {
            interpreter,
            this,
            arguments,
            _ in
            let target = arguments.at(0)
            let object = try interpreter.toObject(this)
            let length = try interpreter.lengthOfArrayLike(object)
            guard length > 0 else { return .boolean(false) }
            var index = try interpreter.relativeIndex(arguments.at(1), length: length, fallback: 0)
            if object.hasDenseElements(upTo: length) {
                try interpreter.step(count: Int(length - index))
                let isFound = withUnsafePointer(to: target) {
                    JSValueSearch.contains(
                        $0,
                        in: object.elements.storage(at: 0),
                        from: Int(index),
                        to: Int(length)
                    )
                }
                return .boolean(isFound)
            }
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
            if object.hasDenseElements(upTo: length) {
                try interpreter.step(count: Int(length))
                values = object.elements.values
            } else {
                var index = 0.0
                while index < length {
                    try interpreter.step()
                    if let value = try interpreter.elementIfPresent(of: object, at: index) {
                        values.append(value)
                    }
                    index += 1
                }
            }
            try interpreter.sort(&values, comparator: comparator)
            if object.hasDenseElements(upTo: Double(values.count)) {
                object.exchangeElements(&values)
            } else {
                for (position, value) in values.enumerated() {
                    try interpreter.setOrThrow(object, interpreter.arrayKey(Double(position)), value)
                }
            }
            var position = Double(values.count)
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

    @inline(__always)
    private func runArrayIteration(
        _ kind: IterationKind,
        name: String,
        this: JSValue,
        arguments: UnsafeBufferPointer<JSValue>
    ) throws -> JSValue {
        let object: JSObject
        let length: Double
        let isFastDenseSource: Bool
        if case .object(let array) = this, array.kind == .array, !array.isProxy, array.elements.isComplete {
            object = array
            length = Double(array.elements.count)
            isFastDenseSource = true
        } else {
            object = try toObject(this)
            length = try lengthOfArrayLike(object)
            isFastDenseSource = false
        }
        let callback = try requireCallable(arguments.at(0), "Array.prototype.\(name)")
        let visitsHoles = kind == .find || kind == .findIndex
        var output = object
        var outputIsFreshOrdinary = false
        if kind == .map || kind == .filter {
            if object.isUnmodifiedArray(arrayPrototype), arrayIntrinsics.speciesIsIntact {
                output = try arrayCreate(kind == .map ? length : 0)
                outputIsFreshOrdinary = true
            } else {
                output = try arraySpeciesCreate(object, kind == .map ? length : 0)
            }
            if kind == .map, isFastDenseSource || object.hasDenseElements(upTo: length),
                outputIsFreshOrdinary || output.acceptsDenseElements(length, at: 0)
            {
                output.reserveElements(Int(length))
            }
        }
        let thisArg = arguments.at(1)
        var kept = 0.0
        var earlyResult: JSValue?
        try withCallbackSession(callback, this: thisArg, maxArguments: 3) { session in
            if isFastDenseSource {
                let count = Int(length)
                var index = 0
                while index < count {
                    try step()
                    let currentIndex = index
                    index &+= 1
                    let resultSlot: UnsafeMutablePointer<JSValue>
                    var savedPlain = true
                    var savedWords = JSValueWords(
                        payload: 0,
                        upper: 0,
                        high: 0,
                        tag: JSValueWords.undefinedTag
                    )
                    var savedValue = JSValue.undefined
                    if currentIndex < object.elements.count, object.elements.isComplete {
                        let elemPtr = object.elements.storage(at: currentIndex)
                        if kind == .filter || kind == .find {
                            if elemPtr.holdsPlainData {
                                savedWords = elemPtr.words.pointee
                            } else {
                                savedPlain = false
                                savedValue = elemPtr.pointee
                            }
                        }
                        resultSlot = try session.invoke(3) { args, used in
                            if used > 0 { args.initializeCopy(of: elemPtr) }
                            if used > 1 { (args + 1).setNumber(Double(currentIndex)) }
                            if used > 2 { (args + 2).initialize(to: .object(object)) }
                        }
                    } else {
                        let dIndex = Double(currentIndex)
                        let key = arrayKey(dIndex)
                        guard try visitsHoles || hasProperty(object, key) else { continue }
                        let value = try get(object, key)
                        if kind == .filter || kind == .find {
                            savedPlain = false
                            savedValue = value
                        }
                        resultSlot = try session.invoke(3) { args, used in
                            if used > 0 { args.initialize(to: value) }
                            if used > 1 { (args + 1).setNumber(dIndex) }
                            if used > 2 { (args + 2).initialize(to: .object(object)) }
                        }
                    }
                    switch kind {
                    case .forEach:
                        if !resultSlot.isPlain { resultSlot.end() }
                    case .map:
                        if outputIsFreshOrdinary, output.elements.count == currentIndex {
                            output.moveElements(from: resultSlot, count: 1)
                            resultSlot.setUndefined()
                        } else if output.acceptsDenseElements(1, at: Double(currentIndex)) {
                            output.moveElements(from: resultSlot, count: 1)
                            resultSlot.setUndefined()
                        } else {
                            try createElement(Double(currentIndex), of: output, resultSlot.take())
                        }
                    case .filter:
                        let accepted = resultSlot.plainTruth ?? JSInterpreter.toBoolean(resultSlot.pointee)
                        if !resultSlot.isPlain { resultSlot.end() }
                        if accepted {
                            if outputIsFreshOrdinary {
                                if savedPlain {
                                    withUnsafeMutablePointer(to: &savedWords) { pointer in
                                        pointer.withMemoryRebound(to: JSValue.self, capacity: 1) {
                                            output.moveElements(from: $0, count: 1)
                                        }
                                    }
                                } else {
                                    output.appendElement(savedValue)
                                }
                            } else {
                                let item =
                                    savedPlain
                                    ? withUnsafePointer(to: savedWords) {
                                        $0.withMemoryRebound(to: JSValue.self, capacity: 1) { $0.pointee }
                                    }
                                    : savedValue
                                try createElement(kept, of: output, item)
                            }
                            kept += 1
                        }
                    case .some:
                        let accepted = resultSlot.plainTruth ?? JSInterpreter.toBoolean(resultSlot.pointee)
                        if !resultSlot.isPlain { resultSlot.end() }
                        if accepted {
                            earlyResult = .boolean(true)
                            return
                        }
                    case .every:
                        let accepted = resultSlot.plainTruth ?? JSInterpreter.toBoolean(resultSlot.pointee)
                        if !resultSlot.isPlain { resultSlot.end() }
                        if !accepted {
                            earlyResult = .boolean(false)
                            return
                        }
                    case .find:
                        let accepted = resultSlot.plainTruth ?? JSInterpreter.toBoolean(resultSlot.pointee)
                        if !resultSlot.isPlain { resultSlot.end() }
                        if accepted {
                            earlyResult =
                                savedPlain
                                ? withUnsafePointer(to: savedWords) {
                                    $0.withMemoryRebound(to: JSValue.self, capacity: 1) { $0.pointee }
                                }
                                : savedValue
                            return
                        }
                    case .findIndex:
                        let accepted = resultSlot.plainTruth ?? JSInterpreter.toBoolean(resultSlot.pointee)
                        if !resultSlot.isPlain { resultSlot.end() }
                        if accepted {
                            earlyResult = .number(Double(currentIndex))
                            return
                        }
                    }
                }
                return
            }

            var index = 0.0
            while index < length {
                try step()
                let currentIndex = index
                index += 1
                let value: JSValue
                if object.hasDenseElements(upTo: currentIndex + 1) {
                    value = object.elements[Int(currentIndex)]
                } else {
                    let key = arrayKey(currentIndex)
                    guard try visitsHoles || hasProperty(object, key) else { continue }
                    value = try get(object, key)
                }
                let resultSlot = try session.invoke(3) { args, used in
                    if used > 0 { args.initialize(to: value) }
                    if used > 1 { (args + 1).setNumber(currentIndex) }
                    if used > 2 { (args + 2).initialize(to: .object(object)) }
                }
                switch kind {
                case .forEach:
                    if !resultSlot.isPlain { resultSlot.end() }
                case .map:
                    if output.acceptsDenseElements(1, at: currentIndex) {
                        output.moveElements(from: resultSlot, count: 1)
                        resultSlot.setUndefined()
                    } else {
                        try createElement(currentIndex, of: output, resultSlot.take())
                    }
                case .filter:
                    let accepted = resultSlot.plainTruth ?? JSInterpreter.toBoolean(resultSlot.pointee)
                    if !resultSlot.isPlain { resultSlot.end() }
                    if accepted {
                        try createElement(kept, of: output, value)
                        kept += 1
                    }
                case .some:
                    let accepted = resultSlot.plainTruth ?? JSInterpreter.toBoolean(resultSlot.pointee)
                    if !resultSlot.isPlain { resultSlot.end() }
                    if accepted {
                        earlyResult = .boolean(true)
                        return
                    }
                case .every:
                    let accepted = resultSlot.plainTruth ?? JSInterpreter.toBoolean(resultSlot.pointee)
                    if !resultSlot.isPlain { resultSlot.end() }
                    if !accepted {
                        earlyResult = .boolean(false)
                        return
                    }
                case .find:
                    let accepted = resultSlot.plainTruth ?? JSInterpreter.toBoolean(resultSlot.pointee)
                    if !resultSlot.isPlain { resultSlot.end() }
                    if accepted {
                        earlyResult = value
                        return
                    }
                case .findIndex:
                    let accepted = resultSlot.plainTruth ?? JSInterpreter.toBoolean(resultSlot.pointee)
                    if !resultSlot.isPlain { resultSlot.end() }
                    if accepted {
                        earlyResult = .number(currentIndex)
                        return
                    }
                }
            }
        }
        if let earlyResult { return earlyResult }
        switch kind {
        case .forEach, .find: return .undefined
        case .map, .filter: return .object(output)
        case .some: return .boolean(false)
        case .every: return .boolean(true)
        case .findIndex: return .number(-1)
        }
    }

    @inline(__always)
    private func runArrayReduce(
        fromRight: Bool,
        name: String,
        this: JSValue,
        arguments: UnsafeBufferPointer<JSValue>
    ) throws -> JSValue {
        let object: JSObject
        let length: Double
        let isFastDenseSource: Bool
        if case .object(let array) = this, array.kind == .array, !array.isProxy, array.elements.isComplete {
            object = array
            length = Double(array.elements.count)
            isFastDenseSource = true
        } else {
            object = try toObject(this)
            length = try lengthOfArrayLike(object)
            isFastDenseSource = false
        }
        let callback = try requireCallable(arguments.at(0), "Array.prototype.\(name)")
        var hasAccumulator = arguments.count > 1
        var finalResult = JSValue.undefined
        try withCallbackSession(callback, this: .undefined, maxArguments: 4) { session in
            let resultSlot = session.resultSlot
            if hasAccumulator {
                resultSlot.initializeCopy(of: arguments.baseAddress.unsafelyUnwrapped + 1)
            }
            if isFastDenseSource {
                let count = Int(length)
                var offset = 0
                while offset < count {
                    try step()
                    let index = fromRight ? (count &- 1 &- offset) : offset
                    offset &+= 1
                    if index < object.elements.count, object.elements.isComplete {
                        let elemPtr = object.elements.storage(at: index)
                        if hasAccumulator {
                            _ = try session.invoke(4) { args, used in
                                if used > 0 {
                                    args.words.pointee = resultSlot.words.pointee
                                    resultSlot.setUndefined()
                                }
                                if used > 1 { (args + 1).initializeCopy(of: elemPtr) }
                                if used > 2 { (args + 2).setNumber(Double(index)) }
                                if used > 3 { (args + 3).initialize(to: .object(object)) }
                            }
                        } else {
                            resultSlot.initializeCopy(of: elemPtr)
                            hasAccumulator = true
                        }
                    } else {
                        let dIndex = Double(index)
                        let key = arrayKey(dIndex)
                        guard try hasProperty(object, key) else { continue }
                        let value = try get(object, key)
                        if hasAccumulator {
                            _ = try session.invoke(4) { args, used in
                                if used > 0 {
                                    args.words.pointee = resultSlot.words.pointee
                                    resultSlot.setUndefined()
                                }
                                if used > 1 { (args + 1).initialize(to: value) }
                                if used > 2 { (args + 2).setNumber(dIndex) }
                                if used > 3 { (args + 3).initialize(to: .object(object)) }
                            }
                        } else {
                            resultSlot.initialize(to: value)
                            hasAccumulator = true
                        }
                    }
                }
            } else {
                var offset = 0.0
                while offset < length {
                    try step()
                    let index = fromRight ? length - 1 - offset : offset
                    offset += 1
                    let value: JSValue
                    if object.hasDenseElements(upTo: index + 1) {
                        value = object.elements[Int(index)]
                    } else {
                        let key = arrayKey(index)
                        guard try hasProperty(object, key) else { continue }
                        value = try get(object, key)
                    }
                    if hasAccumulator {
                        _ = try session.invoke(4) { args, used in
                            if used > 0 {
                                args.words.pointee = resultSlot.words.pointee
                                resultSlot.setUndefined()
                            }
                            if used > 1 { (args + 1).initialize(to: value) }
                            if used > 2 { (args + 2).setNumber(index) }
                            if used > 3 { (args + 3).initialize(to: .object(object)) }
                        }
                    } else {
                        resultSlot.initialize(to: value)
                        hasAccumulator = true
                    }
                }
            }
            if hasAccumulator { finalResult = resultSlot.take() }
        }
        guard hasAccumulator else {
            throw JSError.type("reduce of an empty array with no initial value")
        }
        return finalResult
    }

    private func installArrayIteration(_ arrayPrototype: JSObject) {
        method(arrayPrototype, "forEach", 1) { interpreter, this, arguments, _ in
            try interpreter.runArrayIteration(.forEach, name: "forEach", this: this, arguments: arguments)
        }
        method(arrayPrototype, "map", 1) { interpreter, this, arguments, _ in
            try interpreter.runArrayIteration(.map, name: "map", this: this, arguments: arguments)
        }
        method(arrayPrototype, "filter", 1) { interpreter, this, arguments, _ in
            try interpreter.runArrayIteration(.filter, name: "filter", this: this, arguments: arguments)
        }
        method(arrayPrototype, "some", 1) { interpreter, this, arguments, _ in
            try interpreter.runArrayIteration(.some, name: "some", this: this, arguments: arguments)
        }
        method(arrayPrototype, "every", 1) { interpreter, this, arguments, _ in
            try interpreter.runArrayIteration(.every, name: "every", this: this, arguments: arguments)
        }
        method(arrayPrototype, "find", 1) { interpreter, this, arguments, _ in
            try interpreter.runArrayIteration(.find, name: "find", this: this, arguments: arguments)
        }
        method(arrayPrototype, "findIndex", 1) { interpreter, this, arguments, _ in
            try interpreter.runArrayIteration(.findIndex, name: "findIndex", this: this, arguments: arguments)
        }
        method(arrayPrototype, "reduce", 1) { interpreter, this, arguments, _ in
            try interpreter.runArrayReduce(fromRight: false, name: "reduce", this: this, arguments: arguments)
        }
        method(arrayPrototype, "reduceRight", 1) { interpreter, this, arguments, _ in
            try interpreter.runArrayReduce(
                fromRight: true,
                name: "reduceRight",
                this: this,
                arguments: arguments
            )
        }
    }

    /// `CreateDataProperty` for an index.
    func createElement(_ index: Double, of object: JSObject, _ value: JSValue) throws {
        if object.acceptsDenseElements(1, at: index) { return object.appendElement(value) }
        try createDataProperty(object, arrayKey(index), value)
    }
}
