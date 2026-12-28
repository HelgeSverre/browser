/// An arithmetic or bitwise operator on two numbers.
enum JSNumericOperation {
    case add, subtract, multiply, divide, remainder
    case bitwiseAnd, bitwiseOr, bitwiseXor, leftShift, rightShift, unsignedRightShift

    init?(_ operation: JSBinaryOperator) {
        switch operation {
        case .add: self = .add
        case .subtract: self = .subtract
        case .multiply: self = .multiply
        case .divide: self = .divide
        case .remainder: self = .remainder
        case .bitwiseAnd: self = .bitwiseAnd
        case .bitwiseOr: self = .bitwiseOr
        case .bitwiseXor: self = .bitwiseXor
        case .leftShift: self = .leftShift
        case .rightShift: self = .rightShift
        case .unsignedRightShift: self = .unsignedRightShift
        default: return nil
        }
    }

    /// Transparent, so that a caller with a known operator keeps only the code for that one.
    @_transparent
    func apply(_ x: Double, _ y: Double) -> Double {
        switch self {
        case .add: return x + y
        case .subtract: return x - y
        case .multiply: return x * y
        case .divide: return x / y
        case .remainder: return Self.remainder(x, y)
        case .bitwiseAnd: return Double(JSNumber.toInt32(x) & JSNumber.toInt32(y))
        case .bitwiseOr: return Double(JSNumber.toInt32(x) | JSNumber.toInt32(y))
        case .bitwiseXor: return Double(JSNumber.toInt32(x) ^ JSNumber.toInt32(y))
        case .leftShift: return Double(JSNumber.toInt32(x) << (JSNumber.toUint32(y) & 31))
        case .rightShift: return Double(JSNumber.toInt32(x) >> (JSNumber.toUint32(y) & 31))
        case .unsignedRightShift: return Double(JSNumber.toUint32(x) >> (JSNumber.toUint32(y) & 31))
        }
    }

    @_transparent
    private static func remainder(_ x: Double, _ y: Double) -> Double {
        let dividend = JSNumber.toInt32(x)
        let divisor = JSNumber.toInt32(y)
        if dividend > 0, divisor > 0, Double(dividend) == x, Double(divisor) == y {
            return Double(UInt32(bitPattern: dividend) % UInt32(bitPattern: divisor))
        }
        return exactRemainder(x, y)
    }

    @inline(never)
    private static func exactRemainder(_ x: Double, _ y: Double) -> Double {
        // Exact and much faster for the common positive integers. A dividend that is negative, or
        // negative zero, can produce negative zero.
        if x > 0, y > 0, x <= 9_007_199_254_740_991, y <= 9_007_199_254_740_991 {
            let dividend = Int64(x)
            let divisor = Int64(y)
            if Double(dividend) == x, Double(divisor) == y { return Double(dividend % divisor) }
        }
        return x.truncatingRemainder(dividingBy: y)
    }
}

enum JSNumericComparison {
    case less, greater, lessOrEqual, greaterOrEqual

    init?(_ operation: JSBinaryOperator) {
        switch operation {
        case .lessThan: self = .less
        case .greaterThan: self = .greater
        case .lessThanOrEqual: self = .lessOrEqual
        case .greaterThanOrEqual: self = .greaterOrEqual
        default: return nil
        }
    }

    @_transparent
    func compare(_ x: Double, _ y: Double) -> Bool {
        switch self {
        case .less: return x < y
        case .greater: return x > y
        case .lessOrEqual: return x <= y
        case .greaterOrEqual: return x >= y
        }
    }
}

extension JSInterpreter {
    /// The old and new values of `++` or `--`, after `ToNumeric`.
    @inline(__always)
    func updated(_ value: JSValue, by delta: Double) throws -> (old: JSValue, new: JSValue) {
        if case .number(let number) = value { return (value, .number(number + delta)) }
        return try updatedSlowly(value, by: delta)
    }

    @inline(never)
    private func updatedSlowly(_ value: JSValue, by delta: Double) throws -> (old: JSValue, new: JSValue) {
        let old: JSValue
        if case .bigInt = value { old = value } else { old = try toNumeric(value) }
        if case .bigInt(let integer) = old {
            return (old, .bigInt(try integer.adding(delta > 0 ? .one : -.one)))
        }
        return (old, .number(try toNumber(old) + delta))
    }

    // MARK: Registers

    /// Stores the result of an operator in a register. The operands can be anywhere, also in that
    /// register, and code that the operator runs can replace them.
    @inline(never)
    func applyBinary(
        _ operation: JSBinaryOperator,
        _ left: UnsafePointer<JSValue>,
        _ right: UnsafePointer<JSValue>,
        into result: UnsafeMutablePointer<JSValue>
    ) throws {
        if (left.words.pointee.tag & 0xFE) == JSValueWords.smallBigIntTag,
            (right.words.pointee.tag & 0xFE) == JSValueWords.smallBigIntTag,
            let value = JSBigInt.applyBorrowed(operation, left, right)
        {
            result.store(.bigInt(value))
            return
        }
        result.store(try applyBinary(operation, left.pointee, right.pointee))
    }

    /// Adds `delta` to a register after `ToNumeric` and returns the converted old value.
    @inline(never)
    func update(_ register: UnsafeMutablePointer<JSValue>, by delta: Double) throws -> JSValue {
        let (old, new) = try updated(register.pointee, by: delta)
        register.store(new)
        return old
    }
}
