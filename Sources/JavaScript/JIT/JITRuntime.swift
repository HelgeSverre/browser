import Foundation
import ObjectiveC

/// Per-interpreter JIT telemetry counters (zero hot-path cost).
struct JSJITTelemetry: Sendable, Equatable {
    var compiledFunctions: Int = 0
    var skippedFunctions: Int = 0
    var deoptimizedFunctions: Int = 0
    var emittedCodeBytes: Int = 0
    var compileTimeNanoseconds: UInt64 = 0
    var fallbackCalls: UInt64 = 0
    var tier2CompiledFunctions: Int = 0
    var tier2DeoptimizedFunctions: Int = 0
    var tier2InlinedCalls: Int = 0
    var tier2RejectedFunctions: Int = 0
    var tier2RejectedNanoseconds: UInt64 = 0

    static var isEnabledInEnvironment: Bool {
        guard
            let raw = ProcessInfo.processInfo.environment["BROWSER_JS_JIT_STATS"]?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
        else { return false }
        return raw == "1" || raw == "true" || raw == "yes"
    }

    var summaryLine: String {
        let ms = Double(compileTimeNanoseconds) / 1_000_000.0
        var line = String(
            format:
                "[jit] compiled=%d skipped=%d deopts=%d code=%dB compile=%.2fms fallbacks=%llu",
            compiledFunctions,
            skippedFunctions,
            deoptimizedFunctions,
            emittedCodeBytes,
            ms,
            fallbackCalls
        )
        if tier2CompiledFunctions != 0 || tier2DeoptimizedFunctions != 0 || tier2InlinedCalls != 0 {
            line +=
                " tier2_compiled=\(tier2CompiledFunctions) tier2_deopts=\(tier2DeoptimizedFunctions) tier2_inlined=\(tier2InlinedCalls)"
        }
        if tier2RejectedFunctions != 0 {
            let rejectMs = Double(tier2RejectedNanoseconds) / 1_000_000.0
            line += String(format: " tier2_reject=%d(%.2fms)", tier2RejectedFunctions, rejectMs)
        }
        return line
    }
}

/// Startup-computed, runtime-verified byte offsets for the ARM64 baseline JIT.
///
/// Struct offsets come directly from `MemoryLayout.offset(of:)` (or pointer deltas for `~Copyable`
/// types). Class stored-property offsets are probed on live instances (`withUnsafeMutablePointer`
/// for mutable fields, differential two-instance byte scans for immutable `let` fields) and
/// cross-checked against alignment, instance size, and non-overlap invariants.
struct JSJITOffsets: Sendable {
    struct ExecutionStateOffsets: Sendable {
        let stepsRemaining: Int
        let callDepth: Int
        let sourceDepth: Int
        let strict: Int
        let frameStack: Int
        let bindingEpoch: Int
        let frame: Int
        let interpreter: Int
        let globalObject: Int
        let maximumCallDepth: Int
        let failure: Int
        let jitThreshold: Int
        let tier2Threshold: Int
    }

    struct FrameOffsets: Sendable {
        let registers: Int
        let scope: Int
        let instruction: Int
        let scopeDepth: Int
        let flags: Int
        let callerIsStrict: Int
        let callerStep: Int
        let callerTop: Int
        let result: Int
        let code: Int
        let caller: Int
        let sourceDepth: Int
        let callerNativeResume: Int
        let stride: Int
    }

    struct FrameStackOffsets: Sendable {
        let registersTop: Int
        let registersEnd: Int
        let framesTop: Int
        let framesEnd: Int
    }

    struct ValueWordsOffsets: Sendable {
        let payload: Int
        let upper: Int
        let high: Int
        let tag: Int
        let stride: Int
    }

    struct ReadCacheOffsets: Sendable {
        let ownShape: Int
        let ownSlot: Int
        let more: Int
        let first: Int
        let count: Int
        let stride: Int
        let entryReceiver: Int
        let entrySlot: Int
        let entryHops: Int
        let entryKind: Int
        let entryDepth: Int
        let entryStride: Int
    }

    struct WriteCacheOffsets: Sendable {
        let ownShape: Int
        let ownSlot: Int
        let stride: Int
        let entryNext: Int
        let entryGeneration: Int
        let entryReceiver: Int
        let entrySlot: Int
        let entryHops: Int
        let entryKind: Int
        let entryDepth: Int
        let entryEndsChain: Int
        let entryStride: Int
    }

    struct DenseElementsOffsets: Sendable {
        let storage: Int
        let storedLength: Int
        let headerCount: Int
        let headerVacant: Int
        let headerCapacity: Int
        let headerSizeClass: Int
    }

    struct ObjectOffsets: Sendable {
        let kind: Int
        let kindArray: UInt8
        let kindFunction: UInt8
        let shapeID: Int
        let slots: Int
        let elements: Int
        let flags: Int
        let prototypeRef: Int
        let instanceSize: Int
    }

    struct FunctionOffsets: Sendable {
        let code: Int
        let closureRef: Int
        let isNative: Int
        let forwarding: Int
        let nativeDirect: Int
        let instanceSize: Int
    }

    struct BytecodeOffsets: Sendable {
        let words: Int
        let constants: Int
        let readCaches: Int
        let writeCaches: Int
        let variables: Int
        let registerCount: Int
        let parameterCount: Int
        let entrySteps: Int
        let isCalledPlainly: Int
        let isCalledPlainlyOnObjects: Int
        let strict: Int
        let callCount: Int
        let jitEntry: Int
        let jitOffsets: Int
        let jitAttempted: Int
        let jitUsesCalleeSavedFP: Int
        let jitTier2Entry: Int
        let tier2DeoptCount: Int
        let instanceSize: Int
    }

    struct EnvironmentCacheOffsets: Sendable {
        let fixedStart: Int
        let targetLayout: Int
        let generalLayout: Int
        let generalEpoch: Int
        let distance: Int
        let slot: Int
        let globalPlaceShape: Int
        let globalPlaceSlot: Int
        let globalWritePlaceShape: Int
        let globalWritePlaceSlot: Int
        let isGlobal: Int
        let privateName: Int
    }

    struct ScopeOffsets: Sendable {
        let parentRef: Int
        let layoutID: Int
        let bindingsValues: Int
        let bindingsIsFixed: Int
        let instanceSize: Int
    }

    struct BindingOffsets: Sendable {
        let value: Int
        let flags: Int
        let stride: Int
    }

    let executionState: ExecutionStateOffsets
    let frame: FrameOffsets
    let frameStack: FrameStackOffsets
    let valueWords: ValueWordsOffsets
    let readCache: ReadCacheOffsets
    let writeCache: WriteCacheOffsets
    let denseElements: DenseElementsOffsets
    let object: ObjectOffsets
    let function: FunctionOffsets
    let bytecode: BytecodeOffsets
    let environmentCache: EnvironmentCacheOffsets
    let scope: ScopeOffsets
    let binding: BindingOffsets

    static let shared = Self.compute()

    private static func compute() -> JSJITOffsets {
        let state = ExecutionStateOffsets(
            stepsRemaining: MemoryLayout<JSInterpreter.ExecutionState>.offset(of: \.stepsRemaining)!,
            callDepth: MemoryLayout<JSInterpreter.ExecutionState>.offset(of: \.callDepth)!,
            sourceDepth: MemoryLayout<JSInterpreter.ExecutionState>.offset(of: \.sourceDepth)!,
            strict: MemoryLayout<JSInterpreter.ExecutionState>.offset(of: \.strict)!,
            frameStack: MemoryLayout<JSInterpreter.ExecutionState>.offset(of: \.frameStack)!,
            bindingEpoch: MemoryLayout<JSInterpreter.ExecutionState>.offset(of: \.bindingEpoch)!,
            frame: MemoryLayout<JSInterpreter.ExecutionState>.offset(of: \.frame)!,
            interpreter: MemoryLayout<JSInterpreter.ExecutionState>.offset(of: \.interpreter)!,
            globalObject: MemoryLayout<JSInterpreter.ExecutionState>.offset(of: \.globalObject)!,
            maximumCallDepth: MemoryLayout<JSInterpreter.ExecutionState>.offset(of: \.maximumCallDepth)!,
            failure: MemoryLayout<JSInterpreter.ExecutionState>.offset(of: \.failure)!,
            jitThreshold: MemoryLayout<JSInterpreter.ExecutionState>.offset(of: \.jitThreshold)!,
            tier2Threshold: MemoryLayout<JSInterpreter.ExecutionState>.offset(of: \.tier2Threshold)!
        )

        let frame = FrameOffsets(
            registers: MemoryLayout<JSFrame>.offset(of: \.registers)!,
            scope: MemoryLayout<JSFrame>.offset(of: \.scope)!,
            instruction: MemoryLayout<JSFrame>.offset(of: \.instruction)!,
            scopeDepth: MemoryLayout<JSFrame>.offset(of: \.scopeDepth)!,
            flags: MemoryLayout<JSFrame>.offset(of: \.flags)!,
            callerIsStrict: MemoryLayout<JSFrame>.offset(of: \.callerIsStrict)!,
            callerStep: MemoryLayout<JSFrame>.offset(of: \.callerStep)!,
            callerTop: MemoryLayout<JSFrame>.offset(of: \.callerTop)!,
            result: MemoryLayout<JSFrame>.offset(of: \.result)!,
            code: MemoryLayout<JSFrame>.offset(of: \.code)!,
            caller: MemoryLayout<JSFrame>.offset(of: \.caller)!,
            sourceDepth: MemoryLayout<JSFrame>.offset(of: \.sourceDepth)!,
            callerNativeResume: MemoryLayout<JSFrame>.offset(of: \.callerNativeResume)!,
            stride: MemoryLayout<JSFrame>.stride
        )

        let frameStackLayout = JSFrameStack.jitLayoutOffsets
        let frameStack = FrameStackOffsets(
            registersTop: frameStackLayout.registersTop,
            registersEnd: frameStackLayout.registersEnd,
            framesTop: frameStackLayout.framesTop,
            framesEnd: frameStackLayout.framesEnd
        )

        let valueWords = ValueWordsOffsets(
            payload: MemoryLayout<JSValueWords>.offset(of: \.payload)!,
            upper: MemoryLayout<JSValueWords>.offset(of: \.upper)!,
            high: MemoryLayout<JSValueWords>.offset(of: \.high)!,
            tag: MemoryLayout<JSValueWords>.offset(of: \.tag)!,
            stride: MemoryLayout<JSValue>.stride
        )

        let readCacheMoreAndCount = probeReadCacheMoreAndCountOffsets()
        let readCache = ReadCacheOffsets(
            ownShape: MemoryLayout<JSReadCache>.offset(of: \.ownShape)!,
            ownSlot: MemoryLayout<JSReadCache>.offset(of: \.ownSlot)!,
            more: readCacheMoreAndCount.more,
            first: JSReadCache.jitFirstOffset,
            count: readCacheMoreAndCount.count,
            stride: MemoryLayout<JSReadCache>.stride,
            entryReceiver: MemoryLayout<JSReadEntry>.offset(of: \.receiver)!,
            entrySlot: MemoryLayout<JSReadEntry>.offset(of: \.slot)!,
            entryHops: MemoryLayout<JSReadEntry>.offset(of: \.hops)!,
            entryKind: MemoryLayout<JSReadEntry>.offset(of: \.kind)!,
            entryDepth: MemoryLayout<JSReadEntry>.offset(of: \.depth)!,
            entryStride: MemoryLayout<JSReadEntry>.stride
        )

        let writeCache = WriteCacheOffsets(
            ownShape: MemoryLayout<JSWriteCache>.offset(of: \.ownShape)!,
            ownSlot: MemoryLayout<JSWriteCache>.offset(of: \.ownSlot)!,
            stride: MemoryLayout<JSWriteCache>.stride,
            entryNext: MemoryLayout<JSWriteEntry>.offset(of: \.next)!,
            entryGeneration: MemoryLayout<JSWriteEntry>.offset(of: \.generation)!,
            entryReceiver: MemoryLayout<JSWriteEntry>.offset(of: \.receiver)!,
            entrySlot: MemoryLayout<JSWriteEntry>.offset(of: \.slot)!,
            entryHops: MemoryLayout<JSWriteEntry>.offset(of: \.hops)!,
            entryKind: MemoryLayout<JSWriteEntry>.offset(of: \.kind)!,
            entryDepth: MemoryLayout<JSWriteEntry>.offset(of: \.depth)!,
            entryEndsChain: MemoryLayout<JSWriteEntry>.offset(of: \.endsChain)!,
            entryStride: MemoryLayout<JSWriteEntry>.stride
        )

        let denseLayout = JSDenseElements.jitLayoutOffsets
        let denseElements = DenseElementsOffsets(
            storage: denseLayout.storage,
            storedLength: denseLayout.storedLength,
            headerCount: denseLayout.headerCount,
            headerVacant: denseLayout.headerVacant,
            headerCapacity: denseLayout.headerCapacity,
            headerSizeClass: denseLayout.headerSizeClass
        )

        let objectLayout = JSObject.jitFieldOffsets()
        let objectSize = class_getInstanceSize(JSObject.self)
        let object = ObjectOffsets(
            kind: objectLayout.kind,
            kindArray: objectLayout.kindArray,
            kindFunction: objectLayout.kindFunction,
            shapeID: objectLayout.shapeID,
            slots: objectLayout.slots,
            elements: objectLayout.elements,
            flags: objectLayout.flags,
            prototypeRef: objectLayout.prototypeRef,
            instanceSize: objectSize
        )

        let functionLayout = JSFunction.jitFunctionFieldOffsets()
        let functionProbe = JSNativeFunction(.released, length: 0, prototype: nil)
        let functionProbeBase = UnsafeRawPointer(Unmanaged.passUnretained(functionProbe).toOpaque())
        let forwardingOffset = withUnsafeMutablePointer(to: &functionProbe.forwarding) {
            UnsafeRawPointer($0) - functionProbeBase
        }
        let functionSize = class_getInstanceSize(JSFunction.self)
        let function = FunctionOffsets(
            code: functionLayout.code,
            closureRef: functionLayout.closureRef,
            isNative: functionLayout.isNative,
            forwarding: forwardingOffset,
            nativeDirect: functionLayout.nativeDirect,
            instanceSize: functionSize
        )

        let bytecode = probeBytecodeOffsets()

        precondition(
            MemoryLayout<JSEnvironmentSite>.offset(of: \.cache)! == 0,
            "JSEnvironmentSite.cache must be at offset 0"
        )
        let envLayout = JSEnvironmentCache.jitLayoutOffsets
        let environmentCache = EnvironmentCacheOffsets(
            fixedStart: envLayout.fixedStart,
            targetLayout: envLayout.targetLayout,
            generalLayout: envLayout.generalLayout,
            generalEpoch: envLayout.generalEpoch,
            distance: envLayout.distance,
            slot: envLayout.slot,
            globalPlaceShape: envLayout.globalPlaceShape,
            globalPlaceSlot: envLayout.globalPlaceSlot,
            globalWritePlaceShape: envLayout.globalWritePlaceShape,
            globalWritePlaceSlot: envLayout.globalWritePlaceSlot,
            isGlobal: envLayout.isGlobal,
            privateName: envLayout.privateName
        )

        let scopeLayout = JSScope.jitFieldOffsets()
        let scope = ScopeOffsets(
            parentRef: scopeLayout.parentRef,
            layoutID: scopeLayout.layoutID,
            bindingsValues: scopeLayout.bindingsValues,
            bindingsIsFixed: scopeLayout.bindingsIsFixed,
            instanceSize: class_getInstanceSize(JSScope.self)
        )

        let binding = BindingOffsets(
            value: MemoryLayout<JSScope.Binding>.offset(of: \.value)!,
            flags: MemoryLayout<JSScope.Binding>.offset(of: \.flags)!,
            stride: MemoryLayout<JSScope.Binding>.stride
        )

        return JSJITOffsets(
            executionState: state,
            frame: frame,
            frameStack: frameStack,
            valueWords: valueWords,
            readCache: readCache,
            writeCache: writeCache,
            denseElements: denseElements,
            object: object,
            function: function,
            bytecode: bytecode,
            environmentCache: environmentCache,
            scope: scope,
            binding: binding
        )
    }

    /// Probes the private `more` pointer and `count` byte offsets of `JSReadCache` on live values.
    private static func probeReadCacheMoreAndCountOffsets() -> (more: Int, count: Int) {
        let size = MemoryLayout<JSReadCache>.size
        var c0 = JSReadCache()
        var c1 = JSReadCache()
        var c2 = JSReadCache()
        var c3 = JSReadCache()
        defer {
            c0.removeAll()
            c1.removeAll()
            c2.removeAll()
            c3.removeAll()
        }
        let e1 = JSReadEntry(receiver: 101, slot: 1, hops: (11, 0, 0, 0, 0), kind: .data, depth: 1)
        let e2 = JSReadEntry(receiver: 202, slot: 2, hops: (22, 0, 0, 0, 0), kind: .data, depth: 1)
        let e3 = JSReadEntry(receiver: 303, slot: 3, hops: (33, 0, 0, 0, 0), kind: .data, depth: 1)
        c1.add(e1)
        c2.add(e1)
        c2.add(e2)
        c3.add(e1)
        c3.add(e2)
        c3.add(e3)

        // Locate `count` byte: equals 0 in c0, 1 in c1, 2 in c2, 3 in c3 outside `first`.
        let firstRange =
            JSReadCache.jitFirstOffset..<(JSReadCache.jitFirstOffset + MemoryLayout<JSReadEntry>.size)
        var countMatches: [Int] = []
        withUnsafeBytes(of: c0) { b0 in
            withUnsafeBytes(of: c1) { b1 in
                withUnsafeBytes(of: c2) { b2 in
                    withUnsafeBytes(of: c3) { b3 in
                        for offset in 0..<size where !firstRange.contains(offset) {
                            if b0[offset] == 0 && b1[offset] == 1 && b2[offset] == 2 && b3[offset] == 3 {
                                countMatches.append(offset)
                            }
                        }
                    }
                }
            }
        }
        precondition(
            countMatches.count == 1,
            "expected unique JSReadCache.count offset, found \(countMatches)"
        )
        let countOffset = countMatches[0]

        // Locate `more` pointer: 0 in c0/c1, non-zero aligned pointer to `[e2, e3]` in c2/c3.
        var moreMatches: [Int] = []
        let ptrSize = MemoryLayout<UInt>.size
        withUnsafeBytes(of: c1) { b1 in
            withUnsafeBytes(of: c2) { b2 in
                withUnsafeBytes(of: c3) { b3 in
                    var offset = 0
                    while offset + ptrSize <= size {
                        let overlapFirst =
                            offset < firstRange.upperBound && (offset + ptrSize) > firstRange.lowerBound
                        if !overlapFirst {
                            let v1 = b1.load(fromByteOffset: offset, as: UInt.self)
                            let v2 = b2.load(fromByteOffset: offset, as: UInt.self)
                            let v3 = b3.load(fromByteOffset: offset, as: UInt.self)
                            if v1 == 0 && v2 != 0 && v3 != 0 && v2 != v3 {
                                let p3 = UnsafePointer<JSReadEntry>(bitPattern: v3)!
                                if p3[0].receiver == 202 && p3[1].receiver == 303 {
                                    moreMatches.append(offset)
                                }
                            }
                        }
                        offset += ptrSize
                    }
                }
            }
        }
        precondition(moreMatches.count == 1, "expected unique JSReadCache.more offset, found \(moreMatches)")
        return (more: moreMatches[0], count: countOffset)
    }

    /// Probes every stored `JSBytecode` offset on live instances without assuming field order.
    private static func probeBytecodeOffsets() -> BytecodeOffsets {
        let size = class_getInstanceSize(JSBytecode.self)
        let headerSize = 16

        func makeSample(
            strict: Bool = false,
            needsReceiver: Bool = false,
            registerCount: Int = 1,
            parameterCount: Int = 1,
            entrySteps: Int = 1,
            readCacheCount: Int = 0,
            writeCacheCount: Int = 0,
            variables: [JSEnvironmentSite] = []
        ) -> JSBytecode {
            var tables = JSCodeTables()
            tables.readCacheCount = readCacheCount
            tables.writeCacheCount = writeCacheCount
            tables.variables = variables
            return JSBytecode(
                name: nil,
                strict: strict,
                referrer: nil,
                words: [0],
                constants: [.undefined],
                tables: tables,
                registerCount: registerCount,
                parameterCount: parameterCount,
                needsReceiver: needsReceiver,
                entry: JSBytecodeEntry(isCallable: true),
                entrySteps: entrySteps
            )
        }

        func diffBytes(_ lhs: JSBytecode, _ rhs: JSBytecode, ignoring: Set<Int> = []) -> Set<Int> {
            let leftBase = Unmanaged.passUnretained(lhs).toOpaque()
            let rightBase = Unmanaged.passUnretained(rhs).toOpaque()
            var changed = Set<Int>()
            for offset in headerSize..<size where !ignoring.contains(offset) {
                if leftBase.load(fromByteOffset: offset, as: UInt8.self)
                    != rightBase.load(fromByteOffset: offset, as: UInt8.self)
                {
                    changed.insert(offset)
                }
            }
            return changed
        }

        // Any aligned 8-byte slot that differs between two identical instances holds a fresh heap
        // pointer (such as `words`, `constants`, or `sites`). Mark every byte in those slots volatile.
        let volatileSlots = diffBytes(makeSample(), makeSample()).union(diffBytes(makeSample(), makeSample()))
        var volatileBytes = Set<Int>()
        for byte in volatileSlots {
            let slotStart = (byte / 8) * 8
            for offset in slotStart..<min(slotStart + 8, size) {
                volatileBytes.insert(offset)
            }
        }

        func uniquePointerOffset(in object: JSBytecode, matching pointer: UnsafeRawPointer) -> Int {
            let base = Unmanaged.passUnretained(object).toOpaque()
            let target = UInt(bitPattern: pointer)
            let alignment = MemoryLayout<UnsafeRawPointer>.alignment
            let width = MemoryLayout<UnsafeRawPointer>.size
            var matches: [Int] = []
            var offset = (headerSize + alignment - 1) & ~(alignment - 1)
            while offset + width <= size {
                if base.load(fromByteOffset: offset, as: UInt.self) == target {
                    matches.append(offset)
                }
                offset += alignment
            }
            precondition(matches.count == 1, "expected unique pointer offset, found \(matches)")
            return matches[0]
        }

        func uniqueIntOffset(lhs: JSBytecode, rhs: JSBytecode, expectedLHS: Int, expectedRHS: Int) -> Int {
            let changed = diffBytes(lhs, rhs, ignoring: volatileBytes)
            precondition(!changed.isEmpty, "expected differing bytes for Int field")
            let alignment = MemoryLayout<Int>.alignment
            let leftBase = Unmanaged.passUnretained(lhs).toOpaque()
            let rightBase = Unmanaged.passUnretained(rhs).toOpaque()
            let candidates = Set(changed.map { ($0 / alignment) * alignment }).filter { offset in
                offset + MemoryLayout<Int>.size <= size
                    && leftBase.load(fromByteOffset: offset, as: Int.self) == expectedLHS
                    && rightBase.load(fromByteOffset: offset, as: Int.self) == expectedRHS
            }
            precondition(candidates.count == 1, "expected single aligned Int slot, found \(candidates)")
            return candidates.first!
        }

        let dummySite = JSEnvironmentSite(
            cache: JSEnvironmentCache(PackedASCII()),
            identifier: JSIdentifier("probe")
        )
        let pointerSample = makeSample(
            readCacheCount: 1,
            writeCacheCount: 1,
            variables: [dummySite]
        )
        let wordsOffset = uniquePointerOffset(
            in: pointerSample,
            matching: UnsafeRawPointer(pointerSample.words)
        )
        let constantsOffset = uniquePointerOffset(
            in: pointerSample,
            matching: UnsafeRawPointer(pointerSample.constants)
        )
        let readCachesOffset = uniquePointerOffset(
            in: pointerSample,
            matching: UnsafeRawPointer(pointerSample.readCaches.start)
        )
        let writeCachesOffset = uniquePointerOffset(
            in: pointerSample,
            matching: UnsafeRawPointer(pointerSample.writeCaches.start)
        )
        let variablesOffset = uniquePointerOffset(
            in: pointerSample,
            matching: UnsafeRawPointer(pointerSample.variables.start)
        )

        let regA = 0x0011_2233_4455_6677
        let regB = 0x0066_5544_3322_1108
        let registerCountOffset = uniqueIntOffset(
            lhs: makeSample(registerCount: regA),
            rhs: makeSample(registerCount: regB),
            expectedLHS: regA,
            expectedRHS: regB
        )
        let paramA = 0x0012_3456_789A_BCDE
        let paramB = 0x0065_4321_FEDC_BA98
        let parameterCountOffset = uniqueIntOffset(
            lhs: makeSample(parameterCount: paramA),
            rhs: makeSample(parameterCount: paramB),
            expectedLHS: paramA,
            expectedRHS: paramB
        )
        let stepsA = 0x000F_1E2D_3C4B_5A69
        let stepsB = 0x0078_695A_4B3C_2D1E
        let entryStepsOffset = uniqueIntOffset(
            lhs: makeSample(entrySteps: stepsA),
            rhs: makeSample(entrySteps: stepsB),
            expectedLHS: stepsA,
            expectedRHS: stepsB
        )

        // Isolate `strict` and `isCalledPlainly` using the exact init invariant:
        // `isCalledPlainly == isCalledPlainlyOnObjects && (strict || !needsReceiver)`.
        let sFalseNFalse = makeSample(strict: false, needsReceiver: false)
        let sTrueNFalse = makeSample(strict: true, needsReceiver: false)
        let sTrueNTrue = makeSample(strict: true, needsReceiver: true)
        let sFalseNTrue = makeSample(strict: false, needsReceiver: true)

        let strictDiff = diffBytes(sFalseNFalse, sTrueNFalse, ignoring: volatileBytes)
        precondition(strictDiff.count == 1, "expected unique byte for strict, found \(strictDiff)")
        let strictOffset = strictDiff.first!

        let needsReceiverDiff = diffBytes(sTrueNFalse, sTrueNTrue, ignoring: volatileBytes)
        precondition(
            needsReceiverDiff.count == 1,
            "expected unique byte for needsReceiver, found \(needsReceiverDiff)"
        )
        let plainDiff = diffBytes(sTrueNTrue, sFalseNTrue, ignoring: volatileBytes).subtracting(strictDiff)
        precondition(plainDiff.count == 1, "expected unique byte for isCalledPlainly, found \(plainDiff)")
        let isCalledPlainlyOffset = plainDiff.first!

        let varSample = makeSample()
        let varBase = UnsafeRawPointer(Unmanaged.passUnretained(varSample).toOpaque())
        let isCalledPlainlyOnObjectsOffset = withUnsafeMutablePointer(
            to: &varSample.isCalledPlainlyOnObjects
        ) {
            UnsafeRawPointer($0) - varBase
        }
        let callCountOffset = withUnsafeMutablePointer(to: &varSample.callCount) {
            UnsafeRawPointer($0) - varBase
        }
        let jitEntryOffset = withUnsafeMutablePointer(to: &varSample.jitEntry) {
            UnsafeRawPointer($0) - varBase
        }
        let jitOffsetsOffset = withUnsafeMutablePointer(to: &varSample.jitOffsets) {
            UnsafeRawPointer($0) - varBase
        }
        let jitAttemptedOffset = withUnsafeMutablePointer(to: &varSample.jitAttempted) {
            UnsafeRawPointer($0) - varBase
        }
        let jitUsesCalleeSavedFPOffset = withUnsafeMutablePointer(to: &varSample.jitUsesCalleeSavedFP) {
            UnsafeRawPointer($0) - varBase
        }
        let jitTier2EntryOffset = withUnsafeMutablePointer(to: &varSample.jitTier2Entry) {
            UnsafeRawPointer($0) - varBase
        }
        let tier2DeoptCountOffset = withUnsafeMutablePointer(to: &varSample.tier2DeoptCount) {
            UnsafeRawPointer($0) - varBase
        }

        return BytecodeOffsets(
            words: wordsOffset,
            constants: constantsOffset,
            readCaches: readCachesOffset,
            writeCaches: writeCachesOffset,
            variables: variablesOffset,
            registerCount: registerCountOffset,
            parameterCount: parameterCountOffset,
            entrySteps: entryStepsOffset,
            isCalledPlainly: isCalledPlainlyOffset,
            isCalledPlainlyOnObjects: isCalledPlainlyOnObjectsOffset,
            strict: strictOffset,
            callCount: callCountOffset,
            jitEntry: jitEntryOffset,
            jitOffsets: jitOffsetsOffset,
            jitAttempted: jitAttemptedOffset,
            jitUsesCalleeSavedFP: jitUsesCalleeSavedFPOffset,
            jitTier2Entry: jitTier2EntryOffset,
            tier2DeoptCount: tier2DeoptCountOffset,
            instanceSize: size
        )
    }
}

