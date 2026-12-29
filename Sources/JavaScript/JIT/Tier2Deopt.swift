/// Fixed-layout C-ABI register save area populated by a Tier-2 deoptimization stub before calling
/// `JSJITRuntime.deoptExit`.
///
/// Explicit byte offsets (all 8-byte aligned, total size 368 bytes = 23 × 16, 16-byte aligned for
/// ARM64 `sp` and `stp` instructions):
/// - `0..<232`:   `x0`..`x28` (29 × `UInt64`, register `i` at offset `i * 8`)
/// - `232..<240`: `spillBase` (`UnsafeRawPointer?`, base address for `.stackSpill(spOffset:)`)
/// - `240..<368`: `d0`..`d15` (16 × `Double`, register `i` at offset `240 + i * 8`)
struct JSJITDeoptSaveArea {
    static let gprBaseOffset = 0
    static let gprCount = 29
    static let spillBaseOffset = 232
    static let fprBaseOffset = 240
    static let fprCount = 16
    static let byteSize = 368

    @inline(__always)
    static func gprByteOffset(_ register: UInt8) -> Int {
        precondition(Int(register) < gprCount, "ARM64 GPR index out of range: \(register)")
        return gprBaseOffset + Int(register) * 8
    }

    @inline(__always)
    static func fprByteOffset(_ register: UInt8) -> Int {
        precondition(Int(register) < fprCount, "ARM64 FPR index out of range: \(register)")
        return fprBaseOffset + Int(register) * 8
    }

    var x0: UInt64 = 0
    var x1: UInt64 = 0
    var x2: UInt64 = 0
    var x3: UInt64 = 0
    var x4: UInt64 = 0
    var x5: UInt64 = 0
    var x6: UInt64 = 0
    var x7: UInt64 = 0
    var x8: UInt64 = 0
    var x9: UInt64 = 0
    var x10: UInt64 = 0
    var x11: UInt64 = 0
    var x12: UInt64 = 0
    var x13: UInt64 = 0
    var x14: UInt64 = 0
    var x15: UInt64 = 0
    var x16: UInt64 = 0
    var x17: UInt64 = 0
    var x18: UInt64 = 0
    var x19: UInt64 = 0
    var x20: UInt64 = 0
    var x21: UInt64 = 0
    var x22: UInt64 = 0
    var x23: UInt64 = 0
    var x24: UInt64 = 0
    var x25: UInt64 = 0
    var x26: UInt64 = 0
    var x27: UInt64 = 0
    var x28: UInt64 = 0

    /// Base pointer used to resolve `.stackSpill(spOffset:encoding:)` locations.
    var spillBase: UnsafeRawPointer? = nil

    var d0: Double = 0
    var d1: Double = 0
    var d2: Double = 0
    var d3: Double = 0
    var d4: Double = 0
    var d5: Double = 0
    var d6: Double = 0
    var d7: Double = 0
    var d8: Double = 0
    var d9: Double = 0
    var d10: Double = 0
    var d11: Double = 0
    var d12: Double = 0
    var d13: Double = 0
    var d14: Double = 0
    var d15: Double = 0

    init() {}

    /// Reads saved GPR `x0`..`x28` from a pointer to `JSJITDeoptSaveArea`.
    @inline(__always)
    static func loadGPR(_ area: UnsafePointer<JSJITDeoptSaveArea>, _ register: UInt8) -> UInt64 {
        UnsafeRawPointer(area).load(fromByteOffset: gprByteOffset(register), as: UInt64.self)
    }

    /// Reads saved FPR `d0`..`d15` from a pointer to `JSJITDeoptSaveArea`.
    @inline(__always)
    static func loadFPR(_ area: UnsafePointer<JSJITDeoptSaveArea>, _ register: UInt8) -> Double {
        UnsafeRawPointer(area).load(fromByteOffset: fprByteOffset(register), as: Double.self)
    }

    /// Writes saved GPR `x0`..`x28` into `self` (for tests and synthetic stubs).
    mutating func setGPR(_ register: UInt8, _ value: UInt64) {
        let offset = Self.gprByteOffset(register)
        withUnsafeMutableBytes(of: &self) { bytes in
            bytes.storeBytes(of: value, toByteOffset: offset, as: UInt64.self)
        }
    }

