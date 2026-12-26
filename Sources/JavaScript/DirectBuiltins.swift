/// The body of a built-in for a call whose arguments are numbers or strings in registers, which is most
/// calls of the built-ins that have one.
///
/// It gets the first argument, whose predecessor is the receiver, the number of arguments, a register
/// with plain data for the value, and the interpreter. It stores the value and returns true, or returns
/// false and has done nothing, and then the call takes the general body. It runs no script, fails in no
/// way, keeps none of its arguments and leaves them in their registers.
///
/// The parameters are raw pointers and the function has no context, so that a call of it counts no
/// reference.
typealias JSDirectBody =
    @convention(c) (UnsafeRawPointer, Int, UnsafeMutableRawPointer, UnsafeRawPointer)
    -> Bool

/// What the bodies of direct built-ins are made of.
enum JSDirect {
    /// The argument at `index` if it is a number.
    @inline(__always)
    static func number(_ arguments: UnsafeRawPointer, _ index: Int, of count: Int) -> Double? {
        guard index < count,
            case .number(let number) = (arguments.assumingMemoryBound(to: JSValue.self) + index).pointee
        else { return nil }
        return number
    }

    @inline(__always)
    static func store(_ value: JSValue, in result: UnsafeMutableRawPointer) -> Bool {
        // The register holds plain data, which needs no release.
        result.assumingMemoryBound(to: JSValue.self).initialize(to: value)
        return true
    }

    /// A function of one number.
    @inline(__always)
    static func unary(
        _ arguments: UnsafeRawPointer,
        _ count: Int,
        _ result: UnsafeMutableRawPointer,
        _ operation: (Double) -> Double
    ) -> Bool {
        guard let number = number(arguments, 0, of: count) else { return false }
        return store(.number(operation(number)), in: result)
    }

    /// A function of two numbers.
    @inline(__always)
    static func binary(
        _ arguments: UnsafeRawPointer,
        _ count: Int,
        _ result: UnsafeMutableRawPointer,
        _ operation: (Double, Double) -> Double
    ) -> Bool {
        guard let left = number(arguments, 0, of: count), let right = number(arguments, 1, of: count) else {
            return false
        }
        return store(.number(operation(left, right)), in: result)
    }

    /// The code unit of a string receiver at the position that the first argument names, if the string
    /// has it and finds it in constant time, on its own or because the interpreter holds its code units.
    @inline(__always)
    static func codeUnit(_ arguments: UnsafeRawPointer, _ count: Int, _ interpreter: UnsafeRawPointer)
        -> UInt16?
    {
        guard let position = number(arguments, 0, of: count), let index = Int(exactly: position),
            case .string(let text) = (arguments.assumingMemoryBound(to: JSValue.self) - 1).pointee
        else { return nil }
        if text.isIndexed { return text.codeUnit(at: index) }
        return Unmanaged<JSInterpreter>.fromOpaque(interpreter)._withUnsafeGuaranteedRef {
            text.heldCodeUnit(at: index, in: $0.codeUnits)
        }
    }
}
