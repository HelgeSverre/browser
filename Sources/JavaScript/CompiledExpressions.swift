// MARK: Operators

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

    @inline(__always)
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

    private static func remainder(_ x: Double, _ y: Double) -> Double {
        // Exact and much faster for the common non-negative integers. A negative
        // dividend can produce negative zero.
        if x >= 0, y > 0, x <= 9_007_199_254_740_991, y <= 9_007_199_254_740_991 {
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

    @inline(__always)
    func compare(_ x: Double, _ y: Double) -> Bool {
        switch self {
        case .less: return x < y
        case .greater: return x > y
        case .lessOrEqual: return x <= y
        case .greaterOrEqual: return x >= y
        }
    }
}

extension JSCompiledExpression {
    /// Whether evaluation only reads constants and variables, so that `plainNumber` changes
    /// nothing even when it succeeds.
    fileprivate var onlyReads: Bool {
        self is JSConstant || self is JSRegisterRead || self is JSEnvironmentRead
            || (self as? JSNumericBinary)?.operandsOnlyRead == true
    }
}

final class JSNumericBinary: JSCompiledExpression {
    let left: JSCompiledExpression
    let right: JSCompiledExpression
    let numeric: JSNumericOperation
    let operation: JSBinaryOperator
    /// The left operand has no effect that a failing right operand would leave behind.
    private let leftOnlyReads: Bool
    private let leftOperand: JSOperand
    private let rightOperand: JSOperand
    fileprivate let operandsOnlyRead: Bool

    init(
        _ left: JSCompiledExpression,
        _ numeric: JSNumericOperation,
        _ operation: JSBinaryOperator,
        _ right: JSCompiledExpression
    ) {
        self.left = left
        self.numeric = numeric
        self.operation = operation
        self.right = right
        leftOperand = JSOperand(left)
        rightOperand = JSOperand(right)
        leftOnlyReads = left.onlyReads
        operandsOnlyRead = leftOnlyReads && right.onlyReads
    }

    override func plainNumber(_ interpreter: JSInterpreter, _ frame: JSFramePointer) -> Double? {
        guard leftOnlyReads, let x = leftOperand.plainNumber(interpreter, frame),
            let y = rightOperand.plainNumber(interpreter, frame)
        else { return nil }
        return numeric.apply(x, y)
    }

    override func value(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSValue {
        guard let x = try leftOperand.number(interpreter, frame) else {
            let left = interpreter.takeOperand()
            return try interpreter.applyBinary(operation, left, try right.value(interpreter, frame))
        }
        guard let y = try rightOperand.number(interpreter, frame) else {
            return try interpreter.applyBinary(operation, .number(x), interpreter.takeOperand())
        }
        return .number(numeric.apply(x, y))
    }

    override func number(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> Double? {
        guard let x = try leftOperand.number(interpreter, frame) else {
            let left = interpreter.takeOperand()
            let right = try right.value(interpreter, frame)
            return interpreter.operand(try interpreter.applyBinary(operation, left, right))
        }
        guard let y = try rightOperand.number(interpreter, frame) else {
            let right = interpreter.takeOperand()
            return interpreter.operand(try interpreter.applyBinary(operation, .number(x), right))
        }
        return numeric.apply(x, y)
    }
}

final class JSComparison: JSCompiledExpression {
    let left: JSCompiledExpression
    let right: JSCompiledExpression
    let numeric: JSNumericComparison
    let operation: JSBinaryOperator
    private let leftOperand: JSOperand
    private let rightOperand: JSOperand

    init(
        _ left: JSCompiledExpression,
        _ numeric: JSNumericComparison,
        _ operation: JSBinaryOperator,
        _ right: JSCompiledExpression
    ) {
        self.left = left
        self.numeric = numeric
        self.operation = operation
        self.right = right
        leftOperand = JSOperand(left)
        rightOperand = JSOperand(right)
    }

    override func value(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSValue {
        .boolean(try test(interpreter, frame))
    }

    override func test(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> Bool {
        guard let x = try leftOperand.number(interpreter, frame) else {
            let left = interpreter.takeOperand()
            let right = try right.value(interpreter, frame)
            return JSInterpreter.toBoolean(try interpreter.applyBinary(operation, left, right))
        }
        guard let y = try rightOperand.number(interpreter, frame) else {
            let right = interpreter.takeOperand()
            return JSInterpreter.toBoolean(try interpreter.applyBinary(operation, .number(x), right))
        }
        return numeric.compare(x, y)
    }
}

final class JSStrictEquality: JSCompiledExpression {
    let left: JSCompiledExpression
    let right: JSCompiledExpression
    let expected: Bool

    init(_ left: JSCompiledExpression, _ right: JSCompiledExpression, expected: Bool) {
        self.left = left
        self.right = right
        self.expected = expected
    }

    override func value(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSValue {
        .boolean(try test(interpreter, frame))
    }

    override func test(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> Bool {
        guard let x = try left.number(interpreter, frame) else {
            let left = interpreter.takeOperand()
            let right = try right.value(interpreter, frame)
            return JSInterpreter.isStrictlyEqual(left, right) == expected
        }
        guard let y = try right.number(interpreter, frame) else {
            interpreter.dropOperand()
            return !expected
        }
        return (x == y) == expected
    }
}

/// Operators without a specialized node.
final class JSGeneralBinary: JSCompiledExpression {
    let left: JSCompiledExpression
    let operation: JSBinaryOperator
    let right: JSCompiledExpression

    init(_ left: JSCompiledExpression, _ operation: JSBinaryOperator, _ right: JSCompiledExpression) {
        self.left = left
        self.operation = operation
        self.right = right
    }

    override func value(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSValue {
        let left = try left.value(interpreter, frame)
        let right = try right.value(interpreter, frame)
        return try interpreter.applyBinary(operation, left, right)
    }
}

final class JSLogical: JSCompiledExpression {
    let left: JSCompiledExpression
    let operation: JSBinaryOperator
    let right: JSCompiledExpression

    init(_ left: JSCompiledExpression, _ operation: JSBinaryOperator, _ right: JSCompiledExpression) {
        self.left = left
        self.operation = operation
        self.right = right
    }

    override func value(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSValue {
        let left = try left.value(interpreter, frame)
        let continues: Bool
        switch operation {
        case .logicalAnd: continues = JSInterpreter.toBoolean(left)
        case .logicalOr: continues = !JSInterpreter.toBoolean(left)
        default: continues = JSInterpreter.isNullish(left)
        }
        return continues ? try right.value(interpreter, frame) : left
    }

    override func test(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> Bool {
        switch operation {
        case .logicalAnd: return try left.test(interpreter, frame) && right.test(interpreter, frame)
        case .logicalOr: return try left.test(interpreter, frame) || right.test(interpreter, frame)
        default: return JSInterpreter.toBoolean(try value(interpreter, frame))
        }
    }

    override func discard(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws {
        switch operation {
        case .logicalAnd:
            if try left.test(interpreter, frame) { try right.discard(interpreter, frame) }
        case .logicalOr:
            if try !left.test(interpreter, frame) { try right.discard(interpreter, frame) }
        default: _ = try value(interpreter, frame)
        }
    }
}

final class JSConditional: JSCompiledExpression {
    let condition: JSCompiledExpression
    let consequent: JSCompiledExpression
    let alternative: JSCompiledExpression

    init(
        _ condition: JSCompiledExpression,
        _ consequent: JSCompiledExpression,
        _ alternative: JSCompiledExpression
    ) {
        self.condition = condition
        self.consequent = consequent
        self.alternative = alternative
    }

    override func value(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSValue {
        try condition.test(interpreter, frame)
            ? consequent.value(interpreter, frame) : alternative.value(interpreter, frame)
    }

    override func test(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> Bool {
        try condition.test(interpreter, frame)
            ? consequent.test(interpreter, frame) : alternative.test(interpreter, frame)
    }

    override func discard(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws {
        try condition.test(interpreter, frame)
            ? consequent.discard(interpreter, frame) : alternative.discard(interpreter, frame)
    }
}

final class JSSequence: JSCompiledExpression {
    let effects: JSNodeList<JSCompiledExpression>
    let last: JSCompiledExpression

    init(_ effects: [JSCompiledExpression], _ last: JSCompiledExpression) {
        self.effects = JSNodeList(effects)
        self.last = last
    }

    @inline(__always)
    private func runEffects(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws {
        for index in 0..<effects.count {
            try effects.nodes[index]._withUnsafeGuaranteedRef { try $0.discard(interpreter, frame) }
        }
    }

    override func value(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSValue {
        try runEffects(interpreter, frame)
        return try last.value(interpreter, frame)
    }

    override func test(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> Bool {
        try runEffects(interpreter, frame)
        return try last.test(interpreter, frame)
    }

    override func discard(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws {
        try runEffects(interpreter, frame)
        try last.discard(interpreter, frame)
    }
}

final class JSNot: JSCompiledExpression {
    let operand: JSCompiledExpression

    init(_ operand: JSCompiledExpression) { self.operand = operand }

    override func value(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSValue {
        .boolean(try !operand.test(interpreter, frame))
    }

    override func test(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> Bool {
        try !operand.test(interpreter, frame)
    }
}

final class JSUnary: JSCompiledExpression {
    let operation: JSUnaryOperator
    let operand: JSCompiledExpression

    init(_ operation: JSUnaryOperator, _ operand: JSCompiledExpression) {
        self.operation = operation
        self.operand = operand
    }

    override func value(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSValue {
        try interpreter.applyUnary(operation, to: operand.value(interpreter, frame))
    }
}

/// `delete object[key]`.
final class JSDeleteMember: JSCompiledExpression {
    let object: JSCompiledExpression
    let key: JSCompiledExpression

    init(_ object: JSCompiledExpression, _ key: JSCompiledExpression) {
        self.object = object
        self.key = key
    }

    override func value(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSValue {
        let base = try object.value(interpreter, frame)
        let key = try key.value(interpreter, frame)
        return .boolean(try interpreter.deleteMember(base, key))
    }
}

// MARK: Members

/// The name of a property that one site in the source reads, with its packed key and the cache of the
/// site.
struct JSCompiledName {
    let name: JSString
    let packed: PackedASCII?
    private let cache: UnsafeMutablePointer<JSReadCache>
    private let isLength: Bool
    /// Some kinds of objects have such a property without storing it, or lack it without looking at
    /// their prototype.
    private let isCanonicalNumber: Bool

    /// The compiled function that holds the name holds `caches` too.
    init(name: JSString, packed: PackedASCII?, caches: JSPropertyCaches) {
        self.name = name
        self.packed = packed
        cache = caches.makeReadCache()
        isLength = name == "length"
        isCanonicalNumber = JSObject.isCanonicalNumber(name, packed)
    }

    @inline(__always)
    func read(_ base: JSValue, _ interpreter: JSInterpreter) throws -> JSValue {
        if case .object(let object) = base { return try read(object: object, interpreter) }
        if isLength, case .string(let text) = base { return .number(Double(text.length)) }
        return try readPrimitive(base, interpreter)
    }

    /// Reads the property of an object that the caller keeps alive in a variable.
    @inline(__always)
    func read(object: JSObject, _ interpreter: JSInterpreter) throws -> JSValue {
        if object.shapeID == cache.pointee.ownShape {
            return object.cachedValue(at: cache.pointee.ownSlot, of: name)
        }
        if isLength, object.kind == .array { return .number(Double(object.arrayLength)) }
        // A getter can replace the variable, so the lookup holds the object itself.
        if isCanonicalNumber { return try readUncached(.object(object), interpreter) }
        return try interpreter.readNamed(object, name, packed, cache)
    }

    @inline(never)
    private func readPrimitive(_ base: JSValue, _ interpreter: JSInterpreter) throws -> JSValue {
        guard !isCanonicalNumber, let prototype = interpreter.primitivePrototype(of: base) else {
            return try readUncached(base, interpreter)
        }
        return try interpreter.readNamed(of: base, from: prototype, name, packed, cache)
    }

    @inline(never)
    private func readUncached(_ base: JSValue, _ interpreter: JSInterpreter) throws -> JSValue {
        if JSInterpreter.isNullish(base) { _ = try interpreter.propertyKey(.string(name), of: base) }
        return try interpreter.getValue(base, .string(name), packed: packed)
    }
}

/// The name of a property that one site in the source assigns, with its packed key and the cache of the
/// site.
struct JSAssignedName {
    let name: JSString
    private let packed: PackedASCII?
    private let cache: UnsafeMutablePointer<JSWriteCache>
    /// Some kinds of objects keep such a property in another place, or ignore the assignment.
    private let isCanonicalNumber: Bool

    /// The compiled function that holds the name holds `caches` too.
    init(name: JSString, packed: PackedASCII?, caches: JSPropertyCaches) {
        self.name = name
        self.packed = packed
        cache = caches.makeWriteCache()
        isCanonicalNumber = JSObject.isCanonicalNumber(name, packed)
    }

    /// Writes the property of an object that the caller keeps alive until a setter runs.
    @inline(__always)
    func write(object: JSObject, _ value: JSValue, _ interpreter: JSInterpreter) throws {
        if object.shapeID == cache.pointee.ownShape {
            object.replaceCachedData(at: cache.pointee.ownSlot, of: name, value)
            return
        }
        if isCanonicalNumber { return try writeUncached(.object(object), value, interpreter) }
        try interpreter.writeNamed(object, name, packed, value, cache)
    }

    @inline(__always)
    func write(_ base: JSValue, _ value: JSValue, _ interpreter: JSInterpreter) throws {
        if case .object(let object) = base { return try write(object: object, value, interpreter) }
        try writeUncached(base, value, interpreter)
    }

    @inline(never)
    private func writeUncached(_ base: JSValue, _ value: JSValue, _ interpreter: JSInterpreter) throws {
        try interpreter.put(base, .string(name), value)
    }
}

extension JSInterpreter {
    @inline(__always)
    func readElement(_ base: JSValue, _ key: JSValue) throws -> JSValue {
        if case .number(let number) = key, case .object(let object) = base, object.kind == .array,
            let index = Int(exactly: number), index >= 0, index < object.elements.count
        {
            return object.elements[index]
        }
        return try readElementSlowly(base, key)
    }

    @inline(never)
    private func readElementSlowly(_ base: JSValue, _ key: JSValue) throws -> JSValue {
        if let value = try fastGetElement(base, key) { return value }
        return try getValue(base, try propertyKey(key, of: base))
    }

    /// Reads an element of an object that the caller keeps alive in a variable.
    @inline(__always)
    func readElement(of object: JSObject, _ number: Double) throws -> JSValue {
        if object.kind == .array, let index = Int(exactly: number), index >= 0, index < object.elements.count
        {
            return object.elements[index]
        }
        // A getter can replace the variable, so the lookup holds the object itself.
        return try readElementSlowly(.object(object), .number(number))
    }

    /// Writes an element of an object that the caller keeps alive in a variable.
    @inline(__always)
    func writeElement(of object: JSObject, _ number: Double, _ value: JSValue) throws {
        if object.kind == .array, let index = Int(exactly: number), index >= 0,
            object.elements.replace(at: index, with: value)
        {
            return
        }
        try writeElementSlowly(.object(object), .number(number), value)
    }

    @inline(__always)
    func writeElement(_ base: JSValue, _ key: JSValue, _ value: JSValue) throws {
        if case .number(let number) = key, case .object(let object) = base, object.kind == .array,
            let index = Int(exactly: number), index >= 0, object.elements.replace(at: index, with: value)
        {
            return
        }
        try writeElementSlowly(base, key, value)
    }

    @inline(never)
    private func writeElementSlowly(_ base: JSValue, _ key: JSValue, _ value: JSValue) throws {
        if try fastPutElement(base, key, value) != nil { return }
        try put(base, try propertyKey(key, of: base), value, origin: .data)
    }
}

final class JSNamedMember: JSCompiledExpression {
    let object: JSCompiledExpression
    let name: JSCompiledName
    private let objectOperand: JSOperand

    init(_ object: JSCompiledExpression, _ name: JSCompiledName) {
        self.object = object
        self.name = name
        objectOperand = JSOperand(object)
    }

    override func value(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSValue {
        if let base = objectOperand.storage(interpreter, frame)?.unretainedObject {
            return try base._withUnsafeGuaranteedRef { try name.read(object: $0, interpreter) }
        }
        let base = try object.value(interpreter, frame)
        return try name.read(base, interpreter)
    }
}

final class JSElement: JSCompiledExpression {
    let object: JSCompiledExpression
    let key: JSCompiledExpression
    private let objectOperand: JSOperand
    private let keyOperand: JSOperand

    init(_ object: JSCompiledExpression, _ key: JSCompiledExpression) {
        self.object = object
        self.key = key
        objectOperand = JSOperand(object)
        keyOperand = JSOperand(key)
    }

    override func value(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSValue {
        if let base = objectOperand.storage(interpreter, frame)?.unretainedObject {
            // An object in a variable stays alive while a plain key is read.
            if let number = keyOperand.plainNumber(interpreter, frame) {
                return try base._withUnsafeGuaranteedRef { try interpreter.readElement(of: $0, number) }
            }
            // Any other key can run code that replaces the variable.
            let target = base.takeUnretainedValue()
            guard let number = try keyOperand.number(interpreter, frame) else {
                return try interpreter.readElement(.object(target), interpreter.takeOperand())
            }
            return try interpreter.readElement(of: target, number)
        }
        let base = try object.value(interpreter, frame)
        let key = try key.value(interpreter, frame)
        return try interpreter.readElement(base, key)
    }

    override func number(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> Double? {
        if let base = objectOperand.storage(interpreter, frame)?.unretainedObject {
            if let number = keyOperand.plainNumber(interpreter, frame) {
                return try base._withUnsafeGuaranteedRef { try self.number(of: $0, number, interpreter) }
            }
            let target = base.takeUnretainedValue()
            guard let number = try keyOperand.number(interpreter, frame) else {
                let key = interpreter.takeOperand()
                return interpreter.operand(try interpreter.readElement(.object(target), key))
            }
            return try self.number(of: target, number, interpreter)
        }
        return interpreter.operand(try value(interpreter, frame))
    }

    @inline(__always)
    private func number(of object: JSObject, _ number: Double, _ interpreter: JSInterpreter) throws -> Double?
    {
        if object.kind == .array, let index = Int(exactly: number), index >= 0,
            index < object.elements.count, case .number(let element) = object.elements[index]
        {
            return element
        }
        return interpreter.operand(try interpreter.readElement(of: object, number))
    }
}

final class JSPrivateRead: JSCompiledExpression {
    let object: JSCompiledExpression
    let name: String

    init(_ object: JSCompiledExpression, _ name: String) {
        self.object = object
        self.name = name
    }

    override func value(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSValue {
        let base = try object.value(interpreter, frame)
        return try interpreter.privateGet(
            base,
            try interpreter.privateName(name, in: frame.pointee.environment)
        )
    }
}

final class JSNamedAssignment: JSCompiledExpression {
    let object: JSCompiledExpression
    let name: JSAssignedName
    let operand: JSCompiledExpression
    private let objectOperand: JSOperand
    private let valueOperand: JSOperand

    init(_ object: JSCompiledExpression, _ name: JSAssignedName, _ operand: JSCompiledExpression) {
        self.object = object
        self.name = name
        self.operand = operand
        objectOperand = JSOperand(object)
        valueOperand = JSOperand(operand)
    }

    override func value(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSValue {
        // An object in a variable stays alive while another variable is read.
        if let base = objectOperand.storage(interpreter, frame)?.unretainedObject {
            if let source = valueOperand.storage(interpreter, frame) {
                let value = source.pointee
                try base._withUnsafeGuaranteedRef { try name.write(object: $0, value, interpreter) }
                return value
            }
            // The value can run code that replaces the variable.
            let target = base.takeUnretainedValue()
            let value = try operand.value(interpreter, frame)
            try name.write(object: target, value, interpreter)
            return value
        }
        let base = try object.value(interpreter, frame)
        let value = try operand.value(interpreter, frame)
        if JSInterpreter.isNullish(base) { _ = try interpreter.propertyKey(.string(name.name), of: base) }
        try name.write(base, value, interpreter)
        return value
    }
}

final class JSElementAssignment: JSCompiledExpression {
    let object: JSCompiledExpression
    let key: JSCompiledExpression
    let operand: JSCompiledExpression
    private let objectOperand: JSOperand
    private let keyOperand: JSOperand
    private let valueOperand: JSOperand

    init(_ object: JSCompiledExpression, _ key: JSCompiledExpression, _ operand: JSCompiledExpression) {
        self.object = object
        self.key = key
        self.operand = operand
        objectOperand = JSOperand(object)
        keyOperand = JSOperand(key)
        valueOperand = JSOperand(operand)
    }

    override func value(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSValue {
        if let base = objectOperand.storage(interpreter, frame)?.unretainedObject {
            // An object in a variable stays alive while a plain key and a variable are read.
            if let number = keyOperand.plainNumber(interpreter, frame) {
                if let source = valueOperand.storage(interpreter, frame) {
                    let value = source.pointee
                    try base._withUnsafeGuaranteedRef { try interpreter.writeElement(of: $0, number, value) }
                    return value
                }
                // The key has been evaluated, and the value can run code that replaces the variable.
                let target = base.takeUnretainedValue()
                let value = try operand.value(interpreter, frame)
                try interpreter.writeElement(of: target, number, value)
                return value
            }
            // Any other key can run such code as well.
            let target = base.takeUnretainedValue()
            if let number = try keyOperand.number(interpreter, frame) {
                let value = try operand.value(interpreter, frame)
                try interpreter.writeElement(of: target, number, value)
                return value
            }
            let key = interpreter.takeOperand()
            let value = try operand.value(interpreter, frame)
            try interpreter.writeElement(.object(target), key, value)
            return value
        }
        let base = try object.value(interpreter, frame)
        let key = try key.value(interpreter, frame)
        let value = try operand.value(interpreter, frame)
        try interpreter.writeElement(base, key, value)
        return value
    }
}

final class JSPrivateAssignment: JSCompiledExpression {
    let object: JSCompiledExpression
    let name: String
    let operand: JSCompiledExpression

    init(_ object: JSCompiledExpression, _ name: String, _ operand: JSCompiledExpression) {
        self.object = object
        self.name = name
        self.operand = operand
    }

    override func value(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSValue {
        let base = try object.value(interpreter, frame)
        let key = try interpreter.privateName(name, in: frame.pointee.environment)
        let value = try operand.value(interpreter, frame)
        try interpreter.privateSet(base, key, value)
        return value
    }
}

/// A compound or logical assignment to a member.
final class JSMemberCompoundAssignment: JSCompiledExpression {
    let target: JSMemberTarget
    let operation: JSAssignmentOperator
    let operand: JSCompiledExpression

    init(_ target: JSMemberTarget, _ operation: JSAssignmentOperator, _ operand: JSCompiledExpression) {
        self.target = target
        self.operation = operation
        self.operand = operand
    }

    override func value(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSValue {
        var reference = try target.reference(interpreter, frame)
        let existing = try target.read(&reference, interpreter)
        if let binary = operation.binary {
            let operand = try operand.value(interpreter, frame)
            let value = try interpreter.applyBinary(binary, existing, operand)
            try target.write(reference, value, interpreter)
            return value
        }
        guard operation.assigns(over: existing) else { return existing }
        let value = try operand.value(interpreter, frame)
        try target.write(reference, value, interpreter)
        return value
    }
}

final class JSMemberUpdate: JSCompiledExpression {
    let target: JSMemberTarget
    let delta: Double
    let prefix: Bool

    init(_ target: JSMemberTarget, delta: Double, prefix: Bool) {
        self.target = target
        self.delta = delta
        self.prefix = prefix
    }

    override func value(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSValue {
        var reference = try target.reference(interpreter, frame)
        let (old, new) = try interpreter.updated(try target.read(&reference, interpreter), by: delta)
        try target.write(reference, new, interpreter)
        return prefix ? new : old
    }
}

/// A member that is read and then written with one evaluation of its base and key.
final class JSMemberTarget {
    enum Key {
        case named(JSCompiledName)
        case computed(JSCompiledExpression)
        case privateName(String)
    }

    enum Reference {
        case named(JSValue)
        case element(JSValue, JSValue)
        case privateName(JSValue, JSPrivateName)
    }

    let object: JSCompiledExpression
    let key: Key
    /// The name for assignments, if the key is a name.
    let assignedName: JSAssignedName?

    init(_ object: JSCompiledExpression, _ key: Key, _ assignedName: JSAssignedName? = nil) {
        self.object = object
        self.key = key
        self.assignedName = assignedName
    }

    @inline(__always)
    func reference(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> Reference {
        let base = try object.value(interpreter, frame)
        switch key {
        case .named: return .named(base)
        case .computed(let key): return .element(base, try key.value(interpreter, frame))
        case .privateName(let name):
            return .privateName(base, try interpreter.privateName(name, in: frame.pointee.environment))
        }
    }

    /// Converts a key once when the ordinary property path handles it.
    @inline(__always)
    func read(_ reference: inout Reference, _ interpreter: JSInterpreter) throws -> JSValue {
        switch reference {
        case .named(let base):
            guard case .named(let name) = key else { preconditionFailure("a named reference has a name") }
            return try name.read(base, interpreter)
        case .element(let base, let key):
            if let value = try interpreter.fastGetElement(base, key) { return value }
            let name = try interpreter.propertyKey(key, of: base)
            reference = .element(base, name.value)
            return try interpreter.getValue(base, name)
        case .privateName(let base, let name): return try interpreter.privateGet(base, name)
        }
    }

    @inline(__always)
    func write(_ reference: Reference, _ value: JSValue, _ interpreter: JSInterpreter) throws {
        switch reference {
        case .named(let base):
            guard let name = assignedName else { preconditionFailure("a named reference has a name") }
            if JSInterpreter.isNullish(base) {
                _ = try interpreter.propertyKey(.string(name.name), of: base)
            }
            try name.write(base, value, interpreter)
        case .element(let base, let key): try interpreter.writeElement(base, key, value)
        case .privateName(let base, let name): try interpreter.privateSet(base, name, value)
        }
    }
}

// MARK: Optional chains

/// The extent of an optional chain, which is `undefined` when a link inside it exits.
final class JSOptionalChain: JSCompiledExpression {
    let chain: JSCompiledExpression

    init(_ chain: JSCompiledExpression) { self.chain = chain }

    override func value(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSValue {
        do { return try chain.value(interpreter, frame) } catch is JSOptionalChainExit { return .undefined }
    }
}

final class JSOptionalMember: JSCompiledExpression {
    let object: JSCompiledExpression
    let key: JSMemberTarget.Key
    /// The whole chain is this link, so it can finish without unwinding.
    let endsChain: Bool

    init(_ object: JSCompiledExpression, _ key: JSMemberTarget.Key, endsChain: Bool) {
        self.object = object
        self.key = key
        self.endsChain = endsChain
    }

    override func value(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSValue {
        let base: JSValue
        if endsChain {
            // The base can hold an earlier link of the same chain.
            do { base = try object.value(interpreter, frame) } catch is JSOptionalChainExit {
                return .undefined
            }
        } else {
            base = try object.value(interpreter, frame)
        }
        if JSInterpreter.isNullish(base) {
            if endsChain { return .undefined }
            throw JSOptionalChainExit()
        }
        return try read(base, interpreter, frame)
    }

    @inline(__always)
    func read(_ base: JSValue, _ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSValue {
        switch key {
        case .named(let name): return try name.read(base, interpreter)
        case .computed(let key): return try interpreter.readElement(base, key.value(interpreter, frame))
        case .privateName(let name):
            return try interpreter.privateGet(
                base,
                try interpreter.privateName(name, in: frame.pointee.environment)
            )
        }
    }
}

// MARK: Literals

final class JSFunctionLiteral: JSCompiledExpression {
    let node: JSFunctionNode

    init(_ node: JSFunctionNode) { self.node = node }

    override func value(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSValue {
        .object(interpreter.makeFunction(node, scope: frame.pointee.environment))
    }
}

final class JSRegExpLiteral: JSCompiledExpression {
    let pattern: JSRegExpState

    init(_ pattern: JSRegExpState) { self.pattern = pattern }

    override func value(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSValue {
        .object(interpreter.makeRegExp(pattern))
    }
}

final class JSTemplate: JSCompiledExpression {
    let strings: [JSString]
    let substitutions: [JSCompiledExpression]

    init(_ strings: [JSString], _ substitutions: [JSCompiledExpression]) {
        self.strings = strings
        self.substitutions = substitutions
    }

    override func value(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSValue {
        var result = strings.first ?? ""
        for index in 0..<substitutions.count {
            try interpreter.appendSubstitution(
                try substitutions[index].value(interpreter, frame),
                suffix: strings[index + 1],
                to: &result
            )
        }
        return .string(result)
    }
}

final class JSArrayLiteral: JSCompiledExpression {
    enum Element {
        case value(JSCompiledExpression)
        case spread(JSCompiledExpression)
        case hole
    }

    let elements: [Element]
    /// The operands of a literal without holes and spread elements.
    let operands: JSNodeList<JSCompiledExpression>?

    init(_ elements: [Element]) {
        self.elements = elements
        let values = elements.compactMap { element in
            if case .value(let operand) = element { return operand }
            return nil
        }
        operands = values.count == elements.count ? JSNodeList(values) : nil
    }

    override func value(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSValue {
        if let operands {
            return .object(interpreter.makeArray(try operands.values(interpreter, frame)))
        }
        let array = interpreter.makeArray()
        array.elements.reserveCapacity(elements.count)
        for index in 0..<elements.count {
            switch elements[index] {
            case .value(let operand): append(try operand.value(interpreter, frame), to: array)
            case .spread(let operand):
                for value in try interpreter.iterate(operand.value(interpreter, frame)) {
                    append(value, to: array)
                }
            case .hole: array.arrayLength += 1
            }
        }
        return .object(array)
    }

    @inline(__always)
    private func append(_ value: JSValue, to array: JSObject) {
        if array.elements.count == array.arrayLength {
            array.elements.append(value)
            array.arrayLength += 1
        } else {
            array.defineOwn(String(array.arrayLength), JSProperty(slot: .data(value)))
        }
    }
}

final class JSObjectLiteral: JSCompiledExpression {
    struct Property {
        let syntax: JSPropertyNode
        /// The expression of a computed key.
        let key: JSCompiledExpression?
        let value: JSCompiledExpression
    }

    let properties: [Property]
    private var plan: JSLiteralPlan?
    /// The values of the properties, for a literal with a plan.
    private let values: JSNodeList<JSCompiledExpression>
    private let slotClass: UInt8
    /// The properties whose values are methods with a home object, for a literal with a plan.
    private let methods: [Int]

    init(_ properties: [Property]) {
        self.properties = properties
        plan = JSLiteralPlan(properties.map(\.syntax))
        values = JSNodeList(plan == nil ? [] : properties.map(\.value))
        slotClass = JSSlotBuffer.sizeClass(for: values.count)
        methods =
            plan == nil
            ? []
            : properties.indices.filter { index in
                if case .function(let node) = properties[index].syntax.value { return node.needsHomeObject }
                return false
            }
    }

    override func value(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSValue {
        let count = values.count
        guard count > 0 else { return try defineProperties(interpreter, frame) }
        let slots = JSSlotBuffer.allocate(slotClass)
        var filled = 0
        do {
            while filled < count {
                (slots + filled).initialize(to: try values.value(filled, interpreter, frame))
                filled += 1
            }
        } catch {
            JSSlotBuffer.destroy(slots, slotClass, initialized: filled)
            throw error
        }
        // The values can have run this literal, or freed the shape.
        let object: JSObject
        if let shape = plan?.shape(in: interpreter.realm.shapes) {
            object = interpreter.makeObject(shape: shape, slots, slotClass)
        } else {
            object = interpreter.makeObject()
            plan?.define(slots, on: object)
            JSSlotBuffer.free(slots, slotClass)
        }
        for index in methods {
            if case .object(let method) = object.storedValues[index] { method.homeObject = object }
        }
        return .object(object)
    }

    @inline(never)
    private func defineProperties(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSValue {
        let object = interpreter.makeObject()
        object.reserveSlots(properties.count)
        for index in 0..<properties.count {
            let key: JSPropertyKey
            if let computed = properties[index].key {
                key = try interpreter.toPropertyKey(try computed.value(interpreter, frame))
            } else if case .fixed(let name) = properties[index].syntax.key {
                key = .string(name)
            } else {
                preconditionFailure("a computed key has an expression")
            }
            let value = try properties[index].value.value(interpreter, frame)
            try interpreter.define(properties[index].syntax, on: object, key: key, value: value)
        }
        return .object(object)
    }
}

/// A destructuring assignment, whose value is its source.
final class JSDestructuringAssignment: JSCompiledExpression {
    let pattern: JSCompiledPattern
    let source: JSCompiledExpression

    init(_ pattern: JSCompiledPattern, _ source: JSCompiledExpression) {
        self.pattern = pattern
        self.source = source
    }

    override func value(_ interpreter: JSInterpreter, _ frame: JSFramePointer) throws -> JSValue {
        let value = try source.value(interpreter, frame)
        try pattern.bind(value, interpreter, frame)
        return value
    }
}