    /// Reads saved GPR `x0`..`x28` from `self`.
    func gpr(_ register: UInt8) -> UInt64 {
        let offset = Self.gprByteOffset(register)
        return withUnsafeBytes(of: self) { bytes in
            bytes.load(fromByteOffset: offset, as: UInt64.self)
        }
    }

    /// Writes saved FPR `d0`..`d15` into `self` (for tests and synthetic stubs).
    mutating func setFPR(_ register: UInt8, _ value: Double) {
        let offset = Self.fprByteOffset(register)
        withUnsafeMutableBytes(of: &self) { bytes in
            bytes.storeBytes(of: value, toByteOffset: offset, as: Double.self)
        }
    }

    /// Reads saved FPR `d0`..`d15` from `self`.
    func fpr(_ register: UInt8) -> Double {
        let offset = Self.fprByteOffset(register)
        return withUnsafeBytes(of: self) { bytes in
            bytes.load(fromByteOffset: offset, as: Double.self)
        }
    }
}

/// How raw bits stored at a deoptimization location are decoded into a `JSValue`.
enum JSJITDeoptEncoding: UInt8, Sendable, Equatable {
    /// Full 16-byte tagged `JSValue`:
    /// - `.stackSpill`: 16-byte `JSValue` stored directly at `spillBase + spOffset`
    /// - `.gpr`: 64-bit pointer (`UnsafePointer<JSValue>`) to a live 16-byte `JSValue`
    /// - `.gprPair`: 16-byte `JSValue` split across `(payload: bytes 0..7, upper: bytes 8..15)`
    case tagged = 0
    /// Signed 32-bit integer in the low 32 bits -> `JSValue.number(Double(Int32))`.
    case int32 = 1
    /// IEEE-754 binary64 float -> `JSValue.number(Double)`.
    case float64 = 2
    /// Boolean in LSB (non-zero = `true`) -> `JSValue.boolean(Bool)`.
    case bool = 3
    /// Raw 64-bit unretained `JSObject` pointer -> `JSValue.object(JSObject)` (retained on copy).
    case object = 4
}

/// Where a live bytecode virtual register's value resides when a Tier-2 guard fails.
enum JSJITDeoptLocation: Sendable, Equatable {
    /// Value in saved ARM64 GPR `x0`..`x28`.
    case gpr(UInt8, encoding: JSJITDeoptEncoding)
    /// Full 16-byte tagged `JSValue` split across two saved GPRs (`payload` = bytes 0..7,
    /// `upper` = bytes 8..15).
    case gprPair(payload: UInt8, upper: UInt8)
    /// Value in saved ARM64 FPR `d0`..`d15` (`.float64`, or `.int32` via bit pattern).
    case fpr(UInt8, encoding: JSJITDeoptEncoding = .float64)
    /// Value stored at `saveArea.spillBase + Int(spOffset)`.
    case stackSpill(spOffset: Int32, encoding: JSJITDeoptEncoding)
    /// Constant from the frame's `code.constants[Int(index)]`.
    case constant(Int32)
    /// Literal `JSValue.undefined`.
    case undefined
    /// Literal `JSValue.null`.
    case null
    /// Value is already materialized in the root frame's existing `frame.registers[reg]` slot.
    case existingRegister
}

/// Mapping from a bytecode virtual register index to its Tier-2 deoptimization location.
struct JSJITDeoptRegister: Sendable, Equatable {
    let register: Int32
    let location: JSJITDeoptLocation

    init(register: Int32, location: JSJITDeoptLocation) {
        self.register = register
        self.location = location
    }
}

