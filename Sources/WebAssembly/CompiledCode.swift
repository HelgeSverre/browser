/// Flat, zero-ARC call target entry cached per function index on `WebAssemblyInstance`.
/// All referenced `CompiledFunction` objects are kept alive by `instance.module` or
/// `instance.importedFunctions` for the lifetime of the instance.
struct DirectCallEntry: BitwiseCopyable {
    static let sameInstanceFlag: UInt8 = 1
    static let nonScalarLocalsFlag: UInt8 = 2
    static let hostFlag: UInt8 = 4

    let compiled: Unmanaged<CompiledFunction>?
    let code: UnsafePointer<CompiledInstruction>?
    let paramCount: Int
    let resultCount: Int
    let localCount: Int
    let referencedLocalCount: Int
    let localFuelCost: Int
    let maxOperandDepth: Int
    let maxLabelDepth: Int
    let functionIndex: Int
    let flags: UInt8

    static func hostPlaceholder(index: Int) -> DirectCallEntry {
        DirectCallEntry(
            compiled: nil,
            code: nil,
            paramCount: 0,
            resultCount: 0,
            localCount: 0,
            referencedLocalCount: 0,
            localFuelCost: 0,
            maxOperandDepth: 0,
            maxLabelDepth: 0,
            functionIndex: index,
            flags: hostFlag
        )
    }
}

/// Fixed-width, trivially copyable instruction representation for fast dispatch.
/// Control targets use the same indices as the validated `WebAssemblyInstruction` array.
struct CompiledInstruction: Sendable, BitwiseCopyable {
    let opcode: UInt16
    let aux: UInt16
    let a: UInt32
    let b: UInt64

    @inline(__always)
    init(_ opcode: CompiledOpcode, aux: UInt16 = 0, a: UInt32 = 0, b: UInt64 = 0) {
        self.opcode = opcode.rawValue
        self.aux = aux
        self.a = a
        self.b = b
    }
}

enum CompiledOpcode: UInt16 {
    // Control & calls
    case unreachable = 0
    case nop
    case drop
    case select
    case block
    case loop
    case ifThen
    case `else`
    case end
    case `return`
    case branch
    case branchIf
    case branchTable
    case branchNull
    case tryTable
    case throwTag
    case throwRef
    case call
    case returnCall
    case callIndirect
    case returnCallIndirect
    case callReference

    // Variables & constants
    case binaryLocals
    case load32Local
    case localGet
    case localSet
    case localTee
    case globalGet
    case globalSet
    case i32Const
    case i64Const
    case f32Const
    case f64Const
    case refFunction
    case constant

    // References & cold ops
    case refIsNull
    case nonNull
    case referenceEqual
    case gc
    case gcBranch
    case vector
    case vectorMemory
    case atomic
    case saturatingConversion
    case wideArithmetic
    case memorySize
    case cold

    // Linear memory loads (0x28...0x35)
    case i32Load
    case i64Load
    case f32Load
    case f64Load
    case i32Load8S
    case i32Load8U
    case i32Load16S
    case i32Load16U
    case i64Load8S
    case i64Load8U
    case i64Load16S
    case i64Load16U
    case i64Load32S
    case i64Load32U

    // Linear memory stores (0x36...0x3e)
    case i32Store
    case i64Store
    case f32Store
    case f64Store
    case i32Store8
    case i32Store16
    case i64Store8
    case i64Store16
    case i64Store32

    // Numeric (0x45...0xc4)
    case i32Eqz
    case i32Eq
    case i32Ne
    case i32LtS
    case i32LtU
    case i32GtS
    case i32GtU
    case i32LeS
    case i32LeU
    case i32GeS
    case i32GeU

    case i64Eqz
    case i64Eq
    case i64Ne
    case i64LtS
    case i64LtU
    case i64GtS
    case i64GtU
    case i64LeS
    case i64LeU
    case i64GeS
    case i64GeU

    case f32Eq
    case f32Ne
    case f32Lt
    case f32Gt
    case f32Le
    case f32Ge

    case f64Eq
    case f64Ne
    case f64Lt
    case f64Gt
    case f64Le
    case f64Ge

    case i32Clz
    case i32Ctz
    case i32Popcnt
    case i32Add
    case i32Sub
    case i32Mul
    case i32DivS
    case i32DivU
    case i32RemS
    case i32RemU
    case i32And
    case i32Or
    case i32Xor
    case i32Shl
    case i32ShrS
    case i32ShrU
    case i32Rotl
    case i32Rotr

