/// Instruction and signature work limits apply across all bodies in a module.
/// Stack limits apply per body and exclude the implicit function label.
public struct WebAssemblyValidationLimits: Sendable, Equatable {
    public internal(set) var maximumInstructions: Int
    public internal(set) var maximumSignatureValues: Int
    public let maximumNesting: Int
    public let maximumOperands: Int

    public init(
        maximumInstructions: Int = 4_000_000,
        maximumSignatureValues: Int = 16_000_000,
        maximumNesting: Int = 10_000,
        maximumOperands: Int = 100_000
    ) {
        self.maximumInstructions = maximumInstructions
        self.maximumSignatureValues = maximumSignatureValues
        self.maximumNesting = maximumNesting
        self.maximumOperands = maximumOperands
    }
}

public enum WebAssemblyValidationError: Error, Sendable, Equatable {
    case instructionLimit, signatureLimit, nestingLimit, operandLimit
    case missingEnd, trailingInstructions, unexpectedElse, missingElse
    case stackUnderflow, typeMismatch, extraOperands, inconsistentBranchArity
    case invalidBlockType, invalidSelectArity, invalidAlignment, invalidMemoryOffset
    case invalidLabel(UInt32)
    case invalidLocal(UInt32)
    case immutableGlobal(UInt32)
    case invalidFunction(UInt32)
    case undeclaredFunction(UInt32)
    case invalidElement(UInt32)
    case invalidData(UInt32)
    case missingDataCount
    case unsupportedTags, unsupportedMultipleMemories
    case unsupportedType(WebAssemblyValueType)
    case unsupportedInstruction(opcode: UInt8, offset: Int)
    case unsupportedExtendedInstruction(opcode: UInt32, offset: Int)
}

/// Retains the source for segment byte ranges. Only validation can construct this module.
public struct WebAssemblyValidatedModule: Sendable {
    public let module: WebAssemblyModule
    public let declarations: WebAssemblyDeclarations
    public let segments: WebAssemblySegments
    public let functions: [WebAssemblyValidatedFunction]
}

public struct WebAssemblyValidatedFunction: Sendable {
    public let body: WebAssemblyFunctionBody
    public var instructionCount: Int { instructions.count }
    let instructions: [WebAssemblyInstruction]
}

/// Flat code with decoded immediates. Control targets index the matching delimiter
/// in this body. For an if with an else, the else points to the end.
enum WebAssemblyInstruction: Sendable, Equatable {
    case unreachable, nop, drop, select, refIsNull
    case block(parameters: UInt32, results: UInt32, end: UInt32)
    case loop(parameters: UInt32, results: UInt32, end: UInt32)
    case ifThen(parameters: UInt32, results: UInt32, alternate: UInt32)
    case `else`(end: UInt32)
    case end
    case branch(UInt32)
    case branchIf(UInt32)
    case branchTable([UInt32], fallback: UInt32)
    case `return`
    case call(UInt32)
    case callIndirect(type: UInt32, table: UInt32)
    case localGet(UInt32)
    case localSet(UInt32)
    case localTee(UInt32)
    case globalSet(UInt32)
    case constant(WebAssemblyConstantExpression)
    case numeric(UInt8)
    case saturatingConversion(UInt32)
    case memoryAccess(opcode: UInt8, offset: UInt32)
    case memorySize, memoryGrow
    case memoryInit(UInt32)
    case dataDrop(UInt32)
    case memoryCopy, memoryFill
    case tableGet(UInt32)
    case tableSet(UInt32)
    case tableInit(element: UInt32, table: UInt32)
    case elementDrop(UInt32)
    case tableCopy(destination: UInt32, source: UInt32)
    case tableGrow(UInt32)
    case tableSize(UInt32)
    case tableFill(UInt32)
}

extension WebAssemblyModule {
    /// Validates the scalar, multivalue, reference-types and bulk-memory subset without instantiation.
    public func validate(
        limits: WebAssemblyValidationLimits = .init()
    ) throws -> WebAssemblyValidatedModule {
        guard (0...Int(UInt32.max)).contains(limits.maximumInstructions),
            limits.maximumNesting >= 0, limits.maximumOperands >= 0, limits.maximumSignatureValues >= 0
        else { throw WebAssemblyBinaryError.invalidLimits }

        for section in sections where section.id == .custom {
            var reader = BinaryReader(bytes: bytes, range: section.payloadRange)
            _ = try reader.readName(limits: self.limits)
        }
        let declarations = try decodeDeclarations()
        let segments = try decodeSegments(using: declarations)
        let context = try ValidationContext(module: self, declarations: declarations, segments: segments)
        let bodies = try decodeFunctionBodies(using: declarations)
        var budget = limits
        var functions: [WebAssemblyValidatedFunction] = []
        functions.reserveCapacity(bodies.functions.count)
        for (body, type) in zip(bodies.functions, declarations.definedFunctionTypeIndices) {
            for run in body.locals { try run.type.checkSupported(typeCount: context.types.count) }
            var validator = InstructionValidator(
                context: context,
                body: body,
                budget: budget,
                reader: BinaryReader(bytes: bytes, range: body.expressionRange)
            )
            try validator.validate(results: declarations.functionTypes[Int(type)].results)
            budget = validator.budget
            functions.append(.init(body: body, instructions: validator.instructions))
        }
        return .init(module: self, declarations: declarations, segments: segments, functions: functions)
    }
}