/// Executes one bytecode instruction at `(frame, pc)` with full error recovery.
/// Writes the next frame and instruction pointer to `outFrame`/`outPC` and returns `true`
/// if execution continues in bytecode, or `false` if the entry frame returned or failed
/// (with any unhandled error stored in `ExecutionState.failure`).
typealias JSJITPerformOneFn =
    @convention(c) (
        _ state: UnsafeMutableRawPointer,
        _ frame: UnsafeMutableRawPointer,
        _ pc: UnsafePointer<Int32>,
        _ outFrame: UnsafeMutablePointer<UnsafeMutableRawPointer?>,
        _ outPC: UnsafeMutablePointer<UnsafePointer<Int32>?>
    ) -> Bool

/// Charges `steps` against the execution budget and handles step exhaustion, stack checks,
/// interruption requests, and cycle collection. Returns `true` to continue executing.
typealias JSJITChargeStepsFn =
    @convention(c) (
        _ state: UnsafeMutableRawPointer,
        _ frame: UnsafeMutableRawPointer,
        _ pc: UnsafePointer<Int32>,
        _ steps: Int,
        _ outFrame: UnsafeMutablePointer<UnsafeMutableRawPointer?>,
        _ outPC: UnsafeMutablePointer<UnsafePointer<Int32>?>
    ) -> Bool

/// ARC-safe object/non-plain value copy (`*dst = *src`) matching `runCopy`/`runCopyObject`/
/// `runCopyOverObject`, preserving byte 15 of `dst` (safe for `JSScope.Binding.valueStorage`).
typealias JSJITCopyValueFn =
    @convention(c) (
        _ dst: UnsafeMutableRawPointer,
        _ src: UnsafeRawPointer
    ) -> Void

/// Direct loop-budget poll helper called when `remaining & 63 < steps`.
/// Returns `true` to jump directly to the loop target, or `false` on error/interruption with
/// `outFrame`/`outPC` populated (`non-nil` if caught by a JS handler, `nil` if uncaught).
typealias JSJITChargeLoopFn =
    @convention(c) (
        _ state: UnsafeMutableRawPointer,
        _ frame: UnsafeMutableRawPointer,
        _ pc: UnsafePointer<Int32>,
        _ steps: Int,
        _ outFrame: UnsafeMutablePointer<UnsafeMutableRawPointer?>,
        _ outPC: UnsafeMutablePointer<UnsafePointer<Int32>?>
    ) -> Bool

/// Direct built-in call helper invoking `callDirectly` for `call`/`callMethod`/`callNamed`.
/// Returns `true` if the direct built-in succeeded in-place, or `false` to fall back to `performOne`.
typealias JSJITCallDirectFn =
    @convention(c) (
        _ state: UnsafeMutableRawPointer,
        _ pc: UnsafePointer<Int32>,
        _ registers: UnsafeMutableRawPointer
    ) -> Bool

/// Ends a non-plain register value in-place (setting it to `undefined`) without leaving JIT.
typealias JSJITClearValueFn =
    @convention(c) (
        _ target: UnsafeMutableRawPointer
    ) -> Void

/// Ends all non-plain registers in `regs ..< regs + count` except `skip` (setting them to
/// `undefined`). `result` is cleared separately via `clearValue` when non-plain.
typealias JSJITClearFrameRegistersFn =
    @convention(c) (
        _ regs: UnsafeMutableRawPointer,
        _ count: Int,
        _ skip: UnsafeRawPointer
    ) -> Void

/// Non-throwing in-place helper taking `(state, frame, pc)`.
typealias JSJITVoidPCFn =
    @convention(c) (
        _ state: UnsafeMutableRawPointer,
        _ frame: UnsafeMutableRawPointer,
        _ pc: UnsafePointer<Int32>
    ) -> Void

/// Non-throwing in-place helper taking `(state, frame)`.
typealias JSJITVoidFrameFn =
    @convention(c) (
        _ state: UnsafeMutableRawPointer,
        _ frame: UnsafeMutableRawPointer
    ) -> Void

/// Throwing in-place helper taking `(state, frame, pc, outFrame, outPC)`.
/// Returns `true` if the instruction completed in-frame with no exception, or `false` on error
/// with `outFrame`/`outPC` populated (`non-nil` if caught by a JS handler, `nil` if uncaught).
typealias JSJITTryPCFn =
    @convention(c) (
        _ state: UnsafeMutableRawPointer,
        _ frame: UnsafeMutableRawPointer,
        _ pc: UnsafePointer<Int32>,
        _ outFrame: UnsafeMutablePointer<UnsafeMutableRawPointer?>,
        _ outPC: UnsafeMutablePointer<UnsafePointer<Int32>?>
    ) -> Bool

/// Reads the UTF-16 length of a `JSValue.string` in-place, or returns `-1` if not a string.
typealias JSJITStringLengthFn =
    @convention(c) (
        _ src: UnsafeRawPointer
    ) -> Int

/// Reads an own data element from an unmapped `arguments` object at `index` into `dst`.
/// Returns `true` if handled in-place, or `false` to fall back to `performOne`.
typealias JSJITGetArgumentsElementFn =
    @convention(c) (
        _ obj: UnsafeRawPointer,
        _ index: Double,
        _ dst: UnsafeMutableRawPointer
    ) -> Bool

/// In-place `forInNext` helper. Returns `1` to continue to next instruction, `0` to jump to the
/// loop exit target, or `-1` on exception (with `outFrame`/`outPC` populated).
typealias JSJITForInNextFn =
    @convention(c) (
        _ state: UnsafeMutableRawPointer,
        _ frame: UnsafeMutableRawPointer,
        _ pc: UnsafePointer<Int32>,
        _ outFrame: UnsafeMutablePointer<UnsafeMutableRawPointer?>,
        _ outPC: UnsafeMutablePointer<UnsafePointer<Int32>?>
    ) -> Int8

/// In-place slow `getNamed` helper supporting polymorphic data/absent caches, direct getters, and
/// JIT-to-JIT script getter frames without leaving the JIT trampoline.
typealias JSJITGetNamedSlowFn =
    @convention(c) (
        _ state: UnsafeMutableRawPointer,
        _ frame: UnsafeMutableRawPointer,
        _ pc: UnsafePointer<Int32>,
        _ outFrame: UnsafeMutablePointer<UnsafeMutableRawPointer?>,
        _ outPC: UnsafeMutablePointer<UnsafePointer<Int32>?>
    ) -> Bool

/// In-place slow call helper for `.call`, `.callMethod`, `.callNamed`, `.applyElements`, and
/// `.callWithSpread`. Returns `false` on uncaught error (`outFrame == nil`), or `true` with
/// `(outFrame, outPC)` set to either `(frame, pc + step)` (completed in-place), a newly pushed
/// callee frame (which the caller may jump into directly if `jitEntry != nil`), or a catch handler.
typealias JSJITCallSlowFn =
    @convention(c) (
        _ state: UnsafeMutableRawPointer,
        _ frame: UnsafeMutableRawPointer,
        _ pc: UnsafePointer<Int32>,
        _ outFrame: UnsafeMutablePointer<UnsafeMutableRawPointer?>,
        _ outPC: UnsafeMutablePointer<UnsafePointer<Int32>?>
    ) -> Bool

/// Tier-up helper: bumps `code.callCount` and compiles `code` once `callCount >= jitThreshold`.
/// Returns the compiled ARM64 entry pointer, or `nil` if cold or compilation failed.
typealias JSJITCompileIfHotFn =
    @convention(c) (
        _ state: UnsafeMutableRawPointer,
        _ code: UnsafeMutableRawPointer
    ) -> UnsafeRawPointer?

/// Speculative Tier-2 deoptimization exit trampoline.
///
/// Reconstructs live bytecode virtual registers for the root frame and every nested inlined callee
/// frame from `saveArea` using `frame.code.jitTier2DeoptTable[deoptPointIndex]`, pushes the inlined
/// frames onto `ExecutionState.frameStack`, increments `tier2DeoptCount` and
/// `jitTelemetry.tier2DeoptimizedFunctions`, clears `jitTier2Entry`, and populates `(outFrame, outPC)`
/// so execution resumes cleanly in the interpreter.
typealias JSJITDeoptExitFn =
    @convention(c) (
        _ state: UnsafeMutableRawPointer,
        _ frame: UnsafeMutableRawPointer,
        _ deoptPointIndex: UInt32,
        _ saveArea: UnsafeRawPointer,
        _ outFrame: UnsafeMutablePointer<UnsafeMutableRawPointer?>,
        _ outPC: UnsafeMutablePointer<UnsafePointer<Int32>?>
    ) -> Bool

/// Entry signature of baseline-compiled ARM64 functions.
///
/// Jumps straight to `targetAddr` (either function entry or a mid-function bytecode boundary for
/// resume / OSR) after saving callee-saved registers and loading the pinned JIT frame registers.
/// Returns `true` if bytecode execution should continue at `(outFrame, outPC)`, or `false` if
/// the entry frame returned or terminated with an unhandled error in `ExecutionState.failure`.
typealias JSJITTrampoline =
    @convention(c) (
        _ state: UnsafeMutableRawPointer,
        _ frame: UnsafeMutableRawPointer,
        _ targetAddr: UnsafeRawPointer,
        _ outFrame: UnsafeMutablePointer<UnsafeMutableRawPointer?>,
        _ outPC: UnsafeMutablePointer<UnsafePointer<Int32>?>,
        _ runtime: UnsafeRawPointer
    ) -> Bool

/// C-ABI table of runtime helper callbacks exposed to compiled ARM64 code.
struct JSJITRuntime: Sendable {
    var performOne: JSJITPerformOneFn
    var chargeSteps: JSJITChargeStepsFn
    var compileIfHot: JSJITCompileIfHotFn
    var copyValueSlow: JSJITCopyValueFn
    var chargeLoop: JSJITChargeLoopFn
    var callDirect: JSJITCallDirectFn
    var clearValue: JSJITClearValueFn
    var clearFrameRegisters: JSJITClearFrameRegistersFn
    var newObject: JSJITVoidPCFn
    var newArray: JSJITVoidPCFn
    var newObjectFromPlan: JSJITVoidPCFn
    var newFunction: JSJITVoidPCFn
    var pushScope: JSJITVoidPCFn
    var popScope: JSJITVoidFrameFn
    var copyScope: JSJITVoidFrameFn
    var leaveScopes: JSJITVoidFrameFn
    var templateObject: JSJITVoidPCFn
    var appendSubstitution: JSJITTryPCFn
    var getIterator: JSJITTryPCFn
    var iteratorClose: JSJITTryPCFn
    var stringLength: JSJITStringLengthFn
    var getArgumentsElement: JSJITGetArgumentsElementFn
    var appendSpread: JSJITTryPCFn
    var appendElements: JSJITVoidPCFn
    var forInStart: JSJITTryPCFn
    var forInNext: JSJITForInNextFn
    var getNamedSlow: JSJITGetNamedSlowFn
    var callSlow: JSJITCallSlowFn
    /// Speculative Tier-2 deoptimization exit trampoline.
    var deoptExit: JSJITDeoptExitFn
    // MARK: Tier-2 Optimizing JIT Helpers
    var tier2FmodF64: @convention(c) (Double, Double) -> Double
    var tier2PowF64: @convention(c) (Double, Double) -> Double
    var tier2CheckTypedArray: @convention(c) (UnsafeRawPointer, UInt8) -> Bool
    var tier2TypedArrayLength: @convention(c) (UnsafeRawPointer) -> Int32
    var tier2TypedArrayStorage: @convention(c) (UnsafeRawPointer) -> UnsafeMutableRawPointer?
    var tier2Float16Decode: @convention(c) (UInt16) -> Double
    var tier2Float16Encode: @convention(c) (Double) -> UInt16
    var tier2LoadCharCode: @convention(c) (UnsafeRawPointer, Int32) -> Int32
    var tier2StringNarrowPtr: @convention(c) (UnsafeRawPointer) -> UnsafePointer<UInt8>?
    var tier2CharFromCode: @convention(c) (Int32, UnsafeMutableRawPointer) -> Void
    var tier2CheckArrayIteratorIntact: @convention(c) (UnsafeMutableRawPointer) -> Bool
    var tier2CheckPristineArrayIter: @convention(c) (UnsafeMutableRawPointer, UnsafeRawPointer) -> Bool
    var tier2StoreObjectSlot:
        @convention(c) (UnsafeRawPointer, UnsafeMutableRawPointer, UnsafeRawPointer) -> Void
    var tier2StrictEqual: @convention(c) (UnsafeRawPointer, UnsafeRawPointer) -> Bool
    var tier2ToBool: @convention(c) (UnsafeRawPointer) -> Bool
    var tier2GenericBinary:
        @convention(c) (
            UnsafeMutableRawPointer, UnsafeMutableRawPointer, UInt64,
            UnsafeRawPointer, UnsafeRawPointer, UnsafeMutableRawPointer,
            UnsafeMutablePointer<UnsafeMutableRawPointer?>, UnsafeMutablePointer<UnsafePointer<Int32>?>
        ) -> Bool
    var tier2GenericUnary:
        @convention(c) (
            UnsafeMutableRawPointer, UnsafeMutableRawPointer, UInt64,
            UnsafeRawPointer, UnsafeMutableRawPointer,
            UnsafeMutablePointer<UnsafeMutableRawPointer?>, UnsafeMutablePointer<UnsafePointer<Int32>?>
        ) -> Bool
    var tier2GenericCmp:
        @convention(c) (
            UnsafeMutableRawPointer, UnsafeMutableRawPointer, UInt64,
            UnsafeRawPointer, UnsafeRawPointer, UnsafeMutablePointer<UInt8>,
            UnsafeMutablePointer<UnsafeMutableRawPointer?>, UnsafeMutablePointer<UnsafePointer<Int32>?>
        ) -> Bool
    var tier2CallGeneric:
        @convention(c) (
            UnsafeMutableRawPointer, UnsafeMutableRawPointer, UnsafeRawPointer,
            UnsafeMutablePointer<UnsafeMutableRawPointer?>, UnsafeMutablePointer<UnsafePointer<Int32>?>
        ) -> Bool
    var tier2MaterializeCaller:
        @convention(c) (UnsafeMutableRawPointer, UInt32, UnsafeRawPointer, Int32) -> Void
    var tier2ChargeLoop:
        @convention(c) (
            UnsafeMutableRawPointer, UnsafeMutableRawPointer, UnsafePointer<Int32>, Int,
            UnsafeMutablePointer<UnsafeMutableRawPointer?>, UnsafeMutablePointer<UnsafePointer<Int32>?>
        ) -> Bool
    var tier2SinF64: @convention(c) (Double) -> Double
    var tier2CosF64: @convention(c) (Double) -> Double
    var tier2LogF64: @convention(c) (Double) -> Double
    var tier2Log2F64: @convention(c) (Double) -> Double
    var tier2ExpF64: @convention(c) (Double) -> Double
    var tier2CbrtF64: @convention(c) (Double) -> Double
    var tier2RoundF64: @convention(c) (Double) -> Double
    var tier2HypotF64: @convention(c) (Double, Double) -> Double
    var tier2LoadSuperBase: @convention(c) (UnsafeMutableRawPointer, UnsafeMutableRawPointer) -> Bool
    var tier2ChargeStepsFast: @convention(c) (UnsafeMutableRawPointer, Int) -> Bool
    var tier2ArrayPush1: @convention(c) (UnsafeMutableRawPointer, UnsafeRawPointer, UnsafeRawPointer) -> Int64
    var tier2ArrayPop:
        @convention(c) (UnsafeMutableRawPointer, UnsafeRawPointer, UnsafeMutableRawPointer) -> Bool
    var tier2CheckBoundFunction: @convention(c) (UnsafeRawPointer, UnsafeRawPointer, Int32) -> Bool
    var tier2LoadBoundTarget: @convention(c) (UnsafeRawPointer, UnsafeMutableRawPointer) -> Void
    var tier2LoadBoundThis: @convention(c) (UnsafeRawPointer, UnsafeMutableRawPointer) -> Void
    var tier2LoadBoundArg: @convention(c) (UnsafeRawPointer, Int32, UnsafeMutableRawPointer) -> Void
    var tier2LoadTemplateObject:
        @convention(c) (UnsafeMutableRawPointer, UnsafeRawPointer, UnsafeMutableRawPointer) -> Void
    var tier2LoadTemplateRaw:
        @convention(c) (UnsafeMutableRawPointer, UnsafeRawPointer, UnsafeMutableRawPointer) -> Void
    var tier2CheckObjectProtoShape: @convention(c) (UnsafeMutableRawPointer, UInt32) -> Bool
    var tier2AllocEmptyObject: @convention(c) (UnsafeMutableRawPointer, UnsafeMutableRawPointer) -> Void
    var tier2AllocArray:
        @convention(c) (
            UnsafeMutableRawPointer, UnsafeRawPointer?, Int32, UnsafeMutableRawPointer
        ) -> Void
    var tier2GetElemString:
        @convention(c) (
            UnsafeMutableRawPointer, UnsafeRawPointer, UnsafeRawPointer, UnsafeMutableRawPointer
        ) -> Bool
    var tier2SetElemString:
        @convention(c) (
            UnsafeMutableRawPointer, UnsafeRawPointer, UnsafeRawPointer, UnsafeRawPointer
        ) -> Bool
    var tier2AllocObjectFromPlan:
        @convention(c) (
            UnsafeMutableRawPointer, UnsafeMutableRawPointer, UnsafeRawPointer, Int32,
            UnsafeMutableRawPointer
        ) -> Void
    var tier2AppendSubInt32:
        @convention(c) (UnsafeRawPointer, Int32, UnsafeRawPointer, UnsafeMutableRawPointer) -> Void
    var tier2AppendSubstitution:
        @convention(c) (
            UnsafeMutableRawPointer, UnsafeMutableRawPointer, UInt64,
            UnsafeRawPointer, UnsafeRawPointer, UnsafeMutableRawPointer,
            UnsafeMutablePointer<UnsafeMutableRawPointer?>, UnsafeMutablePointer<UnsafePointer<Int32>?>
        ) -> Bool
    var tier2CheckConstructTarget:
        @convention(c) (UnsafeRawPointer, UnsafeRawPointer, UnsafeRawPointer?) -> Bool
    var tier2LoadCtorPrototype: @convention(c) (UnsafeRawPointer, UnsafeMutableRawPointer) -> Bool
    var tier2AllocConstructed:
        @convention(c) (
            UnsafeMutableRawPointer, UnsafeRawPointer, UnsafeRawPointer, UnsafeMutableRawPointer
        ) -> Void
    var tier2AddOwnSlotFromCache:
        @convention(c) (
            UnsafeMutableRawPointer, UnsafeRawPointer, UnsafeRawPointer,
            UnsafeMutableRawPointer, UnsafeRawPointer, UInt64
        ) -> Bool
    var tier2InitClassField:
        @convention(c) (UnsafeMutableRawPointer, UnsafeRawPointer, UnsafeRawPointer, UInt64) -> Bool
    var tier2InstanceOf: @convention(c) (UnsafeMutableRawPointer, UnsafeRawPointer, UnsafeRawPointer) -> Int8
    var tier2ProtoInstanceOf:
        @convention(c) (UnsafeMutableRawPointer, UnsafeRawPointer, UnsafeRawPointer) -> Int8
    var tier2ResolveLazyFunctionCode: @convention(c) (UnsafeMutableRawPointer, UnsafeRawPointer) -> Bool
    var tier2MathMinMaxArray: @convention(c) (UInt8, UnsafeRawPointer, UnsafeMutablePointer<Double>) -> Bool
    var tier2AppendSpreadDense:
        @convention(c) (UnsafeMutableRawPointer, UnsafeRawPointer, UnsafeRawPointer) -> Bool
    var tier2GetPrivate:
        @convention(c) (
            UnsafeMutableRawPointer, UnsafeRawPointer, UnsafeMutableRawPointer,
            UnsafeRawPointer, UnsafeMutableRawPointer
        ) -> Bool
    var tier2SetPrivate:
        @convention(c) (
            UnsafeMutableRawPointer, UnsafeRawPointer, UnsafeMutableRawPointer,
            UnsafeRawPointer, UnsafeRawPointer
        ) -> Bool
    var tier2HasPrivate:
        @convention(c) (
            UnsafeMutableRawPointer, UnsafeRawPointer, UnsafeMutableRawPointer,
            UnsafeRawPointer
        ) -> Int8
    var tier2LoadNamedDynamic:
        @convention(c) (
            UnsafeMutableRawPointer, UnsafeRawPointer, UnsafeMutableRawPointer,
            UnsafeRawPointer, UnsafeMutableRawPointer
        ) -> Bool
    var tier2ConstructFallback: JSJITPerformOneFn
    var tier2CopyScope: @convention(c) (UnsafeMutableRawPointer, UnsafeMutableRawPointer) -> Void
    var tier2NewFunction:
        @convention(c) (
            UnsafeMutableRawPointer, UnsafeMutableRawPointer, Int32, UnsafeMutableRawPointer
        ) -> Void
    var tier2CheckStringProtoDirect: @convention(c) (UnsafeMutableRawPointer, UInt32, Int32, UInt64) -> Bool
    var tier2SpreadObject:
        @convention(c) (UnsafeMutableRawPointer, UnsafeRawPointer, UnsafeRawPointer) -> Bool
    var tier2DefineOwnData:
        @convention(c) (
            UnsafeMutableRawPointer, UnsafeRawPointer, UnsafeRawPointer, UnsafeRawPointer
        ) -> Bool
    var tier2RestObject:
        @convention(c) (
            UnsafeMutableRawPointer, UnsafeRawPointer, UnsafeRawPointer?, Int32,
            UnsafeMutableRawPointer
        ) -> Bool
    var tier2RetryNativeDirect:
        @convention(c) (
            UnsafeMutableRawPointer, UInt64, UnsafeRawPointer, Int, UnsafeMutableRawPointer
        ) -> Bool
    var tier2StoreNamedDynamic:
        @convention(c) (
            UnsafeMutableRawPointer, UnsafeRawPointer, UnsafeMutableRawPointer,
            UnsafeRawPointer, UnsafeRawPointer
        ) -> Bool
    var tier2ObjectPlainKeyCount: @convention(c) (UnsafeRawPointer) -> Int32
    var tier2AllocSpreadObject:
        @convention(c) (
            UnsafeMutableRawPointer, UnsafeRawPointer, UnsafeRawPointer, UnsafeRawPointer,
            UnsafeRawPointer, Int32, UnsafeMutableRawPointer, UnsafeMutableRawPointer
        ) -> Bool