    case i64Clz
    case i64Ctz
    case i64Popcnt
    case i64Add
    case i64Sub
    case i64Mul
    case i64DivS
    case i64DivU
    case i64RemS
    case i64RemU
    case i64And
    case i64Or
    case i64Xor
    case i64Shl
    case i64ShrS
    case i64ShrU
    case i64Rotl
    case i64Rotr

    case f32Abs
    case f32Neg
    case f32Ceil
    case f32Floor
    case f32Trunc
    case f32Nearest
    case f32Sqrt
    case f32Add
    case f32Sub
    case f32Mul
    case f32Div
    case f32Min
    case f32Max
    case f32Copysign

    case f64Abs
    case f64Neg
    case f64Ceil
    case f64Floor
    case f64Trunc
    case f64Nearest
    case f64Sqrt
    case f64Add
    case f64Sub
    case f64Mul
    case f64Div
    case f64Min
    case f64Max
    case f64Copysign

    case i32WrapI64
    case i32TruncF32S
    case i32TruncF32U
    case i32TruncF64S
    case i32TruncF64U
    case i64ExtendI32S
    case i64ExtendI32U
    case i64TruncF32S
    case i64TruncF32U
    case i64TruncF64S
    case i64TruncF64U
    case f32ConvertI32S
    case f32ConvertI32U
    case f32ConvertI64S
    case f32ConvertI64U
    case f32DemoteF64
    case f64ConvertI32S
    case f64ConvertI32U
    case f64ConvertI64S
    case f64ConvertI64U
    case f64PromoteF32
    case i32ReinterpretF32
    case i64ReinterpretF64
    case f32ReinterpretI32
    case f64ReinterpretI64
    case i32Extend8S
    case i32Extend16S
    case i64Extend8S
    case i64Extend16S
    case i64Extend32S
}

struct CompiledCatchClause: Sendable, BitwiseCopyable {
    let kind: UInt8
    let tag: UInt32
    let labelDepth: UInt32
}

struct CompiledTryTable: Sendable {
    let parameters: UInt32
    let results: UInt32
    let end: UInt32
    let catches: [CompiledCatchClause]
}

/// Immutable compiled representation owned per validated guest function.
/// The instruction buffer is pointer-stable across calls and freed in `deinit`.
final class CompiledFunction: @unchecked Sendable {
    let base: UnsafePointer<CompiledInstruction>
    let count: Int
    let localFuelCost: Int
    let localCount: Int
    let referencedLocalCount: Int
    let hasNonScalarLocals: Bool
    let maxOperandDepth: Int
    let maxLabelDepth: Int
    let branchTables: [[UInt32]]
    let tryTables: [CompiledTryTable]
    let gcOps: [GCOperation]
    let vectorOps: [VectorInstruction]
    let constants: [WebAssemblyConstantExpression]
    let coldInstructions: [WebAssemblyInstruction]

