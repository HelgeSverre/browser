extension JSInterpreter {
    /// ToBigInt. Only a call to the BigInt function permits Number input.
    func toBigInt(_ value: JSValue, allowNumber: Bool = false) throws -> JSBigInt {
        switch try toPrimitive(value, hint: .number) {
        case .bigInt(let integer): return integer
        case .boolean(let flag): return flag ? .one : .zero
        case .number(let number) where allowNumber: return try JSBigInt(number)
        case .string(let text):
            guard let integer = try stringToBigInt(text.text) else { throw JSError.syntax("invalid BigInt") }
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
        for (name, signed) in [("asIntN", true), ("asUintN", false)] {
            method(function, name, 2) { interpreter, _, arguments, _ in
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
        method(bigIntPrototype, "toString", 1) { interpreter, this, arguments, _ in
            let value = try Self.thisBigInt(this)
            let radix = try interpreter.stringRadix(arguments.at(0))
            return .string(try interpreter.bigIntString(value, radix: radix))
        }
    }

    func applyBigInt(_ operation: String, _ x: JSBigInt, _ y: JSBigInt) throws -> JSBigInt {
        try chargeBigIntWork(Int128(x.wordCount + y.wordCount))
        switch operation {
        case "+": return try x.adding(y)
        case "-": return try x.adding(-y)
        case "*":
            try chargeBigIntWork(Int128(x.wordCount) * Int128(y.wordCount))
            return try x.multiplied(by: y)
        case "**": return try x.power(y, charge: chargeBigIntWork)
        case "/", "%":
            if y.wordCount > 1 {
                try chargeBigIntWork(Int128(x.wordCount) * Int128(max(1, x.wordCount - y.wordCount + 1)) * 64)
            }
            let result = try x.divided(by: y)
            return operation == "/" ? result.quotient : result.remainder
        case "&": return try x.bitwise(y, &)
        case "|": return try x.bitwise(y, |)
        case "^": return try x.bitwise(y, ^)
        case "<<": return try x.shifted(by: y)
        case ">>": return try x.shifted(by: -y)
        case ">>>": throw JSError.type("BigInt has no unsigned right shift")
        default: throw JSError.syntax("unsupported binary operator '\(operation)'")
        }
    }

    func stringToBigInt(_ text: String) throws -> JSBigInt.Parsed? {
        try chargeBigIntWork(JSBigInt.parsingWork(bytes: text.utf8.count))
        return JSBigInt.parse(text)
    }

    func bigIntString(_ value: JSBigInt, radix: Int = 10) throws -> String {
        try chargeBigIntWork(Int128(value.wordCount) * Int128(value.wordCount))
        return value.string(radix: radix)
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