    static let shared = JSJITRuntime(
        performOne: jsJITPerformOne,
        chargeSteps: jsJITChargeSteps,
        compileIfHot: jsJITCompileIfHot,
        copyValueSlow: jsJITCopyValueSlow,
        chargeLoop: jsJITChargeLoop,
        callDirect: jsJITCallDirect,
        clearValue: jsJITClearValue,
        clearFrameRegisters: jsJITClearFrameRegisters,
        newObject: jsJITNewObject,
        newArray: jsJITNewArray,
        newObjectFromPlan: jsJITNewObjectFromPlan,
        newFunction: jsJITNewFunction,
        pushScope: jsJITPushScope,
        popScope: jsJITPopScope,
        copyScope: jsJITCopyScope,
        leaveScopes: jsJITLeaveScopes,
        templateObject: jsJITTemplateObject,
        appendSubstitution: jsJITAppendSubstitution,
        getIterator: jsJITGetIterator,
        iteratorClose: jsJITIteratorClose,
        stringLength: jsJITStringLength,
        getArgumentsElement: jsJITGetArgumentsElement,
        appendSpread: jsJITAppendSpread,
        appendElements: jsJITAppendElements,
        forInStart: jsJITForInStart,
        forInNext: jsJITForInNext,
        getNamedSlow: jsJITGetNamedSlow,
        callSlow: jsJITCallSlow,
        deoptExit: jsJITDeoptExit,
        tier2FmodF64: jsJITTier2FmodF64,
        tier2PowF64: jsJITTier2PowF64,
        tier2CheckTypedArray: jsJITTier2CheckTypedArray,
        tier2TypedArrayLength: jsJITTier2TypedArrayLength,
        tier2TypedArrayStorage: jsJITTier2TypedArrayStorage,
        tier2Float16Decode: jsJITTier2Float16Decode,
        tier2Float16Encode: jsJITTier2Float16Encode,
        tier2LoadCharCode: jsJITTier2LoadCharCode,
        tier2StringNarrowPtr: jsJITTier2StringNarrowPtr,
        tier2CharFromCode: jsJITTier2CharFromCode,
        tier2CheckArrayIteratorIntact: jsJITTier2CheckArrayIteratorIntact,
        tier2CheckPristineArrayIter: jsJITTier2CheckPristineArrayIter,
        tier2StoreObjectSlot: jsJITTier2StoreObjectSlot,
        tier2StrictEqual: jsJITTier2StrictEqual,
        tier2ToBool: jsJITTier2ToBool,
        tier2GenericBinary: jsJITTier2GenericBinary,
        tier2GenericUnary: jsJITTier2GenericUnary,
        tier2GenericCmp: jsJITTier2GenericCmp,
        tier2CallGeneric: jsJITTier2CallGeneric,
        tier2MaterializeCaller: jsJITMaterializeCallerFrame,
        tier2ChargeLoop: jsJITTier2ChargeLoop,
        tier2SinF64: jsJITTier2SinF64,
        tier2CosF64: jsJITTier2CosF64,
        tier2LogF64: jsJITTier2LogF64,
        tier2Log2F64: jsJITTier2Log2F64,
        tier2ExpF64: jsJITTier2ExpF64,
        tier2CbrtF64: jsJITTier2CbrtF64,
        tier2RoundF64: jsJITTier2RoundF64,
        tier2HypotF64: jsJITTier2HypotF64,
        tier2LoadSuperBase: jsJITTier2LoadSuperBase,
        tier2ChargeStepsFast: jsJITTier2ChargeStepsFast,
        tier2ArrayPush1: jsJITTier2ArrayPush1,
        tier2ArrayPop: jsJITTier2ArrayPop,
        tier2CheckBoundFunction: jsJITTier2CheckBoundFunction,
        tier2LoadBoundTarget: jsJITTier2LoadBoundTarget,
        tier2LoadBoundThis: jsJITTier2LoadBoundThis,
        tier2LoadBoundArg: jsJITTier2LoadBoundArg,
        tier2LoadTemplateObject: jsJITTier2LoadTemplateObject,
        tier2LoadTemplateRaw: jsJITTier2LoadTemplateRaw,
        tier2CheckObjectProtoShape: jsJITTier2CheckObjectProtoShape,
        tier2AllocEmptyObject: jsJITTier2AllocEmptyObject,
        tier2AllocArray: jsJITTier2AllocArray,
        tier2GetElemString: jsJITTier2GetElemString,
        tier2SetElemString: jsJITTier2SetElemString,
        tier2AllocObjectFromPlan: jsJITTier2AllocObjectFromPlan,
        tier2AppendSubInt32: jsJITTier2AppendSubInt32,
        tier2AppendSubstitution: jsJITTier2AppendSubstitution,
        tier2CheckConstructTarget: jsJITTier2CheckConstructTarget,
        tier2LoadCtorPrototype: jsJITTier2LoadCtorPrototype,
        tier2AllocConstructed: jsJITTier2AllocConstructed,
        tier2AddOwnSlotFromCache: jsJITTier2AddOwnSlotFromCache,
        tier2InitClassField: jsJITTier2InitClassField,
        tier2InstanceOf: jsJITTier2InstanceOf,
        tier2ProtoInstanceOf: jsJITTier2ProtoInstanceOf,
        tier2ResolveLazyFunctionCode: jsJITTier2ResolveLazyFunctionCode,
        tier2MathMinMaxArray: jsJITTier2MathMinMaxArray,
        tier2AppendSpreadDense: jsJITTier2AppendSpreadDense,
        tier2GetPrivate: jsJITTier2GetPrivate,
        tier2SetPrivate: jsJITTier2SetPrivate,
        tier2HasPrivate: jsJITTier2HasPrivate,
        tier2LoadNamedDynamic: jsJITTier2LoadNamedDynamic,
        tier2ConstructFallback: jsJITTier2ConstructFallback,
        tier2CopyScope: jsJITTier2CopyScope,
        tier2NewFunction: jsJITTier2NewFunction,
        tier2CheckStringProtoDirect: jsJITTier2CheckStringProtoDirect,
        tier2SpreadObject: jsJITTier2SpreadObject,
        tier2DefineOwnData: jsJITTier2DefineOwnData,
        tier2RestObject: jsJITTier2RestObject,
        tier2RetryNativeDirect: jsJITTier2RetryNativeDirect,
        tier2StoreNamedDynamic: jsJITTier2StoreNamedDynamic,
        tier2ObjectPlainKeyCount: jsJITTier2ObjectPlainKeyCount,
        tier2AllocSpreadObject: jsJITTier2AllocSpreadObject
    )

    /// Stable heap-allocated pointer to `JSJITRuntime.shared` passed in `x5`/`x28` to compiled code.
    nonisolated(unsafe) static let sharedPointer: UnsafeRawPointer = {
        let pointer = UnsafeMutablePointer<JSJITRuntime>.allocate(capacity: 1)
        pointer.initialize(to: shared)
        return UnsafeRawPointer(pointer)
    }()
}

@inline(__always)
private func recordJITSlowCall(
    _ state: UnsafeMutablePointer<JSInterpreter.ExecutionState>,
    _ frame: JSFramePointer,
    _ interpreter: Unmanaged<JSInterpreter>
) {
    let threshold = state.pointee.jitThreshold
    guard threshold != 1 && threshold != .max else { return }
    let deoptimized = frame.pointee.code._withUnsafeGuaranteedRef { code -> Bool in
        let slow = code.jitSlowCalls &+ 1
        code.jitSlowCalls = slow
        let fast = code.jitFastTicks
        if code.jitEntry != nil,
            (fast <= 2 && slow >= 32) || (slow >= 128 && slow > (fast &+ 1) &* 4)
        {
            code.jitEntry = nil
            code.callCount = UInt32.max
            return true
        }
        return false
    }
    if deoptimized {
        interpreter._withUnsafeGuaranteedRef { vm in
            vm.jitTelemetry.deoptimizedFunctions &+= 1
            // In `.tier2` mode, functions that Tier-1 deopts due to missing baseline fast paths
            // (such as TypedArray element accesses) already accumulated exact Tier-2 feedback during
            // those fallback calls; immediately promote them to Tier-2 when eligible.
            if state.pointee.tier2Threshold != .max {
                let baseTier2 = state.pointee.tier2Threshold
                frame.pointee.code._withUnsafeGuaranteedRef { code in
                    if code.jitTier2Entry == nil,
                        let fb = code.tier2Feedback,
                        !fb.tier2Disabled,
                        Tier2Codegen.staticProfileInfo(code).loopCount == 1
                    {
                        let effectiveTier2 = JSInterpreter.tier2Threshold(
                            base: baseTier2,
                            wordCount: code.wordCount
                        )
                        let tickThreshold = max(UInt32(1), effectiveTier2 >> 6)
                        if fb.hasTypedArrayObservation || fb.hasMathIntrinsicObservation
                            || code.jitFastTicks >= tickThreshold
                        {
                            _ = vm.compileForTier2JIT(code)
                        }
                    }
                }
            }
        }
    }
}

/// Returns whether `codeRef` should still record Tier-2 warmup feedback on Tier-1 slow paths.
/// Once a function is Tier-2 compiled, disabled, over its deopt limit, or already sampled by
/// `profileTier2Burst`, slow-path feedback recording is skipped to avoid steady-state overhead.
@inline(__always)
private func shouldRecordTier2Feedback(_ codeRef: Unmanaged<JSBytecode>) -> Bool {
    codeRef._withUnsafeGuaranteedRef { code in
        code.tier2DeoptCount < JSInterpreter.tier2MaxDeoptCount
            && code.jitTier2Entry == nil
            && !code.entry.isAsync
            && !code.entry.isGenerator
            && !code.entry.isAsyncGenerator
            && code.tier2Feedback?.tier2Disabled != true
            && (code.tier2Feedback?.profileSamples ?? 0) == 0
    }
}

private func jsJITPerformOne(
    _ rawState: UnsafeMutableRawPointer,
    _ rawFrame: UnsafeMutableRawPointer,
    _ pc: UnsafePointer<Int32>,
    _ outFrame: UnsafeMutablePointer<UnsafeMutableRawPointer?>,
    _ outPC: UnsafeMutablePointer<UnsafePointer<Int32>?>
) -> Bool {
    let state = rawState.assumingMemoryBound(to: JSInterpreter.ExecutionState.self)
    let frame = rawFrame.assumingMemoryBound(to: JSFrame.self)
    let interpreter = state.pointee.interpreter.unsafelyUnwrapped
    interpreter._withUnsafeGuaranteedRef { $0.jitTelemetry.fallbackCalls &+= 1 }

    let registers = UnsafeMutableRawPointer(frame.pointee.registers)
    let opcode = unsafeBitCast(UInt8(truncatingIfNeeded: pc.pointee), to: JSOpcode.self)
    if state.pointee.tier2Threshold != .max,
        jsJITOpcodeRecordsTier2Feedback(opcode),
        shouldRecordTier2Feedback(frame.pointee.code)
    {
        let eligible = frame.pointee.code._withUnsafeGuaranteedRef { code -> Bool in
            if code.tier2Feedback != nil { return true }
            let info = Tier2Codegen.staticProfileInfo(code)
            if !info.eligible {
                code.tier2DeoptCount = JSInterpreter.tier2MaxDeoptCount
                return false
            }
            let fb = code.ensureTier2Feedback()
            fb.cachedMayBeEligible = true
            fb.cachedLoopCount = info.loopCount
            return true
        }
        if eligible {
            jsJITRecordInstructionFeedback(frame: frame, pc: pc)
        }
    }

    // In-frame shared fast paths (matching `Execute.swift`'s specialized handlers without leaving
    // the JIT frame or entering the 130-case `perform` switch). These do not count as slow deopt
    // fallbacks unless they miss into a general or frame-switching path.
    switch opcode {
    case .jumpIfStrictlyEqual, .jumpIfStrictlyNotEqual, .jumpIfStrictlyEqualNumber,
        .jumpIfStrictlyNotEqualNumber:
        let hasConstant = opcode == .jumpIfStrictlyEqualNumber || opcode == .jumpIfStrictlyNotEqualNumber
        let left = pc.register(1, registers)
        let right: UnsafePointer<JSValue> =
            hasConstant
            ? frame.pointee.code._withUnsafeGuaranteedRef {
                pc.constant(2, UnsafeRawPointer($0.constants))
            }
            : UnsafePointer(pc.register(2, registers))
        let isEqual: Bool
        if left.words.pointee.isInlineString || right.words.pointee.isInlineString {
            isEqual = left.words.pointee.isSame(as: right.words.pointee)
        } else {
            isEqual = JSInterpreter.isStrictlyEqual(left.pointee, right.pointee)
        }
        let jumps = isEqual == (opcode == .jumpIfStrictlyEqual || opcode == .jumpIfStrictlyEqualNumber)
        outFrame.pointee = rawFrame
        outPC.pointee = pc + (jumps ? Int(pc[3]) : 4)
        return true

    case .newObject:
        interpreter._withUnsafeGuaranteedRef { $0.newObjectFast(frame, pc) }
        outFrame.pointee = rawFrame
        outPC.pointee = pc + 3
        return true

    case .newArray:
        interpreter._withUnsafeGuaranteedRef { $0.newArrayFast(frame, pc) }
        outFrame.pointee = rawFrame
        outPC.pointee = pc + 4
        return true

    case .newObjectFromPlan:
        interpreter._withUnsafeGuaranteedRef { $0.newObjectFromPlanFast(frame, pc) }
        outFrame.pointee = rawFrame
        outPC.pointee = pc + 5
        return true

    case .newFunction:
        recordJITSlowCall(state, frame, interpreter)
        interpreter._withUnsafeGuaranteedRef { $0.newPooledFunction(frame, pc) }
        outFrame.pointee = rawFrame
        outPC.pointee = pc + 3
        return true

    case .return:
        let flags = frame.pointee.flags.rawValue
        if frame.pointee.scopeDepth == 0,
            flags <= JSFrame.Flags.isEntry.rawValue || flags == JSFrame.Flags.isGetter.rawValue
                || flags == JSFrame.Flags.isSetter.rawValue
        {
            recordJITSlowCall(state, frame, interpreter)
            let result = frame.pointee.result
            var reg = frame.pointee.registers
            let end = reg + frame.pointee.code._withUnsafeGuaranteedRef { $0.registerCount }
            let step = Int(frame.pointee.callerStep)
            if flags == JSFrame.Flags.isSetter.rawValue {
                pc.register(1, registers).end()
                (reg + JSBytecode.functionRegister).end()
                (reg + JSBytecode.thisRegister).end()
            } else {
                result.end()
                result.words.pointee = pc.register(1, registers).words.pointee
                pc.register(1, registers).setUndefined()
                if flags == JSFrame.Flags.isGetter.rawValue {
                    (reg + JSBytecode.functionRegister).end()
                    (reg + JSBytecode.thisRegister).end()
                } else if flags != 0 {
                    (reg + JSBytecode.thisRegister).end()
                }
            }
            while reg < end {
                if !reg.isPlain { reg.end() }
                reg += 1
            }
            let caller = frame.pointee.caller
            state.pointee.frameStack.top = frame.pointee.callerTop.unsafelyUnwrapped
            state.pointee.callDepth = state.pointee.callDepth &- 1
            state.pointee.strict = frame.pointee.callerIsStrict
            state.pointee.frame = caller
            state.pointee.frameStack.leave(frame)
            guard flags != JSFrame.Flags.isEntry.rawValue, let caller else {
                outFrame.pointee = nil
                outPC.pointee = nil
                return false
            }
            outFrame.pointee = UnsafeMutableRawPointer(caller)
            outPC.pointee = caller.pointee.instruction.unsafelyUnwrapped + step
            return true
        }

    default:
        break
    }

    var target: JSFramePointer?
    var nextPC = pc
    do {
        switch opcode {
        case .callNamed:
            let window = pc.register(2, registers)
            let receiver = window + 1
            if receiver.isObject {
                let cache = frame.pointee.code._withUnsafeGuaranteedRef {
                    pc.readCache(5, UnsafeMutableRawPointer($0.readCaches.start))
                }
                if let source = JSReadCache.findData(cache, of: receiver.knownObject), source.isObject {
                    if !window.isObject
                        || window.words.pointee.payload.bitPattern
                            != source.words.pointee.payload.bitPattern
                    {
                        _ = source.knownObject.retain()
                        if window.isObject {
                            let old = window.knownObject
                            window.words.pointee = source.words.pointee
                            releaseOrRecycle(old)
                        } else {
                            if !window.isPlain { window.clear() }
                            window.words.pointee = source.words.pointee
                        }
                    }
                    if let direct = window.knownObject._withUnsafeGuaranteedRef({ $0.directBody }),
                        callDirectly(direct, state, pc, registers)
                    {
                        outFrame.pointee = rawFrame
                        outPC.pointee = pc + JSBytecode.callNamedLength
                        return true
                    }
                    recordJITSlowCall(state, frame, interpreter)
                    let entered = try interpreter._withUnsafeGuaranteedRef { try $0.callMethod(frame, pc) }
                    target = entered
                    nextPC = entered.pointee.instruction.unsafelyUnwrapped
                    break
                }
            }
            recordJITSlowCall(state, frame, interpreter)
            let entered = try interpreter._withUnsafeGuaranteedRef { try $0.callNamed(frame, pc) }
            target = entered
            nextPC = entered.pointee.instruction.unsafelyUnwrapped

        case .call, .callMethod:
            let window = pc.register(2, registers)
            if window.isObject,
                let direct = window.knownObject._withUnsafeGuaranteedRef({ $0.directBody }),
                callDirectly(direct, state, pc, registers)
            {
                outFrame.pointee = rawFrame
                outPC.pointee = pc + JSBytecode.callLength
                return true
            }
            recordJITSlowCall(state, frame, interpreter)
            let entered = try interpreter._withUnsafeGuaranteedRef { vm in
                opcode == .callMethod ? try vm.callMethod(frame, pc) : try vm.call(frame, pc)
            }
            target = entered
            nextPC = entered.pointee.instruction.unsafelyUnwrapped

        case .getNamed, .getLength:
            let object = pc.register(2, registers)
            if opcode == .getLength, case .string(let text) = object.pointee {
                let dst = pc.register(1, registers)
                if !dst.isPlain { dst.end() }
                dst.setNumber(Double(text.length))
                outFrame.pointee = rawFrame
                outPC.pointee = pc + 5
                return true
            }
            if object.isObject {
                let cache = frame.pointee.code._withUnsafeGuaranteedRef {
                    pc.readCache(4, UnsafeMutableRawPointer($0.readCaches.start))
                }
                if let hit = JSReadCache.findEntry(cache, of: object.knownObject) {
                    switch hit.kind {
                    case .data:
                        let source = hit.holder._withUnsafeGuaranteedRef { $0.cachedStorage(at: hit.slot) }
                        jsJITCopyValueSlow(UnsafeMutableRawPointer(pc.register(1, registers)), source)
                        outFrame.pointee = rawFrame
                        outPC.pointee = pc + 5
                        return true
                    case .absent:
                        let dst = pc.register(1, registers)
                        if !dst.isPlain { dst.end() }
                        dst.setUndefined()
                        outFrame.pointee = rawFrame
                        outPC.pointee = pc + 5
                        return true
                    case .getter:
                        let getter = hit.holder._withUnsafeGuaranteedRef { $0.cachedStorage(at: hit.slot) }
                        if getter.isUndefined {
                            let dst = pc.register(1, registers)
                            if !dst.isPlain { dst.end() }
                            dst.setUndefined()
                            outFrame.pointee = rawFrame
                            outPC.pointee = pc + 5
                            return true
                        }
                        if getter.isObject {
                            if let entered = tryPushFastGetterFrame(
                                getter: getter,
                                receiver: object,
                                result: pc.register(1, registers),
                                caller: frame,
                                pc: pc,
                                state: state
                            ) {
                                recordJITSlowCall(state, frame, interpreter)
                                outFrame.pointee = UnsafeMutableRawPointer(entered)
                                outPC.pointee = entered.pointee.instruction.unsafelyUnwrapped
                                return true
                            }
                            if let direct = getter.knownObject._withUnsafeGuaranteedRef({ $0.directBody }),
                                callGetterDirectly(
                                    direct,
                                    getter.words.pointee,
                                    object.words.pointee,
                                    pc.register(1, registers),
                                    state
                                )
                            {
                                outFrame.pointee = rawFrame
                                outPC.pointee = pc + 5
                                return true
                            }
                        }
                    case .none:
                        break
                    }
                }
            }
            recordJITSlowCall(state, frame, interpreter)
            try interpreter._withUnsafeGuaranteedRef { vm in
                if opcode == .getLength {
                    try vm.getLength(frame, pc)
                } else {
                    try vm.getNamed(frame, pc)
                }
            }
            target = frame
            nextPC = pc + 5

        case .getElement:
            let object = pc.register(2, registers)
            let key = pc.register(3, registers)
            if object.isObject, key.isNumber,
                let source = object.argumentsElement(at: key.number)
            {
                jsJITCopyValueSlow(UnsafeMutableRawPointer(pc.register(1, registers)), source)
                outFrame.pointee = rawFrame
                outPC.pointee = pc + 4
                return true
            }
            recordJITSlowCall(state, frame, interpreter)
            (target, nextPC) = try interpreter._withUnsafeGuaranteedRef { try $0.perform(pc, frame) }

        case .setNamed:
            let object = pc.register(1, registers)
            let source = pc.register(3, registers)
            if object.isObject {
                let cache = frame.pointee.code._withUnsafeGuaranteedRef {
                    pc.writeCache(4, UnsafeMutableRawPointer($0.writeCaches.start))
                }
                if let setter = JSWriteCache.findSetter(cache, of: object.knownObject),
                    let entered = tryPushFastSetterFrame(
                        setter: setter,
                        receiver: object,
                        source: source,
                        caller: frame,
                        pc: pc,
                        state: state
                    )
                {
                    recordJITSlowCall(state, frame, interpreter)
                    outFrame.pointee = UnsafeMutableRawPointer(entered)
                    outPC.pointee = entered.pointee.instruction.unsafelyUnwrapped
                    return true
                }
            }
            recordJITSlowCall(state, frame, interpreter)
            try interpreter._withUnsafeGuaranteedRef { try $0.setNamed(frame, pc) }
            target = frame
            nextPC = pc + 5

        case .appendSpread:
            try interpreter._withUnsafeGuaranteedRef { try $0.appendSpreadFast(frame, pc) }
            target = frame
            nextPC = pc + 3

        case .pushScope:
            recordJITSlowCall(state, frame, interpreter)
            try interpreter._withUnsafeGuaranteedRef { try $0.pushScope(frame, pc) }
            target = frame
            nextPC = pc + 2

        case .popScope:
            recordJITSlowCall(state, frame, interpreter)
            try interpreter._withUnsafeGuaranteedRef { try $0.popScope(frame) }
            target = frame
            nextPC = pc + 1

        case .copyScope:
            recordJITSlowCall(state, frame, interpreter)
            try interpreter._withUnsafeGuaranteedRef { try $0.copyScope(frame) }
            target = frame
            nextPC = pc + 1

        default:
            recordJITSlowCall(state, frame, interpreter)
            (target, nextPC) = try interpreter._withUnsafeGuaranteedRef { try $0.perform(pc, frame) }
        }
    } catch {
        target = interpreter._withUnsafeGuaranteedRef { $0.recover(from: error, frame, pc) }
        if let target { nextPC = target.pointee.instruction.unsafelyUnwrapped }
    }
    guard let target else {
        outFrame.pointee = nil
        outPC.pointee = nil
        return false
    }
    outFrame.pointee = UnsafeMutableRawPointer(target)
    outPC.pointee = nextPC
    return true
}

