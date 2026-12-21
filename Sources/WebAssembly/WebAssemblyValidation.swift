/// Instruction and signature work limits apply across all bodies in a module.
/// Stack limits apply per body and exclude the implicit function label.
public struct WebAssemblyValidationLimits: Sendable, Equatable {
    public internal(set) var maximumInstructions: Int
    public internal(set) var maximumSignatureValues: Int
    public let maximumNesting: Int
    public let maximumOperands: Int

    public init(
        maximumInstructions: Int = .max,
        maximumSignatureValues: Int = .max,
        maximumNesting: Int = .max,
        maximumOperands: Int = .max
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
    case invalidLane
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
    let referencedLocals: [WebAssemblyValueType]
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
    case vector(VectorInstruction)
    case vectorMemory(opcode: UInt8, offset: UInt32, lane: Int)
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
        var validation = ModuleValidation(limits: self.limits, budget: limits, isCancelled: { false })
        try validation.checkLimits()
        for section in sections {
            try validation.consume(section, in: bytes)
        }
        return try validation.finish(module: self)
    }
}

/// Both buffered and streaming validation use these same per-section checks.
/// Before code, all index spaces are known. Instructions use the declared
/// data count until the trailing data section can be checked against it.
struct ModuleValidation: Sendable {
    let limits: WebAssemblyDecodingLimits
    var budget: WebAssemblyValidationLimits
    let isCancelled: @Sendable () -> Bool
    private var declarations = DeclarationDecoder()
    private var segments = SegmentDecoder()
    private var hasTags = false
    private var code: CodeSectionReader?
    private var prepared: (WebAssemblyDeclarations, ValidationContext)?
    private(set) var functions: [WebAssemblyValidatedFunction] = []

    init(
        limits: WebAssemblyDecodingLimits,
        budget: WebAssemblyValidationLimits,
        isCancelled: @escaping @Sendable () -> Bool
    ) {
        self.limits = limits
        self.budget = budget
        self.isCancelled = isCancelled
    }

    func checkLimits() throws {
        guard budget.maximumInstructions >= 0,
            budget.maximumNesting >= 0, budget.maximumOperands >= 0, budget.maximumSignatureValues >= 0
        else { throw WebAssemblyBinaryError.invalidLimits }
    }

    mutating func consume(_ section: WebAssemblySection, in bytes: [UInt8]) throws {
        if isCancelled() { throw CancellationError() }
        if section.id == .code {
            try validateCode(section, in: bytes)
            return
        }
        var reader = BinaryReader(bytes: bytes, range: section.payloadRange, isCancelled: isCancelled)
        switch section.id {
        case .custom: _ = try reader.readName(limits: limits)
        case .tag: hasTags = true
        case .type, .importSection, .function, .export:
            try declarations.read(section.id, from: &reader, limits: limits)
        default:
            try segments.read(
                section.id,
                from: &reader,
                limits: limits,
                imports: declarations.imports,
                definedFunctionCount: declarations.definedFunctionTypeIndices.count
            )
        }
    }

    private mutating func prepare() throws -> (WebAssemblyDeclarations, ValidationContext) {
        if let prepared { return prepared }
        let declarations = declarations.finish()
        try segments.validatePrefix(using: declarations)
        let context = try ValidationContext(
            limits: limits,
            hasTags: hasTags,
            declarations: declarations,
            segments: segments
        )
        prepared = (declarations, context)
        return (declarations, context)
    }

    private mutating func validateCode(_ section: WebAssemblySection, in bytes: [UInt8]) throws {
        let (declarations, context) = try prepare()
        if code == nil { code = CodeSectionReader(range: section.payloadRange) }
        while let body = try code?.nextBody(
            in: bytes,
            declarations: declarations,
            limits: limits,
            isCancelled: isCancelled
        ) {
            let type = declarations.definedFunctionTypeIndices[functions.count]
            for run in body.locals { try run.type.checkSupported(typeCount: context.types.count) }
            var validator = InstructionValidator(
                context: context,
                body: body,
                budget: budget,
                reader: BinaryReader(bytes: bytes, range: body.expressionRange, isCancelled: isCancelled)
            )
            try validator.validate(results: declarations.functionTypes[Int(type)].results)
            budget = validator.budget
            functions.append(
                .init(
                    body: body,
                    referencedLocals: validator.referencedLocals,
                    instructions: validator.instructions
                )
            )
        }
    }

    mutating func finish(module: WebAssemblyModule) throws -> WebAssemblyValidatedModule {
        let (declarations, _) = try prepare()
        let segments = try segments.finish(using: declarations)
        try declarations.checkFunctionCount(functions.count)
        return .init(module: module, declarations: declarations, segments: segments, functions: functions)
    }
}

struct ValidationContext: Sendable {
    let limits: WebAssemblyDecodingLimits
    let types: [WebAssemblyFunctionType]
    let functions: [UInt32]
    let tables: [WebAssemblyTableType]
    let globals: [WebAssemblyGlobalType]
    let hasMemory: Bool
    let elements: [WebAssemblyElementSegment]
    let dataCount: Int?
    let declaredFunctions: Set<UInt32>

    init(
        limits: WebAssemblyDecodingLimits,
        hasTags: Bool,
        declarations: WebAssemblyDeclarations,
        segments: SegmentDecoder
    )
        throws
    {
        let spaces = declarations.indexSpaces
        guard spaces.importedTagCount == 0, !hasTags else {
            throw WebAssemblyValidationError.unsupportedTags
        }
        let memoryCount = spaces.importedMemoryCount + segments.memories.count
        guard memoryCount <= 1 else { throw WebAssemblyValidationError.unsupportedMultipleMemories }
        self.limits = limits
        types = declarations.functionTypes
        functions = declarations.functionTypeIndices
        tables = declarations.importedTables + segments.tables
        globals = declarations.importedGlobals + segments.globals.map(\.type)
        hasMemory = memoryCount == 1
        elements = segments.elements
        dataCount = segments.dataCount.map(Int.init)

        for type in types {
            for value in type.parameters { try value.checkSignatureType(typeCount: types.count) }
            for value in type.results { try value.checkSignatureType(typeCount: types.count) }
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

    // Nullable abstract references can appear in imported signatures even
    // when the module has no GC instructions or reference storage.
    func checkSignatureType(typeCount: Int) throws {
        if case .reference(let ref) = self, ref.isNullable, ref.heapType == .any || ref.heapType == .equality
        {
            return
        }
        try checkSupported(typeCount: typeCount)
    }

    func checkSupported(typeCount: Int? = nil) throws {
        if let typeCount { try checkTypeIndex(count: typeCount) }
        switch self {
        case .i32, .i64, .f32, .f64, .v128: return
        case .reference(let type)
        where type.isNullable && (type.heapType == .function || type.heapType == .external):
            return
        default: throw WebAssemblyValidationError.unsupportedType(self)
        }
    }
}