    init(
        instructions: [WebAssemblyInstruction],
        body: WebAssemblyFunctionBody,
        referencedLocals: [WebAssemblyValueType],
        memories: [WebAssemblyMemoryType],
        maxOperandDepth: Int,
        maxLabelDepth: Int
    ) {
        var branchTables: [[UInt32]] = []
        var tryTables: [CompiledTryTable] = []
        var gcOps: [GCOperation] = []
        var vectorOps: [VectorInstruction] = []
        var constants: [WebAssemblyConstantExpression] = []
        var coldInstructions: [WebAssemblyInstruction] = []

        let count = instructions.count
        let buffer = UnsafeMutablePointer<CompiledInstruction>.allocate(capacity: max(count, 1))
        for i in 0..<count {
            let compiled: CompiledInstruction
            switch instructions[i] {
            case .unreachable:
                compiled = CompiledInstruction(.unreachable)
            case .nop:
                compiled = CompiledInstruction(.nop)
            case .drop:
                compiled = CompiledInstruction(.drop)
            case .select:
                compiled = CompiledInstruction(.select)
            case .block(let parameters, let results, let end):
                compiled = CompiledInstruction(
                    .block,
                    a: end,
                    b: UInt64(parameters) | (UInt64(results) << 32)
                )
            case .loop(let parameters, _, let end):
                compiled = CompiledInstruction(.loop, a: end, b: UInt64(parameters))
            case .ifThen(let parameters, let results, let alternate):
                let hasElse: UInt16
                if case .else = instructions[Int(alternate)] {
                    hasElse = 1
                } else {
                    hasElse = 0
                }
                compiled = CompiledInstruction(
                    .ifThen,
                    aux: hasElse,
                    a: alternate,
                    b: UInt64(parameters) | (UInt64(results) << 32)
                )
            case .else(let end):
                compiled = CompiledInstruction(.else, a: end)
            case .end:
                compiled = CompiledInstruction(.end)
            case .return:
                compiled = CompiledInstruction(.return)
            case .branch(let depth):
                compiled = CompiledInstruction(.branch, a: depth)
            case .branchIf(let depth):
                compiled = CompiledInstruction(.branchIf, a: depth)
            case .branchTable(let depths, let fallback):
                let index = UInt32(branchTables.count)
                branchTables.append(depths)
                compiled = CompiledInstruction(.branchTable, a: index, b: UInt64(fallback))
            case .branchNull(let depth, let whenNull):
                compiled = CompiledInstruction(.branchNull, aux: whenNull ? 1 : 0, a: depth)
            case .tryTable(let parameters, let results, let end, let catches):
                let index = UInt32(tryTables.count)
                tryTables.append(
                    CompiledTryTable(
                        parameters: parameters,
                        results: results,
                        end: end,
                        catches: catches.map {
                            CompiledCatchClause(
                                kind: $0.kind.rawValue,
                                tag: $0.tag,
                                labelDepth: $0.labelDepth
                            )
                        }
                    )
                )
                compiled = CompiledInstruction(.tryTable, a: index)
            case .throwTag(let tag):
                compiled = CompiledInstruction(.throwTag, a: tag)
            case .throwRef:
                compiled = CompiledInstruction(.throwRef)
            case .call(let index, let tail):
                compiled = CompiledInstruction(tail ? .returnCall : .call, a: index)
            case .callIndirect(let type, let table, let tail):
                compiled = CompiledInstruction(
                    tail ? .returnCallIndirect : .callIndirect,
                    a: type,
                    b: UInt64(table)
                )
            case .callReference(let tail):
                compiled = CompiledInstruction(.callReference, aux: tail ? 1 : 0)
            case .localGet(let index):
                compiled = CompiledInstruction(.localGet, a: index)
            case .localSet(let index):
                compiled = CompiledInstruction(.localSet, a: index)
            case .localTee(let index):
                compiled = CompiledInstruction(.localTee, a: index)
            case .globalSet(let index):
                compiled = CompiledInstruction(.globalSet, a: index)
            case .constant(let expression):
                switch expression {
                case .i32(let value):
                    compiled = CompiledInstruction(.i32Const, b: UInt64(UInt32(bitPattern: value)))
                case .i64(let value):
                    compiled = CompiledInstruction(.i64Const, b: UInt64(bitPattern: value))
                case .f32(let bits):
                    compiled = CompiledInstruction(.f32Const, b: UInt64(bits))
                case .f64(let bits):
                    compiled = CompiledInstruction(.f64Const, b: bits)
                case .globalGet(let index):
                    compiled = CompiledInstruction(.globalGet, a: index)
                case .refFunction(let index):
                    compiled = CompiledInstruction(.refFunction, a: index)
                default:
                    let index = UInt32(constants.count)
                    constants.append(expression)
                    compiled = CompiledInstruction(.constant, a: index)
                }
            case .refIsNull:
                compiled = CompiledInstruction(.refIsNull)
            case .nonNull:
                compiled = CompiledInstruction(.nonNull)
            case .referenceEqual:
                compiled = CompiledInstruction(.referenceEqual)
            case .gc(let op):
                let index = UInt32(gcOps.count)
                gcOps.append(op)
                if op.opcode == 24 || op.opcode == 25 {
                    compiled = CompiledInstruction(.gcBranch, aux: op.opcode == 24 ? 1 : 0, a: index)
                } else {
                    compiled = CompiledInstruction(.gc, a: index)
                }
            case .vector(let op):
                let index = UInt32(vectorOps.count)
                vectorOps.append(op)
                compiled = CompiledInstruction(.vector, a: index)
            case .saturatingConversion(let opcode):
                compiled = CompiledInstruction(.saturatingConversion, a: opcode)
            case .wideArithmetic(let opcode):
                compiled = CompiledInstruction(.wideArithmetic, a: opcode)
            case .numeric(let opcode):
                let operation = CompiledOpcode.numeric(opcode)
                compiled = CompiledInstruction(operation)
                // Keep the original indices for branches and fuel. The second
                // get and arithmetic instruction also serve as the slow path.
                switch operation {
                case .i32Add, .i32Sub, .i32Mul, .f32Add, .f32Sub, .f32Mul:
                    if i >= 2, buffer[i - 2].opcode == CompiledOpcode.localGet.rawValue,
                        buffer[i - 1].opcode == CompiledOpcode.localGet.rawValue
                    {
                        buffer[i - 2] = CompiledInstruction(
                            .binaryLocals,
                            aux: operation.rawValue,
                            a: buffer[i - 2].a,
                            b: UInt64(buffer[i - 1].a)
                        )
                    }
                default: break
                }
            case .memoryAccess(let opcode, let offset, let memory):
                let wide: UInt16 = memories[Int(memory)].limits.uses64BitAddresses ? 1 : 0
                let operation = CompiledOpcode.memoryAccess(opcode)
                compiled = CompiledInstruction(operation, aux: wide, a: memory, b: offset)
                // Keep the load in place for traps and for frames that need individual stack checks.
                if memory == 0, wide == 0, operation == .i32Load || operation == .f32Load,
                    i > 0, buffer[i - 1].opcode == CompiledOpcode.localGet.rawValue
                {
                    buffer[i - 1] = CompiledInstruction(.load32Local, a: buffer[i - 1].a, b: offset)
                }
            case .memorySize(let memory):
                let wide: UInt16 = memories[Int(memory)].limits.uses64BitAddresses ? 1 : 0
                compiled = CompiledInstruction(.memorySize, aux: wide, a: memory)
            case .atomic(let op, let offset, let memory):
                compiled = CompiledInstruction(.atomic, aux: UInt16(op), a: memory, b: offset)
            case let other:
                let index = UInt32(coldInstructions.count)
                coldInstructions.append(other)
                if case .vectorMemory = other {
                    compiled = CompiledInstruction(.vectorMemory, a: index)
                } else {
                    compiled = CompiledInstruction(.cold, a: index)
                }
            }
            buffer.advanced(by: i).initialize(to: compiled)
        }

        self.base = UnsafePointer(buffer)
        self.count = count
        var fuelCost = 0
        for run in body.locals {
            fuelCost += 1 + Int(run.count) / 256
        }
        self.localFuelCost = fuelCost
        self.localCount = Int(body.localCount)
        self.referencedLocalCount = referencedLocals.count
        self.hasNonScalarLocals = referencedLocals.contains {
            switch $0 {
            case .v128, .reference: true
            case .i32, .i64, .f32, .f64: false
            }
        }
        self.maxOperandDepth = maxOperandDepth
        self.maxLabelDepth = maxLabelDepth
        self.branchTables = branchTables
        self.tryTables = tryTables
        self.gcOps = gcOps
        self.vectorOps = vectorOps
        self.constants = constants
        self.coldInstructions = coldInstructions
    }

