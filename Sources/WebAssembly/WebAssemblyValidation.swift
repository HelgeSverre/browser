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
    case invalidTag(UInt32)
    case undeclaredFunction(UInt32)
    case invalidElement(UInt32)
    case invalidData(UInt32)
    case missingDataCount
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
    let compiled: CompiledFunction
}

/// A decoded catch clause on a `try_table` instruction.
struct TryCatchClause: Sendable, Equatable {
    enum Kind: UInt8, Sendable, Equatable {
        case `catch` = 0
        case catchRef = 1
        case catchAll = 2
        case catchAllRef = 3
    }

    let kind: Kind
    let tag: UInt32
    let labelDepth: UInt32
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
    case gc(GCOperation)
    case referenceEqual, nonNull
    case branchNull(UInt32, whenNull: Bool)
    case tryTable(parameters: UInt32, results: UInt32, end: UInt32, catches: [TryCatchClause])
    case throwTag(UInt32)
    case throwRef
    case callReference(tail: Bool)
    case call(UInt32, tail: Bool = false)
    case callIndirect(type: UInt32, table: UInt32, tail: Bool = false)
    case localGet(UInt32)
    case localSet(UInt32)
    case localTee(UInt32)
    case globalSet(UInt32)
    case constant(WebAssemblyConstantExpression)
    case numeric(UInt8)
    case vector(VectorInstruction)
    case vectorMemory(opcode: UInt8, offset: UInt64, lane: Int, memory: UInt32 = 0)
    case atomic(opcode: UInt8, offset: UInt64, memory: UInt32 = 0)
    case saturatingConversion(UInt32)
    case wideArithmetic(UInt32)
    case memoryAccess(opcode: UInt8, offset: UInt64, memory: UInt32 = 0)
    case memorySize(UInt32)
    case memoryGrow(UInt32)
    case memoryInit(UInt32, memory: UInt32 = 0)
    case dataDrop(UInt32)
    case memoryCopy(destination: UInt32, source: UInt32)
    case memoryFill(UInt32)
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
        case .type, .importSection, .function, .export:
            try declarations.read(section.id, from: &reader, limits: limits)
        default:
            try segments.read(
                section.id,
                from: &reader,
                limits: limits
            )
        }
    }

    private mutating func prepare() throws -> (WebAssemblyDeclarations, ValidationContext) {
        if let prepared { return prepared }
        let declarations = declarations.finish()
        try segments.validatePrefix(using: declarations)
        let context = try ValidationContext(
            limits: limits,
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
            for run in body.locals { try run.type.checkTypeIndex(count: context.types.count) }
            var validator = InstructionValidator(
                context: context,
                body: body,
                budget: budget,
                reader: BinaryReader(bytes: bytes, range: body.expressionRange, isCancelled: isCancelled)
            )
            try validator.validate(results: declarations.functionTypes[Int(type)].results)
            budget = validator.budget
            let compiled = CompiledFunction(
                instructions: validator.instructions,
                body: body,
                referencedLocals: validator.referencedLocals,
                memories: context.memories,
                maxOperandDepth: validator.maxOperandDepth,
                maxLabelDepth: validator.maxLabelDepth
            )
            functions.append(
                .init(
                    body: body,
                    referencedLocals: validator.referencedLocals,
                    instructions: validator.instructions,
                    compiled: compiled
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
    let definitions: [GCType]
    let types: [WebAssemblyFunctionType]
    let functions: [UInt32]
    let tables: [WebAssemblyTableType]
    let globals: [WebAssemblyGlobalType]
    let memories: [WebAssemblyMemoryType]
    let elements: [WebAssemblyElementSegment]
    let tags: [UInt32]
    let dataCount: Int?
    let declaredFunctions: Set<UInt32>

    init(
        limits: WebAssemblyDecodingLimits,
        declarations: WebAssemblyDeclarations,
        segments: SegmentDecoder
    )
        throws
    {
        memories = declarations.importedMemories + segments.memories
        self.limits = limits
        definitions = declarations.definitions
        types = declarations.functionTypes
        functions = declarations.functionTypeIndices
        tables = declarations.importedTables + segments.tables
        globals = declarations.importedGlobals + segments.globals.map(\.type)
        elements = segments.elements
        tags =
            declarations.imports.compactMap {
                if case .tag(let index) = $0.descriptor { return index }
                return nil
            } + segments.tagTypes
        dataCount = segments.dataCount.map(Int.init)

        for table in tables {
            try WebAssemblyValueType.reference(table.element).checkTypeIndex(count: types.count)
        }
        for global in globals { try global.value.checkTypeIndex(count: types.count) }

        var references: Set<UInt32> = []
        for item in declarations.exports {
            if case .function(let index) = item.descriptor { references.insert(index) }
        }
        func collect(_ value: WebAssemblyConstantExpression) {
            if case .refFunction(let index) = value { references.insert(index) }
            if case .arithmetic(let terms) = value { for term in terms { collect(term) } }
        }
        for global in segments.globals { collect(global.initializer) }
        for case let value? in segments.tableInitializers { collect(value) }
        for element in elements {
            try WebAssemblyValueType.reference(element.type).checkTypeIndex(count: types.count)
            for value in element.initializers { collect(value) }
        }
        declaredFunctions = references
    }

    func type(_ index: UInt32) throws -> WebAssemblyFunctionType {
        guard index < types.count, definitions[Int(index)].kind == .function else {
            throw WebAssemblyBinaryError.invalidTypeIndex(index)
        }
        return types[Int(index)]
    }

    func tag(_ index: UInt32) throws -> WebAssemblyFunctionType {
        guard index < tags.count else { throw WebAssemblyValidationError.invalidTag(index) }
        let signature = try type(tags[Int(index)])
        guard signature.results.isEmpty else { throw WebAssemblyValidationError.typeMismatch }
        return signature
    }

    func global(_ index: UInt32) throws -> WebAssemblyGlobalType {
        guard index < globals.count else { throw WebAssemblyBinaryError.invalidGlobalIndex(index) }
        return globals[Int(index)]
    }

    func table(_ index: UInt32) throws -> WebAssemblyValueType {
        guard index < tables.count else { throw WebAssemblyBinaryError.invalidTableIndex(index) }
        return .reference(tables[Int(index)].element)
    }

    func memoryAddress(_ index: UInt32) throws -> WebAssemblyValueType {
        guard index < memories.count else { throw WebAssemblyBinaryError.invalidMemoryIndex(index) }
        return memories[Int(index)].limits.addressType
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

}
