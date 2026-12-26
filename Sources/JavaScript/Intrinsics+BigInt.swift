extension JSInterpreter {
    /// ToBigInt. Only a call to the BigInt function permits Number input.
    func toBigInt(_ value: JSValue, allowNumber: Bool = false) throws -> JSBigInt {
        switch try toPrimitive(value, hint: .number) {
        case .bigInt(let integer): return integer
        case .boolean(let flag): return flag ? .one : .zero
        case .number(let number) where allowNumber: return try JSBigInt(number)
        case .string(let text):
            guard let integer = try stringToBigInt(text) else { throw JSError.syntax("invalid BigInt") }
            return try integer.materialized()
        default: throw JSError.type("cannot convert value to a BigInt")
        }
    }

    private static func thisBigInt(_ value: JSValue) throws -> JSBigInt {
        if case .bigInt(let integer) = value { return integer }
        if case .object(let wrapper) = value, case .bigInt(let integer) = wrapper.primitive { return integer }
        throw JSError.type("incompatible BigInt receiver")
    }

    func installBigInt() {
        let function = constructor("BigInt", 1, prototype: bigIntPrototype) {
            interpreter,
            _,
            arguments,
            target in
            guard target == nil else { throw JSError.type("BigInt is not a constructor") }
            return .bigInt(try interpreter.toBigInt(arguments.at(0), allowNumber: true))
        }
        function.asFunction?.native?.direct = { arguments, count, result, _ in
            guard count > 0 else { return false }
            switch arguments.assumingMemoryBound(to: JSValue.self).pointee {
            case .bigInt(let integer): return JSDirect.store(.bigInt(integer), in: result)
            case .number(let number):
                guard let integer = Int64(exactly: number) else { return false }
                return JSDirect.store(
                    .bigInt(JSBigInt(bitPattern: UInt64(bitPattern: integer), signed: true)),
                    in: result
                )
            default: return false
            }
        }
        let directBodies: [JSDirectBody] = [
            { arguments, count, result, _ in JSDirect.truncate(arguments, count, result, signed: true) },
            { arguments, count, result, _ in JSDirect.truncate(arguments, count, result, signed: false) },
        ]
        for (index, (name, signed)) in [("asIntN", true), ("asUintN", false)].enumerated() {
            method(function, name, 2, direct: directBodies[index]) { interpreter, _, arguments, _ in
                let bits = try interpreter.toIntegerOrInfinity(arguments.at(0))
                guard bits >= 0, bits <= 9_007_199_254_740_991 else {
                    throw JSError.range("invalid bit width")
                }
                let integer = try interpreter.toBigInt(arguments.at(1))
                return .bigInt(try integer.truncated(to: Int(bits), signed: signed))
            }
        }
        defineTag(bigIntPrototype, "BigInt")
        method(bigIntPrototype, "valueOf", 0) { _, this, _, _ in
            .bigInt(try Self.thisBigInt(this))
        }
        method(bigIntPrototype, "toLocaleString", 0) { interpreter, this, arguments, _ in
            try interpreter.localizedNumber(.bigInt(Self.thisBigInt(this)), arguments)
        }
        method(
            bigIntPrototype,
            "toString",
            1,
            direct: { arguments, count, result, _ in
                guard count == 0 else { return false }
                let receiver = arguments.assumingMemoryBound(to: JSValue.self) - 1
                return JSDirect.storeText(of: receiver, in: result)
            }
        ) { interpreter, this, arguments, _ in
            let value = try Self.thisBigInt(this)
            let radix = try interpreter.stringRadix(arguments.at(0))
            return .string(try interpreter.bigIntString(value, radix: radix))
        }
    }

    func applyBigInt(_ operation: JSBinaryOperator, _ x: JSBigInt, _ y: JSBigInt) throws -> JSBigInt {
        switch operation {
        case .add:
            try chargeBigIntWork(x, y)
            return try x.adding(y)
        case .subtract:
            try chargeBigIntWork(x, y)
            return try x.subtracting(y)
        case .multiply:
            try chargeBigIntProduct(x, y)
            return try x.multiplied(by: y)
        case .power: return try x.power(y, charge: chargeBigIntWork)
        case .divide, .remainder:
            try chargeBigIntProduct(x, y)
            return try x.divided(by: y, wantsRemainder: operation == .remainder)
        case .bitwiseAnd:
            try chargeBigIntWork(x, y)
            return try x.bitwise(.and, y)
        case .bitwiseOr:
            try chargeBigIntWork(x, y)
            return try x.bitwise(.or, y)
        case .bitwiseXor:
            try chargeBigIntWork(x, y)
            return try x.bitwise(.xor, y)
        case .leftShift, .rightShift:
            try chargeBigIntWork(x, y)
            return try x.shifted(by: y, right: operation == .rightShift)
        case .unsignedRightShift: throw JSError.type("BigInt has no unsigned right shift")
        default: throw JSError.syntax("unsupported binary operator '\(operation.rawValue)'")
        }
    }

    func stringToBigInt(_ text: JSString) throws -> JSBigInt.Parsed? {
        try chargeBigIntWork(JSBigInt.parsingWork(bytes: text.length))
        return text.withUTF8(JSBigInt.parse)
    }

    func bigIntString(_ value: JSBigInt, radix: Int = 10) throws -> JSString {
        try chargeBigIntProduct(value, value)
        return value.text(radix: radix)
    }

    @inline(__always)
    private func chargeBigIntWork(_ x: JSBigInt, _ y: JSBigInt) throws {
        guard x.isLarge || y.isLarge else { return }
        let count = x.wordCount + y.wordCount
        if count >= 16 { try chargeBigIntWork(Int128(count)) }
    }

    @inline(__always)
    private func chargeBigIntProduct(_ x: JSBigInt, _ y: JSBigInt) throws {
        guard x.isLarge || y.isLarge else { return }
        let (count, otherCount) = (x.wordCount, y.wordCount)
        if count + otherCount >= 8 { try chargeBigIntWork(Int128(count) * Int128(otherCount)) }
    }

    /// Charge batches of word operations against the same budget as JS code.
    /// Small integers are covered by the ordinary expression step.
    private func chargeBigIntWork(_ units: Int128) throws {
        let cost = units / 16
        guard cost > 0 else { return }
        guard stepsRemaining >= cost else { throw JSError.budgetExceeded("maximumSteps reached") }
        if interruptionRequested?() == true { throw JSError.budgetExceeded("execution interrupted") }
        stepsRemaining -= Int(cost)
    }
}

extension JSDirect {
    @inline(__always)
    fileprivate static func truncate(
        _ arguments: UnsafeRawPointer,
        _ count: Int,
        _ result: UnsafeMutableRawPointer,
        signed: Bool
    ) -> Bool {
        guard count > 1, let bits = number(arguments, 0, of: count), let bits = Int(exactly: bits),
            bits >= 0, bits <= 64,
            case .bigInt(let integer) = (arguments.assumingMemoryBound(to: JSValue.self) + 1).pointee,
            let truncated = try? integer.truncated(to: bits, signed: signed)
        else { return false }
        return store(.bigInt(truncated), in: result)
    }

    /// Stores the decimal text of an integer that is not long.
    @inline(__always)
    static func storeText(of value: UnsafePointer<JSValue>, in result: UnsafeMutableRawPointer) -> Bool {
        guard case .bigInt(let integer) = value.pointee, integer.wordCount <= 32 else { return false }
        return store(.string(integer.text()), in: result)
    }
}
