public enum WebAssemblyTrap: Error, Equatable {
    case unreachable, typeMismatch, unsupportedInstruction
    case callDepthExceeded, stackOverflow, fuelExhausted, cancelled
    case integerDivideByZero, integerOverflow, invalidConversionToInteger
    case memoryOutOfBounds, tableOutOfBounds, uninitializedElement, indirectCallTypeMismatch
}

public enum WebAssemblyLinkError: Error, Equatable {
    case missingImport(module: String, name: String)
    case incompatibleImport(module: String, name: String)
    case missingFunction(String)
    case resourceLimit, unsupportedStorage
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

struct WebAssemblyExecutionBudget {
    var fuel: Int
    let isCancelled: () -> Bool

    mutating func consume(_ count: Int = 1) throws {
        guard !isCancelled() else { throw WebAssemblyTrap.cancelled }
        guard fuel >= count else { throw WebAssemblyTrap.fuelExhausted }
        fuel -= count
    }
}