/// Pushes a fast `.isGetter` frame matching `Execute.swift`'s `runGetNamedOther`, or returns `nil`.
@inline(__always)
private func tryPushFastGetterFrame(
    getter: UnsafeMutablePointer<JSValue>,
    receiver: UnsafeMutablePointer<JSValue>,
    result: UnsafeMutablePointer<JSValue>,
    caller: JSFramePointer,
    pc: UnsafePointer<Int32>,
    state: UnsafeMutablePointer<JSInterpreter.ExecutionState>
) -> JSFramePointer? {
    guard let code = getter.knownObject._withUnsafeGuaranteedRef({ $0.codeToEnter }),
        code._withUnsafeGuaranteedRef({ $0.isPlainGetter })
    else { return nil }
    let depth = state.pointee.callDepth
    let remaining = state.pointee.stepsRemaining
    let steps = code._withUnsafeGuaranteedRef { $0.entrySteps &+ 2 }
    let window = state.pointee.frameStack.top
    let registers = window - JSBytecode.functionRegister
    let end = registers + code._withUnsafeGuaranteedRef { $0.registerCount }
    guard depth < state.pointee.maximumCallDepth, remaining & 63 >= steps,
        state.pointee.frameStack.holdsRegisters(upTo: end),
        let entered = state.pointee.frameStack.openFrame
    else { return nil }
    state.pointee.stepsRemaining = remaining &- steps
    caller.pointee.instruction = pc
    _ = getter.knownObject.retain()
    window.words.pointee = getter.words.pointee
    _ = receiver.knownObject.retain()
    (window + 1).words.pointee = receiver.words.pointee
    var reg = registers
    while reg < end {
        reg.setUndefined()
        reg += 1
    }
    state.pointee.frameStack.top = end
    let first = code._withUnsafeGuaranteedRef { UnsafePointer($0.words) }
    entered.start(
        code,
        at: first,
        registers: registers,
        scope: getter.knownObject._withUnsafeGuaranteedRef { $0.closureToEnter },
        flags: .isGetter,
        callerIsStrict: state.pointee.strict,
        callerStep: UInt8(JSBytecode.getNamedLength),
        callerTop: window,
        result: result,
        caller: caller,
        sourceDepth: state.pointee.sourceDepth
    )
    state.pointee.frameStack.enter(entered)
    state.pointee.callDepth = depth &+ 1
    state.pointee.strict = code._withUnsafeGuaranteedRef { $0.strict }
    state.pointee.frame = entered
    return entered
}

/// Pushes a fast `.isSetter` frame matching `Execute.swift`'s `runSetNamedOther`, or returns `nil`.
@inline(__always)
private func tryPushFastSetterFrame(
    setter: Unmanaged<JSObject>,
    receiver: UnsafeMutablePointer<JSValue>,
    source: UnsafeMutablePointer<JSValue>,
    caller: JSFramePointer,
    pc: UnsafePointer<Int32>,
    state: UnsafeMutablePointer<JSInterpreter.ExecutionState>
) -> JSFramePointer? {
    guard let code = setter._withUnsafeGuaranteedRef({ $0.codeToEnter }),
        code._withUnsafeGuaranteedRef({ $0.isPlainGetter })
    else { return nil }
    let depth = state.pointee.callDepth
    let remaining = state.pointee.stepsRemaining
    let steps = code._withUnsafeGuaranteedRef { $0.entrySteps &+ 2 }
    let window = state.pointee.frameStack.top
    let registers = window - JSBytecode.functionRegister
    let end = registers + code._withUnsafeGuaranteedRef { $0.registerCount }
    guard depth < state.pointee.maximumCallDepth, remaining & 63 >= steps,
        state.pointee.frameStack.holdsRegisters(upTo: end),
        let entered = state.pointee.frameStack.openFrame
    else { return nil }
    state.pointee.stepsRemaining = remaining &- steps
    caller.pointee.instruction = pc
    window.initialize(to: .object(setter.takeUnretainedValue()))
    _ = receiver.knownObject.retain()
    (window + 1).words.pointee = receiver.words.pointee
    var reg = registers
    if code._withUnsafeGuaranteedRef({ $0.parameterCount }) > 0 {
        if source.isPlain {
            reg.words.pointee = source.words.pointee
        } else {
            reg.initialize(to: source.pointee)
        }
        reg += 1
    }
    while reg < end {
        reg.setUndefined()
        reg += 1
    }
    state.pointee.frameStack.top = end
    let first = code._withUnsafeGuaranteedRef { UnsafePointer($0.words) }
    entered.start(
        code,
        at: first,
        registers: registers,
        scope: setter._withUnsafeGuaranteedRef { $0.closureToEnter },
        flags: .isSetter,
        callerIsStrict: state.pointee.strict,
        callerStep: 5,
        callerTop: window,
        result: window,
        caller: caller,
        sourceDepth: state.pointee.sourceDepth
    )
    state.pointee.frameStack.enter(entered)
    state.pointee.callDepth = depth &+ 1
    state.pointee.strict = code._withUnsafeGuaranteedRef { $0.strict }
    state.pointee.frame = entered
    return entered
}

private func jsJITChargeSteps(
    _ rawState: UnsafeMutableRawPointer,
    _ rawFrame: UnsafeMutableRawPointer,
    _ pc: UnsafePointer<Int32>,
    _ steps: Int,
    _ outFrame: UnsafeMutablePointer<UnsafeMutableRawPointer?>,
    _ outPC: UnsafeMutablePointer<UnsafePointer<Int32>?>
) -> Bool {
    let state = rawState.assumingMemoryBound(to: JSInterpreter.ExecutionState.self)
    let frame = rawFrame.assumingMemoryBound(to: JSFrame.self)
    let interpreter = state.pointee.interpreter.unsafelyUnwrapped
    do {
        try interpreter._withUnsafeGuaranteedRef { try $0.charge(steps) }
        outFrame.pointee = UnsafeMutableRawPointer(frame)
        outPC.pointee = pc
        return true
    } catch {
        let target = interpreter._withUnsafeGuaranteedRef { $0.recover(from: error, frame, pc) }
        guard let target else {
            outFrame.pointee = nil
            outPC.pointee = nil
            return false
        }
        outFrame.pointee = UnsafeMutableRawPointer(target)
        outPC.pointee = target.pointee.instruction
        return true
    }
}

private func jsJITCompileIfHot(
    _ rawState: UnsafeMutableRawPointer,
    _ rawCode: UnsafeMutableRawPointer
) -> UnsafeRawPointer? {
    let state = rawState.assumingMemoryBound(to: JSInterpreter.ExecutionState.self)
    let code = Unmanaged<JSBytecode>.fromOpaque(rawCode).takeUnretainedValue()
    if let entry = code.jitEntry { return entry }
    guard !code.jitAttempted else { return nil }
    let threshold = state.pointee.jitThreshold
    guard threshold != .max else { return nil }
    let effectiveThreshold = JSInterpreter.baselineThreshold(base: threshold, wordCount: code.wordCount)
    let next = code.callCount &+ 1
    code.callCount = next
    guard next >= effectiveThreshold else { return nil }
    let interpreter = state.pointee.interpreter.unsafelyUnwrapped
    return interpreter._withUnsafeGuaranteedRef { $0.compileForJIT(code) }
}

private func jsJITCopyValueSlow(
    _ rawDst: UnsafeMutableRawPointer,
    _ rawSrc: UnsafeRawPointer
) {
    let target = rawDst.assumingMemoryBound(to: JSValue.self)
    let source = rawSrc.assumingMemoryBound(to: JSValue.self)
    // Fast path for the most common JIT slow-copy case: writing an object over a plain slot
    // (such as loading a function into an `undefined` call window).
    if target.isPlain {
        if source.isObject {
            _ = source.knownObject.retain()
            target.copyPayloadAndTag(from: source)
            return
        }
        if source.words.pointee.isReferenceFree {
            target.words.pointee = source.words.pointee
            return
        }
        target.initialize(to: source.pointee)
        return
    }
    if target.words.pointee.isSame(as: source.words.pointee) {
        return
    }
    if source.words.pointee.isReferenceFree || source.isObject, target.isObject {
        if source.isObject { _ = source.knownObject.retain() }
        let old = target.knownObject
        target.words.pointee = source.words.pointee
        releaseOrRecycleFast(old)
    } else if source.words.pointee.isReferenceFree, target.words.pointee.isReferenceFree {
        target.words.pointee = source.words.pointee
    } else {
        target.store(source.pointee)
    }
}

private func jsJITChargeLoop(
    _ rawState: UnsafeMutableRawPointer,
    _ rawFrame: UnsafeMutableRawPointer,
    _ pc: UnsafePointer<Int32>,
    _ steps: Int,
    _ outFrame: UnsafeMutablePointer<UnsafeMutableRawPointer?>,
    _ outPC: UnsafeMutablePointer<UnsafePointer<Int32>?>
) -> Bool {
    let state = rawState.assumingMemoryBound(to: JSInterpreter.ExecutionState.self)
    let frame = rawFrame.assumingMemoryBound(to: JSFrame.self)
    let interpreter = state.pointee.interpreter.unsafelyUnwrapped
    let tier2Threshold = state.pointee.tier2Threshold
    let isLoopOpcode = UInt8(truncatingIfNeeded: pc.pointee) == JSOpcode.loop.rawValue
    let needsTier2Exit = frame.pointee.code._withUnsafeGuaranteedRef { code -> Bool in
        let next = code.jitFastTicks &+ 1
        code.jitFastTicks = next
        // Only exit for Tier-2 profiling or OSR at actual `.loop` backedges. Other baseline
        // `chargeLoop` callers (such as post-call step polls after a native direct call) pass
        // `pc` solely for exception attribution after side effects have already occurred.
        guard tier2Threshold != .max, isLoopOpcode else { return false }
        if let t2 = code.jitTier2Entry, let table = code.jitTier2DeoptTable {
            let targetPC = pc + Int(pc[1])
            let word = targetPC - UnsafePointer(code.words)
            if table.osrEntry(forWord: word, baseEntry: t2) != nil {
                return true
            }
            return false
        }
        guard code.jitTier2Entry == nil,
            code.jitTier2DeoptTable == nil,
            code.tier2DeoptCount < JSInterpreter.tier2MaxDeoptCount,
            code.tier2Feedback?.tier2Disabled != true
        else { return false }
        let effectiveTier2 = JSInterpreter.tier2Threshold(
            base: tier2Threshold,
            wordCount: code.wordCount
        )
        let profileTick = max(UInt32(1), effectiveTier2 >> 6)
        guard next >= profileTick else { return false }
        let info = Tier2Codegen.staticProfileInfo(code)
        if !info.eligible {
            code.tier2DeoptCount = JSInterpreter.tier2MaxDeoptCount
            return false
        }
        let samples = code.tier2Feedback?.profileSamples ?? 0
        if samples > 0 {
            let loopCount = info.loopCount
            let maxSamples = UInt16(min(loopCount + 1, 8))
            guard loopCount > 1 && samples < maxSamples else { return false }
            let targetPC = pc + Int(pc[1])
            let word = targetPC - UnsafePointer(code.words)
            guard code.tier2Feedback?.profiledBackedgeWords.contains(word) != true else {
                return false
            }
        }
        return true
    }
    do {
        try interpreter._withUnsafeGuaranteedRef { vm in
            _ = vm.begin(frame, pc)
            try vm.step(count: steps)
        }
        if needsTier2Exit {
            outFrame.pointee = rawFrame
            outPC.pointee = pc + Int(pc[1])
            return false
        }
        return true
    } catch {
        let target = interpreter._withUnsafeGuaranteedRef { $0.recover(from: error, frame, pc) }
        guard let target else {
            outFrame.pointee = nil
            outPC.pointee = nil
            return false
        }
        outFrame.pointee = UnsafeMutableRawPointer(target)
        outPC.pointee = target.pointee.instruction
        return false
    }
}

/// Tier-2 loop step-charge helper: enforces step budgets and periodic interrupts without ever
/// triggering Tier-1-to-Tier-2 profile/OSR exits (the caller is already executing inside Tier-2).
private func jsJITTier2ChargeLoop(
    _ rawState: UnsafeMutableRawPointer,
    _ rawFrame: UnsafeMutableRawPointer,
    _ pc: UnsafePointer<Int32>,
    _ steps: Int,
    _ outFrame: UnsafeMutablePointer<UnsafeMutableRawPointer?>,
    _ outPC: UnsafeMutablePointer<UnsafePointer<Int32>?>
) -> Bool {
    let state = rawState.assumingMemoryBound(to: JSInterpreter.ExecutionState.self)
    let frame = rawFrame.assumingMemoryBound(to: JSFrame.self)
    let interpreter = state.pointee.interpreter.unsafelyUnwrapped
    do {
        try interpreter._withUnsafeGuaranteedRef { vm in
            _ = vm.begin(frame, pc)
            try vm.step(count: steps)
        }
        return true
    } catch {
        let target = interpreter._withUnsafeGuaranteedRef { $0.recover(from: error, frame, pc) }
        guard let target else {
            outFrame.pointee = nil
            outPC.pointee = nil
            return false
        }
        outFrame.pointee = UnsafeMutableRawPointer(target)
        outPC.pointee = target.pointee.instruction
        return false
    }
}

private func jsJITCallDirect(
    _ rawState: UnsafeMutableRawPointer,
    _ pc: UnsafePointer<Int32>,
    _ registers: UnsafeMutableRawPointer
) -> Bool {
    let state = rawState.assumingMemoryBound(to: JSInterpreter.ExecutionState.self)
    let window = pc.register(2, registers)
    guard window.isObject,
        let direct = window.knownObject._withUnsafeGuaranteedRef({ $0.directBody })
    else { return false }
    return callDirectly(direct, state, pc, registers)
}

private func jsJITClearValue(_ rawTarget: UnsafeMutableRawPointer) {
    let target = rawTarget.assumingMemoryBound(to: JSValue.self)
    if target.isObject {
        let object = target.knownObject
        target.setUndefined()
        releaseOrRecycleFast(object)
    } else if !target.words.pointee.isReferenceFree {
        target.clear()
    } else {
        target.setUndefined()
    }
}

private func jsJITClearFrameRegisters(
    _ rawRegs: UnsafeMutableRawPointer,
    _ count: Int,
    _ rawSkip: UnsafeRawPointer
) {
    var reg = rawRegs.assumingMemoryBound(to: JSValue.self)
    let end = reg + count
    let skip = UnsafeMutableRawPointer(mutating: rawSkip).assumingMemoryBound(to: JSValue.self)
    while reg < end {
        if !reg.words.pointee.isReferenceFree, reg != skip {
            if reg.isObject {
                let object = reg.knownObject
                reg.setUndefined()
                releaseOrRecycleFast(object)
            } else {
                reg.clear()
            }
        }
        reg += 1
    }
}

private func jsJITNewObject(
    _ rawState: UnsafeMutableRawPointer,
    _ rawFrame: UnsafeMutableRawPointer,
    _ pc: UnsafePointer<Int32>
) {
    let state = rawState.assumingMemoryBound(to: JSInterpreter.ExecutionState.self)
    let frame = rawFrame.assumingMemoryBound(to: JSFrame.self)
    state.pointee.interpreter.unsafelyUnwrapped._withUnsafeGuaranteedRef { $0.newObjectFast(frame, pc) }
}

private func jsJITNewArray(
    _ rawState: UnsafeMutableRawPointer,
    _ rawFrame: UnsafeMutableRawPointer,
    _ pc: UnsafePointer<Int32>
) {
    let state = rawState.assumingMemoryBound(to: JSInterpreter.ExecutionState.self)
    let frame = rawFrame.assumingMemoryBound(to: JSFrame.self)
    state.pointee.interpreter.unsafelyUnwrapped._withUnsafeGuaranteedRef { $0.newArrayFast(frame, pc) }
}

private func jsJITNewObjectFromPlan(
    _ rawState: UnsafeMutableRawPointer,
    _ rawFrame: UnsafeMutableRawPointer,
    _ pc: UnsafePointer<Int32>
) {
    let state = rawState.assumingMemoryBound(to: JSInterpreter.ExecutionState.self)
    let frame = rawFrame.assumingMemoryBound(to: JSFrame.self)
    state.pointee.interpreter.unsafelyUnwrapped._withUnsafeGuaranteedRef { vm in
        let code = frame.pointee.code._withUnsafeGuaranteedRef { $0 }
        let plan = code.plans[pc[4]]
        let slotClass = plan.pointee.slotClass
        guard plan.pointee.methods.isEmpty,
            slotClass > 0,
            let shape = plan.pointee.shape.shape(in: vm.realm.shapes)
        else {
            vm.newObjectFromPlanFast(frame, pc)
            return
        }
        let count = plan.pointee.count
        let registers = UnsafeMutableRawPointer(frame.pointee.registers)
        let window = pc.register(2, registers)
        let target = pc.register(1, registers)
        let taken = vm.realm.takeOrdinaryObjectWithSlotsUnmanaged(
            prototype: vm.objectPrototype,
            shape: shape,
            slotClass: slotClass
        )
        let slots: UnsafeMutablePointer<JSValue> =
            taken?.slots ?? JSSlotBuffer.allocate(slotClass)
        var hasObject = false
        for index in 0..<count {
            let source = window + index
            let destination = slots + index
            if source.words.pointee.isReferenceFree {
                destination.words.pointee = source.words.pointee
                if !source.isPlain { source.setUndefined() }
            } else if source.isObject {
                hasObject = true
                destination.copyPayloadAndTag(from: source)
                source.setUndefined()
            } else {
                destination.moveInitialize(from: source, count: 1)
                source.setUndefined()
            }
        }
        let objRef: Unmanaged<JSObject>
        if let taken {
            vm.realm.addPooledOrdinary(taken.object, hasObjects: hasObject)
            objRef = taken.object
        } else {
            let created = vm.makeObject(shape: shape, slots, slotClass)
            if hasObject {
                created.noteStored(UnsafeBufferPointer(start: slots, count: count))
            }
            objRef = .passRetained(created)
        }
        let objWords = JSValueWords(
            payload: Double(bitPattern: UInt64(UInt(bitPattern: objRef.toOpaque()))),
            upper: 0,
            high: 0,
            tag: JSValueWords.objectTag
        )
        if target.isObject {
            let old = target.knownObject
            target.words.pointee = objWords
            releaseOrRecycleFast(old)
        } else {
            if !target.words.pointee.isReferenceFree { target.end() }
            target.words.pointee = objWords
        }
    }
}

private func jsJITNewFunction(
    _ rawState: UnsafeMutableRawPointer,
    _ rawFrame: UnsafeMutableRawPointer,
    _ pc: UnsafePointer<Int32>
) {
    let state = rawState.assumingMemoryBound(to: JSInterpreter.ExecutionState.self)
    let frame = rawFrame.assumingMemoryBound(to: JSFrame.self)
    state.pointee.interpreter.unsafelyUnwrapped._withUnsafeGuaranteedRef {
        $0.newPooledFunction(frame, pc)
    }
}

private func jsJITPushScope(
    _ rawState: UnsafeMutableRawPointer,
    _ rawFrame: UnsafeMutableRawPointer,
    _ pc: UnsafePointer<Int32>
) {
    let state = rawState.assumingMemoryBound(to: JSInterpreter.ExecutionState.self)
    let frame = rawFrame.assumingMemoryBound(to: JSFrame.self)
    state.pointee.interpreter.unsafelyUnwrapped._withUnsafeGuaranteedRef {
        try! $0.pushScope(frame, pc)
    }
}

private func jsJITPopScope(
    _ rawState: UnsafeMutableRawPointer,
    _ rawFrame: UnsafeMutableRawPointer
) {
    let state = rawState.assumingMemoryBound(to: JSInterpreter.ExecutionState.self)
    let frame = rawFrame.assumingMemoryBound(to: JSFrame.self)
    state.pointee.interpreter.unsafelyUnwrapped._withUnsafeGuaranteedRef {
        try! $0.popScope(frame)
    }
}

private func jsJITCopyScope(
    _ rawState: UnsafeMutableRawPointer,
    _ rawFrame: UnsafeMutableRawPointer
) {
    let state = rawState.assumingMemoryBound(to: JSInterpreter.ExecutionState.self)
    let frame = rawFrame.assumingMemoryBound(to: JSFrame.self)
    state.pointee.interpreter.unsafelyUnwrapped._withUnsafeGuaranteedRef {
        try! $0.copyScope(frame)
    }
}

private func jsJITLeaveScopes(
    _ rawState: UnsafeMutableRawPointer,
    _ rawFrame: UnsafeMutableRawPointer
) {
    let state = rawState.assumingMemoryBound(to: JSInterpreter.ExecutionState.self)
    let frame = rawFrame.assumingMemoryBound(to: JSFrame.self)
    state.pointee.interpreter.unsafelyUnwrapped._withUnsafeGuaranteedRef {
        $0.leaveScopes(frame)
    }
}

private func jsJITTemplateObject(
    _ rawState: UnsafeMutableRawPointer,
    _ rawFrame: UnsafeMutableRawPointer,
    _ pc: UnsafePointer<Int32>
) {
    let state = rawState.assumingMemoryBound(to: JSInterpreter.ExecutionState.self)
    let frame = rawFrame.assumingMemoryBound(to: JSFrame.self)
    state.pointee.interpreter.unsafelyUnwrapped._withUnsafeGuaranteedRef {
        try! $0.templateObject(frame, pc)
    }
}

private func jsJITAppendSubstitution(
    _ rawState: UnsafeMutableRawPointer,
    _ rawFrame: UnsafeMutableRawPointer,
    _ pc: UnsafePointer<Int32>,
    _ outFrame: UnsafeMutablePointer<UnsafeMutableRawPointer?>,
    _ outPC: UnsafeMutablePointer<UnsafePointer<Int32>?>
) -> Bool {
    let state = rawState.assumingMemoryBound(to: JSInterpreter.ExecutionState.self)
    let frame = rawFrame.assumingMemoryBound(to: JSFrame.self)
    let interpreter = state.pointee.interpreter.unsafelyUnwrapped
    do {
        try interpreter._withUnsafeGuaranteedRef { try $0.appendSubstitution(frame, pc) }
        return true
    } catch {
        let target = interpreter._withUnsafeGuaranteedRef { $0.recover(from: error, frame, pc) }
        outFrame.pointee = target.map { UnsafeMutableRawPointer($0) }
        outPC.pointee = target?.pointee.instruction
        return false
    }
}

private func jsJITGetIterator(
    _ rawState: UnsafeMutableRawPointer,
    _ rawFrame: UnsafeMutableRawPointer,
    _ pc: UnsafePointer<Int32>,
    _ outFrame: UnsafeMutablePointer<UnsafeMutableRawPointer?>,
    _ outPC: UnsafeMutablePointer<UnsafePointer<Int32>?>
) -> Bool {
    let state = rawState.assumingMemoryBound(to: JSInterpreter.ExecutionState.self)
    let frame = rawFrame.assumingMemoryBound(to: JSFrame.self)
    let interpreter = state.pointee.interpreter.unsafelyUnwrapped
    do {
        try interpreter._withUnsafeGuaranteedRef { try $0.getIterator(frame, pc) }
        return true
    } catch {
        let target = interpreter._withUnsafeGuaranteedRef { $0.recover(from: error, frame, pc) }
        outFrame.pointee = target.map { UnsafeMutableRawPointer($0) }
        outPC.pointee = target?.pointee.instruction
        return false
    }
}

private func jsJITIteratorClose(
    _ rawState: UnsafeMutableRawPointer,
    _ rawFrame: UnsafeMutableRawPointer,
    _ pc: UnsafePointer<Int32>,
    _ outFrame: UnsafeMutablePointer<UnsafeMutableRawPointer?>,
    _ outPC: UnsafeMutablePointer<UnsafePointer<Int32>?>
) -> Bool {
    let state = rawState.assumingMemoryBound(to: JSInterpreter.ExecutionState.self)
    let frame = rawFrame.assumingMemoryBound(to: JSFrame.self)
    let interpreter = state.pointee.interpreter.unsafelyUnwrapped
    do {
        try interpreter._withUnsafeGuaranteedRef { try $0.iteratorClose(frame, pc) }
        return true
    } catch {
        let target = interpreter._withUnsafeGuaranteedRef { $0.recover(from: error, frame, pc) }
        outFrame.pointee = target.map { UnsafeMutableRawPointer($0) }
        outPC.pointee = target?.pointee.instruction
        return false
    }
}

private func jsJITStringLength(_ rawSrc: UnsafeRawPointer) -> Int {
    guard case .string(let text) = rawSrc.assumingMemoryBound(to: JSValue.self).pointee else {
        return -1
    }
    return text.length
}

private func jsJITGetArgumentsElement(
    _ rawObj: UnsafeRawPointer,
    _ index: Double,
    _ rawDst: UnsafeMutableRawPointer
) -> Bool {
    let objPtr = UnsafeMutableRawPointer(mutating: rawObj).assumingMemoryBound(to: JSValue.self)
    guard let source = objPtr.argumentsElement(at: index) else { return false }
    jsJITCopyValueSlow(rawDst, source)
    return true
}

private func jsJITAppendSpread(
    _ rawState: UnsafeMutableRawPointer,
    _ rawFrame: UnsafeMutableRawPointer,
    _ pc: UnsafePointer<Int32>,
    _ outFrame: UnsafeMutablePointer<UnsafeMutableRawPointer?>,
    _ outPC: UnsafeMutablePointer<UnsafePointer<Int32>?>
) -> Bool {
    let state = rawState.assumingMemoryBound(to: JSInterpreter.ExecutionState.self)
    let frame = rawFrame.assumingMemoryBound(to: JSFrame.self)
    let interpreter = state.pointee.interpreter.unsafelyUnwrapped
    do {
        try interpreter._withUnsafeGuaranteedRef { try $0.appendSpreadFast(frame, pc) }
        return true
    } catch {
        let target = interpreter._withUnsafeGuaranteedRef { $0.recover(from: error, frame, pc) }
        outFrame.pointee = target.map { UnsafeMutableRawPointer($0) }
        outPC.pointee = target?.pointee.instruction
        return false
    }
}

private func jsJITAppendElements(
    _ rawState: UnsafeMutableRawPointer,
    _ rawFrame: UnsafeMutableRawPointer,
    _ pc: UnsafePointer<Int32>
) {
    let state = rawState.assumingMemoryBound(to: JSInterpreter.ExecutionState.self)
    let frame = rawFrame.assumingMemoryBound(to: JSFrame.self)
    state.pointee.interpreter.unsafelyUnwrapped._withUnsafeGuaranteedRef {
        try! $0.appendElements(frame, pc)
    }
}