/// Metadata describing one inlined JS callee frame to materialize onto `ExecutionState.frameStack`
/// when a speculative guard fails inside it (or inside a deeper callee inlined within it).
struct JSJITInlinedFrame {
    /// Weak reference to the inlined callee's bytecode (avoids retain cycles for recursive or
    /// mutually-recursive inlining; kept strongly alive by `calleeFunction` on the live JS stack).
    private let calleeCodeBox: JSWeakBytecodeBox
    /// Location of the callee `JSFunction` object (written to `registers[JSBytecode.functionRegister]`
    /// and used to recover the frame's closure `scope`).
    let calleeFunction: JSJITDeoptLocation
    /// Location of the callee's `this` value (written to `registers[JSBytecode.thisRegister]`).
    let thisLocation: JSJITDeoptLocation
    /// Bytecode word index in `calleeCode` where execution resumes (either immediately if this is
    /// the innermost frame, or when the next deeper inlined frame returns).
    let resumeWord: Int32
    /// Virtual register index in the immediate caller frame that receives this frame's return value.
    let resultReg: Int32
    /// Bytecode word length of the call instruction in the immediate caller (defaults to `0`, in
    /// which case `caller.instruction` points directly at the caller's `resumeWord`). When non-zero,
    /// `caller.instruction` is placed at `callerResumeWord - Int(callerStep)` so stack traces point
    /// at the call instruction while `return` resumes at `callerResumeWord`.
    let callerStep: UInt8
    /// Live virtual registers to materialize into this frame's `registers[0..<registerCount]`.
    let virtualRegisters: [JSJITDeoptRegister]

    var calleeCode: JSBytecode? { calleeCodeBox.code }

    init(
        calleeCode: JSBytecode,
        calleeFunction: JSJITDeoptLocation,
        thisLocation: JSJITDeoptLocation = .undefined,
        resumeWord: Int32,
        resultReg: Int32,
        callerStep: UInt8 = 0,
        virtualRegisters: [JSJITDeoptRegister]
    ) {
        self.calleeCodeBox = JSWeakBytecodeBox(calleeCode)
        self.calleeFunction = calleeFunction
        self.thisLocation = thisLocation
        self.resumeWord = resumeWord
        self.resultReg = resultReg
        self.callerStep = callerStep
        self.virtualRegisters = virtualRegisters
    }
}

/// Complete deoptimization state for one speculative guard site in a Tier-2 compiled function.
struct JSJITDeoptPoint {
    /// Bytecode word index in the root frame where execution resumes (immediately when
    /// `inlinedFrames` is empty, or upon return of `inlinedFrames[0]`).
    let resumeWord: Int32
    /// Live virtual registers to reconstruct in the root frame.
    let virtualRegisters: [JSJITDeoptRegister]
    /// Nested inlined callee frames from outermost (`[0]`) to innermost (`[count - 1]`).
    let inlinedFrames: [JSJITInlinedFrame]

    init(
        resumeWord: Int32,
        virtualRegisters: [JSJITDeoptRegister],
        inlinedFrames: [JSJITInlinedFrame] = []
    ) {
        self.resumeWord = resumeWord
        self.virtualRegisters = virtualRegisters
        self.inlinedFrames = inlinedFrames
    }
}

/// Compact table of speculative deoptimization points and retained Tier-2 constants attached to a
/// Tier-2 compiled `JSBytecode`.
final class JSJITDeoptTable {
    let points: [JSJITDeoptPoint]
    /// Maps a root bytecode loop-header word index to its native OSR entry byte offset from `jitTier2Entry`.
    var osrByteOffsets: [Int: Int]
    private let constantBuffer: UnsafeMutableBufferPointer<JSValue>

    init(
        points: [JSJITDeoptPoint],
        retainedConstants: [JSValue] = [],
        osrByteOffsets: [Int: Int] = [:]
    ) {
        self.points = points
        self.osrByteOffsets = osrByteOffsets
        if retainedConstants.isEmpty {
            self.constantBuffer = UnsafeMutableBufferPointer(start: nil, count: 0)
        } else {
            let ptr = UnsafeMutablePointer<JSValue>.allocate(capacity: retainedConstants.count)
            for i in 0..<retainedConstants.count {
                (ptr + i).initialize(to: retainedConstants[i])
            }
            self.constantBuffer = UnsafeMutableBufferPointer(start: ptr, count: retainedConstants.count)
        }
    }

    deinit {
        if let base = constantBuffer.baseAddress, constantBuffer.count > 0 {
            base.deinitialize(count: constantBuffer.count)
            base.deallocate()
        }
    }

    var count: Int { points.count }

    /// Stable raw pointer to retained constant `index` (valid for the lifetime of this table).
    func constantPointer(at index: Int) -> UnsafeRawPointer {
        precondition(index >= 0 && index < constantBuffer.count, "Tier-2 constant index out of bounds")
        return UnsafeRawPointer(constantBuffer.baseAddress! + index)
    }

