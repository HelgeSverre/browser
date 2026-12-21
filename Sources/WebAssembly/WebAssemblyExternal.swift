/// Values exchanged through a module's imports and exports.
public enum WebAssemblyExternal {
    case function(WebAssemblyFunction)
    case global(WebAssemblyGlobalInstance)
    case memory(WebAssemblyMemoryInstance)
    case table(WebAssemblyTableInstance)
    case tag(WebAssemblyTag)
}

/// Tags have identity even when their parameter signatures match.
public final class WebAssemblyTag {
    public let parameters: [WebAssemblyValueType]
    public init(parameters: [WebAssemblyValueType]) { self.parameters = parameters }
}