private func jsJITForInStart(
    _ rawState: UnsafeMutableRawPointer,
    _ rawFrame: UnsafeMutableRawPointer,
    _ pc: UnsafePointer<Int32>,
    _ outFrame: UnsafeMutablePointer<UnsafeMutableRawPointer?>,
    _ outPC: UnsafeMutablePointer<UnsafePointer<Int32>?>
) -> Bool {
    let state = rawState.assumingMemoryBound(to: JSInterpreter.ExecutionState.self)
    let frame = rawFrame.assumingMemoryBound(to: JSFrame.self)
    let interpreter = state.pointee.interpreter.unsafelyUnwrapped
    do {
        try interpreter._withUnsafeGuaranteedRef { try $0.forInStart(frame, pc) }
        return true
    } catch {
        let target = interpreter._withUnsafeGuaranteedRef { $0.recover(from: error, frame, pc) }
        outFrame.pointee = target.map { UnsafeMutableRawPointer($0) }
        outPC.pointee = target?.pointee.instruction
        return false
    }
}

private func jsJITForInNext(
    _ rawState: UnsafeMutableRawPointer,
    _ rawFrame: UnsafeMutableRawPointer,
    _ pc: UnsafePointer<Int32>,
    _ outFrame: UnsafeMutablePointer<UnsafeMutableRawPointer?>,
    _ outPC: UnsafeMutablePointer<UnsafePointer<Int32>?>
) -> Int8 {
    let state = rawState.assumingMemoryBound(to: JSInterpreter.ExecutionState.self)
    let frame = rawFrame.assumingMemoryBound(to: JSFrame.self)
    let interpreter = state.pointee.interpreter.unsafelyUnwrapped
    do {
        let hasNext = try interpreter._withUnsafeGuaranteedRef { try $0.forInNext(frame, pc) }
        return hasNext ? 1 : 0
    } catch {
        let target = interpreter._withUnsafeGuaranteedRef { $0.recover(from: error, frame, pc) }
        outFrame.pointee = target.map { UnsafeMutableRawPointer($0) }
        outPC.pointee = target?.pointee.instruction
        return -1
    }
}

private func jsJITGetNamedSlow(
    _ rawState: UnsafeMutableRawPointer,
    _ rawFrame: UnsafeMutableRawPointer,
    _ pc: UnsafePointer<Int32>,
    _ outFrame: UnsafeMutablePointer<UnsafeMutableRawPointer?>,
    _ outPC: UnsafeMutablePointer<UnsafePointer<Int32>?>
) -> Bool {
    let state = rawState.assumingMemoryBound(to: JSInterpreter.ExecutionState.self)
    let frame = rawFrame.assumingMemoryBound(to: JSFrame.self)
    let interpreter = state.pointee.interpreter.unsafelyUnwrapped
    let registers = UnsafeMutableRawPointer(frame.pointee.registers)
    let object = pc.register(2, registers)

    if object.isObject {
        let cache = frame.pointee.code._withUnsafeGuaranteedRef {
            pc.readCache(4, UnsafeMutableRawPointer($0.readCaches.start))
        }
        if let hit = JSReadCache.findEntry(cache, of: object.knownObject) {
            switch hit.kind {
            case .data:
                let source = hit.holder._withUnsafeGuaranteedRef { $0.cachedStorage(at: hit.slot) }
                jsJITCopyValueSlow(UnsafeMutableRawPointer(pc.register(1, registers)), source)
                outFrame.pointee = rawFrame
                outPC.pointee = pc + JSBytecode.getNamedLength
                return true
            case .absent:
                let dst = pc.register(1, registers)
                if !dst.isPlain { dst.end() }
                dst.setUndefined()
                outFrame.pointee = rawFrame
                outPC.pointee = pc + JSBytecode.getNamedLength
                return true
            case .getter:
                let getter = hit.holder._withUnsafeGuaranteedRef { $0.cachedStorage(at: hit.slot) }
                if getter.isUndefined {
                    let dst = pc.register(1, registers)
                    if !dst.isPlain { dst.end() }
                    dst.setUndefined()
                    outFrame.pointee = rawFrame
                    outPC.pointee = pc + JSBytecode.getNamedLength
                    return true
                }
                if getter.isObject {
                    if let entered = tryPushFastGetterFrame(
                        getter: getter,
                        receiver: object,
                        result: pc.register(1, registers),
                        caller: frame,
                        pc: pc,
                        state: state
                    ) {
                        let shouldRecordSlow: Bool = entered.pointee.code._withUnsafeGuaranteedRef { code in
                            if code.jitEntry != nil || code.jitTier2Entry != nil { return false }
                            if code.jitAttempted { return true }
                            let threshold = state.pointee.jitThreshold
                            guard threshold != .max else { return false }
                            let effectiveThreshold = JSInterpreter.baselineThreshold(
                                base: threshold,
                                wordCount: code.wordCount
                            )
                            let next = code.callCount &+ 1
                            code.callCount = next
                            guard next >= effectiveThreshold else { return false }
                            return interpreter._withUnsafeGuaranteedRef { $0.compileForJIT(code) == nil }
                        }
                        if shouldRecordSlow {
                            recordJITSlowCall(state, frame, interpreter)
                        }
                        outFrame.pointee = UnsafeMutableRawPointer(entered)
                        outPC.pointee = entered.pointee.instruction.unsafelyUnwrapped
                        return true
                    }
                    if let direct = getter.knownObject._withUnsafeGuaranteedRef({ $0.directBody }),
                        callGetterDirectly(
                            direct,
                            getter.words.pointee,
                            object.words.pointee,
                            pc.register(1, registers),
                            state
                        )
                    {
                        outFrame.pointee = rawFrame
                        outPC.pointee = pc + JSBytecode.getNamedLength
                        return true
                    }
                }
            case .none:
                break
            }
        }
    }

    recordJITSlowCall(state, frame, interpreter)
    do {
        try interpreter._withUnsafeGuaranteedRef { try $0.getNamed(frame, pc) }
        outFrame.pointee = rawFrame
        outPC.pointee = pc + JSBytecode.getNamedLength
        return true
    } catch {
        let target = interpreter._withUnsafeGuaranteedRef { $0.recover(from: error, frame, pc) }
        guard let target else {
            outFrame.pointee = nil
            outPC.pointee = nil
            return false
        }
        outFrame.pointee = UnsafeMutableRawPointer(target)
        outPC.pointee = target.pointee.instruction
        return true
    }
}

private func jsJITCallSlow(
    _ rawState: UnsafeMutableRawPointer,
    _ rawFrame: UnsafeMutableRawPointer,
    _ pc: UnsafePointer<Int32>,
    _ outFrame: UnsafeMutablePointer<UnsafeMutableRawPointer?>,
    _ outPC: UnsafeMutablePointer<UnsafePointer<Int32>?>
) -> Bool {
    let state = rawState.assumingMemoryBound(to: JSInterpreter.ExecutionState.self)
    let frame = rawFrame.assumingMemoryBound(to: JSFrame.self)
    let interpreter = state.pointee.interpreter.unsafelyUnwrapped
    let registers = UnsafeMutableRawPointer(frame.pointee.registers)
    let opcode = unsafeBitCast(UInt8(truncatingIfNeeded: pc.pointee), to: JSOpcode.self)

    var target: JSFramePointer?
    var nextPC = pc
    do {
        switch opcode {
        case .callNamed:
            let window = pc.register(2, registers)
            let receiver = window + 1
            if receiver.isObject {
                let cache = frame.pointee.code._withUnsafeGuaranteedRef {
                    pc.readCache(5, UnsafeMutableRawPointer($0.readCaches.start))
                }
                if let source = JSReadCache.findData(cache, of: receiver.knownObject), source.isObject {
                    if !window.isObject
                        || window.words.pointee.payload.bitPattern
                            != source.words.pointee.payload.bitPattern
                    {
                        _ = source.knownObject.retain()
                        if window.isObject {
                            let old = window.knownObject
                            window.words.pointee = source.words.pointee
                            releaseOrRecycle(old)
                        } else {
                            if !window.isPlain { window.clear() }
                            window.words.pointee = source.words.pointee
                        }
                    }
                    if let direct = window.knownObject._withUnsafeGuaranteedRef({ $0.directBody }),
                        callDirectly(direct, state, pc, registers)
                    {
                        if state.pointee.tier2Threshold != .max,
                            shouldRecordTier2Feedback(frame.pointee.code)
                        {
                            jsJITRecordNonBytecodeCallFeedback(callerFrame: frame, callPC: pc)
                        }
                        outFrame.pointee = rawFrame
                        outPC.pointee = pc + JSBytecode.callNamedLength
                        return true
                    }
                    let entered = try interpreter._withUnsafeGuaranteedRef { try $0.callMethod(frame, pc) }
                    target = entered
                    nextPC = entered.pointee.instruction.unsafelyUnwrapped
                    break
                }
            }
            let entered = try interpreter._withUnsafeGuaranteedRef { try $0.callNamed(frame, pc) }
            target = entered
            nextPC = entered.pointee.instruction.unsafelyUnwrapped

        case .call, .callMethod:
            let window = pc.register(2, registers)
            if window.isObject,
                let direct = window.knownObject._withUnsafeGuaranteedRef({ $0.directBody }),
                callDirectly(direct, state, pc, registers)
            {
                if state.pointee.tier2Threshold != .max, shouldRecordTier2Feedback(frame.pointee.code) {
                    jsJITRecordNonBytecodeCallFeedback(callerFrame: frame, callPC: pc)
                }
                outFrame.pointee = rawFrame
                outPC.pointee = pc + JSBytecode.callLength
                return true
            }
            let entered = try interpreter._withUnsafeGuaranteedRef { vm in
                opcode == .callMethod ? try vm.callMethod(frame, pc) : try vm.call(frame, pc)
            }
            target = entered
            nextPC = entered.pointee.instruction.unsafelyUnwrapped

        case .applyElements:
            let entered = try interpreter._withUnsafeGuaranteedRef { try $0.applyElements(frame, pc) }
            target = entered
            nextPC = entered.pointee.instruction.unsafelyUnwrapped

        case .callWithSpread:
            let window = pc.register(2, registers)
            if pc[3] == 0, window.isObject,
                let direct = window.knownObject._withUnsafeGuaranteedRef({ $0.directBody })
            {
                let first = window - JSBytecode.functionRegister
                let handled = try interpreter._withUnsafeGuaranteedRef { vm -> Bool in
                    guard let array = vm.pristineArray(first.pointee, reading: 0),
                        array.elements.isComplete
                    else { return false }
                    try vm.charge(2)
                    let count = array.elements.count
                    let result = pc.register(1, registers)
                    if !result.isPlain { result.end() }
                    let ok: Bool
                    if count == 0 {
                        ok = direct(
                            UnsafeRawPointer(first),
                            0,
                            UnsafeMutableRawPointer(result),
                            Unmanaged.passUnretained(vm).toOpaque()
                        )
                    } else {
                        // The body reads the receiver in front of its arguments, so the elements go
                        // behind it in the registers. The array stays alive until the body is done,
                        // and it may be the receiver that the body changes.
                        try vm.executionState.pointee.frameStack.grow(to: first + count)
                        let source = first.take()
                        vm.copyElements(of: array, count, to: first)
                        ok = direct(
                            UnsafeRawPointer(first),
                            count,
                            UnsafeMutableRawPointer(result),
                            Unmanaged.passUnretained(vm).toOpaque()
                        )
                        for index in 0..<count { (first + index).end() }
                        // The general call spreads the array again.
                        if !ok { first.store(source) }
                    }
                    if ok { first.end() }
                    return ok
                }
                if handled {
                    outFrame.pointee = rawFrame
                    outPC.pointee = pc + JSBytecode.callLength
                    return true
                }
            }
            let entered = try interpreter._withUnsafeGuaranteedRef { try $0.callWithSpread(frame, pc) }
            target = entered
            nextPC = entered.pointee.instruction.unsafelyUnwrapped

        default:
            (target, nextPC) = try interpreter._withUnsafeGuaranteedRef { try $0.perform(pc, frame) }
        }
    } catch {
        target = interpreter._withUnsafeGuaranteedRef { $0.recover(from: error, frame, pc) }
        if let target { nextPC = target.pointee.instruction.unsafelyUnwrapped }
    }

    guard let target else {
        outFrame.pointee = nil
        outPC.pointee = nil
        return false
    }

    // If we pushed a fresh callee frame at word 0, attempt hot tier-up immediately so the caller
    // can stay inside the JIT trampoline and jump straight to the callee's native entry.
    if target != frame {
        let shouldRecordSlow: Bool = target.pointee.code._withUnsafeGuaranteedRef { code in
            if code.jitEntry != nil || code.jitTier2Entry != nil { return false }
            if code.jitAttempted {
                // Callee was skipped or previously deopted: repeated bounces to interpreted code
                // should count against this caller's deopt budget.
                return true
            }
            guard nextPC == UnsafePointer(code.words) else { return false }
            let threshold = state.pointee.jitThreshold
            guard threshold != .max else { return false }
            let effectiveThreshold = JSInterpreter.baselineThreshold(
                base: threshold,
                wordCount: code.wordCount
            )
            let next = code.callCount &+ 1
            code.callCount = next
            guard next >= effectiveThreshold else {
                // Callee is still warming up toward `effectiveThreshold`; do not punish the caller.
                return false
            }
            return interpreter._withUnsafeGuaranteedRef { $0.compileForJIT(code) == nil }
        }
        if shouldRecordSlow {
            recordJITSlowCall(state, frame, interpreter)
        }
    }

    outFrame.pointee = UnsafeMutableRawPointer(target)
    outPC.pointee = nextPC
    return true
}

// MARK: - Tier-2 Optimizing JIT Runtime Helpers

/// Binary generic operation tag passed to `jsJITTier2GenericBinary`.
enum JSJITTier2BinaryOp: UInt8 {
    case add = 0
    case sub = 1
    case mul = 2
    case div = 3
    case rem = 4
    case pow = 5
    case bitAnd = 6
    case bitOr = 7
    case bitXor = 8
    case shl = 9
    case shr = 10
    case ushr = 11

    var jsOperator: JSBinaryOperator {
        switch self {
        case .add: return .add
        case .sub: return .subtract
        case .mul: return .multiply
        case .div: return .divide
        case .rem: return .remainder
        case .pow: return .power
        case .bitAnd: return .bitwiseAnd
        case .bitOr: return .bitwiseOr
        case .bitXor: return .bitwiseXor
        case .shl: return .leftShift
        case .shr: return .rightShift
        case .ushr: return .unsignedRightShift
        }
    }
}

/// Unary generic operation tag passed to `jsJITTier2GenericUnary`.
enum JSJITTier2UnaryOp: UInt8 {
    case neg = 0
    case bitNot = 1
    case toNumber = 2
}

/// Compact call descriptor passed on the Tier-2 stack to `jsJITTier2CallGeneric`.
///
/// `windowPtr` points to a contiguous `[callee, receiver, arg0, arg1, ..., arg_{N-1}]` buffer
/// of `argCount + 2` `JSValue`s (matching the exact layout expected by `JSDirectBody`).
struct JSJITTier2CallDesc {
    var windowPtr: UnsafeRawPointer
    var dstPtr: UnsafeMutableRawPointer
    var pc: UnsafePointer<Int32>
    var argCount: Int32
    var nameIndex: Int32
    var readCacheIndex: Int32
    var isMethod: UInt8
    var _pad0: UInt8 = 0
    var _pad1: UInt16 = 0
}

private let jsJITTier2TypedKinds: [JSTypedElementKind] = JSTypedElementKind.allCases

private func jsJITTier2FmodF64(_ lhs: Double, _ rhs: Double) -> Double {
    lhs.truncatingRemainder(dividingBy: rhs)
}

private func jsJITTier2PowF64(_ lhs: Double, _ rhs: Double) -> Double {
    JSNumber.power(lhs, rhs)
}

private func jsJITTier2SinF64(_ x: Double) -> Double { sin(x) }
private func jsJITTier2CosF64(_ x: Double) -> Double { cos(x) }
private func jsJITTier2LogF64(_ x: Double) -> Double { log(x) }
private func jsJITTier2Log2F64(_ x: Double) -> Double { log2(x) }
private func jsJITTier2ExpF64(_ x: Double) -> Double { exp(x) }
private func jsJITTier2CbrtF64(_ x: Double) -> Double { cbrt(x) }
private func jsJITTier2RoundF64(_ x: Double) -> Double { JSNumber.roundHalfUp(x) }
private func jsJITTier2HypotF64(_ a: Double, _ b: Double) -> Double { hypot(a, b) }

private func jsJITTier2CheckTypedArray(_ rawObj: UnsafeRawPointer, _ kindIndex: UInt8) -> Bool {
    guard Int(kindIndex) < jsJITTier2TypedKinds.count else { return false }
    let expected = jsJITTier2TypedKinds[Int(kindIndex)]
    let obj = Unmanaged<JSObject>.fromOpaque(rawObj).takeUnretainedValue()
    guard !obj.isProxy, let ta = obj.typedArray else { return false }
    return ta.elementKind == expected && !ta.isOutOfBounds && ta.buffer.ownedBase != nil
        && ta.length <= Int(Int32.max)
}

private func jsJITTier2TypedArrayLength(_ rawObj: UnsafeRawPointer) -> Int32 {
    let obj = Unmanaged<JSObject>.fromOpaque(rawObj).takeUnretainedValue()
    guard let ta = obj.typedArray else { return 0 }
    return Int32(truncatingIfNeeded: ta.length)
}

private func jsJITTier2TypedArrayStorage(_ rawObj: UnsafeRawPointer) -> UnsafeMutableRawPointer? {
    let obj = Unmanaged<JSObject>.fromOpaque(rawObj).takeUnretainedValue()
    guard let ta = obj.typedArray, let base = ta.buffer.ownedBase else { return nil }
    return base.advanced(by: ta.byteOffset)
}

private func jsJITTier2Float16Decode(_ bits: UInt16) -> Double {
    JSBinary16.decode(bits)
}

private func jsJITTier2Float16Encode(_ value: Double) -> UInt16 {
    JSBinary16.encode(value)
}

private func jsJITTier2LoadCharCode(_ rawStr: UnsafeRawPointer, _ index: Int32) -> Int32 {
    guard case .string(let text) = rawStr.assumingMemoryBound(to: JSValue.self).pointee,
        let unit = text.codeUnit(at: Int(index))
    else { return -1 }
    return Int32(unit)
}

private func jsJITTier2StringNarrowPtr(_ rawStr: UnsafeRawPointer) -> UnsafePointer<UInt8>? {
    guard case .string(let text) = rawStr.assumingMemoryBound(to: JSValue.self).pointee else {
        return nil
    }
    let view = text.stableView
    guard view.count > 0 else { return nil }
    return view.narrow
}

private func jsJITTier2CharFromCode(_ codeUnit: Int32, _ rawDst: UnsafeMutableRawPointer) {
    let dst = rawDst.assumingMemoryBound(to: JSValue.self)
    dst.store(.string(JSString(unit: UInt16(truncatingIfNeeded: codeUnit))))
}

private struct JSJITArrayIterReturnCache {
    var p1: UnsafeRawPointer? = nil
    var s1: UInt32 = 0
    var p2: UnsafeRawPointer? = nil
    var s2: UInt32 = 0
    var p3: UnsafeRawPointer? = nil
    var s3: UInt32 = 0
}

private let jsJITArrayIterReturnCacheKey: pthread_key_t = {
    var key: pthread_key_t = 0
    pthread_key_create(&key) { raw in
        raw.assumingMemoryBound(to: JSJITArrayIterReturnCache.self).deallocate()
    }
    return key
}()

private func jsJITTier2CheckArrayIteratorIntact(_ rawState: UnsafeMutableRawPointer) -> Bool {
    let state = rawState.assumingMemoryBound(to: JSInterpreter.ExecutionState.self)
    return state.pointee.interpreter.unsafelyUnwrapped._withUnsafeGuaranteedRef { vm in
        guard vm.originalArrayIteratorNext != nil,
            case .object(let iterFn)? = vm.data(
                of: vm.arrayPrototype,
                .symbol(vm.symbols.iterator),
                &state.pointee.arrayIterator
            ),
            iterFn === vm.arrayValues
        else { return false }

        // Fast path: verify the standard 3-hop `ArrayIterator.prototype -> Iterator.prototype ->
        // Object.prototype -> nil` chain against this thread's cached `"return"`-absence shape tuple.
        let p1 = vm.arrayIteratorPrototypeObject
        let s1 = p1.shapeID
        if s1 != 0, let p2Ref = p1.prototypeRef {
            let s2 = p2Ref._withUnsafeGuaranteedRef { $0.shapeID }
            if s2 != 0, let p3Ref = p2Ref._withUnsafeGuaranteedRef({ $0.prototypeRef }) {
                let s3 = p3Ref._withUnsafeGuaranteedRef { $0.shapeID }
                let p4Nil = p3Ref._withUnsafeGuaranteedRef { $0.prototypeRef == nil }
                if s3 != 0 && p4Nil {
                    let p1Ptr = UnsafeRawPointer(Unmanaged.passUnretained(p1).toOpaque())
                    let p2Ptr = UnsafeRawPointer(p2Ref.toOpaque())
                    let p3Ptr = UnsafeRawPointer(p3Ref.toOpaque())
                    if let rawCache = pthread_getspecific(jsJITArrayIterReturnCacheKey) {
                        let c = rawCache.assumingMemoryBound(to: JSJITArrayIterReturnCache.self).pointee
                        if c.p1 == p1Ptr && c.s1 == s1 && c.p2 == p2Ptr && c.s2 == s2
                            && c.p3 == p3Ptr && c.s3 == s3
                        {
                            return true
                        }
                    }
                    if p1.ownProperty("return") != nil
                        || p2Ref._withUnsafeGuaranteedRef({ $0.ownProperty("return") != nil })
                        || p3Ref._withUnsafeGuaranteedRef({ $0.ownProperty("return") != nil })
                    {
                        return false
                    }
                    let cachePtr: UnsafeMutablePointer<JSJITArrayIterReturnCache>
                    if let existing = pthread_getspecific(jsJITArrayIterReturnCacheKey) {
                        cachePtr = existing.assumingMemoryBound(to: JSJITArrayIterReturnCache.self)
                    } else {
                        cachePtr = .allocate(capacity: 1)
                        pthread_setspecific(jsJITArrayIterReturnCacheKey, cachePtr)
                    }
                    cachePtr.pointee = JSJITArrayIterReturnCache(
                        p1: p1Ptr,
                        s1: s1,
                        p2: p2Ptr,
                        s2: s2,
                        p3: p3Ptr,
                        s3: s3
                    )
                    return true
                }
            }
        }

        var current: JSObject? = p1
        while let obj = current {
            if obj.ownProperty("return") != nil { return false }
            current = obj.prototype
        }
        return true
    }
}

private func jsJITTier2CheckPristineArrayIter(
    _ rawState: UnsafeMutableRawPointer,
    _ rawObjPtr: UnsafeRawPointer
) -> Bool {
    guard jsJITTier2CheckArrayIteratorIntact(rawState) else { return false }
    let state = rawState.assumingMemoryBound(to: JSInterpreter.ExecutionState.self)
    let array = Unmanaged<JSObject>.fromOpaque(rawObjPtr).takeUnretainedValue()
    guard array.kind == .array, !array.isProxy, !array.hasStoredSymbols, array.elements.isComplete else {
        return false
    }
    return state.pointee.interpreter.unsafelyUnwrapped._withUnsafeGuaranteedRef { vm in
        array.prototype === vm.arrayPrototype
    }
}

private func jsJITTier2StoreObjectSlot(
    _ rawObj: UnsafeRawPointer,
    _ rawDst: UnsafeMutableRawPointer,
    _ rawSrc: UnsafeRawPointer
) {
    let source = rawSrc.assumingMemoryBound(to: JSValue.self)
    if source.isObject {
        let obj = Unmanaged<JSObject>.fromOpaque(rawObj).takeUnretainedValue()
        if !obj.holdsObjects {
            let flagsPtr = UnsafeMutableRawPointer(mutating: rawObj)
                .advanced(by: JSJITOffsets.shared.object.flags)
                .assumingMemoryBound(to: UInt16.self)
            flagsPtr.pointee |= JSObject.Flags.holdsObjects.rawValue
            obj.registerInRealm()
        }
    }
    jsJITCopyValueSlow(rawDst, rawSrc)
}

private func jsJITTier2StrictEqual(_ rawLhs: UnsafeRawPointer, _ rawRhs: UnsafeRawPointer) -> Bool {
    let lhs = rawLhs.assumingMemoryBound(to: JSValue.self).pointee
    let rhs = rawRhs.assumingMemoryBound(to: JSValue.self).pointee
    return JSInterpreter.isStrictlyEqual(lhs, rhs)
}

private func jsJITTier2ToBool(_ rawVal: UnsafeRawPointer) -> Bool {
    JSInterpreter.toBoolean(rawVal.assumingMemoryBound(to: JSValue.self).pointee)
}

