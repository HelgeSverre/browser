public enum WebAssemblyTrap: Error, Equatable {
    case nullReference, castFailure, arrayOutOfBounds
    case unreachable, typeMismatch
    case callDepthExceeded, stackOverflow, fuelExhausted, cancelled
    case integerDivideByZero, integerOverflow, invalidConversionToInteger
    case memoryOutOfBounds, tableOutOfBounds, uninitializedElement, indirectCallTypeMismatch
    case unhandledException
}

/// Internal carrier for a thrown Wasm exception while unwinding across interpreter frames.
package struct WebAssemblyThrownException: Error {
    package let exception: WebAssemblyException

    package init(exception: WebAssemblyException) {
        self.exception = exception
    }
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
    /// A nil fuel budget allows execution until completion, a trap, or cancellation.
    public var fuel: Int?
    /// Aggregate budget in standard 64 KiB units, including memories with smaller pages.
    public var maximumMemoryPages: Int
    package var maximumMemoryBytes: Int = .max
    var memoryByteBudget: Int {
        let unit = WebAssemblyMemoryInstance.pageSize
        guard maximumMemoryPages >= 0 else { return -1 }
        let bytes = maximumMemoryPages > Int.max / unit ? Int.max : maximumMemoryPages * unit
        return min(bytes, maximumMemoryBytes)
    }
    public var maximumTableElements: Int

    public init(
        maximumCallDepth: Int = .max,
        maximumStackValues: Int = .max,
        fuel: Int? = nil,
        maximumMemoryPages: Int = .max,
        maximumTableElements: Int = .max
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
    let propagatesExceptions: Bool
    private let isCancelled: () -> Bool
    package typealias CodeAllocator = ([UInt32]) -> UnsafeRawPointer?
    let makeCodeAllocator: () -> CodeAllocator?
    private var active: WebAssemblyExecutionBudget?

    package init(
        limits: WebAssemblyExecutionLimits,
        propagatesExceptions: Bool = false,
        makeCodeAllocator: @escaping () -> CodeAllocator? = { nil },
        isCancelled: @escaping () -> Bool
    ) {
        self.limits = limits
        self.propagatesExceptions = propagatesExceptions
        self.makeCodeAllocator = makeCodeAllocator
        self.isCancelled = isCancelled
    }

    var isOutermost: Bool { active == nil }

    func withBudget<T>(_ body: (WebAssemblyExecutionBudget) throws -> T) rethrows -> T {
        if let active { return try body(active) }
        let budget = WebAssemblyExecutionBudget(fuel: limits.fuel, isCancelled: isCancelled)
        active = budget
        defer { active = nil }
        return try body(budget)
    }
}

final class WebAssemblyExecutionBudget {
    var fuel: Int?
    var pollCounter: UInt8 = 0
    let isCancelled: () -> Bool

    init(fuel: Int?, isCancelled: @escaping () -> Bool) {
        self.fuel = fuel
        self.isCancelled = isCancelled
    }

    func consume(_ count: Int = 1) throws {
        guard !isCancelled() else { throw WebAssemblyTrap.cancelled }
        try charge(count)
    }

    private func charge(_ count: Int) throws {
        guard let fuel else { return }
        guard fuel >= count else { throw WebAssemblyTrap.fuelExhausted }
        self.fuel = fuel - count
    }

    // Non-instruction charges always poll, including host calls and bulk transfers.
    // Straight-line guest code polls at least once every 256 instructions.
    func step() throws {
        try charge(1)
        pollCounter &+= 1
        if pollCounter == 0, isCancelled() { throw WebAssemblyTrap.cancelled }
    }
}