struct ValidationContext {
    let limits: WebAssemblyDecodingLimits
    let types: [WebAssemblyFunctionType]
    let functions: [UInt32]
    let tables: [WebAssemblyTableType]
    let globals: [WebAssemblyGlobalType]
    let hasMemory: Bool
    let elements: [WebAssemblyElementSegment]
    let dataCount: Int?
    let declaredFunctions: Set<UInt32>

    init(module: WebAssemblyModule, declarations: WebAssemblyDeclarations, segments: WebAssemblySegments)
        throws
    {
        let spaces = declarations.indexSpaces
        guard spaces.importedTagCount == 0, !module.sections.contains(where: { $0.id == .tag }) else {
            throw WebAssemblyValidationError.unsupportedTags
        }
        let memoryCount = spaces.importedMemoryCount + segments.memories.count
        guard memoryCount <= 1 else { throw WebAssemblyValidationError.unsupportedMultipleMemories }
        limits = module.limits
        types = declarations.functionTypes
        functions = declarations.functionTypeIndices
        tables = declarations.importedTables + segments.tables
        globals = declarations.importedGlobals + segments.globals.map(\.type)
        hasMemory = memoryCount == 1
        elements = segments.elements
        dataCount = module.sections.contains { $0.id == .dataCount } ? segments.data.count : nil

        for type in types {
            for value in type.parameters { try value.checkSupported(typeCount: types.count) }
            for value in type.results { try value.checkSupported(typeCount: types.count) }
        }
        for table in tables {
            try WebAssemblyValueType.reference(table.element).checkSupported(typeCount: types.count)
        }
        for global in globals { try global.value.checkSupported(typeCount: types.count) }

        var references: Set<UInt32> = []
        for item in declarations.exports {
            if case .function(let index) = item.descriptor { references.insert(index) }
        }
        for global in segments.globals {
            if case .refFunction(let index) = global.initializer { references.insert(index) }
        }
        for element in elements {
            try WebAssemblyValueType.reference(element.type).checkSupported(typeCount: types.count)
            for case .refFunction(let index) in element.initializers { references.insert(index) }
        }
        declaredFunctions = references
    }

    func type(_ index: UInt32) throws -> WebAssemblyFunctionType {
        guard index < types.count else { throw WebAssemblyBinaryError.invalidTypeIndex(index) }
        return types[Int(index)]
    }

    func global(_ index: UInt32) throws -> WebAssemblyGlobalType {
        guard index < globals.count else { throw WebAssemblyBinaryError.invalidGlobalIndex(index) }
        return globals[Int(index)]
    }

    func table(_ index: UInt32) throws -> WebAssemblyValueType {
        guard index < tables.count else { throw WebAssemblyBinaryError.invalidTableIndex(index) }
        return .reference(tables[Int(index)].element)
    }

    func checkMemory(_ index: UInt32) throws {
        guard hasMemory, index == 0 else { throw WebAssemblyBinaryError.invalidMemoryIndex(index) }
    }
}

extension WebAssemblyValueType {
    package static func nullable(_ heap: WebAssemblyHeapType) -> Self {
        .reference(.init(isNullable: true, heapType: heap))
    }

    func checkTypeIndex(count: Int) throws {
        if case .reference(let reference) = self, case .indexed(let index) = reference.heapType,
            index >= count
        {
            throw WebAssemblyBinaryError.invalidTypeIndex(index)
        }
    }

    func checkSupported(typeCount: Int? = nil) throws {
        if let typeCount { try checkTypeIndex(count: typeCount) }
        switch self {
        case .i32, .i64, .f32, .f64: return
        case .reference(let type)
        where type.isNullable && (type.heapType == .function || type.heapType == .external):
            return
        default: throw WebAssemblyValidationError.unsupportedType(self)
        }
    }
}
