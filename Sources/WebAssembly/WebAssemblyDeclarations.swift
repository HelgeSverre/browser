public enum WebAssemblyHeapType: Sendable, Equatable {
    case exception, array, structure, i31, equality, any, external, function
    case bottomReference
    case none, noExternal, noFunction, noException
    case indexed(UInt32)
}

public struct WebAssemblyReferenceType: Sendable, Equatable {
    public let isNullable: Bool
    public let heapType: WebAssemblyHeapType
}

public enum WebAssemblyValueType: Sendable, Equatable {
    case i32, i64, f32, f64, v128
    case reference(WebAssemblyReferenceType)
}

public struct WebAssemblyFunctionType: Sendable, Equatable {
    public let parameters: [WebAssemblyValueType]
    public let results: [WebAssemblyValueType]

    public init(parameters: [WebAssemblyValueType], results: [WebAssemblyValueType]) {
        self.parameters = parameters
        self.results = results
    }
}

public struct WebAssemblyLimits: Sendable, Equatable {
    public let minimum: UInt64
    public let maximum: UInt64?
    public let uses64BitAddresses: Bool
    public let isShared: Bool
    var addressType: WebAssemblyValueType { uses64BitAddresses ? .i64 : .i32 }

    public init(
        minimum: UInt64,
        maximum: UInt64? = nil,
        uses64BitAddresses: Bool = false,
        isShared: Bool = false
    ) {
        self.minimum = minimum
        self.maximum = maximum
        self.uses64BitAddresses = uses64BitAddresses
        self.isShared = isShared
    }
}

public struct WebAssemblyTableType: Sendable, Equatable {
    public let element: WebAssemblyReferenceType
    public let limits: WebAssemblyLimits
}

public struct WebAssemblyMemoryType: Sendable, Equatable {
    public let limits: WebAssemblyLimits
    public let pageSize: Int
}

public struct WebAssemblyGlobalType: Sendable, Equatable {
    public let value: WebAssemblyValueType
    public let isMutable: Bool
}

public enum WebAssemblyImportDescriptor: Sendable, Equatable {
    case function(typeIndex: UInt32)
    case table(WebAssemblyTableType)
    case memory(WebAssemblyMemoryType)
    case global(WebAssemblyGlobalType)
    case tag(typeIndex: UInt32)
}

public struct WebAssemblyImport: Sendable, Equatable {
    public let module: String
    public let name: String
    public let descriptor: WebAssemblyImportDescriptor

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.module.utf8.elementsEqual(rhs.module.utf8) && lhs.name.utf8.elementsEqual(rhs.name.utf8)
            && lhs.descriptor == rhs.descriptor
    }

    public init(module: String, name: String, descriptor: WebAssemblyImportDescriptor) {
        self.module = module
        self.name = name
        self.descriptor = descriptor
    }
}

public enum WebAssemblyExportDescriptor: Sendable, Equatable {
    case function(index: UInt32)
    case table(index: UInt32)
    case memory(index: UInt32)
    case global(index: UInt32)
    case tag(index: UInt32)
}

public struct WebAssemblyExport: Sendable, Equatable {
    public let name: String
    public let descriptor: WebAssemblyExportDescriptor

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.name.utf8.elementsEqual(rhs.name.utf8) && lhs.descriptor == rhs.descriptor
    }

    public init(name: String, descriptor: WebAssemblyExportDescriptor) {
        self.name = name
        self.descriptor = descriptor
    }
}

public struct WebAssemblyIndexSpaces: Sendable, Equatable {
    public let importedFunctionCount: Int
    public let definedFunctionCount: Int
    public let importedTableCount: Int
    public let importedMemoryCount: Int
    public let importedGlobalCount: Int
    public let importedTagCount: Int
}

/// Declaration records decoded from a framed binary module.
///
/// This does not perform complete validation of instruction bodies or defined non-function spaces.
public struct WebAssemblyDeclarations: Sendable, Equatable {
    let definitions: [GCType]
    public let functionTypes: [WebAssemblyFunctionType]
    public let imports: [WebAssemblyImport]
    public let definedFunctionTypeIndices: [UInt32]
    public let exports: [WebAssemblyExport]
    public let indexSpaces: WebAssemblyIndexSpaces
}

extension WebAssemblyDeclarations {
    var functionTypeIndices: [UInt32] {
        let imported = imports.compactMap {
            if case .function(let type) = $0.descriptor { return type }
            return nil
        }
        return imported + definedFunctionTypeIndices
    }

    var importedGlobals: [WebAssemblyGlobalType] { imports.globalTypes }

    var importedMemories: [WebAssemblyMemoryType] {
        imports.compactMap {
            if case .memory(let memory) = $0.descriptor { return memory }
            return nil
        }
    }

    var importedTables: [WebAssemblyTableType] {
        imports.compactMap {
            if case .table(let table) = $0.descriptor { return table }
            return nil
        }
    }
}

extension Array where Element == WebAssemblyImport {
    var globalTypes: [WebAssemblyGlobalType] {
        compactMap {
            if case .global(let global) = $0.descriptor { return global }
            return nil
        }
    }

    var functionCount: Int {
        count { if case .function = $0.descriptor { true } else { false } }
    }
}
