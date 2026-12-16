/// Values exchanged through a module's imports and exports.
public enum WebAssemblyExternal {
    case function(WebAssemblyFunction)
    case global(WebAssemblyGlobalInstance)
    case memory(WebAssemblyMemoryInstance)
    case table(WebAssemblyTableInstance)
}