    deinit {
        UnsafeMutablePointer(mutating: base).deallocate()
    }
}

extension CompiledOpcode {
    fileprivate static func memoryAccess(_ opcode: UInt8) -> CompiledOpcode {
        switch opcode {
        case 0x28: .i32Load
        case 0x29: .i64Load
        case 0x2a: .f32Load
        case 0x2b: .f64Load
        case 0x2c: .i32Load8S
        case 0x2d: .i32Load8U
        case 0x2e: .i32Load16S
        case 0x2f: .i32Load16U
        case 0x30: .i64Load8S
        case 0x31: .i64Load8U
        case 0x32: .i64Load16S
        case 0x33: .i64Load16U
        case 0x34: .i64Load32S
        case 0x35: .i64Load32U
        case 0x36: .i32Store
        case 0x37: .i64Store
        case 0x38: .f32Store
        case 0x39: .f64Store
        case 0x3a: .i32Store8
        case 0x3b: .i32Store16
        case 0x3c: .i64Store8
        case 0x3d: .i64Store16
        case 0x3e: .i64Store32
        default: .unreachable
        }
    }

    fileprivate static func numeric(_ opcode: UInt8) -> CompiledOpcode {
        CompiledOpcode(rawValue: CompiledOpcode.i32Eqz.rawValue + UInt16(opcode - 0x45))!
    }
}