private func jsJITTier2GenericBinary(
    _ rawState: UnsafeMutableRawPointer,
    _ rawFrame: UnsafeMutableRawPointer,
    _ opAndWord: UInt64,
    _ rawLhs: UnsafeRawPointer,
    _ rawRhs: UnsafeRawPointer,
    _ rawDst: UnsafeMutableRawPointer,
    _ outFrame: UnsafeMutablePointer<UnsafeMutableRawPointer?>,
    _ outPC: UnsafeMutablePointer<UnsafePointer<Int32>?>
) -> Bool {
    let state = rawState.assumingMemoryBound(to: JSInterpreter.ExecutionState.self)
    let frame = rawFrame.assumingMemoryBound(to: JSFrame.self)
    let interpreter = state.pointee.interpreter.unsafelyUnwrapped
    let op = JSJITTier2BinaryOp(rawValue: UInt8(truncatingIfNeeded: opAndWord))!
    let wordIndex = Int(opAndWord >> 8)
    let pc = frame.pointee.code._withUnsafeGuaranteedRef { UnsafePointer($0.words) + wordIndex }
    let lhs = rawLhs.assumingMemoryBound(to: JSValue.self).pointee
    let rhs = rawRhs.assumingMemoryBound(to: JSValue.self).pointee
    let dst = rawDst.assumingMemoryBound(to: JSValue.self)
    do {
        frame.pointee.instruction = pc
        let result = try interpreter._withUnsafeGuaranteedRef { try $0.applyBinary(op.jsOperator, lhs, rhs) }
        dst.store(result)
        return true
    } catch {
        let target = interpreter._withUnsafeGuaranteedRef { $0.recover(from: error, frame, pc) }
        outFrame.pointee = target.map { UnsafeMutableRawPointer($0) }
        outPC.pointee = target?.pointee.instruction
        return false
    }
}

private func jsJITTier2GenericUnary(
    _ rawState: UnsafeMutableRawPointer,
    _ rawFrame: UnsafeMutableRawPointer,
    _ opAndWord: UInt64,
    _ rawSrc: UnsafeRawPointer,
    _ rawDst: UnsafeMutableRawPointer,
    _ outFrame: UnsafeMutablePointer<UnsafeMutableRawPointer?>,
    _ outPC: UnsafeMutablePointer<UnsafePointer<Int32>?>
) -> Bool {
    let state = rawState.assumingMemoryBound(to: JSInterpreter.ExecutionState.self)
    let frame = rawFrame.assumingMemoryBound(to: JSFrame.self)
    let interpreter = state.pointee.interpreter.unsafelyUnwrapped
    let op = JSJITTier2UnaryOp(rawValue: UInt8(truncatingIfNeeded: opAndWord))!
    let wordIndex = Int(opAndWord >> 8)
    let pc = frame.pointee.code._withUnsafeGuaranteedRef { UnsafePointer($0.words) + wordIndex }
    let src = rawSrc.assumingMemoryBound(to: JSValue.self).pointee
    let dst = rawDst.assumingMemoryBound(to: JSValue.self)
    do {
        frame.pointee.instruction = pc
        let result: JSValue = try interpreter._withUnsafeGuaranteedRef { vm in
            switch op {
            case .toNumber:
                return .number(try vm.toNumber(src))
            case .neg:
                return try vm.applyUnary(.minus, to: src)
            case .bitNot:
                return try vm.applyUnary(.bitwiseNot, to: src)
            }
        }
        dst.store(result)
        return true
    } catch {
        let target = interpreter._withUnsafeGuaranteedRef { $0.recover(from: error, frame, pc) }
        outFrame.pointee = target.map { UnsafeMutableRawPointer($0) }
        outPC.pointee = target?.pointee.instruction
        return false
    }
}

private func jsJITTier2GenericCmp(
    _ rawState: UnsafeMutableRawPointer,
    _ rawFrame: UnsafeMutableRawPointer,
    _ opAndWord: UInt64,
    _ rawLhs: UnsafeRawPointer,
    _ rawRhs: UnsafeRawPointer,
    _ rawDst: UnsafeMutablePointer<UInt8>,
    _ outFrame: UnsafeMutablePointer<UnsafeMutableRawPointer?>,
    _ outPC: UnsafeMutablePointer<UnsafePointer<Int32>?>
) -> Bool {
    let state = rawState.assumingMemoryBound(to: JSInterpreter.ExecutionState.self)
    let frame = rawFrame.assumingMemoryBound(to: JSFrame.self)
    let interpreter = state.pointee.interpreter.unsafelyUnwrapped
    let cmpOp = IRCompareOp(rawValue: UInt8(truncatingIfNeeded: opAndWord))!
    let wordIndex = Int(opAndWord >> 8)
    let pc = frame.pointee.code._withUnsafeGuaranteedRef { UnsafePointer($0.words) + wordIndex }
    let lhs = rawLhs.assumingMemoryBound(to: JSValue.self).pointee
    let rhs = rawRhs.assumingMemoryBound(to: JSValue.self).pointee
    let jsOp: JSBinaryOperator =
        switch cmpOp {
        case .lt: .lessThan
        case .le: .lessThanOrEqual
        case .gt: .greaterThan
        case .ge: .greaterThanOrEqual
        case .eq: .strictlyEqual
        case .ne: .strictlyNotEqual
        }
    do {
        frame.pointee.instruction = pc
        let result = try interpreter._withUnsafeGuaranteedRef { try $0.applyBinary(jsOp, lhs, rhs) }
        if case .boolean(let flag) = result {
            rawDst.pointee = flag ? 1 : 0
        } else {
            rawDst.pointee = JSInterpreter.toBoolean(result) ? 1 : 0
        }
        return true
    } catch {
        let target = interpreter._withUnsafeGuaranteedRef { $0.recover(from: error, frame, pc) }
        outFrame.pointee = target.map { UnsafeMutableRawPointer($0) }
        outPC.pointee = target?.pointee.instruction
        return false
    }
}

private func jsJITTier2ChargeStepsFast(
    _ rawState: UnsafeMutableRawPointer,
    _ steps: Int
) -> Bool {
    let state = rawState.assumingMemoryBound(to: JSInterpreter.ExecutionState.self)
    do {
        try state.pointee.interpreter.unsafelyUnwrapped._withUnsafeGuaranteedRef { vm in
            try vm.step(count: steps)
        }
        return true
    } catch {
        return false
    }
}

private func jsJITTier2LoadSuperBase(
    _ rawFnObj: UnsafeMutableRawPointer,
    _ dstPtr: UnsafeMutableRawPointer
) -> Bool {
    let fnObj = Unmanaged<JSObject>.fromOpaque(rawFnObj).takeUnretainedValue()
    guard fnObj.asFunction?.node?.isArrow != true,
        let home = fnObj.homeObject,
        !home.isProxy,
        let proto = home.prototype
    else {
        return false
    }
    dstPtr.assumingMemoryBound(to: JSValue.self).store(.object(proto))
    return true
}

private func jsJITTier2ArrayPush1(
    _ rawState: UnsafeMutableRawPointer,
    _ rawArray: UnsafeRawPointer,
    _ rawValue: UnsafeRawPointer
) -> Int64 {
    let state = rawState.assumingMemoryBound(to: JSInterpreter.ExecutionState.self)
    let array = Unmanaged<JSObject>.fromOpaque(rawArray).takeUnretainedValue()
    let interpreter = state.pointee.interpreter.unsafelyUnwrapped
    let ok = interpreter._withUnsafeGuaranteedRef { vm in
        vm.appendsPlainly(1, to: array)
    }
    guard ok else { return -1 }
    let valPtr = rawValue.assumingMemoryBound(to: JSValue.self)
    array.appendElements(UnsafeBufferPointer(start: valPtr, count: 1))
    let len = array.arrayLength
    guard len <= Int(Int32.max) else { return -1 }
    return Int64(len)
}

private func jsJITTier2ArrayPop(
    _ rawState: UnsafeMutableRawPointer,
    _ rawArray: UnsafeRawPointer,
    _ dstPtr: UnsafeMutableRawPointer
) -> Bool {
    let array = Unmanaged<JSObject>.fromOpaque(rawArray).takeUnretainedValue()
    guard array.isPlainArray else { return false }
    let dst = dstPtr.assumingMemoryBound(to: JSValue.self)
    if let last = array.popElement() {
        dst.store(last)
    } else {
        dst.store(.undefined)
    }
    return true
}

private func jsJITTier2CheckBoundFunction(
    _ rawCallee: UnsafeRawPointer,
    _ rawExpectedCode: UnsafeRawPointer,
    _ expectedBoundArgCount: Int32
) -> Bool {
    let obj = Unmanaged<JSObject>.fromOpaque(rawCallee).takeUnretainedValue()
    guard let native = obj.asFunction?.native,
        case .bound(let target, _) = native.callee,
        native.boundArguments.count == Int(expectedBoundArgCount),
        let code = target.enteredCode
    else { return false }
    return code.toOpaque() == rawExpectedCode
}

private func jsJITTier2LoadBoundTarget(
    _ rawCallee: UnsafeRawPointer,
    _ dstPtr: UnsafeMutableRawPointer
) {
    let obj = Unmanaged<JSObject>.fromOpaque(rawCallee).takeUnretainedValue()
    guard let native = obj.asFunction?.native, case .bound(let target, _) = native.callee else {
        preconditionFailure("tier2LoadBoundTarget called on non-bound function")
    }
    dstPtr.assumingMemoryBound(to: JSValue.self).store(.object(target))
}

private func jsJITTier2LoadBoundThis(
    _ rawCallee: UnsafeRawPointer,
    _ dstPtr: UnsafeMutableRawPointer
) {
    let obj = Unmanaged<JSObject>.fromOpaque(rawCallee).takeUnretainedValue()
    guard let native = obj.asFunction?.native, case .bound(_, let boundThis) = native.callee else {
        preconditionFailure("tier2LoadBoundThis called on non-bound function")
    }
    dstPtr.assumingMemoryBound(to: JSValue.self).store(boundThis)
}

private func jsJITTier2LoadBoundArg(
    _ rawCallee: UnsafeRawPointer,
    _ index: Int32,
    _ dstPtr: UnsafeMutableRawPointer
) {
    let obj = Unmanaged<JSObject>.fromOpaque(rawCallee).takeUnretainedValue()
    guard let native = obj.asFunction?.native else {
        preconditionFailure("tier2LoadBoundArg called on non-bound function")
    }
    dstPtr.assumingMemoryBound(to: JSValue.self).store(native.boundArguments[Int(index)])
}

private func jsJITTier2LoadTemplateObject(
    _ rawState: UnsafeMutableRawPointer,
    _ rawSitePtr: UnsafeRawPointer,
    _ dstPtr: UnsafeMutableRawPointer
) {
    let site = rawSitePtr.assumingMemoryBound(to: JSTemplateSite.self).pointee
    if let existing = site.object {
        dstPtr.assumingMemoryBound(to: JSValue.self).store(.object(existing))
        return
    }
    let state = rawState.assumingMemoryBound(to: JSInterpreter.ExecutionState.self)
    let obj = state.pointee.interpreter.unsafelyUnwrapped._withUnsafeGuaranteedRef {
        $0.templateObject(for: site)
    }
    dstPtr.assumingMemoryBound(to: JSValue.self).store(.object(obj))
}

private func jsJITTier2LoadTemplateRaw(
    _ rawState: UnsafeMutableRawPointer,
    _ rawSitePtr: UnsafeRawPointer,
    _ dstPtr: UnsafeMutableRawPointer
) {
    let site = rawSitePtr.assumingMemoryBound(to: JSTemplateSite.self).pointee
    let obj: JSObject
    if let existing = site.object {
        obj = existing
    } else {
        let state = rawState.assumingMemoryBound(to: JSInterpreter.ExecutionState.self)
        obj = state.pointee.interpreter.unsafelyUnwrapped._withUnsafeGuaranteedRef {
            $0.templateObject(for: site)
        }
    }
    if case .data(let rawVal)? = obj.ownProperty("raw")?.slot {
        dstPtr.assumingMemoryBound(to: JSValue.self).store(rawVal)
    } else {
        dstPtr.assumingMemoryBound(to: JSValue.self).store(.undefined)
    }
}

private func jsJITTier2CheckObjectProtoShape(
    _ rawState: UnsafeMutableRawPointer,
    _ expectedShapeID: UInt32
) -> Bool {
    let state = rawState.assumingMemoryBound(to: JSInterpreter.ExecutionState.self)
    return state.pointee.interpreter.unsafelyUnwrapped._withUnsafeGuaranteedRef { vm in
        let proto = vm.objectPrototype
        return proto.shapeID == expectedShapeID && proto.prototypeRef == nil
    }
}

/// Fast release helper that skips atomic `swift_isUniquelyReferenced` for registered objects
/// (whose realm registry entry guarantees refcount >= 2).
@inline(__always)
private func releaseOrRecycleFast(_ object: Unmanaged<JSObject>) {
    if object._withUnsafeGuaranteedRef({ $0.isRegistered }) {
        object.release()
        return
    }
    releaseOrRecycle(object)
}

private func jsJITTier2AllocEmptyObject(
    _ rawState: UnsafeMutableRawPointer,
    _ dstPtr: UnsafeMutableRawPointer
) {
    let state = rawState.assumingMemoryBound(to: JSInterpreter.ExecutionState.self)
    let obj = state.pointee.interpreter.unsafelyUnwrapped._withUnsafeGuaranteedRef { vm -> JSObject in
        if let pooled = vm.realm.takeOrdinaryObject(
            prototype: vm.objectPrototype,
            shape: vm.realm.shapes.root(.ordinary)
        ) {
            vm.realm.add(pooled)
            return pooled
        }
        return vm.makeObject()
    }
    let dst = dstPtr.assumingMemoryBound(to: JSValue.self)
    if dst.isObject {
        let old = dst.knownObject
        dst.initialize(to: .object(obj))
        releaseOrRecycleFast(old)
    } else {
        if !dst.isPlain { dst.end() }
        dst.initialize(to: .object(obj))
    }
}

private func jsJITTier2GetElemString(
    _ rawState: UnsafeMutableRawPointer,
    _ rawObj: UnsafeRawPointer,
    _ rawKey: UnsafeRawPointer,
    _ dstPtr: UnsafeMutableRawPointer
) -> Bool {
    let objVal = rawObj.assumingMemoryBound(to: JSValue.self)
    guard objVal.isObject else { return false }
    let keyVal = rawKey.assumingMemoryBound(to: JSValue.self)
    guard case .string(let keyStr) = keyVal.pointee else { return false }
    let obj = objVal.knownObject.takeUnretainedValue()
    guard obj.kind == .ordinary, !obj.isProxy, obj.hostProperties == nil else { return false }
    let dst = dstPtr.assumingMemoryBound(to: JSValue.self)
    let packed = keyStr.packedASCII
    if let slot = (packed != nil ? obj.ownDataSlot(packed: packed!) : obj.ownDataSlot(name: keyStr)) {
        let src = obj.cachedStorage(at: slot)
        if src.words.pointee.isReferenceFree && dst.words.pointee.isReferenceFree {
            dst.words.pointee = src.words.pointee
        } else {
            dst.store(src.pointee)
        }
        return true
    }
    let key = JSPropertyKey.string(keyStr)
    if obj.ownProperty(key) == nil {
        let state = rawState.assumingMemoryBound(to: JSInterpreter.ExecutionState.self)
        let protoMatches = state.pointee.interpreter.unsafelyUnwrapped._withUnsafeGuaranteedRef { vm in
            obj.prototypeRef?.toOpaque() == Unmanaged.passUnretained(vm.objectPrototype).toOpaque()
                && vm.objectPrototype.ownProperty(key) == nil
        }
        if protoMatches {
            if !dst.isPlain { dst.end() }
            dst.initialize(to: .undefined)
            return true
        }
    }
    return false
}

private func jsJITTier2SetElemString(
    _ rawState: UnsafeMutableRawPointer,
    _ rawObj: UnsafeRawPointer,
    _ rawKey: UnsafeRawPointer,
    _ rawVal: UnsafeRawPointer
) -> Bool {
    let objVal = rawObj.assumingMemoryBound(to: JSValue.self)
    guard objVal.isObject else { return false }
    let keyVal = rawKey.assumingMemoryBound(to: JSValue.self)
    guard case .string(let keyStr) = keyVal.pointee else { return false }
    let obj = objVal.knownObject.takeUnretainedValue()
    guard obj.kind == .ordinary, !obj.isProxy, obj.hostProperties == nil else { return false }
    let src = rawVal.assumingMemoryBound(to: JSValue.self)
    let packed = keyStr.packedASCII
    let idx: Int? =
        if let packed { obj.shape.index(packed: packed) } else { obj.shape.index(of: .string(keyStr)) }
    if let idx {
        let prop = obj.shape.property(at: idx)
        guard prop.attributes.isData,
            prop.attributes.contains(.writable),
            !prop.attributes.contains(.lazy)
        else { return false }
        let dstSlot = obj.cachedStorage(at: prop.slot)
        if src.words.pointee.isReferenceFree && dstSlot.words.pointee.isReferenceFree {
            dstSlot.words.pointee = src.words.pointee
        } else {
            obj.defineOwn(
                .string(keyStr),
                JSProperty(
                    slot: .data(src.pointee),
                    writable: prop.attributes.contains(.writable),
                    enumerable: prop.attributes.contains(.enumerable),
                    configurable: prop.attributes.contains(.configurable)
                )
            )
        }
        return true
    }
    guard obj.extensible else { return false }
    let key = JSPropertyKey.string(keyStr)
    let state = rawState.assumingMemoryBound(to: JSInterpreter.ExecutionState.self)
    let protoClear = state.pointee.interpreter.unsafelyUnwrapped._withUnsafeGuaranteedRef { vm in
        obj.prototypeRef?.toOpaque() == Unmanaged.passUnretained(vm.objectPrototype).toOpaque()
            && vm.objectPrototype.ownProperty(key) == nil
    }
    guard protoClear else { return false }
    obj.defineOwn(key, JSProperty(slot: .data(src.pointee)))
    return true
}

private func jsJITTier2AllocArray(
    _ rawState: UnsafeMutableRawPointer,
    _ valuesPtr: UnsafeRawPointer?,
    _ count32: Int32,
    _ dstPtr: UnsafeMutableRawPointer
) {
    let state = rawState.assumingMemoryBound(to: JSInterpreter.ExecutionState.self)
    let count = Int(count32)
    let array = state.pointee.interpreter.unsafelyUnwrapped._withUnsafeGuaranteedRef { vm -> JSObject in
        let arr = vm.makeArray()
        if count > 0, let valuesPtr {
            let vals = valuesPtr.assumingMemoryBound(to: JSValue.self)
            arr.appendElements(UnsafeBufferPointer(start: vals, count: count))
        }
        return arr
    }
    let target = dstPtr.assumingMemoryBound(to: JSValue.self)
    if target.isObject {
        let old = target.knownObject
        target.initialize(to: .object(array))
        releaseOrRecycle(old)
    } else {
        if !target.isPlain { target.end() }
        target.initialize(to: .object(array))
    }
}

private func jsJITTier2AllocObjectFromPlan(
    _ rawState: UnsafeMutableRawPointer,
    _ rawPlanPtr: UnsafeMutableRawPointer,
    _ valuesPtr: UnsafeRawPointer,
    _ count32: Int32,
    _ dstPtr: UnsafeMutableRawPointer
) {
    let state = rawState.assumingMemoryBound(to: JSInterpreter.ExecutionState.self)
    let plan = rawPlanPtr.assumingMemoryBound(to: JSObjectPlan.self)
    // `valuesPtr` holds unretained raw 16-byte `JSValue` words whose owners remain live in the
    // caller's Tier-2 frame across this call; copy reference-free values (primitives + inline
    // strings) directly and retain heap values once directly into the newly allocated `slots`.
    let values = valuesPtr.assumingMemoryBound(to: JSValue.self)
    let count = Int(count32)
    let slotClass = plan.pointee.slotClass
    let target = dstPtr.assumingMemoryBound(to: JSValue.self)

    // Ultra-fast in-place reuse when overwriting a uniquely owned, unregistered, plain ordinary
    // object of the exact same shape & slotClass with reference-free values (zero pool traffic,
    // zero slot buffer alloc/free, zero ARC).
    if target.isObject {
        let old = target.knownObject
        if !old._withUnsafeGuaranteedRef({ $0.isRegistered }), old.isOnlyReference {
            var allRefFree = true
            for idx in 0..<count {
                if !(values + idx).words.pointee.isReferenceFree {
                    allRefFree = false
                    break
                }
            }
            if allRefFree {
                let reused = state.pointee.interpreter.unsafelyUnwrapped._withUnsafeGuaranteedRef {
                    vm -> Bool in
                    guard let shape = plan.pointee.shape.shape(in: vm.realm.shapes) else { return false }
                    return old._withUnsafeGuaranteedRef { obj -> Bool in
                        guard obj.kind == .ordinary,
                            obj.isPoolable,
                            !obj.isRegistered,
                            !obj.needsRegistration,
                            obj.collection == nil,
                            obj.shape === shape,
                            obj.slotClass == slotClass,
                            obj.realm === vm.realm,
                            obj.prototypeRef?.toOpaque()
                                == Unmanaged.passUnretained(vm.objectPrototype).toOpaque(),
                            obj.elements.isEmpty,
                            let existingSlots = old.toOpaque().load(
                                fromByteOffset: JSJITOffsets.shared.object.slots,
                                as: UnsafeMutablePointer<JSValue>?.self
                            )
                        else { return false }
                        for idx in 0..<count {
                            let dst = existingSlots + idx
                            if !dst.words.pointee.isReferenceFree { dst.end() }
                            dst.words.pointee = (values + idx).words.pointee
                        }
                        return true
                    }
                }
                if reused { return }
            }
        }
    }

    // Fast pooled allocation reusing the object's retained slot buffer (zero JSSlotBuffer alloc/free,
    // zero extra ARC on `JSObject`, single-pass slot copy, preserving cycle-collector registration).
    let objectRef: Unmanaged<JSObject> = state.pointee.interpreter.unsafelyUnwrapped._withUnsafeGuaranteedRef
    {
        vm -> Unmanaged<JSObject> in
        if let shape = plan.pointee.shape.shape(in: vm.realm.shapes) {
            if let taken = vm.realm.takeOrdinaryObjectWithSlotsUnmanaged(
                prototype: vm.objectPrototype,
                shape: shape,
                slotClass: slotClass
            ) {
                let slots = taken.slots
                var hasObject = false
                for idx in 0..<count {
                    let src = values + idx
                    let dst = slots + idx
                    if src.words.pointee.isReferenceFree {
                        dst.words.pointee = src.words.pointee
                    } else if src.isObject {
                        hasObject = true
                        _ = src.knownObject.retain()
                        dst.copyPayloadAndTag(from: src)
                    } else {
                        dst.initialize(to: src.pointee)
                    }
                }
                vm.realm.addPooledOrdinary(taken.object, hasObjects: hasObject)
                return taken.object
            }
            let slots = JSSlotBuffer.allocate(slotClass)
            var hasObject = false
            for idx in 0..<count {
                let src = values + idx
                let dst = slots + idx
                if src.words.pointee.isReferenceFree {
                    dst.words.pointee = src.words.pointee
                } else if src.isObject {
                    hasObject = true
                    _ = src.knownObject.retain()
                    dst.copyPayloadAndTag(from: src)
                } else {
                    dst.initialize(to: src.pointee)
                }
            }
            let created = vm.makeObject(shape: shape, slots, slotClass)
            if hasObject {
                created.noteStored(UnsafeBufferPointer(start: slots, count: count))
            }
            return .passRetained(created)
        }
        let slots = JSSlotBuffer.allocate(slotClass)
        for idx in 0..<count {
            let src = values + idx
            let dst = slots + idx
            if src.words.pointee.isReferenceFree {
                dst.words.pointee = src.words.pointee
            } else if src.isObject {
                _ = src.knownObject.retain()
                dst.copyPayloadAndTag(from: src)
            } else {
                dst.initialize(to: src.pointee)
            }
        }
        let obj = vm.makeObject()
        plan.pointee.shape.define(slots, on: obj)
        JSSlotBuffer.free(slots, slotClass)
        return .passRetained(obj)
    }
    let objWords = JSValueWords(
        payload: Double(bitPattern: UInt64(UInt(bitPattern: objectRef.toOpaque()))),
        upper: 0,
        high: 0,
        tag: JSValueWords.objectTag
    )
    if target.isObject {
        let old = target.knownObject
        target.words.pointee = objWords
        releaseOrRecycleFast(old)
    } else {
        if !target.isPlain { target.end() }
        target.words.pointee = objWords
    }
}

