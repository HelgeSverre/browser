public enum WebAssemblyTrap: Error, Equatable {
    case unreachable, typeMismatch
    case callDepthExceeded, stackOverflow, fuelExhausted, cancelled
    case integerDivideByZero, integerOverflow, invalidConversionToInteger
    case memoryOutOfBounds, tableOutOfBounds, uninitializedElement, indirectCallTypeMismatch
}

public enum WebAssemblyLinkError: Error, Equatable {
    case missingImport(module: String, name: String)
    case incompatibleImport(module: String, name: String)
    case missingFunction(String)
    case resourceLimit
}

public struct WebAssemblyExecutionLimits: Sendable {
    public var maximumCallDepth: Int
    public var maximumStackValues: Int
    public var fuel: Int
    public var maximumMemoryPages: Int
    public var maximumTableElements: Int

    public init(
        maximumCallDepth: Int = 1024,
        maximumStackValues: Int = 1_000_000,
        fuel: Int = 10_000_000,
        maximumMemoryPages: Int = 4096,
        maximumTableElements: Int = 1_000_000
    ) {
        self.maximumCallDepth = maximumCallDepth
        self.maximumStackValues = maximumStackValues
        self.fuel = fuel
        self.maximumMemoryPages = maximumMemoryPages
        self.maximumTableElements = maximumTableElements
    }
}

/// A synchronous realm can enter a second instance from an imported callback.
/// Only the outermost entry supplies fuel, including during instantiation.
package final class WebAssemblyExecutionContext {
    let limits: WebAssemblyExecutionLimits
    private let isCancelled: () -> Bool
    private var active: WebAssemblyExecutionBudget?

    package init(limits: WebAssemblyExecutionLimits, isCancelled: @escaping () -> Bool) {
        self.limits = limits
        self.isCancelled = isCancelled
    }

    func withBudget<T>(_ body: (WebAssemblyExecutionBudget) throws -> T) rethrows -> T {
        if let active { return try body(active) }
        let budget = WebAssemblyExecutionBudget(fuel: limits.fuel, isCancelled: isCancelled)
        active = budget
        defer { active = nil }
        return try body(budget)
    }
}

final class WebAssemblyExecutionBudget {
    private var fuel: Int
    private let isCancelled: () -> Bool

    init(fuel: Int, isCancelled: @escaping () -> Bool) {
        self.fuel = fuel
        self.isCancelled = isCancelled
    }

    func consume(_ count: Int = 1) throws {
        guard !isCancelled() else { throw WebAssemblyTrap.cancelled }
        guard fuel >= count else { throw WebAssemblyTrap.fuelExhausted }
        fuel -= count
    }

    // Non-instruction charges always poll, including host calls and bulk transfers.
    // Straight-line guest code polls at least once every 256 instructions.
    func step() throws {
        guard fuel > 0 else { throw WebAssemblyTrap.fuelExhausted }
        fuel -= 1
        if fuel & 255 == 0, isCancelled() { throw WebAssemblyTrap.cancelled }
    }
}