    subscript(index: Int) -> JSJITDeoptPoint? {
        guard index >= 0, index < points.count else { return nil }
        return points[index]
    }

    /// Returns the native Tier-2 OSR entry pointer for bytecode word `word`, or `nil` if no OSR
    /// entry was emitted for that loop header.
    @inline(__always)
    func osrEntry(forWord word: Int, baseEntry: UnsafeRawPointer) -> UnsafeRawPointer? {
        guard let offset = osrByteOffsets[word] else { return nil }
        return baseEntry.advanced(by: offset)
    }
}

// MARK: - Value Materialization & Deopt Exit Runtime

enum JSJITDeoptMaterializer {
    /// Reconstructs a retained `JSValue` from `location` using `saveArea` and `code`'s constant pool.
    static func materialize(
        _ location: JSJITDeoptLocation,
        saveArea: UnsafePointer<JSJITDeoptSaveArea>,
        code: JSBytecode
    ) -> JSValue {
        switch location {
        case .undefined, .existingRegister:
            return .undefined
        case .null:
            return .null
        case .constant(let index):
            let i = Int(index)
            precondition(i >= 0 && i < code.constantCount, "deopt constant index out of bounds: \(i)")
            return code.constants[i]

        case .gpr(let reg, let encoding):
            let raw = JSJITDeoptSaveArea.loadGPR(saveArea, reg)
            return decodeGPRBits(raw, encoding: encoding)

        case .gprPair(let payloadReg, let upperReg):
            let low = JSJITDeoptSaveArea.loadGPR(saveArea, payloadReg)
            let high = JSJITDeoptSaveArea.loadGPR(saveArea, upperReg)
            return decodeTaggedPair(low: low, high: high)

        case .fpr(let reg, let encoding):
            let doubleVal = JSJITDeoptSaveArea.loadFPR(saveArea, reg)
            switch encoding {
            case .float64:
                return .number(doubleVal)
            case .int32:
                return .number(Double(Int32(truncatingIfNeeded: doubleVal.bitPattern)))
            case .bool:
                return .boolean((doubleVal.bitPattern & 1) != 0)
            case .tagged, .object:
                return decodeGPRBits(doubleVal.bitPattern, encoding: encoding)
            }

        case .stackSpill(let spOffset, let encoding):
            guard let spillBase = saveArea.pointee.spillBase else {
                preconditionFailure("deopt .stackSpill requires non-nil JSJITDeoptSaveArea.spillBase")
            }
            let ptr = spillBase.advanced(by: Int(spOffset))
            return decodeSpill(ptr, encoding: encoding)
        }
    }

    private static func decodeGPRBits(_ raw: UInt64, encoding: JSJITDeoptEncoding) -> JSValue {
        switch encoding {
        case .int32:
            return .number(Double(Int32(truncatingIfNeeded: raw)))
        case .float64:
            return .number(Double(bitPattern: raw))
        case .bool:
            return .boolean((raw & 1) != 0)
        case .object:
            guard let ptr = UnsafeRawPointer(bitPattern: UInt(truncatingIfNeeded: raw)) else {
                preconditionFailure("deopt .object location contained null pointer")
            }
            return .object(Unmanaged<JSObject>.fromOpaque(ptr).takeUnretainedValue())
        case .tagged:
            guard let ptr = UnsafeRawPointer(bitPattern: UInt(truncatingIfNeeded: raw)) else {
                preconditionFailure("deopt .tagged GPR location contained null pointer")
            }
            return ptr.assumingMemoryBound(to: JSValue.self).pointee
        }
    }

    /// Reconstructs a retained `JSValue` from an unowned 16-byte bit copy split across two GPRs.
    ///
    /// Copies the bytes into raw temporary storage without taking ownership of the raw bits, then
    /// reads a Swift `JSValue` via `pointee` so any heap object/string/symbol/BigInt is properly
    /// retained without double-releasing the unowned source words.
    private static func decodeTaggedPair(low: UInt64, high: UInt64) -> JSValue {
        withUnsafeTemporaryAllocation(byteCount: MemoryLayout<JSValue>.stride, alignment: 8) { buffer in
            buffer.storeBytes(of: low, toByteOffset: 0, as: UInt64.self)
            buffer.storeBytes(of: high, toByteOffset: 8, as: UInt64.self)
            return buffer.baseAddress!.assumingMemoryBound(to: JSValue.self).pointee
        }
    }

