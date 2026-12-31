/// An instance retains its validated code (the cache keys) and the allocator
/// that owns the entry points. A failed compilation is cached as well.
final class ScalarLoopCache {
    typealias Iteration = @convention(c) (UnsafeMutablePointer<UInt64>, UnsafeMutableRawPointer, Int) -> Int
    private let emit: WebAssemblyExecutionContext.CodeAllocator
    private var entries: [UnsafePointer<CompiledInstruction>: Iteration?] = [:]

    init(emit: @escaping WebAssemblyExecutionContext.CodeAllocator) { self.emit = emit }

    func iteration(code: UnsafePointer<CompiledInstruction>, count: Int, locals: Int) -> Iteration? {
        #if arch(arm64) && os(macOS)
            if let entry = entries[code] { return entry }
            var compiler = ScalarLoopCompiler()
            let entry = compiler.compile(code, count: count, locals: locals)
                .flatMap(emit).map { unsafeBitCast($0, to: Iteration.self) }
            entries[code] = .some(entry)
            return entry
        #else
            return nil
        #endif
    }
}

#if arch(arm64) && os(macOS)
    /// Lower a validated, straight-line loop with no stack inputs or outputs and
    /// one conditional backedge. No native control transfers outside this leaf.
    /// x0 = local slots, x1 = memory, x2 = byte count. Map the operand stack to
    /// caller-saved x3...x15. x16/x17 and s0/s1 are scratch.
    private struct ScalarLoopCompiler {
        private var words: [UInt32] = []
        private var top: UInt32 = 2

        /// Select the most reused byte-load base before its first assignment.
        /// A single unsigned range check can cover all its constant offsets.
        private func repeatedBase(_ code: UnsafePointer<CompiledInstruction>, count: Int)
            -> (slot: UInt32, end: UInt32)?
        {
            var changed = Set<UInt32>()
            var ranges: [UInt32: (uses: Int, end: UInt32)] = [:]
            var best: (slot: UInt32, uses: Int, end: UInt32)?
            for i in 0..<(count - 1) {
                let slot = code[i].a
                switch CompiledOpcode(rawValue: code[i].opcode) {
                case .localSet, .localTee: changed.insert(slot)
                case .localGet:
                    let load = code[i + 1]
                    guard load.opcode == CompiledOpcode.i32Load8S.rawValue, load.b < 4095,
                        !changed.contains(slot)
                    else { continue }
                    var range = ranges[slot, default: (0, 0)]
                    range.uses += 1
                    range.end = max(range.end, UInt32(load.b) + 1)
                    ranges[slot] = range
                    if range.uses > (best?.uses ?? 1) { best = (slot, range.uses, range.end) }
                default: break
                }
            }
            return best.map { ($0.slot, $0.end) }
        }

        mutating func compile(_ code: UnsafePointer<CompiledInstruction>, count: Int, locals: Int)
            -> [UInt32]?
        {
            guard count > 1, code[count - 1].opcode == CompiledOpcode.branchIf.rawValue,
                code[count - 1].a == 0
            else { return nil }
            // Cache the checked host address in x15 until the local changes
            // or the operand stack claims that register. Bail out before any
            // side effects on a failed guard so the interpreter traps in order.
            var cached = repeatedBase(code, count: count)
            if let (slot, end) = cached {
                guard slot < 4096, slot < locals else { return nil }
                words.append(0xf940_000f | (slot << 10))  // ldr x15, [x0, #slot*8]
                words.append(0x2a0f_03ef)  // mov w15, w15
                words.append(0x9100_01f1 | (end << 10))  // add x17, x15, #end
                words.append(0xeb02_023f)  // cmp x17, x2
                words.append(0x5400_0069)  // b.ls ready
                words.append(0xd2f0_0000)  // mov x0, #Int.min (retry interpreted)
                words.append(0xd65f_03c0)  // ret
                words.append(0x8b0f_002f)  // add x15, x1, x15
            }
            for index in 0..<(count - 1) {
                if top == 15 { cached = nil }
                let instruction = code[index]
                guard let op = CompiledOpcode(rawValue: instruction.opcode) else { return nil }
                switch op {
                case .localGet, .binaryLocals, .load32Local, .localSet, .localTee:
                    // Fused opcodes retain the original local.get index and all
                    // following instructions, so lower their unfused form here.
                    guard instruction.a < 4096, instruction.a < locals else { return nil }
                    let offset = instruction.a << 10
                    if op == .localSet || op == .localTee {
                        if instruction.a == cached?.slot { cached = nil }
                        guard top >= 3 else { return nil }
                        words.append(0xf900_0000 | offset | top)  // str xT, [x0, #slot*8]
                        if op == .localSet { top -= 1 }
                    } else {
                        guard top < 15 else { return nil }
                        top += 1
                        words.append(0xf940_0000 | offset | top)  // ldr xT, [x0, #slot*8]
                    }
                case .i32Const, .f32Const:
                    guard top < 15 else { return nil }
                    top += 1
                    let value = UInt32(truncatingIfNeeded: instruction.b)
                    words.append(0x5280_0000 | ((value & 0xffff) << 5) | top)  // movz
                    if value >> 16 != 0 {
                        words.append(0x72a0_0000 | ((value >> 16) << 5) | top)  // movk
                    }
                case .i32Load8S, .i32Load, .f32Load, .i32Store, .f32Store:
                    let store = op == .i32Store || op == .f32Store
                    // Only memory32, memory zero, encodable ADD and MOVN immediates.
                    guard instruction.aux == 0, instruction.a == 0, instruction.b < 4096,
                        index <= UInt16.max, top >= (store ? 4 : 3)
                    else { return nil }
                    if op == .i32Load8S, let cached, instruction.b < cached.end,
                        index > 0, code[index - 1].opcode == CompiledOpcode.localGet.rawValue,
                        code[index - 1].a == cached.slot
                    {
                        // Replace the preceding local.get with ldrsb wT, [x15, #offset].
                        words[words.count - 1] = 0x39c0_01e0 | (UInt32(instruction.b) << 10) | top
                        continue
                    }
                    let address = store ? top - 1 : top
                    // Zero extend the address and check the exclusive end in 64 bits.
                    words.append(0x2a00_03f0 | (address << 16))  // mov w16, wAddress
                    if instruction.b != 0 {
                        words.append(0x9100_0210 | (UInt32(instruction.b) << 10))  // add x16, x16, #offset
                    }
                    words.append(op == .i32Load8S ? 0x9100_0611 : 0x9100_1211)  // add x17, x16, #width
                    words.append(0xeb02_023f)  // cmp x17, x2
                    words.append(0x5400_0069)  // b.ls access
                    words.append(0x9280_0000 | (UInt32(index) << 5))  // movn x0, #index (trap)
                    words.append(0xd65f_03c0)  // ret
                    if store {
                        words.append(0xb830_6820 | top)  // str wT, [x1, x16]
                        top -= 2
                    } else {
                        words.append((op == .i32Load8S ? 0x38f0_6820 : 0xb870_6820) | top)  // ldrsb / ldr
                    }
                case .f32ConvertI32S:
                    guard top >= 3 else { return nil }
                    words.append(0x1e22_0000 | (top << 5))  // scvtf s0, wT
                    words.append(0x1e26_0000 | top)  // fmov wT, s0
                default:
                    guard top >= 4, binary(op) else { return nil }
                }
            }
            guard top == 3 else { return nil }
            words.append(0x2a03_03e0)  // mov w0, w3 (br_if condition)
            words.append(0xd65f_03c0)  // ret
            return words
        }

        private mutating func binary(_ op: CompiledOpcode) -> Bool {
            let rhs = top
            top -= 1
            let registers = (rhs << 16) | (top << 5) | top
            switch op {
            case .i32Add: words.append(0x0b00_0000 | registers)
            case .i32Sub: words.append(0x4b00_0000 | registers)
            case .i32Mul: words.append(0x1b00_7c00 | registers)
            case .i32Shl: words.append(0x1ac0_2000 | registers)
            case .i32Or: words.append(0x2a00_0000 | registers)
            case .i32And: words.append(0x0a00_0000 | registers)
            case .i32Ne, .i32LtS:
                words.append(0x6b00_001f | registers)  // cmp
                words.append((op == .i32Ne ? 0x1a9f_07e0 : 0x1a9f_a7e0) | top)  // cset ne / lt
            case .f32Mul, .f32Add, .f32Sub:
                words.append(0x1e27_0000 | (top << 5))  // fmov s0, wL
                words.append(0x1e27_0001 | (rhs << 5))  // fmov s1, wR
                switch op {
                case .f32Mul: words.append(0x1e21_0800)
                case .f32Add: words.append(0x1e21_2800)
                default: words.append(0x1e21_3800)
                }
                words.append(0x1e26_0000 | top)  // fmov wL, s0
            default: return false
            }
            return true
        }
    }
#endif