private func jsJITTier2AllocSpreadObject(
    _ rawState: UnsafeMutableRawPointer,
    _ rawSource: UnsafeRawPointer,
    _ rawPropsBase: UnsafeRawPointer,
    _ rawPropIndices: UnsafeRawPointer,
    _ rawValues: UnsafeRawPointer,
    _ overrideCount32: Int32,
    _ rawCacheSlot: UnsafeMutableRawPointer,
    _ dstPtr: UnsafeMutableRawPointer
) -> Bool {
    let sourceVal = rawSource.assumingMemoryBound(to: JSValue.self)
    guard sourceVal.isObject else { return false }
    let source = sourceVal.knownObject.takeUnretainedValue()
    let sourceShape = source.shape
    let sourceShapeID = source.shapeID
    guard sourceShapeID != 0,
        sourceShape.kindClass == .ordinary,
        sourceShape.flags.contains(.allPlain),
        sourceShape.flags.isDisjoint(with: [.dictionary, .nonExtensible, .mayHoldIndexKeys, .hasSymbols]),
        !source.isProxy,
        source.hostProperties == nil
    else { return false }
    let sourceCount = Int(sourceShape.count)
    let overrideCount = Int(overrideCount32)
    guard sourceCount <= 64, overrideCount >= 1 && overrideCount <= 4 else { return false }
    let state = rawState.assumingMemoryBound(to: JSInterpreter.ExecutionState.self)
    let cache = rawCacheSlot.assumingMemoryBound(to: JSTier2SpreadObjectCache.self)
    let values = rawValues.assumingMemoryBound(to: JSValue.self)
    let target = dstPtr.assumingMemoryBound(to: JSValue.self)

    let objectRef: Unmanaged<JSObject>? =
        state.pointee.interpreter.unsafelyUnwrapped._withUnsafeGuaranteedRef { vm -> Unmanaged<JSObject>? in
            guard source.realm === vm.realm else { return nil }
            let gen = vm.realm.shapes.generation.pointee
            let finalShape: JSShape
            let slotClass: UInt8
            let overrideMask: UInt64
            let s0: Int16
            let s1: Int16
            let s2: Int16
            let s3: Int16

            if cache.pointee.sourceShapeID == sourceShapeID,
                cache.pointee.generation == gen,
                let cachedShape = cache.pointee.targetShape
            {
                finalShape = cachedShape.takeUnretainedValue()
                slotClass = cache.pointee.slotClass
                overrideMask = cache.pointee.overrideMask
                s0 = cache.pointee.overrideSlot0
                s1 = cache.pointee.overrideSlot1
                s2 = cache.pointee.overrideSlot2
                s3 = cache.pointee.overrideSlot3
            } else {
                let propsBase = rawPropsBase.assumingMemoryBound(to: JSPropertyNode.self)
                let propIndices = rawPropIndices.assumingMemoryBound(to: Int32.self)
                var curShape = sourceShape
                var mask: UInt64 = 0
                var slotsOut: (Int16, Int16, Int16, Int16) = (-1, -1, -1, -1)
                for k in 0..<overrideCount {
                    let prop = (propsBase + Int(propIndices[k])).pointee
                    guard case .fixed(let name) = prop.key, let packed = name.packedASCII,
                        JSObject.arrayIndex(name) == nil
                    else { return nil }
                    let slotIdx: Int
                    if let existingIdx = curShape.index(packed: packed) {
                        let existingProp = curShape.property(at: existingIdx)
                        guard existingProp.attributes.isData,
                            existingProp.attributes.contains(.writable),
                            !existingProp.attributes.contains(.lazy)
                        else { return nil }
                        slotIdx = Int(existingProp.slot)
                        if slotIdx < sourceCount {
                            mask |= 1 << UInt64(slotIdx)
                        }
                    } else {
                        guard
                            let child = vm.realm.shapes.child(
                                of: curShape,
                                .add(.string(name), .plain),
                                origin: .fixed
                            )
                        else { return nil }
                        curShape = child
                        slotIdx = Int(curShape.slotCount) - 1
                    }
                    switch k {
                    case 0: slotsOut.0 = Int16(slotIdx)
                    case 1: slotsOut.1 = Int16(slotIdx)
                    case 2: slotsOut.2 = Int16(slotIdx)
                    default: slotsOut.3 = Int16(slotIdx)
                    }
                }
                guard curShape.id != 0 else { return nil }
                finalShape = curShape
                slotClass = JSSlotBuffer.sizeClass(for: Int(curShape.slotCount))
                overrideMask = mask
                (s0, s1, s2, s3) = slotsOut
                cache.pointee = JSTier2SpreadObjectCache(
                    sourceShapeID: sourceShapeID,
                    generation: gen,
                    targetShape: .passUnretained(finalShape),
                    slotClass: slotClass,
                    sourceSlotCount: UInt8(sourceCount),
                    overrideCount: UInt8(overrideCount),
                    overrideMask: mask,
                    overrideSlot0: s0,
                    overrideSlot1: s1,
                    overrideSlot2: s2,
                    overrideSlot3: s3
                )
            }

            let sourceSlots = source.storedValues.baseAddress
            let taken = vm.realm.takeOrdinaryObjectWithSlotsUnmanaged(
                prototype: vm.objectPrototype,
                shape: finalShape,
                slotClass: slotClass
            )
            let destSlots = taken?.slots ?? JSSlotBuffer.allocate(slotClass)

            var hasObject = false
            if sourceCount > 0, let sourceSlots {
                for idx in 0..<sourceCount where (overrideMask & (1 << UInt64(idx))) == 0 {
                    let src = sourceSlots + idx
                    let dst = destSlots + idx
                    if src.words.pointee.isReferenceFree {
                        dst.words.pointee = src.words.pointee
                    } else if src.isObject {
                        hasObject = true
                        _ = src.knownObject.retain()
                        dst.copyPayloadAndTag(from: src)
                    } else {
                        dst.initialize(to: src.pointee)
                    }
                }
            }

            let overrideArr: (Int16, Int16, Int16, Int16) = (s0, s1, s2, s3)
            for k in 0..<overrideCount {
                let dstIdx: Int =
                    switch k {
                    case 0: Int(overrideArr.0)
                    case 1: Int(overrideArr.1)
                    case 2: Int(overrideArr.2)
                    default: Int(overrideArr.3)
                    }
                // Check if a later override writes to the exact same slot (duplicate key); skip earlier.
                var overwrittenLater = false
                for later in (k + 1)..<overrideCount {
                    let laterIdx: Int =
                        switch later {
                        case 1: Int(overrideArr.1)
                        case 2: Int(overrideArr.2)
                        default: Int(overrideArr.3)
                        }
                    if laterIdx == dstIdx {
                        overwrittenLater = true
                        break
                    }
                }
                if overwrittenLater { continue }
                let src = values + k
                let dst = destSlots + dstIdx
                if src.words.pointee.isReferenceFree {
                    dst.words.pointee = src.words.pointee
                } else if src.isObject {
                    hasObject = true
                    _ = src.knownObject.retain()
                    dst.copyPayloadAndTag(from: src)
                } else {
                    dst.initialize(to: src.pointee)
                }
            }

            if let taken {
                vm.realm.addPooledOrdinary(taken.object, hasObjects: hasObject)
                return taken.object
            }
            let created = vm.makeObject(shape: finalShape, destSlots, slotClass)
            if hasObject {
                created.noteStored(UnsafeBufferPointer(start: destSlots, count: Int(finalShape.slotCount)))
            }
            return .passRetained(created)
        }

    guard let objRef = objectRef else { return false }
    let objWords = JSValueWords(
        payload: Double(bitPattern: UInt64(UInt(bitPattern: objRef.toOpaque()))),
        upper: 0,
        high: 0,
        tag: JSValueWords.objectTag
    )
    if target.isObject {
        let old = target.knownObject
        target.words.pointee = objWords
        releaseOrRecycleFast(old)
    } else {
        if !target.isPlain { target.end() }
        target.words.pointee = objWords
    }
    return true
}

private func jsJITTier2RetryNativeDirect(
    _ rawState: UnsafeMutableRawPointer,
    _ rawDirectPtr: UInt64,
    _ argsPtr: UnsafeRawPointer,
    _ argc: Int,
    _ resultPtr: UnsafeMutableRawPointer
) -> Bool {
    let state = rawState.assumingMemoryBound(to: JSInterpreter.ExecutionState.self)
    let remaining = state.pointee.stepsRemaining
    // Only retry when the 64-step bucket was low; otherwise the builtin genuinely bailed out.
    guard (remaining & 63) < 63 else { return false }
    do {
        try state.pointee.interpreter.unsafelyUnwrapped._withUnsafeGuaranteedRef { vm in
            try vm.step(count: (remaining & 63) + 1)
        }
    } catch {
        return false
    }
    let direct = unsafeBitCast(rawDirectPtr, to: JSDirectBody.self)
    return direct(argsPtr, argc, resultPtr, state.pointee.interpreter.unsafelyUnwrapped.toOpaque())
}

private func jsJITTier2StoreNamedDynamic(
    _ rawState: UnsafeMutableRawPointer,
    _ rawObj: UnsafeRawPointer,
    _ rawSlotCache: UnsafeMutableRawPointer,
    _ rawName: UnsafeRawPointer,
    _ rawVal: UnsafeRawPointer
) -> Bool {
    _ = rawState
    let basePtr = rawObj.assumingMemoryBound(to: JSValue.self)
    guard basePtr.isObject else { return false }
    let obj = basePtr.knownObject.takeUnretainedValue()
    guard obj.kind == .ordinary, !obj.isProxy, obj.hostProperties == nil else { return false }
    let slotCache = rawSlotCache.assumingMemoryBound(to: JSTier2DynamicNamedSlot.self)
    let src = rawVal.assumingMemoryBound(to: JSValue.self)
    let shapeID = obj.shapeID
    if shapeID != 0, slotCache.pointee.receiverShape == shapeID, slotCache.pointee.depth == 0 {
        let dstSlot = obj.cachedStorage(at: slotCache.pointee.slot)
        if src.words.pointee.isReferenceFree && dstSlot.words.pointee.isReferenceFree {
            dstSlot.words.pointee = src.words.pointee
            return true
        }
        if src.isObject {
            obj.noteStored(UnsafeBufferPointer(start: src, count: 1))
        }
        dstSlot.store(src.pointee)
        return true
    }
    let propName = rawName.assumingMemoryBound(to: JSPropertyName.self).pointee
    guard let packed = propName.packed else { return false }
    guard let idx = obj.shape.index(packed: packed) else { return false }
    let prop = obj.shape.property(at: idx)
    guard prop.attributes.isData, prop.attributes.contains(.writable),
        !prop.attributes.contains(.lazy)
    else { return false }
    if let observed = obj.observedShapeID(absence: false) {
        slotCache.pointee = JSTier2DynamicNamedSlot(
            receiverShape: observed,
            protoShape: .max,
            slot: prop.slot,
            depth: 0
        )
    }
    let dstSlot = obj.cachedStorage(at: prop.slot)
    if src.words.pointee.isReferenceFree && dstSlot.words.pointee.isReferenceFree {
        dstSlot.words.pointee = src.words.pointee
    } else {
        if src.isObject {
            obj.noteStored(UnsafeBufferPointer(start: src, count: 1))
        }
        dstSlot.store(src.pointee)
    }
    return true
}

private func jsJITTier2ObjectPlainKeyCount(_ rawObj: UnsafeRawPointer) -> Int32 {
    let objVal = rawObj.assumingMemoryBound(to: JSValue.self)
    guard objVal.isObject else { return -1 }
    guard
        let count = objVal.knownObject._withUnsafeGuaranteedRef({
            $0.countOrdinaryStringKeys(enumerableOnly: true)
        })
    else { return -1 }
    return Int32(count)
}

private func jsJITTier2CheckStringProtoDirect(
    _ rawState: UnsafeMutableRawPointer,
    _ expectedShapeID: UInt32,
    _ slotIndex: Int32,
    _ expectedDirect: UInt64
) -> Bool {
    let state = rawState.assumingMemoryBound(to: JSInterpreter.ExecutionState.self)
    return state.pointee.interpreter.unsafelyUnwrapped._withUnsafeGuaranteedRef { vm in
        let proto = vm.stringPrototype
        guard proto.shapeID == expectedShapeID else { return false }
        let slotPtr = proto.cachedStorage(at: UInt32(slotIndex))
        guard slotPtr.isObject else { return false }
        return slotPtr.knownObject._withUnsafeGuaranteedRef { fnObj in
            guard let direct = fnObj.directBody else { return false }
            return unsafeBitCast(direct, to: UInt64.self) == expectedDirect
        }
    }
}

private func jsJITTier2SpreadObject(
    _ rawState: UnsafeMutableRawPointer,
    _ rawTarget: UnsafeRawPointer,
    _ rawSource: UnsafeRawPointer
) -> Bool {
    let sourceVal = rawSource.assumingMemoryBound(to: JSValue.self)
    if sourceVal.words.pointee.tag == JSValueWords.undefinedTag {
        // Both `undefined` (payload 0) and `null` (payload 1) are no-ops for CopyDataProperties.
        return true
    }
    guard sourceVal.isObject else { return false }
    let targetVal = rawTarget.assumingMemoryBound(to: JSValue.self)
    guard targetVal.isObject else { return false }
    let target = targetVal.knownObject.takeUnretainedValue()
    let source = sourceVal.knownObject.takeUnretainedValue()
    return target.shareStored(of: source)
}

private func jsJITTier2DefineOwnData(
    _ rawState: UnsafeMutableRawPointer,
    _ rawTarget: UnsafeRawPointer,
    _ rawProperty: UnsafeRawPointer,
    _ rawValue: UnsafeRawPointer
) -> Bool {
    let targetVal = rawTarget.assumingMemoryBound(to: JSValue.self)
    guard targetVal.isObject else { return false }
    let target = targetVal.knownObject.takeUnretainedValue()
    guard target.kind == .ordinary, !target.isProxy, target.hostProperties == nil,
        target.shape.flags.contains(.allPlain)
    else { return false }
    let property = rawProperty.assumingMemoryBound(to: JSPropertyNode.self)
    guard case .fixed(let name) = property.pointee.key else { return false }
    let value = rawValue.assumingMemoryBound(to: JSValue.self).pointee
    let packed = name.packedASCII
    switch target.replaceData(name, packed: packed, value) {
    case .stored:
        return true
    case .absent:
        if target.extensible, target.storesName(packed) {
            target.appendData(name, value, origin: .fixed)
            return true
        }
        return false
    case .undecided:
        return false
    }
}

private func jsJITTier2RestObject(
    _ rawState: UnsafeMutableRawPointer,
    _ rawSource: UnsafeRawPointer,
    _ rawExcluded: UnsafeRawPointer?,
    _ excludedCount32: Int32,
    _ dstPtr: UnsafeMutableRawPointer
) -> Bool {
    let sourceVal = rawSource.assumingMemoryBound(to: JSValue.self)
    guard sourceVal.isObject else { return false }
    let source = sourceVal.knownObject.takeUnretainedValue()
    let count = Int(excludedCount32)
    guard count <= 8 else { return false }
    let state = rawState.assumingMemoryBound(to: JSInterpreter.ExecutionState.self)
    let target = dstPtr.assumingMemoryBound(to: JSValue.self)

    // Ultra-fast single inline-string excluded key path with pooled slot buffer + cached shape plan.
    if count == 1, let rawExcluded {
        let exclPtr = rawExcluded.assumingMemoryBound(to: JSValue.self)
        if let packed = exclPtr.words.pointee.inlinePackedASCII {
            let sourceShape = source.shape
            if sourceShape.kindClass == .ordinary,
                sourceShape.flags.contains(.allPlain),
                sourceShape.flags.isDisjoint(with: [.dictionary, .mayHoldIndexKeys, .hasSymbols]),
                source.shapeID != 0,
                source.hostProperties == nil,
                let sourceSlots = source.storedValues.baseAddress
            {
                let sourceCount = Int(sourceShape.count)
                if sourceCount > 0 && sourceCount <= 64 {
                    let fastResult: Unmanaged<JSObject>? =
                        state.pointee.interpreter.unsafelyUnwrapped._withUnsafeGuaranteedRef { vm in
                            guard source.realm === vm.realm,
                                let cached = vm.realm.lookupCopyStoredPlan(
                                    sourceShapeID: source.shapeID,
                                    excluded: packed
                                )
                            else { return nil }
                            let keptCount = Int(cached.keptCount)
                            if keptCount == 0 {
                                return .passRetained(vm.makeObject())
                            }
                            let slotClass = JSSlotBuffer.sizeClass(for: keptCount)
                            let skippedMask = cached.skippedMask
                            let properties = sourceShape.table.properties
                            if let taken = vm.realm.takeOrdinaryObjectWithSlotsUnmanaged(
                                prototype: vm.objectPrototype,
                                shape: cached.targetShape,
                                slotClass: slotClass
                            ) {
                                let destSlots = taken.slots
                                var hasObject = false
                                var written = 0
                                for idx in 0..<sourceCount where (skippedMask & (1 << UInt64(idx))) == 0 {
                                    let srcSlot = sourceSlots + Int(properties[idx].slot)
                                    let dstSlot = destSlots + written
                                    if srcSlot.words.pointee.isReferenceFree {
                                        dstSlot.words.pointee = srcSlot.words.pointee
                                    } else if srcSlot.isObject {
                                        hasObject = true
                                        _ = srcSlot.knownObject.retain()
                                        dstSlot.copyPayloadAndTag(from: srcSlot)
                                    } else {
                                        dstSlot.initialize(to: srcSlot.pointee)
                                    }
                                    written += 1
                                }
                                vm.realm.addPooledOrdinary(taken.object, hasObjects: hasObject)
                                return taken.object
                            }
                            return nil
                        }
                    if let objRef = fastResult {
                        let objWords = JSValueWords(
                            payload: Double(bitPattern: UInt64(UInt(bitPattern: objRef.toOpaque()))),
                            upper: 0,
                            high: 0,
                            tag: JSValueWords.objectTag
                        )
                        if target.isObject {
                            let old = target.knownObject
                            target.words.pointee = objWords
                            releaseOrRecycle(old)
                        } else {
                            if !target.isPlain { target.end() }
                            target.words.pointee = objWords
                        }
                        return true
                    }
                }
            }
        }
    }

    // General fast path: all excluded keys are strings (or symbols), using `copyStored` (which also populates the cache).
    var keys: [JSPropertyKey] = []
    keys.reserveCapacity(count)
    if let rawExcluded {
        let exclPtr = rawExcluded.assumingMemoryBound(to: JSValue.self)
        for idx in 0..<count {
            switch (exclPtr + idx).pointee {
            case .string(let s): keys.append(.string(s))
            case .symbol(let sym): keys.append(.symbol(sym))
            default: return false
            }
        }
    }
    let created: JSObject? = state.pointee.interpreter.unsafelyUnwrapped._withUnsafeGuaranteedRef { vm in
        let rest = vm.makeObject()
        let copied = keys.withUnsafeBufferPointer { rest.copyStored(of: source, excluding: $0) }
        return copied != nil ? rest : nil
    }
    guard let rest = created else { return false }
    if target.isObject {
        let old = target.knownObject
        target.initialize(to: .object(rest))
        releaseOrRecycle(old)
    } else {
        if !target.isPlain { target.end() }
        target.initialize(to: .object(rest))
    }
    return true
}

private func jsJITTier2CopyScope(
    _ rawState: UnsafeMutableRawPointer,
    _ rawFrame: UnsafeMutableRawPointer
) {
    let state = rawState.assumingMemoryBound(to: JSInterpreter.ExecutionState.self)
    let frame = rawFrame.assumingMemoryBound(to: JSFrame.self)
    let scope = frame.pointee.environment
    guard scope.registeredInRealm else { return }
    let copyRef: Unmanaged<JSScope>
    if let recycled = JSThreadHeap.takeScopeUnmanaged() {
        recycled._withUnsafeGuaranteedRef { $0.enter(scope.parent) }
        copyRef = recycled
    } else {
        copyRef = state.pointee.interpreter.unsafelyUnwrapped._withUnsafeGuaranteedRef { vm in
            .passRetained(vm.makeScope(parent: scope.parent))
        }
    }
    copyRef._withUnsafeGuaranteedRef { copy in
        copy.layoutID = scope.layoutID
        copy.hasDynamicLayout = scope.hasDynamicLayout
        copy.copyBindings(of: scope)
    }
    frame.pointee.scope = copyRef.toOpaque()
    Unmanaged.passUnretained(scope).release()
}

private func jsJITTier2NewFunction(
    _ rawState: UnsafeMutableRawPointer,
    _ rawFrame: UnsafeMutableRawPointer,
    _ funcIndex: Int32,
    _ dstPtr: UnsafeMutableRawPointer
) {
    let state = rawState.assumingMemoryBound(to: JSInterpreter.ExecutionState.self)
    let frame = rawFrame.assumingMemoryBound(to: JSFrame.self)
    let function = state.pointee.interpreter.unsafelyUnwrapped._withUnsafeGuaranteedRef { vm -> JSObject in
        let nodeRef = frame.pointee.code._withUnsafeGuaranteedRef { code in
            Unmanaged.passUnretained(code.functions[funcIndex].pointee)
        }
        let scopeRef = Unmanaged<JSScope>.fromOpaque(frame.pointee.scope)
        return nodeRef._withUnsafeGuaranteedRef { node in
            scopeRef._withUnsafeGuaranteedRef { scope in
                vm.makePooledFunction(node, scope: scope)
            }
        }
    }
    let dst = dstPtr.assumingMemoryBound(to: JSValue.self)
    if dst.isObject {
        let old = dst.knownObject
        dst.initialize(to: .object(function))
        releaseOrRecycle(old)
    } else {
        if !dst.isPlain { dst.end() }
        dst.initialize(to: .object(function))
    }
}

private func jsJITTier2AppendSubInt32(
    _ basePtr: UnsafeRawPointer,
    _ value: Int32,
    _ suffixPtr: UnsafeRawPointer,
    _ dstPtr: UnsafeMutableRawPointer
) {
    guard case .string(let text) = basePtr.assumingMemoryBound(to: JSValue.self).pointee,
        case .string(let suffix) = suffixPtr.assumingMemoryBound(to: JSValue.self).pointee
    else {
        preconditionFailure("tier2AppendSubInt32 requires string base and suffix")
    }
    let result = text.appending(JSString(String(value)), suffix)
    dstPtr.assumingMemoryBound(to: JSValue.self).store(.string(result))
}

private let tier2PrototypePacked = "prototype".packedASCII.unsafelyUnwrapped

private func jsJITTier2ResolveLazyFunctionCode(
    _ rawFn: UnsafeMutableRawPointer,
    _ expectedCode: UnsafeRawPointer
) -> Bool {
    let fn = Unmanaged<JSFunction>.fromOpaque(rawFn).takeUnretainedValue()
    guard !fn.isNative,
        let raw = fn.node?.compiledRaw,
        UnsafeRawPointer(raw) == expectedCode,
        let closure = fn.closure, !closure.hasWith
    else { return false }
    fn.code = Unmanaged.fromOpaque(raw)
    return true
}

private func jsJITTier2MathMinMaxArray(
    _ isMax: UInt8,
    _ arrPtr: UnsafeRawPointer,
    _ outResult: UnsafeMutablePointer<Double>
) -> Bool {
    let arr = Unmanaged<JSObject>.fromOpaque(arrPtr).takeUnretainedValue()
    guard arr.kind == .array, arr.elements.isComplete else { return false }
    let count = arr.arrayLength
    if count == 0 {
        outResult.pointee = isMax != 0 ? -Double.infinity : Double.infinity
        return true
    }
    let storage = arr.elements.storage(at: 0)
    var best = isMax != 0 ? -Double.infinity : Double.infinity
    var sawNaN = false
    for idx in 0..<count {
        let slot = storage + idx
        guard slot.words.pointee.tag == JSValueWords.numberTag else { return false }
        let v = slot.words.pointee.payload
        if v.isNaN {
            sawNaN = true
            continue
        }
        if !sawNaN {
            if isMax != 0 {
                if v > best || (v == 0 && best == 0 && v.sign == .plus) {
                    best = v
                }
            } else {
                if v < best || (v == 0 && best == 0 && v.sign == .minus) {
                    best = v
                }
            }
        }
    }
    outResult.pointee = sawNaN ? .nan : best
    return true
}

private func jsJITTier2AppendSpreadDense(
    _ rawState: UnsafeMutableRawPointer,
    _ dstPtr: UnsafeRawPointer,
    _ srcPtr: UnsafeRawPointer
) -> Bool {
    let dstVal = dstPtr.assumingMemoryBound(to: JSValue.self)
    let srcVal = srcPtr.assumingMemoryBound(to: JSValue.self)
    guard dstVal.isObject, srcVal.isObject else { return false }
    guard jsJITTier2CheckPristineArrayIter(rawState, srcVal.knownObject.toOpaque()) else { return false }
    let state = rawState.assumingMemoryBound(to: JSInterpreter.ExecutionState.self)
    return state.pointee.interpreter.unsafelyUnwrapped._withUnsafeGuaranteedRef { vm in
        dstVal.knownObject._withUnsafeGuaranteedRef { dst in
            srcVal.knownObject._withUnsafeGuaranteedRef { src in
                guard dst.kind == .array, dst.elements.isComplete, !dst.isProxy else { return false }
                let count = src.arrayLength
                guard count > 0 else { return true }
                let storage = src.elements.storage(at: 0)
                guard vm.appendsPlainly(count, to: dst) else { return false }
                dst.appendElements(UnsafeBufferPointer(start: storage, count: count))
                return true
            }
        }
    }
}

private func jsJITTier2CheckConstructTarget(
    _ valPtr: UnsafeRawPointer,
    _ expectedCode: UnsafeRawPointer,
    _ expectedSuperCode: UnsafeRawPointer?
) -> Bool {
    let val = valPtr.assumingMemoryBound(to: JSValue.self)
    guard val.isObject else { return false }
    return val.knownObject._withUnsafeGuaranteedRef { obj in
        guard let code = obj.enteredCode, UnsafeRawPointer(code.toOpaque()) == expectedCode else {
            return false
        }
        if let expectedSuperCode {
            guard let superObj = obj.prototypeRef?.takeUnretainedValue(),
                !superObj.isProxy,
                let superCode = superObj.enteredCode,
                UnsafeRawPointer(superCode.toOpaque()) == expectedSuperCode
            else { return false }
        }
        return true
    }
}