    private static func decodeSpill(_ ptr: UnsafeRawPointer, encoding: JSJITDeoptEncoding) -> JSValue {
        switch encoding {
        case .tagged:
            return ptr.assumingMemoryBound(to: JSValue.self).pointee
        case .int32:
            return .number(Double(ptr.loadUnaligned(as: Int32.self)))
        case .float64:
            return .number(ptr.loadUnaligned(as: Double.self))
        case .bool:
            return .boolean(ptr.load(as: UInt8.self) != 0)
        case .object:
            let bits = ptr.loadUnaligned(as: UInt64.self)
            guard let objPtr = UnsafeRawPointer(bitPattern: UInt(truncatingIfNeeded: bits)) else {
                preconditionFailure("deopt .object stack spill contained null pointer")
            }
            return .object(Unmanaged<JSObject>.fromOpaque(objPtr).takeUnretainedValue())
        }
    }
}

/// Speculative Tier-2 deoptimization exit trampoline wired into `JSJITRuntime.deoptExit`.
///
/// Materializes the root frame's virtual registers and any nested inlined JS call frames onto
/// `ExecutionState.frameStack`, updates `tier2DeoptCount`, clears `jitTier2Entry`, records
/// `jitTelemetry.tier2DeoptimizedFunctions`, and populates `(outFrame, outPC)` so the interpreter
/// resumes cleanly at the exact bytecode PC.
func jsJITDeoptExit(
    _ rawState: UnsafeMutableRawPointer,
    _ rawFrame: UnsafeMutableRawPointer,
    _ deoptPointIndex: UInt32,
    _ rawSaveArea: UnsafeRawPointer,
    _ outFrame: UnsafeMutablePointer<UnsafeMutableRawPointer?>,
    _ outPC: UnsafeMutablePointer<UnsafePointer<Int32>?>
) -> Bool {
    let state = rawState.assumingMemoryBound(to: JSInterpreter.ExecutionState.self)
    let rootFrame = rawFrame.assumingMemoryBound(to: JSFrame.self)
    let saveArea = rawSaveArea.assumingMemoryBound(to: JSJITDeoptSaveArea.self)
    let interpreter = state.pointee.interpreter.unsafelyUnwrapped

    let rootCode = rootFrame.pointee.code.takeUnretainedValue()
    guard let table = rootCode.jitTier2DeoptTable,
        let deoptPoint = table[Int(deoptPointIndex)]
    else {
        preconditionFailure("missing Tier-2 deopt point \(deoptPointIndex)")
    }

    // Update Tier-2 deopt counters and invalidate the compiled Tier-2 entry so subsequent calls
    // fall back to Tier-1/interpreter until re-evaluated. Keep `jitTier2DeoptTable` alive in case
    // outer recursive frames on the call stack still reference it.
    if rootCode.tier2DeoptCount < UInt32.max {
        rootCode.tier2DeoptCount &+= 1
    }
    rootCode.jitTier2Entry = nil
    if let fb = rootCode.tier2Feedback {
        fb.profileSamples = 0
        if rootCode.jitEntry == nil, let saved = fb.savedTier1Entry {
            rootCode.jitEntry = saved
        }
    }
    interpreter._withUnsafeGuaranteedRef { $0.jitTelemetry.tier2DeoptimizedFunctions &+= 1 }

    // 1. Stage all materialized root register values FIRST so every live heap value is retained
    //    before any existing root frame register is overwritten (prevents aliasing & premature free).
    var stagedRoot: [(register: Int, value: JSValue)] = []
    stagedRoot.reserveCapacity(deoptPoint.virtualRegisters.count)
    for entry in deoptPoint.virtualRegisters {
        if case .existingRegister = entry.location { continue }
        let regIndex = Int(entry.register)
        precondition(
            regIndex >= 0 && regIndex < rootCode.registerCount,
            "root deopt register \(regIndex) out of bounds (\(rootCode.registerCount))"
        )
        let value = JSJITDeoptMaterializer.materialize(entry.location, saveArea: saveArea, code: rootCode)
        stagedRoot.append((register: regIndex, value: value))
    }

    // Also pre-materialize every inlined frame's values while the root registers and save area are
    // still completely intact (in case an inlined location references a pointer into root registers).
    struct StagedInlinedFrame {
        let code: JSBytecode
        let functionValue: JSValue
        let thisValue: JSValue
        let resumeWord: Int32
        let resultReg: Int32
        let callerStep: UInt8
        let registers: [(register: Int, value: JSValue)]
    }

    var stagedInlined: [StagedInlinedFrame] = []
    stagedInlined.reserveCapacity(deoptPoint.inlinedFrames.count)
    for inlined in deoptPoint.inlinedFrames {
        guard let calleeCode = inlined.calleeCode else {
            preconditionFailure("inlined frame callee JSBytecode was deallocated before deopt")
        }
        let fnVal = JSJITDeoptMaterializer.materialize(
            inlined.calleeFunction,
            saveArea: saveArea,
            code: calleeCode
        )
        let thisVal = JSJITDeoptMaterializer.materialize(
            inlined.thisLocation,
            saveArea: saveArea,
            code: calleeCode
        )
        var regs: [(register: Int, value: JSValue)] = []
        regs.reserveCapacity(inlined.virtualRegisters.count)
        for entry in inlined.virtualRegisters {
            if case .existingRegister = entry.location { continue }
            let regIndex = Int(entry.register)
            precondition(
                regIndex >= 0 && regIndex < calleeCode.registerCount,
                "inlined deopt register \(regIndex) out of bounds (\(calleeCode.registerCount))"
            )
            let value = JSJITDeoptMaterializer.materialize(
                entry.location,
                saveArea: saveArea,
                code: calleeCode
            )
            regs.append((register: regIndex, value: value))
        }
        stagedInlined.append(
            StagedInlinedFrame(
                code: calleeCode,
                functionValue: fnVal,
                thisValue: thisVal,
                resumeWord: inlined.resumeWord,
                resultReg: inlined.resultReg,
                callerStep: inlined.callerStep,
                registers: regs
            )
        )
    }

    // 2. Commit root frame registers and resume instruction.
    let rootRegisters = rootFrame.pointee.registers
    for item in stagedRoot {
        (rootRegisters + item.register).store(item.value)
    }
    rootFrame.pointee.callerNativeResume = nil

    let rootWord = Int(deoptPoint.resumeWord)
    precondition(rootWord >= 0 && rootWord < rootCode.wordCount, "root deopt resumeWord out of range")

    if stagedInlined.isEmpty {
        let resumePC = UnsafePointer(rootCode.words) + rootWord
        rootFrame.pointee.instruction = resumePC
        state.pointee.frame = rootFrame
        outFrame.pointee = UnsafeMutableRawPointer(rootFrame)
        outPC.pointee = resumePC
        return true
    }

    let firstCallerStep = Int(stagedInlined[0].callerStep)
    precondition(rootWord >= firstCallerStep, "root resumeWord < first callerStep")
    rootFrame.pointee.instruction = UnsafePointer(rootCode.words) + (rootWord - firstCallerStep)

    // 3. Push every inlined callee frame (outermost to innermost) onto `ExecutionState.frameStack`.
    //    Each frame uses `.isGetter` flags so it owns its `[function, this, regs...]` window above
    //    its caller's registers and releases the entire window on normal return or exception unwind.
    var activeFrame = rootFrame
    var activeCode = rootCode
    var activePC = rootFrame.pointee.instruction.unsafelyUnwrapped

    do {
        for index in 0..<stagedInlined.count {
            let staged = stagedInlined[index]
            guard state.pointee.callDepth < state.pointee.maximumCallDepth else {
                throw JSError.range("call nesting is too deep")
            }
            let resultReg = Int(staged.resultReg)
            if resultReg >= 0 {
                precondition(
                    resultReg < activeCode.registerCount,
                    "inlined resultReg \(resultReg) out of bounds (\(activeCode.registerCount))"
                )
            }
            let calleeWord = Int(staged.resumeWord)
            precondition(
                calleeWord >= 0 && calleeWord < staged.code.wordCount,
                "inlined resumeWord \(calleeWord) out of bounds (\(staged.code.wordCount))"
            )

            let callerTop = state.pointee.frameStack.top
            let window = try state.pointee.frameStack.reserve(staged.code.registerCount + 2)
            let pushedFrame: JSFramePointer
            do {
                pushedFrame = try state.pointee.frameStack.push()
            } catch {
                state.pointee.frameStack.release(window, count: staged.code.registerCount + 2)
                throw error
            }

            let calleeRegisters = window - JSBytecode.functionRegister
            (calleeRegisters + JSBytecode.functionRegister).store(staged.functionValue)
            (calleeRegisters + JSBytecode.thisRegister).store(staged.thisValue)
            for item in staged.registers {
                (calleeRegisters + item.register).store(item.value)
            }

            let scope: UnsafeMutableRawPointer
            if case .object(let fnObj) = staged.functionValue,
                let fn = fnObj.asFunction,
                let closureRef = fn.closureRef
            {
                scope = closureRef.toOpaque()
            } else {
                scope = activeFrame.pointee.scope
            }

            let nextCallerStep =
                (index + 1 < stagedInlined.count) ? Int(stagedInlined[index + 1].callerStep) : 0
            precondition(calleeWord >= nextCallerStep, "inlined resumeWord < nested callerStep")
            let framePC = UnsafePointer(staged.code.words) + (calleeWord - nextCallerStep)

            pushedFrame.start(
                Unmanaged.passUnretained(staged.code),
                at: framePC,
                registers: calleeRegisters,
                scope: scope,
                flags: resultReg >= 0 ? .isGetter : .isSetter,
                callerIsStrict: state.pointee.strict,
                callerStep: staged.callerStep,
                callerTop: callerTop,
                result: resultReg >= 0 ? activeFrame.pointee.registers + resultReg : window,
                caller: activeFrame,
                sourceDepth: state.pointee.sourceDepth
            )
            state.pointee.callDepth = state.pointee.callDepth &+ 1
            state.pointee.strict = staged.code.strict
            state.pointee.frame = pushedFrame

            activeFrame = pushedFrame
            activeCode = staged.code
            activePC = framePC
        }
    } catch {
        let target = interpreter._withUnsafeGuaranteedRef { $0.recover(from: error, activeFrame, activePC) }
        guard let target else {
            outFrame.pointee = nil
            outPC.pointee = nil
            return false
        }
        outFrame.pointee = UnsafeMutableRawPointer(target)
        outPC.pointee = target.pointee.instruction
        return true
    }

    outFrame.pointee = UnsafeMutableRawPointer(activeFrame)
    outPC.pointee = activePC
    return true
}

