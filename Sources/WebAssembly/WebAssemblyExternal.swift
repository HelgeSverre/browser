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
    private let definitions: [GCType]
    private let typeIndex: UInt32

    public init(parameters: [WebAssemblyValueType]) {
        self.parameters = parameters
        // A host-created tag has a standalone final function type.
        typeIndex = 0
        definitions = [
            GCType(
                kind: .function,
                fields: [],
                signature: .init(parameters: parameters, results: []),
                final: true,
                parent: nil,
                group: 0..<1
            )
        ]
    }

    init(typeIndex: UInt32, in declarations: WebAssemblyDeclarations) {
        self.typeIndex = typeIndex
        definitions = declarations.definitions
        parameters = declarations.functionTypes[Int(typeIndex)].parameters
    }

    func matches(_ index: UInt32, in declarations: WebAssemblyDeclarations) -> Bool {
        // Tag types are invariant. The same payload can occur in distinct
        // recursive groups or on both ends of a subtype relationship.
        definitions.equivalent(typeIndex, to: index, in: declarations.definitions)
    }
}