private func jsJITTier2LoadCtorPrototype(
    _ ctorPtr: UnsafeRawPointer,
    _ dstPtr: UnsafeMutableRawPointer
) -> Bool {
    let val = ctorPtr.assumingMemoryBound(to: JSValue.self)
    guard val.isObject else { return false }
    return val.knownObject._withUnsafeGuaranteedRef { obj in
        guard !obj.isProxy,
            case .object(let proto)? = obj.ownData(packed: tier2PrototypePacked)
        else { return false }
        dstPtr.assumingMemoryBound(to: JSValue.self).store(.object(proto))
        return true
    }
}

private func jsJITTier2AllocConstructed(
    _ rawState: UnsafeMutableRawPointer,
    _ ctorPtr: UnsafeRawPointer,
    _ protoPtr: UnsafeRawPointer,
    _ dstPtr: UnsafeMutableRawPointer
) {
    let state = rawState.assumingMemoryBound(to: JSInterpreter.ExecutionState.self)
    let ctorVal = ctorPtr.assumingMemoryBound(to: JSValue.self)
    let protoVal = protoPtr.assumingMemoryBound(to: JSValue.self)
    guard ctorVal.isObject, protoVal.isObject else {
        preconditionFailure("tier2AllocConstructed requires object ctor and proto")
    }
    let instance: JSObject = state.pointee.interpreter.unsafelyUnwrapped._withUnsafeGuaranteedRef { vm in
        ctorVal.knownObject._withUnsafeGuaranteedRef { ctor in
            protoVal.knownObject._withUnsafeGuaranteedRef { proto in
                let obj: JSObject
                if let pooled = vm.realm.takeOrdinaryObject(
                    prototype: proto,
                    shape: vm.realm.shapes.root(.ordinary)
                ) {
                    vm.realm.add(pooled)
                    obj = pooled
                } else {
                    obj = vm.makeObject(prototype: proto)
                }
                obj.reserveSlots(ctor.instanceSlots)
                return obj
            }
        }
    }
    let dst = dstPtr.assumingMemoryBound(to: JSValue.self)
    if !dst.isPlain { dst.end() }
    dst.initialize(to: .object(instance))
}

private func jsJITTier2AddOwnSlotFromCache(
    _ rawState: UnsafeMutableRawPointer,
    _ objPtr: UnsafeRawPointer,
    _ valPtr: UnsafeRawPointer,
    _ writeCachePtr: UnsafeMutableRawPointer,
    _ namePtr: UnsafeRawPointer,
    _ beforeAndAfterShapes: UInt64
) -> Bool {
    let state = rawState.assumingMemoryBound(to: JSInterpreter.ExecutionState.self)
    let objVal = objPtr.assumingMemoryBound(to: JSValue.self)
    guard objVal.isObject else { return false }
    let val = valPtr.assumingMemoryBound(to: JSValue.self).pointee
    let cache = writeCachePtr.assumingMemoryBound(to: JSWriteCache.self)
    let expectedBefore = UInt32(truncatingIfNeeded: beforeAndAfterShapes)
    let expectedAfter = UInt32(truncatingIfNeeded: beforeAndAfterShapes >> 32)
    return state.pointee.interpreter.unsafelyUnwrapped._withUnsafeGuaranteedRef { vm in
        let gen = vm.realm.shapes.generation.pointee
        return objVal.knownObject._withUnsafeGuaranteedRef { obj in
            if obj.addProperty(val, by: cache, gen) { return true }
            let matched =
                JSWriteCache.firstMatch(cache, obj.shapeID) { entry -> Bool? in
                    guard entry.pointee.kind == .add,
                        entry.pointee.generation == gen,
                        let next = entry.pointee.next,
                        let end = obj.end(of: JSWriteEntry.hops(of: entry), depth: entry.pointee.depth),
                        !entry.pointee.endsChain || end._withUnsafeGuaranteedRef({ $0.prototypeRef == nil })
                    else { return nil }
                    next._withUnsafeGuaranteedRef { obj.appendCached(val, reaching: $0) }
                    return true
                } ?? false
            if matched { return true }
            // After a GC shape-table prune bumps `generation`, refresh the write cache in-place
            // when `obj` still has `expectedBefore` and transitions cleanly to `expectedAfter`.
            guard obj.shapeID == expectedBefore else { return false }
            let propName = namePtr.assumingMemoryBound(to: JSPropertyName.self).pointee
            do {
                try vm.writeNamed(obj, propName.text, propName.packed, val, cache)
                return obj.shapeID == expectedAfter
            } catch {
                return false
            }
        }
    }
}

private func jsJITTier2InitClassField(
    _ rawState: UnsafeMutableRawPointer,
    _ objPtr: UnsafeRawPointer,
    _ ctorPtr: UnsafeRawPointer,
    _ isSuperAndFieldIdx: UInt64
) -> Bool {
    let state = rawState.assumingMemoryBound(to: JSInterpreter.ExecutionState.self)
    let objVal = objPtr.assumingMemoryBound(to: JSValue.self)
    let ctorVal = ctorPtr.assumingMemoryBound(to: JSValue.self)
    guard objVal.isObject, ctorVal.isObject else { return false }
    let isSuper = (isSuperAndFieldIdx >> 32) != 0
    let fieldIdx = Int(UInt32(truncatingIfNeeded: isSuperAndFieldIdx))
    return state.pointee.interpreter.unsafelyUnwrapped._withUnsafeGuaranteedRef { vm in
        objVal.knownObject._withUnsafeGuaranteedRef { obj in
            ctorVal.knownObject._withUnsafeGuaranteedRef { ctor in
                let owner: JSObject
                if isSuper {
                    guard let superObj = ctor.prototypeRef?.takeUnretainedValue() else { return false }
                    owner = superObj
                } else {
                    owner = ctor
                }
                guard let elements = owner.classElements,
                    fieldIdx >= 0 && fieldIdx < elements.fields.count,
                    obj.allowsPrivateElements
                else { return false }
                return elements.fields.withUnsafeMutableBufferPointer { fields in
                    obj.addConstantField(&fields.baseAddress.unsafelyUnwrapped[fieldIdx], vm.realm)
                }
            }
        }
    }
}

private func jsJITTier2InstanceOf(
    _ rawState: UnsafeMutableRawPointer,
    _ lhsPtr: UnsafeRawPointer,
    _ rhsPtr: UnsafeRawPointer
) -> Int8 {
    let lhsVal = lhsPtr.assumingMemoryBound(to: JSValue.self)
    let rhsVal = rhsPtr.assumingMemoryBound(to: JSValue.self)
    guard lhsVal.isObject, rhsVal.isObject else { return -1 }
    let state = rawState.assumingMemoryBound(to: JSInterpreter.ExecutionState.self)
    return state.pointee.interpreter.unsafelyUnwrapped._withUnsafeGuaranteedRef { vm in
        lhsVal.knownObject._withUnsafeGuaranteedRef { lhsObj in
            rhsVal.knownObject._withUnsafeGuaranteedRef { rhsObj in
                vm.tryOrdinaryInstanceOf(lhsObj, rhsObj)
            }
        }
    }
}

private func jsJITTier2ProtoInstanceOf(
    _ rawState: UnsafeMutableRawPointer,
    _ protoPtr: UnsafeRawPointer,
    _ rhsPtr: UnsafeRawPointer
) -> Int8 {
    let protoVal = protoPtr.assumingMemoryBound(to: JSValue.self)
    let rhsVal = rhsPtr.assumingMemoryBound(to: JSValue.self)
    guard protoVal.isObject, rhsVal.isObject else { return -1 }
    let state = rawState.assumingMemoryBound(to: JSInterpreter.ExecutionState.self)
    return state.pointee.interpreter.unsafelyUnwrapped._withUnsafeGuaranteedRef { vm in
        protoVal.knownObject._withUnsafeGuaranteedRef { startProto in
            rhsVal.knownObject._withUnsafeGuaranteedRef { constructor in
                guard !constructor.isProxy, constructor.isCallable,
                    constructor.hostProperties?.value == nil,
                    !constructor.shape.flags.contains(.hasSymbols)
                else { return -1 }
                if let native = constructor.asFunction?.native, case .bound = native.callee { return -1 }
                var meta = constructor.prototypeRef?.takeUnretainedValue()
                var metaRemaining = 8
                while let current = meta {
                    if current === vm.functionPrototype { break }
                    guard metaRemaining > 0, !current.isProxy,
                        current.hostProperties?.value == nil,
                        !current.shape.flags.contains(.hasSymbols)
                    else { return -1 }
                    metaRemaining -= 1
                    meta = current.prototypeRef?.takeUnretainedValue()
                }
                guard meta === vm.functionPrototype, !vm.functionPrototype.isProxy,
                    case .object(let expected)? = constructor.ownData(packed: tier2PrototypePacked)
                else { return -1 }
                var current: JSObject? = startProto
                var remaining = 128
                while let candidate = current {
                    if candidate === expected { return 1 }
                    guard remaining > 0, !candidate.isProxy else { return -1 }
                    remaining -= 1
                    current = candidate.prototypeRef?.takeUnretainedValue()
                }
                return 0
            }
        }
    }
}

private func jsJITTier2AppendSubstitution(
    _ rawState: UnsafeMutableRawPointer,
    _ rawFrame: UnsafeMutableRawPointer,
    _ wordAndConstIdx: UInt64,
    _ basePtr: UnsafeRawPointer,
    _ valPtr: UnsafeRawPointer,
    _ dstPtr: UnsafeMutableRawPointer,
    _ outFrame: UnsafeMutablePointer<UnsafeMutableRawPointer?>,
    _ outPC: UnsafeMutablePointer<UnsafePointer<Int32>?>
) -> Bool {
    let state = rawState.assumingMemoryBound(to: JSInterpreter.ExecutionState.self)
    let frame = rawFrame.assumingMemoryBound(to: JSFrame.self)
    let interpreter = state.pointee.interpreter.unsafelyUnwrapped
    let word = Int(wordAndConstIdx >> 32)
    let constIdx = Int(UInt32(truncatingIfNeeded: wordAndConstIdx))
    let (pc, suffixVal): (UnsafePointer<Int32>, JSValue) = frame.pointee.code._withUnsafeGuaranteedRef {
        code in
        (UnsafePointer(code.words + word), code.constants[constIdx])
    }
    guard case .string(var text) = basePtr.assumingMemoryBound(to: JSValue.self).pointee,
        case .string(let suffix) = suffixVal
    else {
        preconditionFailure("tier2AppendSubstitution requires string base and suffix")
    }
    do {
        frame.pointee.instruction = pc
        let subVal = valPtr.assumingMemoryBound(to: JSValue.self).pointee
        try interpreter._withUnsafeGuaranteedRef {
            try $0.appendSubstitution(subVal, suffix: suffix, to: &text)
        }
        dstPtr.assumingMemoryBound(to: JSValue.self).store(.string(text))
        return true
    } catch {
        let target = interpreter._withUnsafeGuaranteedRef { $0.recover(from: error, frame, pc) }
        outFrame.pointee = target.map { UnsafeMutableRawPointer($0) }
        outPC.pointee = target?.pointee.instruction
        return false
    }
}

private func jsJITTier2CallGeneric(
    _ rawState: UnsafeMutableRawPointer,
    _ rawFrame: UnsafeMutableRawPointer,
    _ rawDesc: UnsafeRawPointer,
    _ outFrame: UnsafeMutablePointer<UnsafeMutableRawPointer?>,
    _ outPC: UnsafeMutablePointer<UnsafePointer<Int32>?>
) -> Bool {
    let state = rawState.assumingMemoryBound(to: JSInterpreter.ExecutionState.self)
    let frame = rawFrame.assumingMemoryBound(to: JSFrame.self)
    let desc = rawDesc.assumingMemoryBound(to: JSJITTier2CallDesc.self).pointee
    let interpreter = state.pointee.interpreter.unsafelyUnwrapped
    let dst = desc.dstPtr.assumingMemoryBound(to: JSValue.self)
    let window = UnsafeMutableRawPointer(mutating: desc.windowPtr).assumingMemoryBound(to: JSValue.self)
    let receiverPtr = window + 1
    let argsBase = window + 2
    let argCount = Int(desc.argCount)
    let windowCount = argCount + 2
    var movedArgCount = 0
    defer {
        if !window.isPlain { window.end() }
        if !receiverPtr.isPlain { receiverPtr.end() }
        for i in movedArgCount..<argCount {
            let slot = argsBase + i
            if !slot.isPlain { slot.end() }
        }
    }

    do {
        frame.pointee.instruction = desc.pc
        let calleeVal: JSValue
        if desc.nameIndex >= 0 {
            let receiverVal = receiverPtr.pointee
            let resolved: JSValue? = frame.pointee.code._withUnsafeGuaranteedRef { code -> JSValue? in
                if desc.readCacheIndex >= 0, receiverPtr.isObject {
                    let cache = code.readCaches.start + Int(desc.readCacheIndex)
                    if let source = JSReadCache.findData(cache, of: receiverPtr.knownObject) {
                        return source.pointee
                    }
                }
                return nil
            }
            if let resolved {
                calleeVal = resolved
            } else {
                let propName = frame.pointee.code._withUnsafeGuaranteedRef {
                    $0.names[desc.nameIndex].pointee.text
                }
                calleeVal = try interpreter._withUnsafeGuaranteedRef { vm in
                    let obj = try vm.toObject(receiverVal)
                    return try vm.get(obj, .string(propName), receiver: receiverVal)
                }
            }
        } else {
            calleeVal = window.pointee
        }

        // Fast synchronous direct native body path (Math.sqrt, Math.abs, Math.imul, Array.push, etc.)
        let remaining = state.pointee.stepsRemaining
        if remaining & 63 >= 2, case .object(let fnObj) = calleeVal, let direct = fnObj.directBody {
            let arguments = UnsafeRawPointer(argsBase)
            var handled = false
            if dst.words.pointee.isReferenceFree {
                handled = direct(arguments, argCount, desc.dstPtr, interpreter.toOpaque())
            } else {
                var tmp = JSValueWords(payload: 0, upper: 0, high: 0, tag: JSValueWords.undefinedTag)
                let ok = withUnsafeMutablePointer(to: &tmp) { ptr in
                    direct(arguments, argCount, ptr, interpreter.toOpaque())
                }
                if ok {
                    dst.end()
                    dst.words.pointee = tmp
                    handled = true
                }
            }
            if handled {
                state.pointee.stepsRemaining = remaining &- 2
                return true
            }
        }

        let receiverVal = desc.isMethod != 0 ? receiverPtr.pointee : .undefined

        // Fast direct JS function path: move arguments straight from the Tier-2 call window into
        // the callee frame stack without allocating a temporary `[JSValue]` array or retaining args.
        if case .object(let fnObj) = calleeVal, let codeRef = fnObj.enteredCode {
            let result = try interpreter._withUnsafeGuaranteedRef { vm in
                try codeRef._withUnsafeGuaranteedRef { code in
                    let count =
                        code.entry.takesEveryArgument ? argCount : min(argCount, code.parameterCount)
                    return try vm.run(code, fnObj, count: count) { argsDst in
                        if count > 0 {
                            argsDst.moveInitialize(from: argsBase, count: count)
                            movedArgCount = count
                        }
                        return receiverVal
                    }
                }
            }
            dst.store(result)
            return true
        }

        var args: [JSValue] = []
        if argCount > 0 {
            args.reserveCapacity(argCount)
            for i in 0..<argCount {
                args.append((argsBase + i).pointee)
            }
        }
        let result = try interpreter._withUnsafeGuaranteedRef {
            try $0.call(calleeVal, this: receiverVal, args)
        }
        dst.store(result)
        return true
    } catch {
        let target = interpreter._withUnsafeGuaranteedRef { $0.recover(from: error, frame, desc.pc) }
        outFrame.pointee = target.map { UnsafeMutableRawPointer($0) }
        outPC.pointee = target?.pointee.instruction
        return false
    }
}

/// Tier-2 cold fallback for `.getPrivate` when `cache.privateName` or `object.shapeID` misses
/// (e.g. a class re-created inside a function on a new invocation). Updates `cache.remember(...)`
/// so subsequent iterations hit the inline ARM64 fast path with zero deopts.
private func jsJITTier2GetPrivate(
    _ rawState: UnsafeMutableRawPointer,
    _ rawScope: UnsafeRawPointer,
    _ rawSite: UnsafeMutableRawPointer,
    _ rawObj: UnsafeRawPointer,
    _ outVal: UnsafeMutableRawPointer
) -> Bool {
    let state = rawState.assumingMemoryBound(to: JSInterpreter.ExecutionState.self)
    guard let interpreter = state.pointee.interpreter else { return false }
    let scope = Unmanaged<JSScope>.fromOpaque(rawScope).takeUnretainedValue()
    let site = rawSite.assumingMemoryBound(to: JSEnvironmentSite.self)
    let base = rawObj.assumingMemoryBound(to: JSValue.self).pointee
    let dst = outVal.assumingMemoryBound(to: JSValue.self)
    do {
        let value: JSValue = try interpreter._withUnsafeGuaranteedRef { vm in
            let name = try vm.resolvePrivateName(site, from: scope)
            if case .object(let object) = base, let element = vm.privateData(name, of: object, site) {
                return object.cachedValue(at: element.slot)
            }
            return try vm.privateGet(base, name)
        }
        dst.store(value)
        return true
    } catch {
        return false
    }
}

/// Tier-2 cold fallback for `.setPrivate` when `cache.privateName`, `object.shapeID`, or
/// non-plain value/slot misses. Updates `cache.remember(...)` so subsequent iterations hit fast path.
private func jsJITTier2SetPrivate(
    _ rawState: UnsafeMutableRawPointer,
    _ rawScope: UnsafeRawPointer,
    _ rawSite: UnsafeMutableRawPointer,
    _ rawObj: UnsafeRawPointer,
    _ rawVal: UnsafeRawPointer
) -> Bool {
    let state = rawState.assumingMemoryBound(to: JSInterpreter.ExecutionState.self)
    guard let interpreter = state.pointee.interpreter else { return false }
    let scope = Unmanaged<JSScope>.fromOpaque(rawScope).takeUnretainedValue()
    let site = rawSite.assumingMemoryBound(to: JSEnvironmentSite.self)
    let base = rawObj.assumingMemoryBound(to: JSValue.self).pointee
    let value = rawVal.assumingMemoryBound(to: JSValue.self).pointee
    do {
        try interpreter._withUnsafeGuaranteedRef { vm in
            let name = try vm.resolvePrivateName(site, from: scope)
            if case .object(let object) = base, let element = vm.privateData(name, of: object, site),
                element.attributes.contains(.writable)
            {
                object.replacePrivateField(at: element.slot, value)
            } else {
                try vm.privateSet(base, name, value)
            }
        }
        return true
    } catch {
        return false
    }
}

/// Tier-2 cold fallback for `.hasPrivate` (`#field in obj`). Returns `1` (true), `0` (false),
/// or `-1` (exception -> deopt). Updates `cache.remember(...)` when `obj` has the private element.
private func jsJITTier2HasPrivate(
    _ rawState: UnsafeMutableRawPointer,
    _ rawScope: UnsafeRawPointer,
    _ rawSite: UnsafeMutableRawPointer,
    _ rawObj: UnsafeRawPointer
) -> Int8 {
    let state = rawState.assumingMemoryBound(to: JSInterpreter.ExecutionState.self)
    guard let interpreter = state.pointee.interpreter else { return -1 }
    let scope = Unmanaged<JSScope>.fromOpaque(rawScope).takeUnretainedValue()
    let site = rawSite.assumingMemoryBound(to: JSEnvironmentSite.self)
    let base = rawObj.assumingMemoryBound(to: JSValue.self).pointee
    do {
        let found: Bool = try interpreter._withUnsafeGuaranteedRef { vm in
            let name = try vm.resolvePrivateName(site, from: scope)
            if case .object(let object) = base {
                _ = vm.privateData(name, of: object, site)
            }
            if case .boolean(let b) = try vm.hasPrivate(name, in: base) {
                return b
            }
            return false
        }
        return found ? 1 : 0
    } catch {
        return -1
    }
}

/// Tier-2 cold refill for `.loadNamedDynamic` (objects whose shapes contain per-class-evaluation
/// private names and therefore change `shapeID` across invocations of an enclosing function).
/// Populates the 1-entry inline cache for own (depth 0) or prototype (depth 1) data properties.
private func jsJITTier2LoadNamedDynamic(
    _ rawState: UnsafeMutableRawPointer,
    _ rawObj: UnsafeRawPointer,
    _ rawSlotCache: UnsafeMutableRawPointer,
    _ rawName: UnsafeRawPointer,
    _ outVal: UnsafeMutableRawPointer
) -> Bool {
    _ = rawState
    let basePtr = rawObj.assumingMemoryBound(to: JSValue.self)
    guard basePtr.isObject else { return false }
    let obj = basePtr.knownObject.takeUnretainedValue()
    guard !obj.isProxy, obj.kind == .ordinary || obj.kind == .function else { return false }
    let propName = rawName.assumingMemoryBound(to: JSPropertyName.self).pointee
    guard let packed = propName.packed else { return false }
    let slotCache = rawSlotCache.assumingMemoryBound(to: JSTier2DynamicNamedSlot.self)
    let dst = outVal.assumingMemoryBound(to: JSValue.self)
    if let idx = obj.shape.index(packed: packed) {
        let prop = obj.shape.property(at: idx)
        guard prop.attributes.isData else { return false }
        if let shapeID = obj.observedShapeID(absence: false) {
            slotCache.pointee = JSTier2DynamicNamedSlot(
                receiverShape: shapeID,
                protoShape: .max,
                slot: prop.slot,
                depth: 0
            )
        }
        dst.store(obj.cachedValue(at: prop.slot))
        return true
    }
    if obj.kind == .function {
        let text = propName.text.text
        if text == "prototype" || text == "length" || text == "name" {
            return false
        }
    }
    var depth = 1
    var curProto = obj.prototype
    var proto1Shape: UInt32 = .max
    while let proto = curProto {
        guard !proto.isProxy, proto.hostProperties == nil,
            proto.kind == .ordinary || proto.kind == .function
        else { return false }
        if depth == 1 {
            proto1Shape = proto.observedShapeID(absence: false) ?? .max
        }
        if let pIdx = proto.shape.index(packed: packed) {
            let prop = proto.shape.property(at: pIdx)
            guard prop.attributes.isData else { return false }
            if depth == 1,
                let rShape = obj.observedShapeID(absence: false),
                proto1Shape != .max
            {
                slotCache.pointee = JSTier2DynamicNamedSlot(
                    receiverShape: rShape,
                    protoShape: proto1Shape,
                    slot: prop.slot,
                    depth: 1,
                    protoShape2: .max
                )
            } else if depth == 2,
                let rShape = obj.observedShapeID(absence: false),
                proto1Shape != .max,
                let p2Shape = proto.observedShapeID(absence: false)
            {
                slotCache.pointee = JSTier2DynamicNamedSlot(
                    receiverShape: rShape,
                    protoShape: proto1Shape,
                    slot: prop.slot,
                    depth: 2,
                    protoShape2: p2Shape
                )
            }
            dst.store(proto.cachedValue(at: prop.slot))
            return true
        }
        curProto = proto.prototype
        depth += 1
    }
    if obj.hostProperties == nil {
        dst.store(.undefined)
        return true
    }
    return false
}

/// Synchronous Tier-2 fallback for `.construct` bytecodes (e.g. `new Account()`, `new Array(500)`,
/// `new Int32Array(64)` in `bb0` before a hot loop). Invokes `interpreter.construct` in-frame so
/// execution stays in Tier-2 and enters the hot loop at iteration 0 without needing mid-loop OSR.
private func jsJITTier2ConstructFallback(
    _ rawState: UnsafeMutableRawPointer,
    _ rawFrame: UnsafeMutableRawPointer,
    _ pc: UnsafePointer<Int32>,
    _ outFrame: UnsafeMutablePointer<UnsafeMutableRawPointer?>,
    _ outPC: UnsafeMutablePointer<UnsafePointer<Int32>?>
) -> Bool {
    let state = rawState.assumingMemoryBound(to: JSInterpreter.ExecutionState.self)
    let frame = rawFrame.assumingMemoryBound(to: JSFrame.self)
    guard let interpreter = state.pointee.interpreter else {
        outFrame.pointee = nil
        outPC.pointee = nil
        return false
    }
    let registers = frame.pointee.registers
    let dst = pc.register(1, registers)
    let window = pc.register(2, registers)
    let argCount = Int(pc[3])
    do {
        frame.pointee.instruction = pc
        let ctorVal = window.pointee
        var args: [JSValue] = []
        if argCount > 0 {
            args.reserveCapacity(argCount)
            for i in 0..<argCount {
                args.append((window + 2 + i).pointee)
            }
        }
        let constructed: JSValue = try interpreter._withUnsafeGuaranteedRef { vm in
            guard case .object(let ctorObj) = ctorVal, JSInterpreter.isConstructor(ctorObj) else {
                throw JSError.type("value is not a constructor")
            }
            return try vm.construct(ctorObj, args)
        }
        dst.store(constructed)
        outFrame.pointee = rawFrame
        outPC.pointee = pc + 4
        return true
    } catch {
        let target = interpreter._withUnsafeGuaranteedRef { $0.recover(from: error, frame, pc) }
        outFrame.pointee = target.map { UnsafeMutableRawPointer($0) }
        outPC.pointee = target?.pointee.instruction
        return false
    }
}