/// Materializes ONLY the root frame's live bytecode registers from `saveArea` using `deoptPointIndex`
/// (skipping `skipRegister`, if `>= 0`), WITHOUT invalidating `jitTier2Entry` or incrementing
/// `tier2DeoptCount`.
///
/// Used when a Tier-2 caller invoked a callee (or fallback) that suspended/deopted/threw into
/// interpreter/Tier-1 execution and will eventually return to the caller's bytecode PC.
func jsJITMaterializeCallerFrame(
    _ rawFrame: UnsafeMutableRawPointer,
    _ deoptPointIndex: UInt32,
    _ rawSaveArea: UnsafeRawPointer,
    _ skipRegister: Int32
) {
    let rootFrame = rawFrame.assumingMemoryBound(to: JSFrame.self)
    let saveArea = rawSaveArea.assumingMemoryBound(to: JSJITDeoptSaveArea.self)
    let rootCode = rootFrame.pointee.code.takeUnretainedValue()
    guard let table = rootCode.jitTier2DeoptTable,
        let deoptPoint = table[Int(deoptPointIndex)]
    else {
        return
    }
    var staged: [(register: Int, value: JSValue)] = []
    staged.reserveCapacity(deoptPoint.virtualRegisters.count)
    for entry in deoptPoint.virtualRegisters {
        if case .existingRegister = entry.location { continue }
        if skipRegister >= 0 && entry.register == skipRegister { continue }
        let regIndex = Int(entry.register)
        guard regIndex >= 0 && regIndex < rootCode.registerCount else { continue }
        let value = JSJITDeoptMaterializer.materialize(entry.location, saveArea: saveArea, code: rootCode)
        staged.append((register: regIndex, value: value))
    }
    let rootRegisters = rootFrame.pointee.registers
    for item in staged {
        (rootRegisters + item.register).store(item.value)
    }
}
