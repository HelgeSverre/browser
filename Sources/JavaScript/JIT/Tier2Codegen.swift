#if arch(arm64) && os(macOS)

    /// ARM64 optimizing code generator for the Tier-2 SSA JIT.
    ///
    /// Lowers an optimized `IRFunction` and its `Tier2RegAlloc.Allocation` into native ARM64 machine
    /// code inside `JSJITCodePool`, along with a `JSJITDeoptTable` mapping every cold deopt stub
    /// back to exact root and nested inlined JS frame state.
    ///
    /// ## Entry Signature (`JSJITTrampoline`)
    /// `(@convention(c)) (x0: state, x1: frame, x2: targetAddr, x3: outFrame, x4: outPC, x5: runtime) -> Bool`
    ///
    /// ## Pinned Register ABI
    /// - `x19`: `ExecutionState*`
    /// - `x20`: `JSFrame*`
    /// - `x21`: `frame->registers` (`JSValue*`)
    /// - `x22`: `code->constants` (`JSValue*`)
    /// - `x25`: `outFrame` (`UnsafeMutableRawPointer?*`)
    /// - `x26`: `outPC` (`UnsafePointer<Int32>?*`)
    /// - `x28`: `runtime` (`JSJITRuntime*`)
    /// - `x18`: NEVER touched.
    enum Tier2Codegen {
        struct CompiledFunction {
            let entry: UnsafeRawPointer
            let deoptTable: JSJITDeoptTable
            let codeBytes: Int
            let inlinedCalls: Int
        }

        private static let allTypedKinds: [JSTypedElementKind] = JSTypedElementKind.allCases

        /// Returns cached static Tier-2 eligibility and `.loop` backedge count for `code`,
        /// computing both in a single O(N) bytecode scan when not yet cached on `code.tier2Feedback`.
        static func staticProfileInfo(_ code: JSBytecode) -> (eligible: Bool, loopCount: Int) {
            if let fb = code.tier2Feedback,
                let eligible = fb.cachedMayBeEligible,
                fb.cachedLoopCount >= 0
            {
                return (eligible, fb.cachedLoopCount)
            }
            let info = computeStaticProfileInfo(code)
            if let fb = code.tier2Feedback {
                fb.cachedMayBeEligible = info.eligible
                fb.cachedLoopCount = info.loopCount
            }
            return info
        }

        /// Counts the number of `.loop` backedges in `code` (used to size warmup profiling bursts).
        static func loopCount(in code: JSBytecode) -> Int {
            if let fb = code.tier2Feedback, fb.cachedLoopCount >= 0 {
                return fb.cachedLoopCount
            }
            return staticProfileInfo(code).loopCount
        }

        /// Cheap O(N) static pre-filter run before warmup profiling to immediately rule out
        /// functions that Tier-2 IR/codegen cannot compile or would never profit from.
        static func mayBeEligible(_ code: JSBytecode) -> Bool {
            staticProfileInfo(code).eligible
        }

        private static func computeStaticProfileInfo(
            _ code: JSBytecode
        ) -> (eligible: Bool, loopCount: Int) {
            guard code.wordCount > 0 && code.wordCount <= 1500 else { return (false, 0) }
            if code.entry.isAsync || code.entry.isGenerator || code.entry.isAsyncGenerator {
                return (false, 0)
            }
            if code.entry.takesArguments || code.entry.takesRest || code.entry.forwardsArguments {
                return (false, 0)
            }
            if code.entry.isDerived { return (false, 0) }

            // Collect `.finally` handler body ranges up front so functions with loops inside
            // `finally` blocks are rejected before warmup profiling or IR construction.
            var finallyRanges: [(start: Int, end: Int, reg: Int32)] = []
            if code.handlers.count > 0 {
                for hIdx in 0..<code.handlers.count {
                    let h = code.handlers.start[hIdx]
                    if h.kind == .finally {
                        finallyRanges.append(
                            (start: Int(h.target), end: code.wordCount, reg: h.register)
                        )
                    }
                }
            }

            var loopCount = 0
            var loopHeaders: [Int] = []
            var callCount = 0
            var hasLoopFreeDisqualifier = false
            var word = 0
            while word < code.wordCount {
                guard let insn = code.instruction(at: word) else { return (false, 0) }
                let op = insn.opcode
                if Tier2IRBuilder.isUnsupportedOpcode(op) { return (false, 0) }
                switch op {
                case .pushWith, .getSuperConstructor, .getSuper,
                    .setSuper, .bindThis, .bindOuterThis,
                    .forInStart, .forInNext:
                    return (false, 0)
                case .loop:
                    loopCount += 1
                    if !finallyRanges.isEmpty, let back = insn.operands.first?.word {
                        loopHeaders.append(insn.start + Int(back))
                    }
                case .endFinally:
                    if !finallyRanges.isEmpty, let reg = insn.operands.first?.word {
                        for idx in finallyRanges.indices
                        where finallyRanges[idx].end == code.wordCount
                            && finallyRanges[idx].reg == reg
                            && insn.start >= finallyRanges[idx].start
                        {
                            finallyRanges[idx].end = insn.end
                        }
                    }
                case .call, .callMethod, .callNamed:
                    callCount += 1
                case .newObject, .newObjectFromPlan, .newArray, .newFunction, .construct,
                    .pushScope, .popScope, .copyScope, .getOuterThis,
                    .newRegExp, .deleteMember, .deleteVariable, .defineComputedProperty,
                    .beginClass, .finishClass, .classKey,
                    .getIterator, .iteratorNext, .typeOf, .typeOfVariable, .isIn:
                    hasLoopFreeDisqualifier = true
                default:
                    break
                }
                word = insn.end
            }
            if !finallyRanges.isEmpty && !loopHeaders.isEmpty {
                for header in loopHeaders {
                    for r in finallyRanges where header >= r.start && header < r.end {
                        return (false, 0)
                    }
                }
            }
            let eligible = loopCount > 0 || (callCount >= 2 && !hasLoopFreeDisqualifier)
            return (eligible, loopCount)
        }

        /// Result of the cheap O(N) pre-IR bytecode + feedback filter run before `Tier2IRBuilder.build`.
        enum PreIRDecision {
            case eligible
            case rejectTemporary
            case rejectPermanent
        }

        /// Returns whether a `.callNamed` instruction at `insn` has feedback or IC observations
        /// that allow `Tier2IRBuilder` to lower it to a fast non-`callGeneric` op.
        private static func isKnownFastCallNamed(
            _ insn: JSInstruction,
            in code: JSBytecode,
            feedback: JSTier2Feedback
        ) -> Bool {
            let w = insn.start
            if feedback.monomorphicCallee(at: w) != nil
                || feedback.monomorphicNativeDirect(at: w) != nil
                || feedback.monomorphicMathIntrinsic(at: w) != nil
                || !feedback.polymorphicCallees(at: w).isEmpty
            {
                return true
            }
            let ops = insn.operands
            guard ops.count >= 5 else { return false }
            let argc = Int(ops[2].word)
            let nameIdx = ops[3].word
            let cacheIdx = Int(ops[4].word) / MemoryLayout<JSReadCache>.stride
            let propName = code.names[nameIdx].pointee.text.text
            let mask: IRTypeMask = feedback.observedTypes(at: w)
            if propName == "charCodeAt", argc == 1, mask.isOnlyString { return true }
            if mask.isOnlyString, feedback.stringPrototypeDirect(named: propName) != nil {
                return true
            }
            if (propName == "push" && argc == 1) || (propName == "pop" && argc == 0),
                feedback.monomorphicArrayIntrinsic(at: w, cacheIndex: cacheIdx, propName: propName)
                    != nil
            {
                return true
            }
            return false
        }

        /// Cheap O(N) pre-IR filter inspecting bytecode structure and accumulated `JSTier2Feedback`
        /// BEFORE `Tier2IRBuilder.build` constructs SSA IR, liveness, phis, and deopt snapshots.
        ///
        /// Rejects functions whose observed runtime feedback or loop structure already guarantees
        /// `isPotentiallyEligibleBeforeInline` / `isEligible` will decline them.
        static func preIRCheck(
            _ code: JSBytecode,
            feedback: JSTier2Feedback
        ) -> PreIRDecision {
            guard code.wordCount > 0 && code.wordCount <= 1500 else { return .rejectPermanent }

            // Linear instruction scan: collect instructions, basic-block leaders, `.loop` backedges,
            // and quick flags for `.newArray` / dense-array observations.
            var instructions: [JSInstruction] = []
            instructions.reserveCapacity(max(16, code.wordCount / 3))
            var leaders = Set<Int>([0])
            var loopBackedges: [(insnIdx: Int, headerWord: Int)] = []
            var hasNewArray = false
            var hasAnyDenseArrayObs = false
            var hasIteratorNext = false
            var word = 0
            while word < code.wordCount {
                guard let insn = code.instruction(at: word) else { return .rejectPermanent }
                let idx = instructions.count
                instructions.append(insn)
                let op = insn.opcode
                switch op {
                case .loop:
                    if let back = insn.operands.first?.word {
                        let header = insn.start + Int(back)
                        leaders.insert(header)
                        loopBackedges.append((insnIdx: idx, headerWord: header))
                    }
                    if insn.end < code.wordCount { leaders.insert(insn.end) }
                case .newArray:
                    hasNewArray = true
                case .iteratorNext:
                    hasIteratorNext = true
                    let mask: IRTypeMask = feedback.observedTypes(at: insn.start)
                    if !mask.isEmpty && !mask.isOnlyDenseArray {
                        return .rejectPermanent
                    }
                case .getElement, .setElement, .getLength, .getIterator:
                    if feedback.observedElementKind(at: insn.start) == .denseArray {
                        hasAnyDenseArrayObs = true
                    }
                default:
                    break
                }
                if let targets = code.targets(of: insn), !targets.isEmpty {
                    for target in targets {
                        leaders.insert(target)
                    }
                    if insn.end < code.wordCount { leaders.insert(insn.end) }
                } else if !op.format.continues && insn.end < code.wordCount {
                    leaders.insert(insn.end)
                }
                word = insn.end
            }

            // Every `.iteratorNext` without dense-array feedback or a statically known dense array
            // lowers to a branching `runtimeFallback`, which `isEligible` unconditionally rejects.
            if hasIteratorNext && !hasNewArray && !hasAnyDenseArrayObs {
                var allDense = true
                for insn in instructions where insn.opcode == .iteratorNext {
                    let mask: IRTypeMask = feedback.observedTypes(at: insn.start)
                    if !mask.isOnlyDenseArray {
                        allDense = false
                        break
                    }
                }
                if !allDense {
                    return .rejectTemporary
                }
            }

            // Loop-free functions (`loopBackedges.isEmpty`): `isEligible` requires at least two
            // inlined calls or a direct self-recursive call, zero slow fallbacks, zero generic
            // calls, and no string length/narrow-byte helper.
            if loopBackedges.isEmpty {
                var potentialInlines = 0
                var selfCalls = 0
                for insn in instructions {
                    let w = insn.start
                    switch insn.opcode {
                    case .getLength:
                        if feedback.observedElementKind(at: w) == .string {
                            return .rejectPermanent
                        }
                    case .call, .callMethod:
                        let isMethod = insn.opcode == .callMethod
                        if let mono = feedback.monomorphicCallee(at: w) {
                            if mono === code {
                                selfCalls += 1
                            } else {
                                potentialInlines += 1
                            }
                        } else if feedback.monomorphicBoundCallee(at: w) != nil
                            || (isMethod && feedback.isForwardingCall(at: w))
                            || feedback.isForwardingApply(at: w)
                        {
                            potentialInlines += 1
                        } else if feedback.monomorphicNativeDirect(at: w) != nil
                            || (isMethod && feedback.monomorphicMathIntrinsic(at: w) != nil)
                        {
                            break
                        } else if feedback.hasAnyCalleeObservation(at: w) {
                            return .rejectPermanent
                        }
                    case .callNamed:
                        if let mono = feedback.monomorphicCallee(at: w) {
                            if mono === code {
                                selfCalls += 1
                            } else {
                                potentialInlines += 1
                            }
                        } else if !feedback.polymorphicCallees(at: w).isEmpty {
                            potentialInlines += 1
                        } else if isKnownFastCallNamed(insn, in: code, feedback: feedback) {
                            break
                        } else if feedback.hasAnyCalleeObservation(at: w) {
                            return .rejectPermanent
                        }
                    case .getNamed:
                        if insn.operands.count >= 4 {
                            let cacheIdx = Int(insn.operands[3].word) / MemoryLayout<JSReadCache>.stride
                            if let entry = feedback.monomorphicReadEntry(at: cacheIdx),
                                entry.kind == .getter
                            {
                                potentialInlines += 1
                            }
                        }
                    case .setNamed:
                        if insn.operands.count >= 4 {
                            let cacheIdx = Int(insn.operands[3].word) / MemoryLayout<JSWriteCache>.stride
                            if feedback.monomorphicSetterEntry(at: cacheIdx) != nil {
                                potentialInlines += 1
                            }
                        }
                    case .construct:
                        if feedback.monomorphicConstructSite(at: w) != nil {
                            potentialInlines += 1
                        }
                    default:
                        break
                    }
                }
                if potentialInlines < 2 && selfCalls == 0 {
                    return .rejectTemporary
                }
                return .eligible
            }

            // Build lightweight bytecode basic blocks and natural loops via backward BFS from each
            // `.loop` backedge to its header (mirrors `IRFunction.ensureCFGAndLoops` without SSA).
            for hIdx in 0..<code.handlers.count {
                let h = code.handlers.start[hIdx]
                leaders.insert(Int(h.target))
            }
            var blockStartInsn: [Int] = []
            var blockEndInsn: [Int] = []
            var blockByWord: [Int: Int] = [:]
            blockByWord.reserveCapacity(leaders.count)
            for idx in instructions.indices {
                let w = instructions[idx].start
                if leaders.contains(w) {
                    if !blockStartInsn.isEmpty {
                        blockEndInsn.append(idx)
                    }
                    blockByWord[w] = blockStartInsn.count
                    blockStartInsn.append(idx)
                }
            }
            if !blockStartInsn.isEmpty {
                blockEndInsn.append(instructions.count)
            }
            let numBlocks = blockStartInsn.count
            guard numBlocks > 0 else { return .rejectPermanent }

            var preds: [[Int]] = Array(repeating: [], count: numBlocks)
            var backedgeBlocks: [(backBlock: Int, headerBlock: Int)] = []
            for b in 0..<numBlocks {
                let lastInsn = instructions[blockEndInsn[b] - 1]
                let op = lastInsn.opcode
                if op == .loop, let back = lastInsn.operands.first?.word {
                    let headerWord = lastInsn.start + Int(back)
                    if let hdr = blockByWord[headerWord] {
                        preds[hdr].append(b)
                        backedgeBlocks.append((backBlock: b, headerBlock: hdr))
                    }
                    if lastInsn.end < code.wordCount, let fall = blockByWord[lastInsn.end] {
                        preds[fall].append(b)
                    }
                } else if let targets = code.targets(of: lastInsn), !targets.isEmpty {
                    for target in targets {
                        if let tBlk = blockByWord[target] {
                            preds[tBlk].append(b)
                        }
                    }
                    if op.format.continues, lastInsn.end < code.wordCount,
                        let fall = blockByWord[lastInsn.end]
                    {
                        preds[fall].append(b)
                    }
                } else if op.format.continues, lastInsn.end < code.wordCount,
                    let fall = blockByWord[lastInsn.end]
                {
                    preds[fall].append(b)
                }
            }

            // Merge natural loops sharing a header block and compute exact `blockLoopDepth`.
            var loopBodiesByHeader: [Int: Set<Int>] = [:]
            for edge in backedgeBlocks {
                var body = loopBodiesByHeader[edge.headerBlock] ?? Set<Int>([edge.headerBlock])
                if !body.contains(edge.backBlock) {
                    var stack = [edge.backBlock]
                    body.insert(edge.backBlock)
                    while let cur = stack.popLast() {
                        for p in preds[cur] where !body.contains(p) {
                            body.insert(p)
                            stack.append(p)
                        }
                    }
                }
                loopBodiesByHeader[edge.headerBlock] = body
            }
            guard !loopBodiesByHeader.isEmpty else { return .eligible }

            // Compute loop depths (number of natural loops containing each header/block).
            var blockLoopDepth = [Int](repeating: 0, count: numBlocks)
            for body in loopBodiesByHeader.values {
                for b in body {
                    blockLoopDepth[b] += 1
                }
            }

            // Check whether `code.constants` has any single-character string constant (used to
            // allow single-char string comparisons like `c >= "0"` that fold in Pass 2).
            var hasSingleCharStringConst: Bool? = nil
            func codeHasSingleCharStringConst() -> Bool {
                if let cached = hasSingleCharStringConst { return cached }
                for i in 0..<code.constantCount {
                    if case .string(let s) = code.constants[i], s.text.utf16.count == 1 {
                        hasSingleCharStringConst = true
                        return true
                    }
                }
                hasSingleCharStringConst = false
                return false
            }

            // Scan every block with `loopDepth > 0` for permanently disqualifying feedback/opcodes.
            var blockBlocked = [Bool](repeating: false, count: numBlocks)
            var blockOwnBlocked = [Int](repeating: 0, count: numBlocks)
            var blockHasUnobservedPlainCall = [Bool](repeating: false, count: numBlocks)
            var blockHasTypedArray = [Bool](repeating: false, count: numBlocks)

            for b in 0..<numBlocks where blockLoopDepth[b] > 0 {
                var ownBlocked = 0
                for idx in blockStartInsn[b]..<blockEndInsn[b] {
                    let insn = instructions[idx]
                    let w = insn.start
                    switch insn.opcode {
                    case .add, .subtract, .multiply, .divide, .remainder, .power,
                        .bitwiseAnd, .bitwiseOr, .bitwiseXor, .leftShift, .rightShift,
                        .unsignedRightShift, .negate, .bitwiseNot,
                        .addNumber, .subtractNumber, .multiplyNumber, .divideNumber,
                        .remainderNumber, .bitwiseAndNumber, .bitwiseOrNumber, .bitwiseXorNumber,
                        .leftShiftNumber, .rightShiftNumber, .unsignedRightShiftNumber,
                        .increment, .decrement:
                        let mask: IRTypeMask = feedback.observedTypes(at: w)
                        if !mask.isEmpty && !mask.isOnlyNumber {
                            return .rejectPermanent
                        }
                    case .toNumber, .toNumeric:
                        let mask: IRTypeMask = feedback.observedTypes(at: w)
                        if !mask.isEmpty && !mask.isOnlyNumber && !mask.isOnlyString {
                            return .rejectPermanent
                        }
                    case .less, .greater, .lessOrEqual, .greaterOrEqual,
                        .jumpIfLess, .jumpIfNotLess, .jumpIfGreater, .jumpIfNotGreater,
                        .jumpIfLessOrEqual, .jumpIfNotLessOrEqual,
                        .jumpIfGreaterOrEqual, .jumpIfNotGreaterOrEqual,
                        .jumpIfLessNumber, .jumpIfNotLessNumber,
                        .jumpIfGreaterNumber, .jumpIfNotGreaterNumber,
                        .jumpIfLessOrEqualNumber, .jumpIfNotLessOrEqualNumber,
                        .jumpIfGreaterOrEqualNumber, .jumpIfNotGreaterOrEqualNumber:
                        let mask: IRTypeMask = feedback.observedTypes(at: w)
                        if !mask.isEmpty && !mask.isOnlyNumber {
                            if !(mask.isOnlyString && codeHasSingleCharStringConst()) {
                                return .rejectPermanent
                            }
                        }
                    case .beginClass, .finishClass, .classKey:
                        return .rejectPermanent
                    case .call, .callMethod:
                        // `jsJITCallSlow` marks direct native calls as megamorphic before
                        // `profileTier2Burst` populates `nativeDirectSites`/`forwardingCallSites`;
                        // only treat call-site observations as permanent blocks after >= 1 sample.
                        let isMethod = insn.opcode == .callMethod
                        if feedback.profileSamples > 0,
                            feedback.hasAnyCalleeObservation(at: w),
                            feedback.monomorphicCallee(at: w) == nil,
                            feedback.monomorphicNativeDirect(at: w) == nil,
                            !(isMethod && feedback.monomorphicMathIntrinsic(at: w) != nil),
                            !(isMethod && feedback.isForwardingCall(at: w)),
                            !feedback.isForwardingApply(at: w),
                            feedback.monomorphicBoundCallee(at: w) == nil
                        {
                            blockBlocked[b] = true
                            ownBlocked += 1
                        } else if !isMethod,
                            feedback.monomorphicCallee(at: w) == nil,
                            feedback.monomorphicNativeDirect(at: w) == nil,
                            !feedback.isForwardingApply(at: w),
                            feedback.monomorphicBoundCallee(at: w) == nil
                        {
                            blockHasUnobservedPlainCall[b] = true
                        }
                    case .callNamed:
                        if feedback.profileSamples > 0,
                            feedback.hasAnyCalleeObservation(at: w),
                            !isKnownFastCallNamed(insn, in: code, feedback: feedback)
                        {
                            blockBlocked[b] = true
                            ownBlocked += 1
                        }
                    case .deleteMember, .deleteVariable, .dispose, .getDisposer,
                        .newRegExp, .defineComputedProperty:
                        blockBlocked[b] = true
                        ownBlocked += 1
                    case .getElement, .setElement:
                        if feedback.observedElementKind(at: w) == .typedArray {
                            blockHasTypedArray[b] = true
                        }
                    default:
                        break
                    }
                }
                blockOwnBlocked[b] = ownBlocked
            }

            var maxPotentiallyCleanDepth = 0
            var hasTypedArrayLoop = false
            var ownBlockedByDepth: [Int: Int] = [:]
            var maxTempCleanDepth = 0
            var maxTempDirtyCallDepth = 0
            var hasTempCleanTypedArrayLoop = false
            for (hdr, body) in loopBodiesByHeader {
                let depth = blockLoopDepth[hdr]
                var isBlocked = false
                var hasUnobservedCall = false
                var hasTyped = false
                for b in body {
                    if blockBlocked[b] { isBlocked = true }
                    if blockHasUnobservedPlainCall[b] { hasUnobservedCall = true }
                    if blockHasTypedArray[b] { hasTyped = true }
                    if blockLoopDepth[b] == depth {
                        ownBlockedByDepth[depth, default: 0] += blockOwnBlocked[b]
                    }
                }
                if !isBlocked {
                    maxPotentiallyCleanDepth = max(maxPotentiallyCleanDepth, depth)
                    if hasTyped { hasTypedArrayLoop = true }
                    if !hasUnobservedCall {
                        maxTempCleanDepth = max(maxTempCleanDepth, depth)
                        if hasTyped { hasTempCleanTypedArrayLoop = true }
                    } else {
                        maxTempDirtyCallDepth = max(maxTempDirtyCallDepth, depth)
                    }
                }
            }
            guard maxPotentiallyCleanDepth > 0 else { return .rejectPermanent }
            var outerBlocked = 0
            for (d, c) in ownBlockedByDepth where d < maxPotentiallyCleanDepth {
                outerBlocked += c
            }
            if outerBlocked > 4 && !hasTypedArrayLoop { return .rejectPermanent }
            // An unobserved plain `.call` inside a loop always lowers to `.callGeneric`, which
            // `isPotentiallyEligibleAfterSpecialize` rejects when its loop depth >= max clean
            // depth (unless a clean TypedArray loop exists at the same depth). Bail out in O(N)
            // before IR construction and wait for another profiling burst.
            if maxTempCleanDepth == 0
                || maxTempDirtyCallDepth > maxTempCleanDepth
                || (maxTempDirtyCallDepth == maxTempCleanDepth && !hasTempCleanTypedArrayLoop)
            {
                return .rejectTemporary
            }
            return .eligible
        }

        /// Fast pre-inlining filter run before `inlineSpeculative` so functions whose loops are
        /// already permanently disqualified (observed non-inlinable native/polymorphic calls,
        /// observed non-numeric generic arithmetic/comparisons, or unsupported loop fallbacks)
        /// skip inlining and all downstream optimization passes completely.
        static func isPotentiallyEligibleBeforeInline(_ fn: IRFunction) -> Bool {
            guard !fn.blocks.isEmpty else { return false }
            let rootCode = fn.rootCode
            guard let fb = rootCode.tier2Feedback else { return true }
            if fn.loops.isEmpty { return true }

            var blockBlocked = Set<Int>()
            var blockHasTypedArray = Set<Int>()
            var blockOwnBlockedCount: [Int: Int] = [:]

            for block in fn.blocks where block.loopDepth > 0 {
                var ownBlocked = 0
                for inst in block.instructions {
                    switch inst.op {
                    case .callGeneric(_, _, _, let isMethod, _, _, _, _, _):
                        let w = inst.bytecodeWord
                        if fb.hasAnyCalleeObservation(at: w),
                            fb.monomorphicCallee(at: w) == nil,
                            fb.monomorphicNativeDirect(at: w) == nil,
                            !(isMethod && fb.isForwardingCall(at: w)),
                            !fb.isForwardingApply(at: w),
                            fb.monomorphicBoundCallee(at: w) == nil
                        {
                            blockBlocked.insert(block.id)
                            ownBlocked += 1
                        }
                    case .genericAdd(_, _, _), .genericSub(_, _, _),
                        .genericMul(_, _, _), .genericDiv(_, _, _),
                        .genericRem(_, _, _), .genericPow(_, _, _),
                        .genericNeg(_, _), .genericBitOp(_, _, _, _),
                        .genericBitNot(_, _):
                        let mask: IRTypeMask = fb.observedTypes(at: inst.bytecodeWord)
                        if !mask.isEmpty && !mask.isOnlyNumber {
                            return false
                        }
                    case .toNumber(_, _):
                        let mask: IRTypeMask = fb.observedTypes(at: inst.bytecodeWord)
                        if !mask.isEmpty && !mask.isOnlyNumber && !mask.isOnlyString {
                            return false
                        }
                    case .genericCmp(_, let a, let b, _):
                        let mask: IRTypeMask = fb.observedTypes(at: inst.bytecodeWord)
                        if !mask.isEmpty && !mask.isOnlyNumber {
                            // Single-char string comparisons (`c >= "0"`) fold to `cmpI32` in Pass 2;
                            // let `isEligible` reject any string comparisons that survive folding.
                            if !(mask.isOnlyString && (a.type == .string || b.type == .string)) {
                                return false
                            }
                        }
                    case .runtimeFallback(let w, _, _):
                        if let op = rootCode.instruction(at: w)?.opcode {
                            switch op {
                            case .iteratorNext, .forInStart, .forInNext,
                                .deleteMember, .dispose, .getDisposer,
                                .newRegExp, .defineComputedProperty:
                                blockBlocked.insert(block.id)
                                ownBlocked += 1
                            default:
                                break
                            }
                        }
                    case .loadTypedElem, .storeTypedElem:
                        blockHasTypedArray.insert(block.id)
                    default:
                        break
                    }
                }
                if ownBlocked > 0 { blockOwnBlockedCount[block.id] = ownBlocked }
            }

            var maxPotentiallyCleanDepth = 0
            var hasTypedArrayLoop = false
            var ownBlockedByDepth: [Int: Int] = [:]
            for loop in fn.loops {
                var isBlocked = false
                var hasTyped = false
                for bID in loop.bodyBlockIDs {
                    if blockBlocked.contains(bID) { isBlocked = true }
                    if blockHasTypedArray.contains(bID) { hasTyped = true }
                    if let bIdx = fn.blockIndex(for: bID), fn.blocks[bIdx].loopDepth == loop.depth {
                        ownBlockedByDepth[loop.depth, default: 0] += blockOwnBlockedCount[bID] ?? 0
                    }
                }
                if !isBlocked {
                    maxPotentiallyCleanDepth = max(maxPotentiallyCleanDepth, loop.depth)
                    if hasTyped { hasTypedArrayLoop = true }
                }
            }
            guard maxPotentiallyCleanDepth > 0 else { return false }
            var outerBlocked = 0
            for (d, c) in ownBlockedByDepth where d < maxPotentiallyCleanDepth { outerBlocked += c }
            if outerBlocked > 4 && !hasTypedArrayLoop { return false }
            return true
        }

        /// Fast post-inlining pre-filter called before running the heavy optimization passes
        /// (type specialization, GVN, LICM, scalar replacement, DCE, borrowed objects).
        /// Returns `false` only when uninlinable calls or non-scalar-replaceable fallbacks
        /// guarantee `isEligible` will reject the function regardless of later passes.
        static func isPotentiallyEligibleAfterInline(_ fn: IRFunction) -> Bool {
            guard !fn.blocks.isEmpty else { return false }
            let totalInsts = fn.blocks.reduce(0) { $0 + $1.instructions.count }
            guard totalInsts > 0 && totalInsts <= 5_000 else { return false }
            let rootCode = fn.rootCode

            var cfHandlers: [(start: Int, end: Int)] = []
            for hIdx in 0..<rootCode.handlers.count {
                let h = rootCode.handlers.start[hIdx]
                if h.kind != .close {
                    cfHandlers.append((start: Int(h.start), end: Int(h.end)))
                }
            }
            func isCoveredByCFHandler(_ word: Int) -> Bool {
                for h in cfHandlers where word >= h.start && word < h.end { return true }
                return false
            }
            func rootSnapshotInfo(for deoptID: Int) -> (resumeWord: Int, isInlined: Bool) {
                var snap = fn.deoptSnapshots[deoptID]
                let isInlined = snap.inlineDepth > 0
                var steps = 0
                while let parent = snap.callerSnapshotID, steps <= fn.deoptSnapshots.count {
                    snap = fn.deoptSnapshots[parent]
                    steps += 1
                }
                return (snap.resumeWord, isInlined)
            }
            func isUnavoidableNonDeoptThrowingOp(_ op: IROp) -> Bool {
                switch op {
                case .callDirect, .callGeneric, .runtimeFallback:
                    return true
                default:
                    return false
                }
            }

            var blockDirtyFallbacks: [Int: Int] = [:]
            var blockDirtyCalls: [Int: Int] = [:]
            var blockHasTypedArray = Set<Int>()
            var rootDirtyFallbacks = 0
            var rootDirtyCalls = 0
            var rootSelfRecursiveCalls = 0
            var rootHasStringHelper = false
            var hasTemplateObject = false
            for blk in fn.blocks where !hasTemplateObject {
                for inst in blk.instructions {
                    if case .loadTemplateObject = inst.op {
                        hasTemplateObject = true
                        break
                    }
                }
            }

            for block in fn.blocks {
                var fallbacks = 0
                var calls = 0
                for inst in block.instructions {
                    if !cfHandlers.isEmpty {
                        if let dID = inst.op.deoptID {
                            let (rootWord, isInlined) = rootSnapshotInfo(for: dID)
                            if isInlined {
                                for h in cfHandlers where rootWord > h.start && rootWord <= h.end {
                                    if rootWord == h.end {
                                        return false
                                    }
                                }
                            } else if isCoveredByCFHandler(inst.bytecodeWord),
                                isUnavoidableNonDeoptThrowingOp(inst.op)
                            {
                                return false
                            }
                        } else if isCoveredByCFHandler(inst.bytecodeWord),
                            isUnavoidableNonDeoptThrowingOp(inst.op)
                        {
                            return false
                        }
                    }

                    switch inst.op {
                    case .storeOwnSlot(_, _, _, let newShapeID):
                        if newShapeID != nil { return false }
                    case .stringLength, .loadStringNarrowBytes:
                        rootHasStringHelper = true
                    case .callGeneric(_, _, _, let isMethod, _, _, _, _, let deoptID):
                        // Surviving calls inside an inlined callee (after post-inline constant
                        // branch folding) cannot be lowered by Tier-2 codegen.
                        if fn.deoptSnapshots[deoptID].inlineDepth > 0 {
                            return false
                        }
                        let isDeadOptionalBranch: Bool =
                            if block.loopDepth > 0, !block.isLoopHeader, isMethod,
                                fn.inlinedCallCount > 0,
                                let fb = rootCode.tier2Feedback
                            {
                                !fb.hasAnyCalleeObservation(at: inst.bytecodeWord)
                                    && fb.observedTypes(at: inst.bytecodeWord).isEmpty
                            } else {
                                false
                            }
                        if !isDeadOptionalBranch {
                            calls += 1
                            rootDirtyCalls += 1
                        }
                    case .callDirect(let callee, _, _, _, _, _, let deoptID):
                        let depth = fn.deoptSnapshots[deoptID].inlineDepth
                        if depth > 0 {
                            if callee === rootCode && depth == 1 && fn.loops.isEmpty {
                                rootSelfRecursiveCalls += 1
                            } else {
                                return false
                            }
                        } else if block.loopDepth > 0 {
                            calls += 1
                            rootDirtyCalls += 1
                        } else if callee === rootCode {
                            rootSelfRecursiveCalls += 1
                        }
                    case .runtimeFallback(let w, _, let deoptID):
                        let snap = fn.deoptSnapshots[deoptID]
                        if snap.inlineDepth > 0 {
                            if !hasTemplateObject { return false }
                            if let op = snap.calleeCode.instruction(at: w)?.opcode,
                                op != .getLength && op != .getElement && op != .getNamed
                            {
                                return false
                            }
                            break
                        }
                        guard let bcInsn = rootCode.instruction(at: w) else { return false }
                        if let targets = rootCode.targets(of: bcInsn), !targets.isEmpty {
                            return false
                        }
                        if bcInsn.opcode != .getCallVariable && bcInsn.opcode != .beginClass {
                            var defCount = 0
                            for op in bcInsn.operands {
                                switch op.kind {
                                case .destination, .update: defCount += 1
                                case .pair: defCount += 2
                                default: break
                                }
                            }
                            if defCount > 1 { return false }
                        }
                        switch bcInsn.opcode {
                        case .iteratorNext, .forInStart, .forInNext,
                            .deleteMember, .deleteVariable, .dispose, .getDisposer,
                            .newRegExp, .defineComputedProperty, .typeOf, .typeOfVariable, .isIn:
                            fallbacks += 1
                            rootDirtyFallbacks += 1
                        case .beginClass, .finishClass, .classKey:
                            if block.loopDepth > 0 { return false }
                            fallbacks += 1
                            rootDirtyFallbacks += 1
                        case .pushWith, .getSuperConstructor, .getSuper,
                            .setSuper, .bindThis, .bindOuterThis,
                            .postIncrement, .postDecrement:
                            return false
                        case .getVariable, .getCallVariable, .copyScope, .newFunction:
                            break
                        case .getLength, .getElement:
                            if !hasTemplateObject && fn.inlinedCallCount == 0 {
                                fallbacks += 1
                                rootDirtyFallbacks += 1
                            }
                        default:
                            // When no calls were inlined, root fallbacks cannot be dead-branch
                            // folded away by constant arguments and will survive to `isEligible`.
                            if fn.inlinedCallCount == 0 {
                                fallbacks += 1
                                rootDirtyFallbacks += 1
                            }
                        }
                    case .genericAdd(_, _, let deoptID), .genericSub(_, _, let deoptID),
                        .genericMul(_, _, let deoptID), .genericDiv(_, _, let deoptID),
                        .genericRem(_, _, let deoptID), .genericPow(_, _, let deoptID),
                        .genericNeg(_, let deoptID), .genericBitOp(_, _, _, let deoptID),
                        .genericBitNot(_, let deoptID):
                        if block.loopDepth > 0,
                            let fb = fn.deoptSnapshots[deoptID].calleeCode.tier2Feedback
                        {
                            let mask: IRTypeMask = fb.observedTypes(at: inst.bytecodeWord)
                            if !mask.isEmpty && !mask.isOnlyNumber {
                                return false
                            }
                        }
                    case .toNumber(_, let deoptID):
                        if block.loopDepth > 0,
                            let fb = fn.deoptSnapshots[deoptID].calleeCode.tier2Feedback
                        {
                            let mask: IRTypeMask = fb.observedTypes(at: inst.bytecodeWord)
                            if !mask.isEmpty && !mask.isOnlyNumber && !mask.isOnlyString {
                                return false
                            }
                        }
                    case .genericCmp(_, let a, let b, let deoptID):
                        if block.loopDepth > 0,
                            let fb = fn.deoptSnapshots[deoptID].calleeCode.tier2Feedback
                        {
                            let mask: IRTypeMask = fb.observedTypes(at: inst.bytecodeWord)
                            if !mask.isEmpty && !mask.isOnlyNumber {
                                if !(mask.isOnlyString && (a.type == .string || b.type == .string)) {
                                    return false
                                }
                            }
                        }
                    case .loadTypedElem, .storeTypedElem:
                        blockHasTypedArray.insert(block.id)
                    default:
                        break
                    }
                }
                blockDirtyFallbacks[block.id] = fallbacks
                blockDirtyCalls[block.id] = calls
            }

            if fn.loops.isEmpty {
                return (fn.inlinedCallCount >= 2 || rootSelfRecursiveCalls >= 1)
                    && rootDirtyFallbacks == 0 && rootDirtyCalls == 0
                    && !rootHasStringHelper
            }

            var maxCleanLoopDepth = 0
            var maxDirtyCallDepth = 0
            var maxDirtyFallbackDepth = 0
            var hasTypedArrayLoop = false
            var ownDirtyByDepth: [Int: Int] = [:]

            for loop in fn.loops {
                var loopFallbacks = 0
                var loopCalls = 0
                var loopTyped = false
                for bID in loop.bodyBlockIDs {
                    loopFallbacks += blockDirtyFallbacks[bID] ?? 0
                    loopCalls += blockDirtyCalls[bID] ?? 0
                    if blockHasTypedArray.contains(bID) { loopTyped = true }
                }
                if loopFallbacks == 0 && loopCalls == 0 {
                    maxCleanLoopDepth = max(maxCleanLoopDepth, loop.depth)
                    if loopTyped { hasTypedArrayLoop = true }
                }
                var ownFallbacks = 0
                var ownCalls = 0
                for bID in loop.bodyBlockIDs {
                    if let bIdx = fn.blockIndex(for: bID), fn.blocks[bIdx].loopDepth == loop.depth {
                        ownFallbacks += blockDirtyFallbacks[bID] ?? 0
                        ownCalls += blockDirtyCalls[bID] ?? 0
                    }
                }
                if ownFallbacks > 0 { maxDirtyFallbackDepth = max(maxDirtyFallbackDepth, loop.depth) }
                if ownCalls > 0 { maxDirtyCallDepth = max(maxDirtyCallDepth, loop.depth) }
                ownDirtyByDepth[loop.depth, default: 0] += ownFallbacks + ownCalls
            }

            guard maxCleanLoopDepth > 0 else { return false }
            if maxDirtyFallbackDepth >= maxCleanLoopDepth { return false }
            if maxDirtyCallDepth > maxCleanLoopDepth
                || (maxDirtyCallDepth == maxCleanLoopDepth && !hasTypedArrayLoop)
            {
                return false
            }
            var outerDirtyOps = 0
            for (d, count) in ownDirtyByDepth where d < maxCleanLoopDepth {
                outerDirtyOps += count
            }
            if outerDirtyOps > 4 && !hasTypedArrayLoop { return false }
            return true
        }

        /// Fast post-specialization filter run after Pass 2 (`specializeTypesAndPeephole`) and
        /// early scalar replacement, BEFORE Pass 3 (GVN), Pass 4 (LICM + loop-carried slot
        /// promotion), and Pass 5. Bails out early when surviving inlined calls/fallbacks or dirty
        /// loops already guarantee `isEligible` will reject the function.
        static func isPotentiallyEligibleAfterSpecialize(_ fn: IRFunction) -> Bool {
            guard !fn.blocks.isEmpty else { return false }
            let totalInsts = fn.blocks.reduce(0) { $0 + $1.instructions.count }
            guard totalInsts > 0 && totalInsts <= 5_000 else { return false }
            let rootCode = fn.rootCode

            var blockSlowFallbacks: [Int: Int] = [:]
            var blockGenericCalls: [Int: Int] = [:]
            var blockHasTypedArray = Set<Int>()
            var rootSlowFallbacks = 0
            var rootGenericCalls = 0
            var rootSelfRecursiveCalls = 0
            var hasInlinedSelfCall = false
            var rootHasStringHelper = false

            for block in fn.blocks {
                var slowFallbacks = 0
                var genericCalls = 0
                for inst in block.instructions {
                    switch inst.op {
                    case .storeOwnSlot(_, _, _, let newShapeID):
                        if newShapeID != nil { return false }
                    case .constructSpeculative, .callSpreadDirect, .osrEntry:
                        return false
                    case .appendSubstitution(_, _, _, _, let deoptID):
                        if fn.deoptSnapshots[deoptID].inlineDepth > 0 { return false }
                        slowFallbacks += 1
                        rootSlowFallbacks += 1
                    case .callGeneric(_, _, _, let isMethod, _, _, _, _, let deoptID):
                        if fn.deoptSnapshots[deoptID].inlineDepth > 0 { return false }
                        let isDeadOptionalBranch: Bool =
                            if block.loopDepth > 0, !block.isLoopHeader, isMethod,
                                fn.inlinedCallCount > 0,
                                let fb = rootCode.tier2Feedback
                            {
                                !fb.hasAnyCalleeObservation(at: inst.bytecodeWord)
                                    && fb.observedTypes(at: inst.bytecodeWord).isEmpty
                            } else {
                                false
                            }
                        if !isDeadOptionalBranch {
                            genericCalls += 1
                            rootGenericCalls += 1
                        }
                    case .runtimeFallback(let w, _, let deoptID):
                        if fn.deoptSnapshots[deoptID].inlineDepth > 0 { return false }
                        guard let bcInsn = rootCode.instruction(at: w) else { return false }
                        if let targets = rootCode.targets(of: bcInsn), !targets.isEmpty {
                            return false
                        }
                        if bcInsn.opcode != .getVariable && bcInsn.opcode != .getCallVariable
                            && bcInsn.opcode != .copyScope && bcInsn.opcode != .newFunction
                        {
                            slowFallbacks += 1
                            rootSlowFallbacks += 1
                        }
                    case .callDirect(let callee, _, _, _, _, _, let deoptID):
                        let depth = fn.deoptSnapshots[deoptID].inlineDepth
                        if depth > 0 {
                            if callee === rootCode && depth == 1 && fn.loops.isEmpty {
                                hasInlinedSelfCall = true
                                rootSelfRecursiveCalls += 1
                            } else {
                                return false
                            }
                        } else if callee === rootCode {
                            rootSelfRecursiveCalls += 1
                            if block.loopDepth > 0 {
                                genericCalls += 1
                                rootGenericCalls += 1
                            }
                        } else if block.loopDepth > 0 {
                            genericCalls += 1
                            rootGenericCalls += 1
                        }
                    case .loadTypedElem, .storeTypedElem:
                        blockHasTypedArray.insert(block.id)
                    case .stringLength, .loadStringNarrowBytes:
                        rootHasStringHelper = true
                    default:
                        break
                    }
                }
                blockSlowFallbacks[block.id] = slowFallbacks
                blockGenericCalls[block.id] = genericCalls
            }

            if fn.loops.isEmpty {
                if hasInlinedSelfCall {
                    return rootSlowFallbacks == 0 && rootGenericCalls == 0 && !rootHasStringHelper
                        && isFastSelfRecursiveEligible(fn)
                }
                return (fn.inlinedCallCount >= 2 || rootSelfRecursiveCalls >= 1)
                    && rootSlowFallbacks == 0 && rootGenericCalls == 0
                    && !rootHasStringHelper
            }

            var maxCleanLoopDepth = 0
            var maxDirtyFallbackDepth = 0
            var maxDirtyCallDepth = 0
            var hasCleanTypedArrayLoop = false
            var ownDirtyByDepth: [Int: Int] = [:]

            for loop in fn.loops {
                var loopFallbacks = 0
                var loopGenericCalls = 0
                var loopHasTypedArray = false
                for bID in loop.bodyBlockIDs {
                    loopFallbacks += blockSlowFallbacks[bID] ?? 0
                    loopGenericCalls += blockGenericCalls[bID] ?? 0
                    if blockHasTypedArray.contains(bID) { loopHasTypedArray = true }
                }
                if loopFallbacks == 0 && loopGenericCalls == 0 {
                    maxCleanLoopDepth = max(maxCleanLoopDepth, loop.depth)
                    if loopHasTypedArray { hasCleanTypedArrayLoop = true }
                }
                var ownFallbacks = 0
                var ownCalls = 0
                for bID in loop.bodyBlockIDs {
                    if let bIdx = fn.blockIndex(for: bID), fn.blocks[bIdx].loopDepth == loop.depth {
                        ownFallbacks += blockSlowFallbacks[bID] ?? 0
                        ownCalls += blockGenericCalls[bID] ?? 0
                    }
                }
                if ownFallbacks > 0 { maxDirtyFallbackDepth = max(maxDirtyFallbackDepth, loop.depth) }
                if ownCalls > 0 { maxDirtyCallDepth = max(maxDirtyCallDepth, loop.depth) }
                ownDirtyByDepth[loop.depth, default: 0] += ownFallbacks + ownCalls
            }

            guard maxCleanLoopDepth > 0 else { return false }
            if maxDirtyFallbackDepth >= maxCleanLoopDepth { return false }
            if maxDirtyCallDepth > maxCleanLoopDepth
                || (maxDirtyCallDepth == maxCleanLoopDepth && !hasCleanTypedArrayLoop)
            {
                return false
            }
            var outerDirtyOps = 0
            for (d, count) in ownDirtyByDepth where d < maxCleanLoopDepth {
                outerDirtyOps += count
            }
            if outerDirtyOps > 4 && !hasCleanTypedArrayLoop { return false }
            return true
        }

        /// Checks whether `fn` is eligible and profitable for Tier-2 ARM64 codegen.
        static func isEligible(_ fn: IRFunction) -> Bool {
            guard !fn.blocks.isEmpty else { return false }
            let totalInsts = fn.blocks.reduce(0) { $0 + $1.instructions.count }
            guard totalInsts > 0 && totalInsts <= 5_000 else { return false }

            // Collect `.catch`/`.finally` handlers. Non-throwing happy paths run natively in Tier-2,
            // while any throw/guard failure inside a handler range must deopt cleanly (reconstructing
            // all live registers before the interpreter runs `catch`/`finally`). Therefore reject any
            // non-deopt throwing instruction inside a catch/finally range.
            let rootCode = fn.rootCode
            var cfHandlers: [(start: Int, end: Int)] = []
            for hIdx in 0..<rootCode.handlers.count {
                let h = rootCode.handlers.start[hIdx]
                if h.kind != .close {
                    cfHandlers.append((start: Int(h.start), end: Int(h.end)))
                    if h.kind == .finally && !fn.loops.isEmpty {
                        // Reject when a loop header lies inside a `finally` block: OSR entry at
                        // that loop after an exception entered `finally` would observe a stale
                        // constant-folded completion register instead of `thrownCompletion`.
                        let finStart = Int(h.target)
                        var finEnd = rootCode.wordCount
                        var scanW = finStart
                        while scanW < rootCode.wordCount {
                            guard let scanInsn = rootCode.instruction(at: scanW) else { break }
                            if scanInsn.opcode == .endFinally,
                                scanInsn.operands.first?.word == h.register
                            {
                                finEnd = scanInsn.end
                                break
                            }
                            scanW = scanInsn.end
                        }
                        for loop in fn.loops {
                            if loop.headerBytecodeWord >= finStart && loop.headerBytecodeWord < finEnd {
                                return false
                            }
                        }
                    }
                }
            }
            func isCoveredByCFHandler(_ word: Int) -> Bool {
                for h in cfHandlers where word >= h.start && word < h.end { return true }
                return false
            }
            func rootSnapshotInfo(for deoptID: Int) -> (resumeWord: Int, isInlined: Bool) {
                var snap = fn.deoptSnapshots[deoptID]
                let isInlined = snap.inlineDepth > 0
                var steps = 0
                while let parent = snap.callerSnapshotID, steps <= fn.deoptSnapshots.count {
                    snap = fn.deoptSnapshots[parent]
                    steps += 1
                }
                return (snap.resumeWord, isInlined)
            }
            func isNonDeoptThrowingOp(_ op: IROp) -> Bool {
                switch op {
                case .callDirect, .callGeneric, .runtimeFallback, .appendSubstitution,
                    .genericAdd, .genericSub, .genericMul, .genericDiv, .genericRem, .genericPow,
                    .genericNeg, .genericBitOp, .genericBitNot, .genericCmp, .toNumber:
                    return true
                default:
                    return false
                }
            }

            var blockSlowFallbacks: [Int: Int] = [:]
            var blockGenericCalls: [Int: Int] = [:]
            var blockFastOps: [Int: Int] = [:]
            var blockHasTypedArray = Set<Int>()
            var rootSlowFallbacks = 0
            var rootGenericCalls = 0
            var rootSelfRecursiveCalls = 0
            var hasInlinedSelfCall = false
            var rootHasStringHelper = false

            for block in fn.blocks {
                var slowFallbacks = 0
                var genericCalls = 0
                var fastOps = 0
                for inst in block.instructions {
                    if !cfHandlers.isEmpty {
                        if let dID = inst.op.deoptID {
                            let (rootWord, isInlined) = rootSnapshotInfo(for: dID)
                            if isInlined {
                                for h in cfHandlers where rootWord > h.start && rootWord <= h.end {
                                    // `deoptExit` sets `rootFrame.instruction = rootWord`; reject if
                                    // an inlined call ended right on `h.end` or holds a non-deopt
                                    // throwing op inside the handler.
                                    if rootWord == h.end || isNonDeoptThrowingOp(inst.op) {
                                        return false
                                    }
                                }
                            } else if isCoveredByCFHandler(inst.bytecodeWord),
                                isNonDeoptThrowingOp(inst.op)
                            {
                                return false
                            }
                        } else if isCoveredByCFHandler(inst.bytecodeWord),
                            isNonDeoptThrowingOp(inst.op)
                        {
                            return false
                        }
                    }

                    switch inst.op {
                    case .storeOwnSlot(_, _, _, let newShapeID):
                        if newShapeID != nil { return false }
                        fastOps += 1

                    case .allocArray:
                        fastOps += 1

                    case .appendSubstitution(_, _, _, _, let deoptID):
                        if fn.deoptSnapshots[deoptID].inlineDepth > 0 { return false }
                        slowFallbacks += 1
                        rootSlowFallbacks += 1

                    case .allocObject, .loadTemplateObject, .loadTemplateRaw, .appendSubInt32,
                        .int32DecimalLength,
                        .loadBoundTarget, .loadBoundThis, .loadBoundArg,
                        .loadCtorPrototype, .allocConstructed, .addOwnSlot,
                        .selectConstructResult, .instanceOf, .protoInstanceOf,
                        .mathMinMaxArray, .appendSpreadDense, .selectTupleElem,
                        .selectTupleI32, .loadSpreadConcatElem,
                        .loadFrameReg, .getPrivate, .setPrivate, .hasPrivate, .loadNamedDynamic,
                        .storeNamedDynamic, .objectPlainKeyCount,
                        .getElemString, .setElemString,
                        .guardStringProtoDirect, .callNativeDirect,
                        .spreadObject, .defineOwnData, .restObject, .allocSpreadObject:
                        fastOps += 1

                    case .constructSpeculative, .callSpreadDirect:
                        return false

                    case .iterInit, .iterNextValue, .iterRest, .iterClose:
                        // Un-scalar-replaced iterator/destructuring inside a loop would deopt repeatedly.
                        if block.loopDepth > 0 { return false }

                    case .callGeneric(_, _, _, let isMethod, _, _, _, _, let deoptID):
                        // Surviving call inside an inlined callee would unconditionally deopt in codegen.
                        if fn.deoptSnapshots[deoptID].inlineDepth > 0 { return false }
                        // Ignore unprofiled dead optional-chaining method branches (`none.f?.()`)
                        // inside a loop when the function already has real inlined calls.
                        let isDeadOptionalBranch: Bool =
                            if block.loopDepth > 0, !block.isLoopHeader, isMethod,
                                fn.inlinedCallCount > 0,
                                fn.deoptSnapshots[deoptID].inlineDepth == 0,
                                let fb = rootCode.tier2Feedback
                            {
                                !fb.hasAnyCalleeObservation(at: inst.bytecodeWord)
                                    && fb.observedTypes(at: inst.bytecodeWord).isEmpty
                            } else {
                                false
                            }
                        if !isDeadOptionalBranch {
                            genericCalls += 1
                            rootGenericCalls += 1
                        }

                    case .osrEntry:
                        return false

                    case .runtimeFallback(let w, _, let deoptID):
                        let snap = fn.deoptSnapshots[deoptID]
                        if snap.inlineDepth > 0 { return false }
                        guard let bcInsn = rootCode.instruction(at: w) else { return false }
                        // Branching fallbacks (`forInNext`, `iteratorNext`, `matchPattern`) cannot be
                        // lowered through a value-returning `runtimeFallback`.
                        if let targets = rootCode.targets(of: bcInsn), !targets.isEmpty {
                            return false
                        }
                        switch bcInsn.opcode {
                        case .beginClass, .finishClass, .classKey:
                            if block.loopDepth > 0 { return false }
                        case .pushWith, .getSuperConstructor, .getSuper,
                            .setSuper, .bindThis, .bindOuterThis,
                            .postIncrement, .postDecrement:
                            return false
                        default:
                            break
                        }
                        // Reject multi-destination fallback bytecodes, except `.getCallVariable`
                        // and `.beginClass` (which `Tier2IRBuilder` explicitly splits).
                        if bcInsn.opcode != .getCallVariable && bcInsn.opcode != .beginClass {
                            var defCount = 0
                            for op in bcInsn.operands {
                                switch op.kind {
                                case .destination, .update: defCount += 1
                                case .pair: defCount += 2
                                default: break
                                }
                            }
                            if defCount > 1 { return false }
                        }
                        // `.getVariable`, `.getCallVariable`, `.copyScope`, and `.newFunction`
                        // have direct native helpers in Tier-2 codegen; every other fallback hits
                        // `performOne`.
                        if bcInsn.opcode != .getVariable && bcInsn.opcode != .getCallVariable
                            && bcInsn.opcode != .copyScope && bcInsn.opcode != .newFunction
                        {
                            slowFallbacks += 1
                            rootSlowFallbacks += 1
                        }

                    case .genericAdd(_, _, let deoptID), .genericSub(_, _, let deoptID),
                        .genericMul(_, _, let deoptID), .genericDiv(_, _, let deoptID),
                        .genericRem(_, _, let deoptID), .genericPow(_, _, let deoptID),
                        .genericNeg(_, let deoptID), .genericBitOp(_, _, _, let deoptID),
                        .genericBitNot(_, let deoptID), .genericCmp(_, _, _, let deoptID):
                        // Only reject a generic op inside a loop when runtime profiling actually
                        // observed non-numeric values there (e.g. string concatenation or BigInt);
                        // unprofiled cold branches inside numeric loops stay eligible.
                        if block.loopDepth > 0,
                            let fb = fn.deoptSnapshots[deoptID].calleeCode.tier2Feedback
                        {
                            let mask: IRTypeMask = fb.observedTypes(at: inst.bytecodeWord)
                            if !mask.isEmpty && !mask.isOnlyNumber {
                                return false
                            }
                        }

                    case .toNumber(_, let deoptID):
                        if block.loopDepth > 0,
                            let fb = fn.deoptSnapshots[deoptID].calleeCode.tier2Feedback
                        {
                            let mask: IRTypeMask = fb.observedTypes(at: inst.bytecodeWord)
                            if !mask.isEmpty && !mask.isOnlyNumber && !mask.isOnlyString {
                                return false
                            }
                        }

                    case .callDirect(let callee, _, _, _, _, _, let deoptID):
                        let depth = fn.deoptSnapshots[deoptID].inlineDepth
                        if depth > 0 {
                            if callee === rootCode && depth == 1 && fn.loops.isEmpty {
                                hasInlinedSelfCall = true
                                rootSelfRecursiveCalls += 1
                                fastOps += 1
                            } else {
                                return false
                            }
                        } else if callee === rootCode {
                            rootSelfRecursiveCalls += 1
                            if block.loopDepth > 0 {
                                // Non-inlined self-recursion inside a loop (e.g. AST tree walkers)
                                // incurs full call-frame overhead per iteration; treat as dirty.
                                genericCalls += 1
                                rootGenericCalls += 1
                            } else {
                                fastOps += 1
                            }
                        } else if block.loopDepth > 0 {
                            // Uninlined non-recursive call inside a loop (e.g. closure with env)
                            // has higher Tier-2 call overhead than Tier-1; treat as dirty.
                            genericCalls += 1
                            rootGenericCalls += 1
                        } else {
                            fastOps += 1
                        }

                    case .loadTypedElem, .storeTypedElem:
                        blockHasTypedArray.insert(block.id)
                        fastOps += 1

                    case .stringLength, .loadStringNarrowBytes:
                        rootHasStringHelper = true

                    case .addI32, .subI32, .mulI32, .addI32Wrap, .subI32Wrap, .mulI32Wrap,
                        .remI32, .negI32,
                        .bitAndI32, .bitOrI32, .bitXorI32, .bitNotI32, .shlI32, .shrI32,
                        .ushrI32, .ushrI32Raw,
                        .cmpI32, .addF64, .subF64, .mulF64, .divF64, .remF64, .negF64, .cmpF64,
                        .mathUnaryF64, .mathBinaryF64, .mathClz32, .mathImul,
                        .loadOwnSlot, .loadOwnSlotBorrowed, .loadProtoSlot, .loadProtoSlotBorrowed,
                        .loadPolySlot, .checkShape, .loadSuperBase, .loadGlobalObject,
                        .loadDenseElem, .loadDenseElemBorrowed, .storeDenseElem, .arrayPush1, .arrayPop,
                        .loadCharCode, .loadCharCodeFast, .charFromCode, .loadEnvVar, .storeEnvVar,
                        .switchI32,
                        .strictEq, .strictNe:
                        fastOps += 1

                    default:
                        break
                    }
                }
                blockSlowFallbacks[block.id] = slowFallbacks
                blockGenericCalls[block.id] = genericCalls
                blockFastOps[block.id] = fastOps
            }

            if fn.loops.isEmpty {
                // Loop-free function: profitable when multi-call inlining or direct self-recursion
                // offsets Tier-1/Tier-2 boundary cost.
                if hasInlinedSelfCall {
                    return rootSlowFallbacks == 0 && rootGenericCalls == 0 && !rootHasStringHelper
                        && isFastSelfRecursiveEligible(fn)
                }
                return (fn.inlinedCallCount >= 2 || rootSelfRecursiveCalls >= 1)
                    && rootSlowFallbacks == 0 && rootGenericCalls == 0
                    && !rootHasStringHelper
            }

            // Loop profitability gate: identify the deepest clean compute loop (zero slow fallbacks
            // and zero uninlined generic calls).
            var maxCleanLoopDepth = 0
            var maxDirtyFallbackDepth = 0
            var maxDirtyCallDepth = 0
            var hasCleanTypedArrayLoop = false
            var ownDirtyByDepth: [Int: Int] = [:]

            for loop in fn.loops {
                var loopFallbacks = 0
                var loopGenericCalls = 0
                var loopFastOps = 0
                var loopHasTypedArray = false
                for bID in loop.bodyBlockIDs {
                    loopFallbacks += blockSlowFallbacks[bID] ?? 0
                    loopGenericCalls += blockGenericCalls[bID] ?? 0
                    loopFastOps += blockFastOps[bID] ?? 0
                    if blockHasTypedArray.contains(bID) { loopHasTypedArray = true }
                }
                if loopFallbacks == 0 && loopGenericCalls == 0 && loopFastOps >= 1 {
                    maxCleanLoopDepth = max(maxCleanLoopDepth, loop.depth)
                    if loopHasTypedArray { hasCleanTypedArrayLoop = true }
                }
                // Count own-loop dirtiness (blocks whose exact loopDepth == loop.depth)
                var ownFallbacks = 0
                var ownCalls = 0
                for bID in loop.bodyBlockIDs {
                    if let bIdx = fn.blockIndex(for: bID), fn.blocks[bIdx].loopDepth == loop.depth {
                        ownFallbacks += blockSlowFallbacks[bID] ?? 0
                        ownCalls += blockGenericCalls[bID] ?? 0
                    }
                }
                if ownFallbacks > 0 { maxDirtyFallbackDepth = max(maxDirtyFallbackDepth, loop.depth) }
                if ownCalls > 0 { maxDirtyCallDepth = max(maxDirtyCallDepth, loop.depth) }
                ownDirtyByDepth[loop.depth, default: 0] += ownFallbacks + ownCalls
            }

            guard maxCleanLoopDepth > 0 else { return false }
            if maxDirtyFallbackDepth >= maxCleanLoopDepth {
                return false
            }
            if maxDirtyCallDepth > maxCleanLoopDepth
                || (maxDirtyCallDepth == maxCleanLoopDepth && !hasCleanTypedArrayLoop)
            {
                return false
            }
            // Reject functions whose outer loops execute heavy dirty work around a tiny clean
            // inner loop (e.g. many library calls per outer iteration).
            var outerDirtyOps = 0
            for (d, count) in ownDirtyByDepth where d < maxCleanLoopDepth {
                outerDirtyOps += count
            }
            if outerDirtyOps > 4 && !hasCleanTypedArrayLoop {
                return false
            }

            return true
        }

        /// Checks whether a loop-free function with inlined self-recursive calls qualifies for
        /// `tryEmitFastSelfRecursion` (pure numeric self-recursion with `1...4` params).
        private static func isFastSelfRecursiveEligible(_ fn: IRFunction) -> Bool {
            guard fn.loops.isEmpty else { return false }
            let paramCount = fn.rootCode.parameterCount
            guard paramCount >= 1 && paramCount <= 4 else { return false }
            for blk in fn.blocks {
                for inst in blk.instructions {
                    switch inst.op {
                    case .param, .constInt32, .constFloat64, .constBool, .constNull, .constUndefined,
                        .phi, .guardInt32, .guardNumber, .guardBool, .guardFunction,
                        .addI32, .subI32, .mulI32, .addI32Wrap, .subI32Wrap, .mulI32Wrap,
                        .remI32, .negI32,
                        .bitAndI32, .bitOrI32, .bitXorI32, .bitNotI32, .shlI32, .shrI32,
                        .ushrI32, .ushrI32Raw, .cmpI32,
                        .addF64, .subF64, .mulF64, .divF64, .negF64, .cmpF64,
                        .mathClz32, .mathImul,
                        .boxInt32, .boxFloat64, .boxBool,
                        .unboxInt32, .unboxFloat64, .unboxBool,
                        .i32ToF64, .f64ToI32, .f64ToI32Trunc,
                        .toBool, .logicalNot, .jump, .branch, .switchI32, .returnVal, .unreachable:
                        break
                    case .loadEnvVar(_, _, _, _, let owner, _):
                        if owner != nil { return false }
                    case .callDirect(let callee, _, _, let args, _, _, let deoptID):
                        guard callee === fn.rootCode,
                            fn.deoptSnapshots[deoptID].inlineDepth <= 1,
                            args.count == paramCount
                        else { return false }
                    default:
                        return false
                    }
                }
            }
            return true
        }

        /// Compiles an optimized `IRFunction` into executable ARM64 machine code in `pool`.
        static func compile(_ fn: IRFunction, into pool: JSJITCodePool) -> CompiledFunction? {
            guard isEligible(fn) else { return nil }
            let alloc = Tier2RegAlloc.allocate(fn)
            var emitter = Emitter(fn: fn, alloc: alloc)
            guard let (machineWords, deoptTable) = emitter.emitAll() else { return nil }
            guard let entry = pool.emit(machineWords) else { return nil }
            return CompiledFunction(
                entry: entry,
                deoptTable: deoptTable,
                codeBytes: machineWords.count * MemoryLayout<UInt32>.stride,
                inlinedCalls: fn.inlinedCallCount
            )
        }

        // MARK: - Emitter

        private struct Emitter {
            let fn: IRFunction
            let alloc: Tier2RegAlloc.Allocation
            let jitOffsets = JSJITOffsets.shared

            // JSJITRuntime callback offsets
            let performOneOffset = MemoryLayout<JSJITRuntime>.offset(of: \.performOne)!
            let newObjectOffset = MemoryLayout<JSJITRuntime>.offset(of: \.newObject)!
            let newArrayOffset = MemoryLayout<JSJITRuntime>.offset(of: \.newArray)!
            let newObjectFromPlanOffset = MemoryLayout<JSJITRuntime>.offset(of: \.newObjectFromPlan)!
            let newFunctionOffset = MemoryLayout<JSJITRuntime>.offset(of: \.newFunction)!
            let pushScopeOffset = MemoryLayout<JSJITRuntime>.offset(of: \.pushScope)!
            let popScopeOffset = MemoryLayout<JSJITRuntime>.offset(of: \.popScope)!
            let copyValueSlowOffset = MemoryLayout<JSJITRuntime>.offset(of: \.copyValueSlow)!
            let chargeLoopOffset = MemoryLayout<JSJITRuntime>.offset(of: \.tier2ChargeLoop)!
            let clearValueOffset = MemoryLayout<JSJITRuntime>.offset(of: \.clearValue)!
            let clearFrameRegistersOffset = MemoryLayout<JSJITRuntime>.offset(of: \.clearFrameRegisters)!
            let stringLengthOffset = MemoryLayout<JSJITRuntime>.offset(of: \.stringLength)!
            let deoptExitOffset = MemoryLayout<JSJITRuntime>.offset(of: \.deoptExit)!
            let fmodF64Offset = MemoryLayout<JSJITRuntime>.offset(of: \.tier2FmodF64)!
            let powF64Offset = MemoryLayout<JSJITRuntime>.offset(of: \.tier2PowF64)!
            let checkTypedArrayOffset = MemoryLayout<JSJITRuntime>.offset(of: \.tier2CheckTypedArray)!
            let typedArrayLengthOffset = MemoryLayout<JSJITRuntime>.offset(of: \.tier2TypedArrayLength)!
            let typedArrayStorageOffset = MemoryLayout<JSJITRuntime>.offset(of: \.tier2TypedArrayStorage)!
            let float16DecodeOffset = MemoryLayout<JSJITRuntime>.offset(of: \.tier2Float16Decode)!
            let float16EncodeOffset = MemoryLayout<JSJITRuntime>.offset(of: \.tier2Float16Encode)!
            let loadCharCodeOffset = MemoryLayout<JSJITRuntime>.offset(of: \.tier2LoadCharCode)!
            let stringNarrowPtrOffset = MemoryLayout<JSJITRuntime>.offset(of: \.tier2StringNarrowPtr)!
            let charFromCodeOffset = MemoryLayout<JSJITRuntime>.offset(of: \.tier2CharFromCode)!
            let checkArrayIterIntactOffset = MemoryLayout<JSJITRuntime>.offset(
                of: \.tier2CheckArrayIteratorIntact
            )!
            let checkPristineArrayIterOffset = MemoryLayout<JSJITRuntime>.offset(
                of: \.tier2CheckPristineArrayIter
            )!
            let storeObjectSlotOffset = MemoryLayout<JSJITRuntime>.offset(of: \.tier2StoreObjectSlot)!
            let strictEqualOffset = MemoryLayout<JSJITRuntime>.offset(of: \.tier2StrictEqual)!
            let toBoolOffset = MemoryLayout<JSJITRuntime>.offset(of: \.tier2ToBool)!
            let genericBinaryOffset = MemoryLayout<JSJITRuntime>.offset(of: \.tier2GenericBinary)!
            let genericUnaryOffset = MemoryLayout<JSJITRuntime>.offset(of: \.tier2GenericUnary)!
            let genericCmpOffset = MemoryLayout<JSJITRuntime>.offset(of: \.tier2GenericCmp)!
            let callGenericOffset = MemoryLayout<JSJITRuntime>.offset(of: \.tier2CallGeneric)!
            let materializeCallerOffset = MemoryLayout<JSJITRuntime>.offset(
                of: \.tier2MaterializeCaller
            )!
            let sinF64Offset = MemoryLayout<JSJITRuntime>.offset(of: \.tier2SinF64)!
            let cosF64Offset = MemoryLayout<JSJITRuntime>.offset(of: \.tier2CosF64)!
            let logF64Offset = MemoryLayout<JSJITRuntime>.offset(of: \.tier2LogF64)!
            let log2F64Offset = MemoryLayout<JSJITRuntime>.offset(of: \.tier2Log2F64)!
            let expF64Offset = MemoryLayout<JSJITRuntime>.offset(of: \.tier2ExpF64)!
            let cbrtF64Offset = MemoryLayout<JSJITRuntime>.offset(of: \.tier2CbrtF64)!
            let roundF64Offset = MemoryLayout<JSJITRuntime>.offset(of: \.tier2RoundF64)!
            let hypotF64Offset = MemoryLayout<JSJITRuntime>.offset(of: \.tier2HypotF64)!
            let loadSuperBaseOffset = MemoryLayout<JSJITRuntime>.offset(of: \.tier2LoadSuperBase)!
            let chargeStepsFastOffset = MemoryLayout<JSJITRuntime>.offset(of: \.tier2ChargeStepsFast)!
            let arrayPush1Offset = MemoryLayout<JSJITRuntime>.offset(of: \.tier2ArrayPush1)!
            let arrayPopOffset = MemoryLayout<JSJITRuntime>.offset(of: \.tier2ArrayPop)!
            let checkBoundFunctionOffset = MemoryLayout<JSJITRuntime>.offset(
                of: \.tier2CheckBoundFunction
            )!
            let loadBoundTargetOffset = MemoryLayout<JSJITRuntime>.offset(of: \.tier2LoadBoundTarget)!
            let loadBoundThisOffset = MemoryLayout<JSJITRuntime>.offset(of: \.tier2LoadBoundThis)!
            let loadBoundArgOffset = MemoryLayout<JSJITRuntime>.offset(of: \.tier2LoadBoundArg)!
            let loadTemplateObjectOffset = MemoryLayout<JSJITRuntime>.offset(
                of: \.tier2LoadTemplateObject
            )!
            let loadTemplateRawOffset = MemoryLayout<JSJITRuntime>.offset(of: \.tier2LoadTemplateRaw)!
            let checkObjectProtoShapeOffset = MemoryLayout<JSJITRuntime>.offset(
                of: \.tier2CheckObjectProtoShape
            )!
            let allocEmptyObjectOffset = MemoryLayout<JSJITRuntime>.offset(of: \.tier2AllocEmptyObject)!
            let allocArrayOffset = MemoryLayout<JSJITRuntime>.offset(of: \.tier2AllocArray)!
            let getElemStringOffset = MemoryLayout<JSJITRuntime>.offset(of: \.tier2GetElemString)!
            let setElemStringOffset = MemoryLayout<JSJITRuntime>.offset(of: \.tier2SetElemString)!
            let allocObjectFromPlanOffset = MemoryLayout<JSJITRuntime>.offset(
                of: \.tier2AllocObjectFromPlan
            )!
            let appendSubInt32Offset = MemoryLayout<JSJITRuntime>.offset(of: \.tier2AppendSubInt32)!
            let appendSubstitutionOffset = MemoryLayout<JSJITRuntime>.offset(
                of: \.tier2AppendSubstitution
            )!
            let checkConstructTargetOffset = MemoryLayout<JSJITRuntime>.offset(
                of: \.tier2CheckConstructTarget
            )!
            let loadCtorPrototypeOffset = MemoryLayout<JSJITRuntime>.offset(
                of: \.tier2LoadCtorPrototype
            )!
            let allocConstructedOffset = MemoryLayout<JSJITRuntime>.offset(of: \.tier2AllocConstructed)!
            let addOwnSlotFromCacheOffset = MemoryLayout<JSJITRuntime>.offset(
                of: \.tier2AddOwnSlotFromCache
            )!
            let initClassFieldOffset = MemoryLayout<JSJITRuntime>.offset(of: \.tier2InitClassField)!
            let instanceOfOffset = MemoryLayout<JSJITRuntime>.offset(of: \.tier2InstanceOf)!
            let protoInstanceOfOffset = MemoryLayout<JSJITRuntime>.offset(of: \.tier2ProtoInstanceOf)!
            let resolveLazyFunctionCodeOffset = MemoryLayout<JSJITRuntime>.offset(
                of: \.tier2ResolveLazyFunctionCode
            )!
            let mathMinMaxArrayOffset = MemoryLayout<JSJITRuntime>.offset(
                of: \.tier2MathMinMaxArray
            )!
            let appendSpreadDenseOffset = MemoryLayout<JSJITRuntime>.offset(
                of: \.tier2AppendSpreadDense
            )!
            let getPrivateOffset = MemoryLayout<JSJITRuntime>.offset(of: \.tier2GetPrivate)!
            let setPrivateOffset = MemoryLayout<JSJITRuntime>.offset(of: \.tier2SetPrivate)!
            let hasPrivateOffset = MemoryLayout<JSJITRuntime>.offset(of: \.tier2HasPrivate)!
            let loadNamedDynamicOffset = MemoryLayout<JSJITRuntime>.offset(
                of: \.tier2LoadNamedDynamic
            )!
            let constructFallbackOffset = MemoryLayout<JSJITRuntime>.offset(
                of: \.tier2ConstructFallback
            )!
            let copyScopeOffset = MemoryLayout<JSJITRuntime>.offset(of: \.tier2CopyScope)!
            let tier2NewFunctionOffset = MemoryLayout<JSJITRuntime>.offset(of: \.tier2NewFunction)!
            let checkStringProtoDirectOffset = MemoryLayout<JSJITRuntime>.offset(
                of: \.tier2CheckStringProtoDirect
            )!
            let spreadObjectOffset = MemoryLayout<JSJITRuntime>.offset(of: \.tier2SpreadObject)!
            let defineOwnDataOffset = MemoryLayout<JSJITRuntime>.offset(of: \.tier2DefineOwnData)!
            let restObjectOffset = MemoryLayout<JSJITRuntime>.offset(of: \.tier2RestObject)!
            let retryNativeDirectOffset = MemoryLayout<JSJITRuntime>.offset(of: \.tier2RetryNativeDirect)!
            let storeNamedDynamicOffset = MemoryLayout<JSJITRuntime>.offset(of: \.tier2StoreNamedDynamic)!
            let objectPlainKeyCountOffset = MemoryLayout<JSJITRuntime>.offset(
                of: \.tier2ObjectPlainKeyCount
            )!
            let allocSpreadObjectOffset = MemoryLayout<JSJITRuntime>.offset(
                of: \.tier2AllocSpreadObject
            )!

            // Pinned registers
            static let rState = ARM64Reg.x19
            static let rFrame = ARM64Reg.x20
            static let rRegs = ARM64Reg.x21
            static let rConsts = ARM64Reg.x22
            static let rOutFrame = ARM64Reg.x25
            static let rOutPC = ARM64Reg.x26
            static let rRuntime = ARM64Reg.x28

            var asm: ARM64Assembler
            var blockLabels: [Int: ARM64Assembler.Label] = [:]
            let epilogueFalse: ARM64Assembler.Label
            let epilogueTrue: ARM64Assembler.Label
            let epiloguePreserveX0: ARM64Assembler.Label
            let sharedDeoptExit: ARM64Assembler.Label

            // Metadata maps precomputed from IR
            let blockIdxByID: [Int: Int]
            /// Values guarded by `guardTypedArray` (so `loadArrayLength`/`loadArrayStorage` dispatch to TypedArray).
            let typedArrayValueIDs: Set<Int>
            /// Maps a `loadArrayStorage` result valueID back to its owning array `IRValue`.
            let storageOwnerArray: [Int: IRValue]
            /// Total use count of each SSA value across instructions + snapshots (for compare-branch fusion).
            let valueUseCount: [Int]
            /// Constant `Int32` values keyed by SSA valueID (for immediate ALU and `remI32` specialization).
            let constInt32ByID: [Int: Int32]
            /// Constant `Double` values keyed by SSA valueID (for constant-divisor `remF64` specialization).
            let constFloat64ByID: [Int: Double]
            /// Inline string `JSValue` bits keyed by SSA valueID (for bit-exact `strictEq` fast paths).
            var constInlineStringByID: [Int: (low: UInt64, high15: UInt64)] = [:]
            /// Pairs of caller-saved GPRs (`x8..x15`) actually allocated by regalloc (saved/restored around C calls).
            let usedCallerGPRPairs: [(ARM64Reg, ARM64Reg, Int)]
            /// Free callee-saved GPR (`x27`) dedicated to caching `state->stepsRemaining` across loops.
            let cachedStepsReg: ARM64Reg?

            // Deopt table & retained constants built during emission
            var deoptPoints: [JSJITDeoptPoint] = []
            var deoptPointIndexByIRID: [Int: Int] = [:]
            var deoptStubLabels: [Int: ARM64Assembler.Label] = [:]
            var deoptStubOrder: [Int] = []
            var retainedConstants: [JSValue] = []
            var constantPointerTable: JSJITDeoptTable? = nil

            // Deferred cold stubs
            struct EdgeStub {
                let label: ARM64Assembler.Label
                let targetBlockID: Int
                let moves: [Tier2RegAlloc.PhiMove]
            }
            var edgeStubs: [EdgeStub] = []

            struct StepCheckStub {
                let label: ARM64Assembler.Label
                let returnLabel: ARM64Assembler.Label
                let bytecodeWord: Int
                let cost: Int
            }
            var stepCheckStubs: [StepCheckStub] = []

            struct RemNegStub {
                let label: ARM64Assembler.Label
                let returnLabel: ARM64Assembler.Label
                let deoptLabel: ARM64Assembler.Label
                let dividendReg: ARM64Reg
                let divisor: UInt64
                let ignoreNegZero: Bool
            }
            var remNegStubs: [RemNegStub] = []
            /// When non-nil, `deoptLabel(for:)` redirects to this local bailout label (used inside
            /// `fastSelfEntry` pure self-recursion stubs).
            var fastSelfBailoutLabel: ARM64Assembler.Label? = nil

            init(fn: IRFunction, alloc: Tier2RegAlloc.Allocation) {
                self.fn = fn
                self.alloc = alloc
                let totalInsts = fn.blocks.reduce(0) { $0 + $1.instructions.count }
                self.asm = ARM64Assembler(
                    capacity: max(128, max(fn.blocks.count * 32, totalInsts * 10)),
                    labelCapacity: max(32, fn.blocks.count * 3 + totalInsts / 2),
                    fixupCapacity: max(32, fn.blocks.count * 4 + totalInsts)
                )
                self.epilogueFalse = self.asm.makeLabel()
                self.epilogueTrue = self.asm.makeLabel()
                self.epiloguePreserveX0 = self.asm.makeLabel()
                self.sharedDeoptExit = self.asm.makeLabel()

                var bMap: [Int: Int] = [:]
                for (idx, b) in fn.blocks.enumerated() {
                    bMap[b.id] = idx
                }
                self.blockIdxByID = bMap

                var taSet = Set<Int>()
                var ownerMap: [Int: IRValue] = [:]
                var uses = [Int](repeating: 0, count: fn.values.count)
                var constI32: [Int: Int32] = [:]
                var constF64: [Int: Double] = [:]

                for block in fn.blocks {
                    for inst in block.instructions {
                        for opnd in inst.op.operands {
                            uses[opnd.id] &+= 1
                        }
                        switch inst.op {
                        case .guardTypedArray(let v, _, _):
                            taSet.insert(v.id)
                        case .loadArrayStorage(let arr):
                            if let res = inst.result {
                                ownerMap[res.id] = arr
                            }
                        case .constInt32(let c):
                            if let res = inst.result {
                                constI32[res.id] = c
                            }
                        case .constFloat64(let d):
                            if let res = inst.result {
                                constF64[res.id] = d
                            }
                        default:
                            break
                        }
                    }
                }
                for snap in fn.deoptSnapshots {
                    for (_, v) in snap.liveRegisters {
                        uses[v.id] &+= 1
                    }
                    for wb in snap.slotWritebacks {
                        uses[wb.object.id] &+= 1
                        uses[wb.value.id] &+= 1
                    }
                }
                self.typedArrayValueIDs = taSet
                self.storageOwnerArray = ownerMap
                self.valueUseCount = uses
                self.constInt32ByID = constI32
                self.constFloat64ByID = constF64

                var usedGPRs = Set<ARM64Reg>()
                for loc in alloc.locations {
                    if case .gpr(let reg) = loc { usedGPRs.insert(reg) }
                }
                let allPairs: [(ARM64Reg, ARM64Reg, Int)] = [
                    (.x8, .x9, 64), (.x10, .x11, 80), (.x12, .x13, 96), (.x14, .x15, 112),
                ]
                self.usedCallerGPRPairs = allPairs.filter {
                    usedGPRs.contains($0.0) || usedGPRs.contains($0.1)
                }
                self.cachedStepsReg = (!fn.loops.isEmpty && !usedGPRs.contains(.x27)) ? .x27 : nil

                for bID in alloc.blockOrder {
                    self.blockLabels[bID] = self.asm.makeLabel()
                }
            }

            // MARK: - Top-Level Emission

            mutating func emitAll() -> ([UInt32], JSJITDeoptTable)? {
                // Pre-scan all retained constants (`constString`, `constTagged`) and build their
                // stable pointer buffer BEFORE emitting code so `movImmediate` embeds exact addresses.
                if let fastSelfResult = tryEmitFastSelfRecursion() {
                    return fastSelfResult
                }
                var constIndexByInst: [Int: Int] = [:]  // key: bIdx * 1_000_000 + iIdx
                for (bIdx, block) in fn.blocks.enumerated() {
                    for (iIdx, inst) in block.instructions.enumerated() {
                        switch inst.op {
                        case .constString(let s):
                            constIndexByInst[bIdx * 1_000_000 + iIdx] = retainedConstants.count
                            retainedConstants.append(.string(JSString(s)))
                        case .constTagged(let c, let idx):
                            constIndexByInst[bIdx * 1_000_000 + iIdx] = retainedConstants.count
                            retainedConstants.append(c.constants[idx])
                        default:
                            break
                        }
                    }
                }

                // Allocate the constant buffer early in a temporary table; final table will be
                // constructed after deopt points are populated (Wait: to keep exact constant pointers
                // identical, we pre-populate deopt points right now for all referenced deoptIDs!).
                prepopulateDeoptPoints()
                let table = JSJITDeoptTable(points: deoptPoints, retainedConstants: retainedConstants)
                self.constantPointerTable = table
                for (bIdx, block) in fn.blocks.enumerated() {
                    for (iIdx, inst) in block.instructions.enumerated() {
                        if case .constString = inst.op, let res = inst.result,
                            let cIdx = constIndexByInst[bIdx * 1_000_000 + iIdx]
                        {
                            let ptr = table.constantPointer(at: cIdx)
                            if ptr.assumingMemoryBound(to: JSValue.self).words.pointee.isInlineString {
                                let low = ptr.load(fromByteOffset: 0, as: UInt64.self)
                                let high15 =
                                    ptr.load(fromByteOffset: 8, as: UInt64.self)
                                    & 0x00FF_FFFF_FFFF_FFFF
                                self.constInlineStringByID[res.id] = (low: low, high15: high15)
                            }
                        }
                    }
                }

                emitPrologue()

                for (orderIdx, bID) in alloc.blockOrder.enumerated() {
                    let bIdx = blockIdxByID[bID]!
                    let block = fn.blocks[bIdx]
                    let nextBlockID: Int? =
                        (orderIdx + 1 < alloc.blockOrder.count) ? alloc.blockOrder[orderIdx + 1] : nil
                    asm.bind(blockLabels[bID]!)

                    // Detect fused compare + branch at end of block.
                    let insns = block.instructions
                    var fusedCompareIndex: Int? = nil
                    if insns.count >= 2,
                        case .branch(let condVal, _, _) = insns[insns.count - 1].op,
                        let cmpRes = insns[insns.count - 2].result,
                        cmpRes.id == condVal.id,
                        valueUseCount[condVal.id] == 1
                    {
                        switch insns[insns.count - 2].op {
                        case .cmpI32, .cmpF64, .checkShape:
                            fusedCompareIndex = insns.count - 2
                        case .strictEq(let sa, let sb), .strictNe(let sa, let sb):
                            if constInlineStringByID[sa.id] != nil
                                || constInlineStringByID[sb.id] != nil
                            {
                                fusedCompareIndex = insns.count - 2
                            }
                        default:
                            break
                        }
                    }

                    // Pre-identify redundant guards, adjacent box+store/return fusions, and
                    // adjacent loadOwnSlot/loadDenseElem + unbox fusions within this block.
                    var skipIndices = Set<Int>()
                    var directUnboxedBoxForConsumer: [Int: IRValue] = [:]
                    var fusedLoadUnboxAt: [Int: (loadOp: IROp, unboxInst: IRInstruction)] = [:]

                    var scanIdx = 0
                    while scanIdx < insns.count {
                        let cur = insns[scanIdx]
                        // 1. Fuse `loadOwnSlot` / `loadDenseElem` -> optional `guard*` -> `unboxInt32`/`unboxFloat64`
                        //    when the boxed load result has no other uses (including deopt snapshots).
                        if let loadRes = cur.result {
                            let isFusableLoad: Bool
                            switch cur.op {
                            case .loadOwnSlot, .loadProtoSlot, .loadDenseElem: isFusableLoad = true
                            case .loadPolySlot(_, let entries, _):
                                isFusableLoad = entries.allSatisfy { $0.kind == .data }
                            default: isFusableLoad = false
                            }
                            if isFusableLoad {
                                let nextIdx = scanIdx + 1
                                // Pattern A: load -> guard -> unbox (2 uses total)
                                if nextIdx + 1 < insns.count, valueUseCount[loadRes.id] == 2 {
                                    let g = insns[nextIdx]
                                    let u = insns[nextIdx + 1]
                                    let matched: Bool =
                                        switch (g.op, u.op) {
                                        case (.guardInt32(let gv, let gd), .unboxInt32(let uv, let ud)):
                                            gv.id == loadRes.id && uv.id == loadRes.id && gd == ud
                                        case (.guardNumber(let gv, let gd), .unboxFloat64(let uv, let ud)):
                                            gv.id == loadRes.id && uv.id == loadRes.id && gd == ud
                                        default: false
                                        }
                                    if matched {
                                        skipIndices.insert(scanIdx)
                                        skipIndices.insert(nextIdx)
                                        fusedLoadUnboxAt[nextIdx + 1] = (cur.op, u)
                                        scanIdx += 3
                                        continue
                                    }
                                }
                                // Pattern B: load -> (optional pure/read-only insns) -> single-use unbox.
                                // Handles binary expressions like `a.x - b.x` or `p.y * p.z` where the
                                // RHS load intervenes between the LHS load and its `unbox*`.
                                if valueUseCount[loadRes.id] == 1 {
                                    var lookIdx = nextIdx
                                    var foundUnboxIdx: Int? = nil
                                    while lookIdx < insns.count {
                                        let cand = insns[lookIdx]
                                        if cand.op.isTerminator { break }
                                        switch cand.op {
                                        case .unboxInt32(let uv, _) where uv.id == loadRes.id,
                                            .unboxFloat64(let uv, _) where uv.id == loadRes.id:
                                            foundUnboxIdx = lookIdx
                                        default:
                                            break
                                        }
                                        if foundUnboxIdx != nil { break }
                                        // Only cross pure / heap-read / guard instructions so the
                                        // loaded heap location cannot be mutated before `unbox`.
                                        switch cand.op.memoryEffect {
                                        case .none, .readHeap, .guardCheck:
                                            lookIdx += 1
                                        default:
                                            lookIdx = insns.count
                                        }
                                    }
                                    if let uIdx = foundUnboxIdx {
                                        skipIndices.insert(scanIdx)
                                        fusedLoadUnboxAt[uIdx] = (cur.op, insns[uIdx])
                                        scanIdx += 1
                                        continue
                                    }
                                }
                            }
                        }

                        // 2. Skip redundant `guardInt32`/`guardNumber`/`guardBool` immediately before matching `unbox*`.
                        if scanIdx + 1 < insns.count {
                            let nxt = insns[scanIdx + 1]
                            let redundantGuard: Bool =
                                switch (cur.op, nxt.op) {
                                case (.guardInt32(let gv, let gd), .unboxInt32(let uv, let ud)),
                                    (.guardInt32(let gv, let gd), .f64ToI32(let uv, let ud)):
                                    gv.id == uv.id && gd == ud
                                case (.guardNumber(let gv, let gd), .unboxFloat64(let uv, let ud)):
                                    gv.id == uv.id && gd == ud
                                case (.guardBool(let gv, let gd), .unboxBool(let uv, let ud)):
                                    gv.id == uv.id && gd == ud
                                default: false
                                }
                            if redundantGuard {
                                skipIndices.insert(scanIdx)
                                scanIdx += 1
                                continue
                            }
                        }

                        // 3. Fuse `boxInt32`/`boxFloat64`/`boxBool` -> optional `guardBounds` ->
                        //    `storeOwnSlot`/`storeDenseElem`/`returnVal` when the boxed value has
                        //    only this single use (eliminates intermediate stack spill).
                        if scanIdx + 1 < insns.count, let boxRes = cur.result, valueUseCount[boxRes.id] == 1 {
                            let rawScalar: IRValue? =
                                switch cur.op {
                                case .boxInt32(let raw), .boxFloat64(let raw), .boxBool(let raw): raw
                                default: nil
                                }
                            if let raw = rawScalar {
                                var consumerIdx = scanIdx + 1
                                if consumerIdx + 1 < insns.count,
                                    case .guardBounds = insns[consumerIdx].op
                                {
                                    consumerIdx += 1
                                }
                                let nxt = insns[consumerIdx]
                                let consumesDirectly: Bool =
                                    switch nxt.op {
                                    case .storeOwnSlot(_, _, let v, _): v.id == boxRes.id
                                    case .storeDenseElem(_, _, let v): v.id == boxRes.id
                                    case .storeEnvVar(_, _, _, _, let v, _, _): v.id == boxRes.id
                                    case .returnVal(let v): v.id == boxRes.id
                                    default: false
                                    }
                                if consumesDirectly {
                                    skipIndices.insert(scanIdx)
                                    directUnboxedBoxForConsumer[consumerIdx] = raw
                                    scanIdx = consumerIdx + 1
                                    continue
                                }
                            }
                        }

                        scanIdx += 1
                    }

                    for iIdx in insns.indices {
                        if iIdx == fusedCompareIndex || skipIndices.contains(iIdx) { continue }
                        let inst = insns[iIdx]
                        if inst.op.isPhi { continue }
                        if let fused = fusedLoadUnboxAt[iIdx] {
                            emitFusedLoadUnbox(loadOp: fused.loadOp, unboxInst: fused.unboxInst)
                        } else if let directScalar = directUnboxedBoxForConsumer[iIdx] {
                            switch inst.op {
                            case .storeOwnSlot(let obj, let slot, _, _):
                                emitStoreOwnSlotDirectScalar(object: obj, slot: slot, scalar: directScalar)
                            case .storeDenseElem(let storage, let index, _):
                                emitStoreDenseElemDirectScalar(
                                    storage: storage,
                                    index: index,
                                    scalar: directScalar
                                )
                            case .storeEnvVar(
                                let varCode,
                                let varOffset,
                                let isGlobal,
                                _,
                                _,
                                let owner,
                                let deoptID
                            ):
                                emitInlineVariableStore(
                                    varCode: varCode,
                                    varOffset: varOffset,
                                    globalOnly: varCode !== fn.rootCode && isGlobal && owner == nil,
                                    scopeOwner: owner,
                                    value: directScalar,
                                    miss: deoptLabel(for: deoptID)
                                )
                            case .returnVal:
                                emitReturnVal(directScalar, bytecodeWord: inst.bytecodeWord)
                            default:
                                preconditionFailure("unexpected direct scalar consumer")
                            }
                        } else if iIdx == insns.count - 1, let cmpIdx = fusedCompareIndex {
                            emitFusedBranch(
                                cmpOp: insns[cmpIdx].op,
                                branchOp: inst.op,
                                fromBlockID: bID,
                                nextBlockID: nextBlockID
                            )
                        } else {
                            emitInstruction(
                                inst,
                                bIdx: bIdx,
                                iIdx: iIdx,
                                blockID: bID,
                                nextBlockID: nextBlockID,
                                constIndexByInst: constIndexByInst
                            )
                        }
                    }
                }

                // Emit deferred edge trampoline stubs (phi parallel copies on critical edges).
                for stub in edgeStubs {
                    asm.bind(stub.label)
                    emitPhiMoves(stub.moves)
                    asm.b(blockLabels[stub.targetBlockID]!)
                }

                // Emit deferred cold `stepCheck` stubs.
                for stub in stepCheckStubs {
                    emitStepCheckSlowStub(stub)
                }

                // Emit deferred cold negative-dividend `remI32` stubs.
                for stub in remNegStubs {
                    asm.bind(stub.label)
                    asm.movImmediate(.x2, stub.divisor)
                    asm.sdiv(.x1, stub.dividendReg, .x2, width: .w32)
                    asm.msub(.x0, .x1, .x2, stub.dividendReg, width: .w32)
                    if !stub.ignoreNegZero {
                        asm.cbz(.x0, stub.deoptLabel, width: .w32)
                    }
                    asm.b(stub.returnLabel)
                }

                // Emit per-site 2-instruction deopt stubs + shared deopt save-and-exit trampoline.
                emitDeoptStubs()

                // Emit shared cleanup + epilogue.
                emitEpilogue()

                // Emit per-loop-header Tier-2 OSR entry stubs (after main epilogue so normal
                // entry stays at byte offset 0).
                table.osrByteOffsets = emitOSREntryStubs(constIndexByInst: constIndexByInst)

                return (asm.finish(), table)
            }

            // MARK: - Fast Pure Native Self-Recursion

            /// Emits a lightweight native ARM64 self-recursive entry (`bl fastSelfEntry`) for pure
            /// numeric self-recursive functions (`1...4` unboxed `i32`/`f64` args, unboxed return),
            /// eliminating per-call `JSFrame` allocation, boxing, and ARC traffic while falling back
            /// cleanly to bytecode word 0 on overflow, stack exhaustion, or guard miss.
            private mutating func tryEmitFastSelfRecursion() -> ([UInt32], JSJITDeoptTable)? {
                guard fn.loops.isEmpty, alloc.scalarSpillCount == 0 else { return nil }
                let paramCount = fn.rootCode.parameterCount
                guard paramCount >= 1 && paramCount <= 4 else { return nil }

                var defOpByID: [Int: IROp] = [:]
                var usesByID: [Int: [(bIdx: Int, iIdx: Int, op: IROp)]] = [:]
                for (bIdx, blk) in fn.blocks.enumerated() {
                    for (iIdx, inst) in blk.instructions.enumerated() {
                        if let res = inst.result { defOpByID[res.id] = inst.op }
                        for opnd in inst.op.operands {
                            usesByID[opnd.id, default: []].append((bIdx, iIdx, inst.op))
                        }
                    }
                }

                // 1. Validate purity and collect self-calls, params, and returns.
                var selfCallInsts:
                    [(bIdx: Int, iIdx: Int, resID: Int, calleeVal: IRValue?, args: [IRValue])] = []
                var paramValIDs: [Int: Int] = [:]  // paramIndex -> valID
                var returnRawByInst: [Int: IRValue] = [:]  // bIdx*1_000_000+iIdx -> raw scalar
                var retType: IRType? = nil

                var paramValToIndex: [Int: Int] = [:]
                var returnParamIndexByInst: [Int: Int] = [:]
                for blk in fn.blocks {
                    for inst in blk.instructions {
                        if case .param(let pIdx) = inst.op, let res = inst.result,
                            pIdx >= 0 && pIdx < paramCount
                        {
                            paramValToIndex[res.id] = pIdx
                        }
                    }
                }
                for (bIdx, blk) in fn.blocks.enumerated() {
                    for (iIdx, inst) in blk.instructions.enumerated() {
                        switch inst.op {
                        case .param(let pIdx):
                            if let res = inst.result, pIdx >= 0 && pIdx < paramCount {
                                paramValIDs[pIdx] = res.id
                            }
                        case .constInt32, .constFloat64, .constBool, .constNull, .constUndefined, .phi,
                            .guardInt32, .guardNumber, .guardBool, .guardFunction,
                            .addI32, .subI32, .mulI32, .addI32Wrap, .subI32Wrap, .mulI32Wrap,
                            .remI32, .negI32,
                            .bitAndI32, .bitOrI32, .bitXorI32, .bitNotI32, .shlI32, .shrI32,
                            .ushrI32, .ushrI32Raw, .cmpI32,
                            .addF64, .subF64, .mulF64, .divF64, .negF64, .cmpF64,
                            .mathClz32, .mathImul,
                            .boxInt32, .boxFloat64, .boxBool,
                            .unboxInt32, .unboxFloat64, .unboxBool,
                            .i32ToF64, .f64ToI32, .f64ToI32Trunc,
                            .toBool, .logicalNot,
                            .jump, .branch, .switchI32, .unreachable:
                            break
                        case .loadEnvVar(_, _, _, _, let owner, _):
                            if owner != nil { return nil }
                        case .callDirect(let callee, let calleeVal, _, let args, _, _, let deoptID):
                            guard callee === fn.rootCode,
                                fn.deoptSnapshots[deoptID].inlineDepth <= 1,
                                args.count == paramCount,
                                let res = inst.result
                            else { return nil }
                            selfCallInsts.append((bIdx, iIdx, res.id, calleeVal, args))
                        case .returnVal(let v):
                            if let pIdx = paramValToIndex[v.id] {
                                returnParamIndexByInst[bIdx * 1_000_000 + iIdx] = pIdx
                            } else {
                                let raw: IRValue
                                let rTy: IRType
                                switch defOpByID[v.id] {
                                case .boxInt32(let r): (raw, rTy) = (r, .int32)
                                case .boxFloat64(let r): (raw, rTy) = (r, .float64)
                                default:
                                    if v.type == .int32 || v.type == .float64 {
                                        (raw, rTy) = (v, v.type)
                                    } else {
                                        return nil
                                    }
                                }
                                if let existing = retType, existing != rTy { return nil }
                                retType = rTy
                                returnRawByInst[bIdx * 1_000_000 + iIdx] = raw
                            }
                        default:
                            return nil
                        }
                    }
                }
                guard !selfCallInsts.isEmpty else { return nil }

                // 2. Identify unboxed parameter values in entry block.
                var paramTypes = [IRType](repeating: .int32, count: paramCount)
                var paramUnboxVals: [[IRValue]] = Array(repeating: [], count: paramCount)
                var skippedValIDs = Set<Int>()
                var skippedInstKeys = Set<Int>()

                for k in 0..<paramCount {
                    guard let pValID = paramValIDs[k] else { return nil }
                    skippedValIDs.insert(pValID)
                    let pUses = usesByID[pValID] ?? []
                    var pType: IRType? = nil
                    for u in pUses {
                        switch u.op {
                        case .guardInt32:
                            if let existing = pType, existing != .int32 { return nil }
                            pType = .int32
                            skippedInstKeys.insert(u.bIdx * 1_000_000 + u.iIdx)
                        case .guardNumber:
                            if let existing = pType, existing != .float64 { return nil }
                            pType = .float64
                            skippedInstKeys.insert(u.bIdx * 1_000_000 + u.iIdx)
                        case .unboxInt32:
                            guard u.bIdx == 0, let res = fn.blocks[u.bIdx].instructions[u.iIdx].result else {
                                return nil
                            }
                            if let existing = pType, existing != .int32 { return nil }
                            pType = .int32
                            paramUnboxVals[k].append(res)
                            skippedInstKeys.insert(u.bIdx * 1_000_000 + u.iIdx)
                        case .unboxFloat64:
                            guard u.bIdx == 0, let res = fn.blocks[u.bIdx].instructions[u.iIdx].result else {
                                return nil
                            }
                            if let existing = pType, existing != .float64 { return nil }
                            pType = .float64
                            paramUnboxVals[k].append(res)
                            skippedInstKeys.insert(u.bIdx * 1_000_000 + u.iIdx)
                        case .returnVal:
                            break
                        default:
                            return nil
                        }
                    }
                    guard let resolvedPType = pType, !paramUnboxVals[k].isEmpty else { return nil }
                    paramTypes[k] = resolvedPType
                }

                // Resolve any `returnVal(param(k))` into `returnRawByInst` using `paramUnboxVals[k][0]`.
                for (rKey, pIdx) in returnParamIndexByInst {
                    let pTy = paramTypes[pIdx]
                    if let existing = retType, existing != pTy { return nil }
                    retType = pTy
                    returnRawByInst[rKey] = paramUnboxVals[pIdx][0]
                }
                guard let finalRetType = retType else { return nil }

                // 3. Validate every self-call's callee, unboxed args, and unboxed result uses.
                struct EnvCalleeCheck: Equatable {
                    let varOffset: Int
                }
                var envCalleeChecks: [EnvCalleeCheck] = []
                var callArgRaws: [Int: [IRValue]] = [:]
                var callResultTargets: [Int: [IRValue]] = [:]

                for sc in selfCallInsts {
                    let callKey = sc.bIdx * 1_000_000 + sc.iIdx
                    if let cVal = sc.calleeVal {
                        switch defOpByID[cVal.id] {
                        case .param(let pIdx) where pIdx == JSBytecode.functionRegister:
                            break
                        case .loadEnvVar(let vCode, let varOffset, _, _, nil, _)
                        where vCode === fn.rootCode:
                            let check = EnvCalleeCheck(varOffset: varOffset)
                            if !envCalleeChecks.contains(check) { envCalleeChecks.append(check) }
                            skippedValIDs.insert(cVal.id)
                            for u in (usesByID[cVal.id] ?? []) {
                                switch u.op {
                                case .guardFunction(_, let expected, _) where expected === fn.rootCode:
                                    skippedInstKeys.insert(u.bIdx * 1_000_000 + u.iIdx)
                                case .callDirect(let c, let cv, _, _, _, _, _)
                                where c === fn.rootCode && cv?.id == cVal.id:
                                    break
                                default:
                                    return nil
                                }
                            }
                        default:
                            return nil
                        }
                    }

                    var raws: [IRValue] = []
                    for (k, argVal) in sc.args.enumerated() {
                        switch (paramTypes[k], defOpByID[argVal.id]) {
                        case (.int32, .boxInt32(let raw)):
                            raws.append(raw)
                        case (.float64, .boxFloat64(let raw)):
                            raws.append(raw)
                        default:
                            return nil
                        }
                    }
                    callArgRaws[callKey] = raws

                    var targets: [IRValue] = []
                    for u in (usesByID[sc.resID] ?? []) {
                        switch (finalRetType, u.op) {
                        case (.int32, .guardInt32), (.float64, .guardNumber):
                            skippedInstKeys.insert(u.bIdx * 1_000_000 + u.iIdx)
                        case (.int32, .unboxInt32):
                            guard let r = fn.blocks[u.bIdx].instructions[u.iIdx].result else { return nil }
                            targets.append(r)
                            skippedInstKeys.insert(u.bIdx * 1_000_000 + u.iIdx)
                        case (.float64, .unboxFloat64):
                            guard let r = fn.blocks[u.bIdx].instructions[u.iIdx].result else { return nil }
                            targets.append(r)
                            skippedInstKeys.insert(u.bIdx * 1_000_000 + u.iIdx)
                        default:
                            return nil
                        }
                    }
                    callResultTargets[callKey] = targets
                    skippedValIDs.insert(sc.resID)
                }

                // Mark unused tagged ops skipped and verify NO surviving op touches tagged spills.
                for (bIdx, blk) in fn.blocks.enumerated() {
                    for (iIdx, inst) in blk.instructions.enumerated() {
                        let key = bIdx * 1_000_000 + iIdx
                        if skippedInstKeys.contains(key) { continue }
                        switch inst.op {
                        case .param, .constUndefined, .constNull, .boxInt32, .boxFloat64, .boxBool:
                            skippedInstKeys.insert(key)
                            if let r = inst.result { skippedValIDs.insert(r.id) }
                        case .loadEnvVar:
                            guard let r = inst.result, skippedValIDs.contains(r.id) else { return nil }
                            skippedInstKeys.insert(key)
                        case .callDirect, .returnVal:
                            break
                        default:
                            if let r = inst.result, r.type.isTaggedCompatible { return nil }
                            for opnd in inst.op.operands {
                                if opnd.type.isTaggedCompatible { return nil }
                            }
                        }
                    }
                }

                // Collect used allocatable GPRs & FPRs for compact recursive save/restore.
                var usedGPRSet = Set<ARM64Reg>()
                var usedFPRSet = Set<ARM64FPReg>()
                for (vID, locOpt) in alloc.locations.enumerated() where !skippedValIDs.contains(vID) {
                    guard let loc = locOpt else { continue }
                    switch loc {
                    case .gpr(let r): usedGPRSet.insert(r)
                    case .fpr(let f): usedFPRSet.insert(f)
                    case .scalarSpill, .taggedSpill: return nil
                    }
                }
                let usedGPRs = Tier2RegAlloc.allocatableGPRs.filter { usedGPRSet.contains($0) }
                let usedFPRs = Tier2RegAlloc.allocatableFPRs.filter { usedFPRSet.contains($0) }

                // Register single empty-materialization entry deopt point (word 0).
                let entryDeoptIdx = deoptPoints.count
                deoptPoints.append(JSJITDeoptPoint(resumeWord: 0, virtualRegisters: []))
                let table = JSJITDeoptTable(points: deoptPoints, retainedConstants: [])
                self.constantPointerTable = table

                let fastSelfEntry = asm.makeLabel()
                let entryDeopt = asm.makeLabel()
                let fastBailDec = asm.makeLabel()
                let fastBailNoDec = asm.makeLabel()
                let fastChargeSteps = asm.makeLabel()
                let afterChargeSteps = asm.makeLabel()

                // --- 1. Top-level Tier-2 Entry Wrapper (byte offset 0) ---
                emitPrologue()

                let fr = jitOffsets.frame
                let st = jitOffsets.executionState
                asm.ldr(.x0, base: Self.rFrame, offset: fr.scopeDepth, width: .w32)
                asm.cbnz(.x0, entryDeopt, width: .w32)
                asm.ldrh(.x0, base: Self.rFrame, offset: fr.flags)
                let flagsOk = asm.makeLabel()
                asm.cbz(.x0, flagsOk, width: .w32)
                asm.cmp(.x0, imm12: UInt32(JSFrame.Flags.isEntry.rawValue), width: .w32)
                asm.b(.eq, flagsOk)
                asm.cmp(.x0, imm12: UInt32(JSFrame.Flags.isGetter.rawValue), width: .w32)
                asm.b(.ne, entryDeopt)
                asm.bind(flagsOk)

                for check in envCalleeChecks {
                    emitCheckEnvVarIsFunction(
                        varOffset: check.varOffset,
                        expectedCode: fn.rootCode,
                        miss: entryDeopt
                    )
                }

                for k in 0..<paramCount {
                    let regOff = k * MemoryLayout<JSValue>.stride
                    asm.ldrb(.x1, base: Self.rRegs, offset: regOff + jitOffsets.valueWords.tag)
                    asm.cmp(.x1, imm12: UInt32(JSValueWords.numberTag), width: .w32)
                    asm.b(.ne, entryDeopt)
                    asm.ldr(.d0, base: Self.rRegs, offset: regOff)
                    if paramTypes[k] == .int32 {
                        asm.fjcvtzs(.x0, .d0)
                        asm.b(.ne, entryDeopt)
                        asm.str(.x0, base: .sp, offset: 160 + k * 8)
                    } else {
                        asm.str(.d0, base: .sp, offset: 160 + k * 8)
                    }
                }
                let argGPRs: [ARM64Reg] = [.x0, .x1, .x2, .x3]
                let argFPRs: [ARM64FPReg] = [.d0, .d1, .d2, .d3]
                for k in 0..<paramCount {
                    if paramTypes[k] == .int32 {
                        asm.ldr(argGPRs[k], base: .sp, offset: 160 + k * 8)
                    } else {
                        asm.ldr(argFPRs[k], base: .sp, offset: 160 + k * 8)
                    }
                }

                asm.bl(fastSelfEntry)
                asm.cbnz(.x1, entryDeopt, width: .w32)

                if finalRetType == .int32 {
                    asm.scvtf(.d0, .x0, width: .w32)
                }
                asm.str(.d0, base: .sp, offset: 160)
                let regCount = fn.rootCode.registerCount
                let isEntryRet = asm.makeLabel()
                let isGetterRet = asm.makeLabel()
                let retStoreAndPop = asm.makeLabel()
                asm.ldrh(.x0, base: Self.rFrame, offset: fr.flags)
                asm.cbz(.x0, retStoreAndPop, width: .w32)
                asm.cmp(.x0, imm12: UInt32(JSFrame.Flags.isEntry.rawValue), width: .w32)
                asm.b(.eq, isEntryRet)
                asm.bind(isGetterRet)
                asm.ldr(.x6, base: Self.rFrame, offset: fr.result)
                asm.ldr(.d0, base: .sp, offset: 160)
                emitStorePlainFloatJSValue(fp: .d0, dstAddr: .x6)
                emitClearFrameSlotIfNonPlain(regOffset: JSBytecode.functionRegister * 16)
                emitClearFrameSlotIfNonPlain(regOffset: JSBytecode.thisRegister * 16)
                emitClearFrameRegistersRange(count: regCount)
                emitPopFrameAndReturn(isEntry: false)

                asm.bind(isEntryRet)
                asm.ldr(.x6, base: Self.rFrame, offset: fr.result)
                asm.ldr(.d0, base: .sp, offset: 160)
                emitStorePlainFloatJSValue(fp: .d0, dstAddr: .x6)
                emitClearFrameSlotIfNonPlain(regOffset: JSBytecode.thisRegister * 16)
                emitClearFrameRegistersRange(count: regCount)
                emitPopFrameAndReturn(isEntry: true)

                asm.bind(retStoreAndPop)
                asm.ldr(.x6, base: Self.rFrame, offset: fr.result)
                asm.ldr(.d0, base: .sp, offset: 160)
                emitStorePlainFloatJSValue(fp: .d0, dstAddr: .x6)
                emitClearFrameRegistersRange(count: regCount)
                emitPopFrameAndReturn(isEntry: false)

                asm.bind(entryDeopt)
                asm.movImmediate(.x16, UInt64(entryDeoptIdx))
                asm.b(sharedDeoptExit)

                // --- 2. Compact Native Recursive Entry (`fastSelfEntry`) ---
                let gprSaveBytes = ((usedGPRs.count + 1) / 2) * 16
                let fprSaveBytes = ((usedFPRs.count + 1) / 2) * 16
                let argScratchBytes = paramCount > 1 ? 32 : 0
                let selfFrameSize = 16 + gprSaveBytes + fprSaveBytes + argScratchBytes
                let entrySteps = fn.rootCode.entrySteps &+ 2

                asm.bind(fastSelfEntry)
                asm.sub(.sp, .sp, imm12: UInt32(selfFrameSize))
                asm.stp(.x29, .x30, base: .sp, offset: 0)
                var saveOff = 16
                var gIdx = 0
                while gIdx < usedGPRs.count {
                    if gIdx + 1 < usedGPRs.count {
                        asm.stp(usedGPRs[gIdx], usedGPRs[gIdx + 1], base: .sp, offset: saveOff)
                    } else {
                        asm.str(usedGPRs[gIdx], base: .sp, offset: saveOff)
                    }
                    saveOff += 16
                    gIdx += 2
                }
                var fIdx = 0
                while fIdx < usedFPRs.count {
                    if fIdx + 1 < usedFPRs.count {
                        asm.stp(usedFPRs[fIdx], usedFPRs[fIdx + 1], base: .sp, offset: saveOff)
                    } else {
                        asm.str(usedFPRs[fIdx], base: .sp, offset: saveOff)
                    }
                    saveOff += 16
                    fIdx += 2
                }
                let argScratchOff = saveOff

                asm.ldr(.x16, base: Self.rState, offset: st.callDepth)
                asm.ldr(.x17, base: Self.rState, offset: st.maximumCallDepth)
                asm.cmp(.x16, .x17)
                asm.b(.ge, fastBailNoDec)
                asm.add(.x16, .x16, imm12: 1)
                asm.str(.x16, base: Self.rState, offset: st.callDepth)

                asm.ldr(.x16, base: Self.rState, offset: st.stepsRemaining)
                asm.and(.x17, .x16, bitmask: 63)
                if entrySteps <= 4095 {
                    asm.cmp(.x17, imm12: UInt32(entrySteps))
                } else {
                    asm.movImmediate(.x4, Int64(entrySteps))
                    asm.cmp(.x17, .x4)
                }
                asm.b(.lo, fastChargeSteps)
                if entrySteps <= 4095 {
                    asm.sub(.x16, .x16, imm12: UInt32(entrySteps))
                } else {
                    asm.movImmediate(.x4, Int64(entrySteps))
                    asm.sub(.x16, .x16, .x4)
                }
                asm.str(.x16, base: Self.rState, offset: st.stepsRemaining)
                asm.bind(afterChargeSteps)

                for k in 0..<paramCount {
                    for target in paramUnboxVals[k] {
                        if paramTypes[k] == .int32 {
                            storeGPR(argGPRs[k], to: target, width: .w32)
                        } else {
                            storeFPR(argFPRs[k], to: target)
                        }
                    }
                }

                self.fastSelfBailoutLabel = fastBailDec
                let fastReturnOK = asm.makeLabel()

                for (orderIdx, bID) in alloc.blockOrder.enumerated() {
                    let bIdx = blockIdxByID[bID]!
                    let block = fn.blocks[bIdx]
                    let nextBlockID: Int? =
                        (orderIdx + 1 < alloc.blockOrder.count) ? alloc.blockOrder[orderIdx + 1] : nil
                    asm.bind(blockLabels[bID]!)

                    let insns = block.instructions
                    var fusedCompareIndex: Int? = nil
                    if insns.count >= 2,
                        case .branch(let condVal, _, _) = insns[insns.count - 1].op,
                        let cmpRes = insns[insns.count - 2].result,
                        cmpRes.id == condVal.id,
                        valueUseCount[condVal.id] == 1
                    {
                        switch insns[insns.count - 2].op {
                        case .cmpI32, .cmpF64:
                            fusedCompareIndex = insns.count - 2
                        default:
                            break
                        }
                    }

                    for iIdx in insns.indices {
                        let key = bIdx * 1_000_000 + iIdx
                        if iIdx == fusedCompareIndex || skippedInstKeys.contains(key) { continue }
                        let inst = insns[iIdx]
                        if inst.op.isPhi { continue }

                        if let argRaws = callArgRaws[key] {
                            if paramCount == 1 {
                                if paramTypes[0] == .int32 {
                                    let rArg = loadGPR(argRaws[0], scratch: .x0, width: .w32)
                                    if rArg != .x0 { asm.mov(.x0, rArg, width: .w32) }
                                } else {
                                    let dArg = loadFPR(argRaws[0], scratch: .d0)
                                    if dArg != .d0 { asm.fmov(.d0, dArg) }
                                }
                            } else {
                                for k in 0..<paramCount {
                                    if paramTypes[k] == .int32 {
                                        let rArg = loadGPR(argRaws[k], scratch: .x4, width: .w32)
                                        asm.str(rArg, base: .sp, offset: argScratchOff + k * 8, width: .w32)
                                    } else {
                                        let dArg = loadFPR(argRaws[k], scratch: .d4)
                                        asm.str(dArg, base: .sp, offset: argScratchOff + k * 8)
                                    }
                                }
                                for k in 0..<paramCount {
                                    if paramTypes[k] == .int32 {
                                        asm.ldr(
                                            argGPRs[k],
                                            base: .sp,
                                            offset: argScratchOff + k * 8,
                                            width: .w32
                                        )
                                    } else {
                                        asm.ldr(argFPRs[k], base: .sp, offset: argScratchOff + k * 8)
                                    }
                                }
                            }
                            asm.bl(fastSelfEntry)
                            asm.cbnz(.x1, fastBailDec, width: .w32)
                            for target in (callResultTargets[key] ?? []) {
                                if finalRetType == .int32 {
                                    storeGPR(.x0, to: target, width: .w32)
                                } else {
                                    storeFPR(.d0, to: target)
                                }
                            }
                        } else if let retRaw = returnRawByInst[key] {
                            if finalRetType == .int32 {
                                let rRet = loadGPR(retRaw, scratch: .x0, width: .w32)
                                if rRet != .x0 { asm.mov(.x0, rRet, width: .w32) }
                            } else {
                                let dRet = loadFPR(retRaw, scratch: .d0)
                                if dRet != .d0 { asm.fmov(.d0, dRet) }
                            }
                            asm.b(fastReturnOK)
                        } else if iIdx == insns.count - 1, let cmpIdx = fusedCompareIndex {
                            emitFusedBranch(
                                cmpOp: insns[cmpIdx].op,
                                branchOp: inst.op,
                                fromBlockID: bID,
                                nextBlockID: nextBlockID
                            )
                        } else {
                            emitInstruction(
                                inst,
                                bIdx: bIdx,
                                iIdx: iIdx,
                                blockID: bID,
                                nextBlockID: nextBlockID,
                                constIndexByInst: [:]
                            )
                        }
                    }
                }

                func emitFastSelfEpilogue() {
                    var off = 16
                    var gi = 0
                    while gi < usedGPRs.count {
                        if gi + 1 < usedGPRs.count {
                            asm.ldp(usedGPRs[gi], usedGPRs[gi + 1], base: .sp, offset: off)
                        } else {
                            asm.ldr(usedGPRs[gi], base: .sp, offset: off)
                        }
                        off += 16
                        gi += 2
                    }
                    var fi = 0
                    while fi < usedFPRs.count {
                        if fi + 1 < usedFPRs.count {
                            asm.ldp(usedFPRs[fi], usedFPRs[fi + 1], base: .sp, offset: off)
                        } else {
                            asm.ldr(usedFPRs[fi], base: .sp, offset: off)
                        }
                        off += 16
                        fi += 2
                    }
                    asm.ldp(.x29, .x30, base: .sp, offset: 0)
                    asm.add(.sp, .sp, imm12: UInt32(selfFrameSize))
                    asm.ret()
                }

                asm.bind(fastReturnOK)
                asm.ldr(.x16, base: Self.rState, offset: st.callDepth)
                asm.sub(.x16, .x16, imm12: 1)
                asm.str(.x16, base: Self.rState, offset: st.callDepth)
                asm.movz(.x1, 0, width: .w32)
                emitFastSelfEpilogue()

                for stub in edgeStubs {
                    asm.bind(stub.label)
                    emitPhiMoves(stub.moves)
                    asm.b(blockLabels[stub.targetBlockID]!)
                }
                for stub in remNegStubs {
                    asm.bind(stub.label)
                    asm.movImmediate(.x2, stub.divisor)
                    asm.sdiv(.x1, stub.dividendReg, .x2, width: .w32)
                    asm.msub(.x0, .x1, .x2, stub.dividendReg, width: .w32)
                    if !stub.ignoreNegZero {
                        asm.cbz(.x0, stub.deoptLabel, width: .w32)
                    }
                    asm.b(stub.returnLabel)
                }

                asm.bind(fastChargeSteps)
                asm.sub(.sp, .sp, imm12: 64)
                asm.stp(.x0, .x1, base: .sp, offset: 0)
                asm.stp(.x2, .x3, base: .sp, offset: 16)
                asm.stp(.d0, .d1, base: .sp, offset: 32)
                asm.stp(.d2, .d3, base: .sp, offset: 48)
                asm.mov(.x0, Self.rState)
                asm.movImmediate(.x1, Int64(entrySteps))
                asm.ldr(.x9, base: Self.rRuntime, offset: chargeStepsFastOffset)
                asm.blr(.x9)
                asm.mov(.x16, .x0, width: .w32)
                asm.ldp(.d2, .d3, base: .sp, offset: 48)
                asm.ldp(.d0, .d1, base: .sp, offset: 32)
                asm.ldp(.x2, .x3, base: .sp, offset: 16)
                asm.ldp(.x0, .x1, base: .sp, offset: 0)
                asm.add(.sp, .sp, imm12: 64)
                asm.cbz(.x16, fastBailDec, width: .w32)
                asm.b(afterChargeSteps)

                asm.bind(fastBailDec)
                asm.ldr(.x16, base: Self.rState, offset: st.callDepth)
                asm.sub(.x16, .x16, imm12: 1)
                asm.str(.x16, base: Self.rState, offset: st.callDepth)
                asm.bind(fastBailNoDec)
                asm.movz(.x1, 1, width: .w32)
                emitFastSelfEpilogue()

                self.fastSelfBailoutLabel = nil

                emitDeoptStubs()
                emitEpilogue()
                return (asm.finish(), table)
            }

            /// Verifies that the cached lexical or global variable at `varOffset` currently holds
            /// a JS bytecode function with `expectedCode`, branching to `miss` otherwise.
            private mutating func emitCheckEnvVarIsFunction(
                varOffset: Int,
                expectedCode: JSBytecode,
                miss: ARM64Assembler.Label
            ) {
                let env = jitOffsets.environmentCache
                let scope = jitOffsets.scope
                let state = jitOffsets.executionState
                let obj = jitOffsets.object
                let cachePtr = UnsafeRawPointer(fn.rootCode.variables.start) + varOffset
                let checkTarget = asm.makeLabel()
                let walkLoop = asm.makeLabel()
                let tryGlobal = asm.makeLabel()
                let checkFn = asm.makeLabel()

                asm.movImmediate(.x0, cachePtr)
                asm.ldr(.x1, base: .x0, offset: env.fixedStart)
                asm.cbz(.x1, tryGlobal)
                asm.ldr(.x2, base: Self.rFrame, offset: jitOffsets.frame.scope)
                asm.cbz(.x2, tryGlobal)
                asm.ldr(.x3, base: .x0, offset: env.distance, width: .w32)
                asm.cmp(.x3, imm12: 0, width: .w32)
                asm.b(.le, checkTarget)
                asm.ldr(.x4, base: .x2, offset: scope.layoutID)
                asm.cmp(.x4, .x1)
                asm.b(.ne, tryGlobal)
                asm.bind(walkLoop)
                asm.ldr(.x2, base: .x2, offset: scope.parentRef)
                asm.cbz(.x2, tryGlobal)
                asm.subs(.x3, .x3, imm12: 1, width: .w32)
                asm.b(.gt, walkLoop)
                asm.bind(checkTarget)
                asm.ldr(.x4, base: .x2, offset: scope.layoutID)
                asm.ldr(.x5, base: .x0, offset: env.targetLayout)
                asm.cmp(.x4, .x5)
                asm.b(.ne, tryGlobal)
                asm.ldrb(.x4, base: .x2, offset: scope.bindingsIsFixed)
                asm.cbz(.x4, tryGlobal, width: .w32)
                asm.ldr(.x4, base: .x2, offset: scope.bindingsValues)
                asm.cbz(.x4, tryGlobal)
                asm.ldr(.x5, base: .x0, offset: env.slot, width: .w32)
                asm.add(.x4, .x4, .x5, shift: .lsl, amount: 4)
                asm.ldrb(.x1, base: .x4, offset: jitOffsets.binding.flags)
                asm.tst(.x1, bitmask: UInt64(JSScope.Binding.Flags.initialized.rawValue), width: .w32)
                asm.b(.eq, miss)
                asm.b(checkFn)

                asm.bind(tryGlobal)
                asm.ldrb(.x1, base: .x0, offset: env.isGlobal)
                asm.cbz(.x1, miss, width: .w32)
                asm.ldr(.x1, base: .x0, offset: env.generalLayout)
                asm.cbz(.x1, miss)
                asm.ldr(.x2, base: .x0, offset: env.generalEpoch)
                asm.ldr(.x3, base: Self.rState, offset: state.bindingEpoch)
                asm.cmp(.x2, .x3)
                asm.b(.ne, miss)
                asm.ldr(.x2, base: Self.rFrame, offset: jitOffsets.frame.scope)
                asm.ldr(.x3, base: .x2, offset: scope.layoutID)
                asm.cmp(.x1, .x3)
                asm.b(.ne, miss)
                asm.ldr(.x2, base: Self.rState, offset: state.globalObject)
                asm.ldr(.x3, base: .x2, offset: obj.shapeID, width: .w32)
                asm.ldr(.x5, base: .x0, offset: env.globalPlaceShape, width: .w32)
                asm.cmp(.x3, .x5, width: .w32)
                asm.b(.ne, miss)
                asm.ldr(.x5, base: .x0, offset: env.globalPlaceSlot, width: .w32)
                asm.ldr(.x4, base: .x2, offset: obj.slots)
                asm.add(.x4, .x4, .x5, shift: .lsl, amount: 4)

                asm.bind(checkFn)
                asm.ldrb(.x1, base: .x4, offset: jitOffsets.valueWords.tag)
                asm.cmp(.x1, imm12: UInt32(JSValueWords.objectTag), width: .w32)
                asm.b(.ne, miss)
                asm.ldr(.x0, base: .x4, offset: 0)
                asm.ldrb(.x1, base: .x0, offset: obj.kind)
                asm.cmp(.x1, imm12: UInt32(obj.kindFunction), width: .w32)
                asm.b(.ne, miss)
                asm.ldrb(.x1, base: .x0, offset: jitOffsets.function.isNative)
                asm.cbnz(.x1, miss, width: .w32)
                asm.ldr(.x1, base: .x0, offset: jitOffsets.function.code)
                asm.movImmediate(.x2, Unmanaged.passUnretained(expectedCode).toOpaque())
                asm.cmp(.x1, .x2)
                asm.b(.ne, miss)
            }

            // MARK: - Deopt Table Prepopulation

            private mutating func prepopulateDeoptPoints() {
                for block in fn.blocks {
                    for inst in block.instructions {
                        if let irDeoptID = inst.op.deoptID {
                            _ = ensureDeoptPoint(forIRDeoptID: irDeoptID)
                        }
                    }
                }
                // Pre-register empty-materialization bailout deopt points for root loop OSR stubs.
                // Because `frame->registers` is already fully materialized by Tier-1/interpreter
                // when entering an OSR stub, bailing out leaves all registers intact and resumes at
                // `headerBytecodeWord`.
                for loop in fn.loops {
                    guard let hIdx = blockIdxByID[loop.headerBlockID] else { continue }
                    let hb = fn.blocks[hIdx]
                    guard hb.bytecodeWord > 0,
                        let eid = hb.entrySnapshotID,
                        eid < fn.deoptSnapshots.count,
                        fn.deoptSnapshots[eid].inlineDepth == 0
                    else { continue }
                    let key = -1 - loop.headerBlockID
                    guard deoptPointIndexByIRID[key] == nil else { continue }
                    let idx = deoptPoints.count
                    deoptPoints.append(
                        JSJITDeoptPoint(resumeWord: Int32(hb.bytecodeWord), virtualRegisters: [])
                    )
                    deoptPointIndexByIRID[key] = idx
                    deoptStubLabels[key] = asm.makeLabel()
                    deoptStubOrder.append(key)
                }
            }

            // MARK: - Tier-2 Loop OSR Entry Stubs

            private mutating func emitOSREntryStubs(
                constIndexByInst: [Int: Int]
            ) -> [Int: Int] {
                guard !fn.loops.isEmpty else { return [:] }

                // Index every value's defining `(blockID, bIdx, iIdx, inst)`.
                var defInfo: [Int: (blockID: Int, bIdx: Int, iIdx: Int, inst: IRInstruction)] = [:]
                for (bIdx, block) in fn.blocks.enumerated() {
                    for (iIdx, inst) in block.instructions.enumerated() {
                        if let res = inst.result {
                            defInfo[res.id] = (block.id, bIdx, iIdx, inst)
                        }
                    }
                }

                var osrOffsets: [Int: Int] = [:]
                for loop in fn.loops {
                    guard let hIdx = blockIdxByID[loop.headerBlockID] else { continue }
                    let hb = fn.blocks[hIdx]
                    guard hb.bytecodeWord > 0,
                        osrOffsets[hb.bytecodeWord] == nil,
                        let eid = hb.entrySnapshotID,
                        eid < fn.deoptSnapshots.count
                    else { continue }
                    let headerSnap = fn.deoptSnapshots[eid]
                    guard headerSnap.inlineDepth == 0 else { continue }
                    let bailoutKey = -1 - loop.headerBlockID
                    guard let bailoutLabel = deoptStubLabels[bailoutKey] else { continue }

                    if let offset = emitSingleOSRStub(
                        loop: loop,
                        headerBlock: hb,
                        headerSnap: headerSnap,
                        bailoutLabel: bailoutLabel,
                        defInfo: defInfo,
                        constIndexByInst: constIndexByInst
                    ) {
                        osrOffsets[hb.bytecodeWord] = offset
                    }
                }
                return osrOffsets
            }

            private enum OSRStep {
                case loadFromFrameReg(value: IRValue, bcReg: Int)
                case reemitPure(bIdx: Int, iIdx: Int, inst: IRInstruction)
                case reemitGuard(inst: IRInstruction)
            }

            private mutating func emitSingleOSRStub(
                loop: IRLoopInfo,
                headerBlock: IRBlock,
                headerSnap: IRDeoptSnapshot,
                bailoutLabel: ARM64Assembler.Label,
                defInfo: [Int: (blockID: Int, bIdx: Int, iIdx: Int, inst: IRInstruction)],
                constIndexByInst: [Int: Int]
            ) -> Int? {
                // Collect every SSA value live immediately after `headerBlock`'s phis.
                var phiIDs = Set<Int>()
                for inst in headerBlock.instructions {
                    guard inst.op.isPhi, let res = inst.result else { break }
                    phiIDs.insert(res.id)
                }
                var neededIDs = alloc.liveIn[headerBlock.id] ?? Set<Int>()
                neededIDs.formUnion(phiIDs)

                // Map SSA value ID -> bytecode register index at `headerBlock.bytecodeWord`.
                var bcRegByValID: [Int: Int] = [:]
                var rawBitsValIDs = Set<Int>()
                for (bcReg, val) in headerSnap.liveRegisters where bcReg >= 0 {
                    bcRegByValID[val.id] = bcReg
                    if let def = defInfo[val.id] {
                        switch def.inst.op {
                        case .boxInt32(let raw), .boxFloat64(let raw), .boxBool(let raw):
                            if bcRegByValID[raw.id] == nil {
                                bcRegByValID[raw.id] = bcReg
                            }
                        case .boxRawBitsI32(let raw):
                            if bcRegByValID[raw.id] == nil {
                                bcRegByValID[raw.id] = bcReg
                                rawBitsValIDs.insert(raw.id)
                            }
                        default:
                            break
                        }
                    }
                }

                // Collect strict dominator chain from root block down to `headerBlock.immediateDominator`.
                var domChain: [Int] = []
                var cur = headerBlock.immediateDominator
                var walkGuard = 0
                while let d = cur, d != headerBlock.id, walkGuard <= fn.blocks.count {
                    domChain.append(d)
                    if let dIdx = blockIdxByID[d] {
                        let parent = fn.blocks[dIdx].immediateDominator
                        cur = (parent == d) ? nil : parent
                    } else {
                        break
                    }
                    walkGuard += 1
                }
                domChain.reverse()
                let domSet = Set(domChain)

                // Gather all dominating speculative guards that the loop body may rely on.
                var domGuards: [IRInstruction] = []
                for dID in domChain {
                    guard let dIdx = blockIdxByID[dID] else { continue }
                    for inst in fn.blocks[dIdx].instructions {
                        switch inst.op {
                        case .guardInt32, .guardNumber, .guardBool, .guardObject, .guardString,
                            .guardShape, .guardProtoChain, .guardFunction, .guardConstructTarget,
                            .guardForwarding, .guardBoundFunction, .guardObjectProtoShape,
                            .guardNativeDirect,
                            .guardDenseArray, .guardTypedArray, .guardArrayIteratorIntact,
                            .guardPristineArrayIter:
                            domGuards.append(inst)
                        default:
                            break
                        }
                    }
                }

                // Recursively resolve how to materialize any needed SSA value in topological order.
                var plan: [OSRStep] = []
                var resolved = Set<Int>()
                var visiting = Set<Int>()
                var emittedGuards = Set<Int>()  // indices into `domGuards`

                func canReemitPure(_ op: IROp) -> Bool {
                    switch op {
                    case .constInt32, .constFloat64, .constBool, .constString, .constNull,
                        .constUndefined, .constTagged, .param,
                        .loadArrayLength, .loadArrayStorage, .loadOwnSlot, .loadOwnSlotBorrowed,
                        .loadProtoSlot, .loadProtoSlotBorrowed, .loadDenseElemBorrowed,
                        .loadPolySlot, .checkShape, .loadSuperBase, .loadGlobalObject,
                        .loadBoundTarget, .loadBoundThis, .loadBoundArg,
                        .loadTemplateObject, .loadTemplateRaw,
                        .loadCtorPrototype, .protoInstanceOf, .mathMinMaxArray,
                        .selectTupleElem, .selectTupleI32,
                        .loadStringNarrowBytes, .stringLength, .loadEnvVar,
                        .i32ToF64, .f64ToI32Trunc, .unboxInt32, .unboxFloat64, .unboxBool,
                        .unboxRawBitsI32, .boxInt32, .boxFloat64, .boxBool, .boxRawBitsI32,
                        .addI32Wrap, .subI32Wrap, .mulI32Wrap, .ushrI32Raw,
                        .bitAndI32, .bitOrI32, .bitXorI32, .bitNotI32, .shlI32, .shrI32,
                        .cmpI32, .addF64, .subF64, .mulF64, .divF64, .negF64, .cmpF64,
                        .mathUnaryF64, .mathBinaryF64, .mathClz32, .mathImul,
                        .strictEq, .strictNe, .isNullish, .isUndefined, .toBool, .logicalNot:
                        return true
                    default:
                        return false
                    }
                }

                func resolveValue(_ valID: Int) -> Bool {
                    if resolved.contains(valID) { return true }
                    guard visiting.insert(valID).inserted else { return false }
                    defer { visiting.remove(valID) }
                    guard alloc.locations[valID] != nil else { return false }
                    let val = fn.values[valID]

                    // 1. Header phis MUST always be loaded from their live `frame->registers[bcReg]`.
                    if phiIDs.contains(valID) {
                        guard val.type != .rawPtr, let bcReg = bcRegByValID[valID] else {
                            return false
                        }
                        plan.append(.loadFromFrameReg(value: val, bcReg: bcReg))
                        resolved.insert(valID)
                        return true
                    }

                    // 2. Constants and parameters are trivially re-emitted without frame-reg lookup.
                    if let def = defInfo[valID] {
                        switch def.inst.op {
                        case .constInt32, .constFloat64, .constBool, .constString, .constNull,
                            .constUndefined, .constTagged, .param:
                            plan.append(.reemitPure(bIdx: def.bIdx, iIdx: def.iIdx, inst: def.inst))
                            resolved.insert(valID)
                            return true
                        default:
                            break
                        }
                    }

                    // 3. Any value directly live in `frame->registers[bcReg]` at the loop header.
                    if val.type != .rawPtr, let bcReg = bcRegByValID[valID] {
                        if let ownerID = fn.borrowedOwners[valID] {
                            guard resolveValue(ownerID) else { return false }
                        }
                        plan.append(.loadFromFrameReg(value: val, bcReg: bcReg))
                        resolved.insert(valID)
                        return true
                    }

                    // 4. Pure or LICM-hoisted dominating definitions (e.g. `loadArrayStorage`,
                    //    `loadArrayLength`, `loadOwnSlot`, `unboxInt32`, `i32ToF64`).
                    guard let def = defInfo[valID], domSet.contains(def.blockID),
                        canReemitPure(def.inst.op)
                    else {
                        return false
                    }
                    if let ownerID = fn.borrowedOwners[valID] {
                        guard resolveValue(ownerID) else { return false }
                    }
                    for opnd in def.inst.op.operands {
                        guard resolveValue(opnd.id) else { return false }
                    }
                    // Before re-emitting a heap load (`loadArrayStorage`/`loadArrayLength`/
                    // `loadOwnSlot`/`stringLength`), ensure any dominating guard on its object
                    // has already been emitted!
                    switch def.inst.op {
                    case .loadArrayStorage(let obj), .loadArrayLength(let obj),
                        .mathMinMaxArray(_, let obj, _),
                        .loadOwnSlot(let obj, _), .loadOwnSlotBorrowed(let obj, _, _),
                        .loadProtoSlot(let obj, _, _), .loadProtoSlotBorrowed(let obj, _, _, _),
                        .loadStringNarrowBytes(let obj), .stringLength(let obj):
                        for (gIdx, g) in domGuards.enumerated() where !emittedGuards.contains(gIdx) {
                            if g.op.operands.contains(where: { $0.id == obj.id }) {
                                for gOp in g.op.operands {
                                    guard resolveValue(gOp.id) else { return false }
                                }
                                emittedGuards.insert(gIdx)
                                plan.append(.reemitGuard(inst: g))
                            }
                        }
                    default:
                        break
                    }
                    plan.append(.reemitPure(bIdx: def.bIdx, iIdx: def.iIdx, inst: def.inst))
                    resolved.insert(valID)
                    return true
                }

                // Resolve non-phi needed values first, then relevant dominating guards (only guards
                // on values actually live/needed by the loop, plus global iterator guard), then phis.
                for vID in neededIDs.sorted() where !phiIDs.contains(vID) {
                    guard resolveValue(vID) else { return nil }
                }
                for (gIdx, g) in domGuards.enumerated() where !emittedGuards.contains(gIdx) {
                    let isGlobalGuard: Bool =
                        switch g.op {
                        case .guardArrayIteratorIntact, .guardObjectProtoShape: true
                        default: false
                        }
                    let guardsNeededVal = g.op.operands.contains {
                        neededIDs.contains($0.id) || resolved.contains($0.id)
                    }
                    if isGlobalGuard || guardsNeededVal {
                        for opnd in g.op.operands {
                            guard resolveValue(opnd.id) else { return nil }
                        }
                        emittedGuards.insert(gIdx)
                        plan.append(.reemitGuard(inst: g))
                    }
                }
                for vID in phiIDs.sorted() {
                    guard resolveValue(vID) else { return nil }
                }

                // Verify NO step in `plan` overwrites a physical location still needed by a later
                // step or by `neededIDs` at `headerBlock` entry!
                var lastUseStep: [Int: Int] = [:]
                for (stepIdx, step) in plan.enumerated() {
                    let opnds: [IRValue] =
                        switch step {
                        case .loadFromFrameReg: []
                        case .reemitPure(_, _, let inst): inst.op.operands
                        case .reemitGuard(let inst): inst.op.operands
                        }
                    for opnd in opnds {
                        lastUseStep[opnd.id] = stepIdx
                    }
                }
                for vID in neededIDs {
                    lastUseStep[vID] = plan.count
                }
                var activeAtLoc: [Tier2RegAlloc.Location: Int] = [:]
                for (stepIdx, step) in plan.enumerated() {
                    let defValID: Int? =
                        switch step {
                        case .loadFromFrameReg(let v, _): v.id
                        case .reemitPure(_, _, let inst): inst.result?.id
                        case .reemitGuard: nil
                        }
                    guard let vID = defValID, let loc = alloc.locations[vID] else { continue }
                    if let prevID = activeAtLoc[loc], prevID != vID,
                        let prevLast = lastUseStep[prevID], prevLast > stepIdx
                    {
                        return nil
                    }
                    activeAtLoc[loc] = vID
                }

                // All checks passed! Emit the OSR entry stub.
                let entryOffset = asm.byteOffset
                emitPrologue()
                for step in plan {
                    switch step {
                    case .loadFromFrameReg(let val, let bcReg):
                        emitOSRLoadFromFrameReg(
                            val: val,
                            bcReg: bcReg,
                            isRawBits: rawBitsValIDs.contains(val.id),
                            bailoutLabel: bailoutLabel
                        )
                    case .reemitPure(let bIdx, let iIdx, var inst):
                        if inst.op.deoptID != nil {
                            inst.op.setDeoptID(-1 - loop.headerBlockID)
                        }
                        emitInstruction(
                            inst,
                            bIdx: bIdx,
                            iIdx: iIdx,
                            blockID: headerBlock.id,
                            nextBlockID: nil,
                            constIndexByInst: constIndexByInst
                        )
                    case .reemitGuard(var inst):
                        inst.op.setDeoptID(-1 - loop.headerBlockID)
                        emitInstruction(
                            inst,
                            bIdx: 0,
                            iIdx: 0,
                            blockID: headerBlock.id,
                            nextBlockID: nil,
                            constIndexByInst: constIndexByInst
                        )
                    }
                }
                asm.b(blockLabels[headerBlock.id]!)
                return entryOffset
            }

            private mutating func emitOSRLoadFromFrameReg(
                val: IRValue,
                bcReg: Int,
                isRawBits: Bool = false,
                bailoutLabel: ARM64Assembler.Label
            ) {
                let byteOff = bcReg * MemoryLayout<JSValue>.stride
                if byteOff >= 0 && byteOff <= 4095 {
                    asm.add(.x1, Self.rRegs, imm12: UInt32(byteOff))
                } else if byteOff < 0 && -byteOff <= 4095 {
                    asm.sub(.x1, Self.rRegs, imm12: UInt32(-byteOff))
                } else {
                    asm.movImmediate(.x1, Int64(byteOff))
                    asm.add(.x1, Self.rRegs, .x1)
                }

                switch val.type {
                case .int32:
                    asm.ldrb(.x2, base: .x1, offset: jitOffsets.valueWords.tag)
                    asm.cmp(.x2, imm12: UInt32(JSValueWords.numberTag), width: .w32)
                    asm.b(.ne, bailoutLabel)
                    if isRawBits {
                        asm.ldr(.x0, base: .x1, offset: 0)
                        asm.lsr(.x2, .x0, shift: 31, width: .x64)
                        asm.cbnz(.x2, bailoutLabel)
                    } else {
                        asm.ldr(.d0, base: .x1, offset: 0)
                        asm.fjcvtzs(.x0, .d0)
                        asm.b(.ne, bailoutLabel)
                    }
                    storeGPR(.x0, to: val, width: .w32)
                case .float64:
                    asm.ldrb(.x2, base: .x1, offset: jitOffsets.valueWords.tag)
                    asm.cmp(.x2, imm12: UInt32(JSValueWords.numberTag), width: .w32)
                    asm.b(.ne, bailoutLabel)
                    let dD = preferredFPR(for: val, scratch: .d0)
                    asm.ldr(dD, base: .x1, offset: 0)
                    storeFPR(dD, to: val)
                case .bool:
                    asm.ldrb(.x2, base: .x1, offset: jitOffsets.valueWords.tag)
                    asm.cmp(.x2, imm12: UInt32(JSValueWords.booleanTag), width: .w32)
                    asm.b(.ne, bailoutLabel)
                    asm.ldrb(.x0, base: .x1, offset: 0)
                    storeGPR(.x0, to: val, width: .w32)
                case .tagged, .object, .string:
                    emitTaggedSlotAddress(into: .x0, value: val)
                    emitTaggedCopy(dstAddr: .x0, srcAddr: .x1)
                case .borrowedObj:
                    asm.ldrb(.x2, base: .x1, offset: jitOffsets.valueWords.tag)
                    asm.cmp(.x2, imm12: UInt32(JSValueWords.objectTag), width: .w32)
                    asm.b(.ne, bailoutLabel)
                    asm.ldr(.x0, base: .x1, offset: 0)
                    storeGPR(.x0, to: val, width: .x64)
                case .rawPtr:
                    preconditionFailure("cannot load rawPtr from frame register")
                }
            }

            private mutating func ensureDeoptPoint(forIRDeoptID irDeoptID: Int) -> Int {
                if let existing = deoptPointIndexByIRID[irDeoptID] {
                    return existing
                }
                let point = buildDeoptPoint(forIRDeoptID: irDeoptID)
                let idx = deoptPoints.count
                deoptPoints.append(point)
                deoptPointIndexByIRID[irDeoptID] = idx
                let lbl = asm.makeLabel()
                deoptStubLabels[irDeoptID] = lbl
                deoptStubOrder.append(irDeoptID)
                return idx
            }

            private func deoptLabel(for irDeoptID: Int) -> ARM64Assembler.Label {
                if let bail = fastSelfBailoutLabel { return bail }
                return deoptStubLabels[irDeoptID]!
            }

            private func deoptPointIndex(for irDeoptID: Int) -> Int {
                deoptPointIndexByIRID[irDeoptID]!
            }

            private func buildDeoptPoint(forIRDeoptID startID: Int) -> JSJITDeoptPoint {
                // Walk callerSnapshotID chain from innermost to root, then reverse so root is [0].
                var chain: [IRDeoptSnapshot] = []
                var cur: Int? = startID
                var guardSteps = 0
                while let id = cur, guardSteps <= fn.deoptSnapshots.count {
                    let snap = fn.deoptSnapshots[id]
                    chain.append(snap)
                    cur = snap.callerSnapshotID
                    guardSteps += 1
                }
                chain.reverse()
                let rootSnap = chain[0]

                var rootRegs: [JSJITDeoptRegister] = []
                rootRegs.reserveCapacity(rootSnap.liveRegisters.count)
                for reg in rootSnap.liveRegisters.keys.sorted() {
                    guard reg >= 0 else { continue }
                    let val = rootSnap.liveRegisters[reg]!
                    rootRegs.append(
                        JSJITDeoptRegister(register: Int32(reg), location: deoptLocation(for: val))
                    )
                }

                var inlinedFrames: [JSJITInlinedFrame] = []
                if chain.count > 1 {
                    inlinedFrames.reserveCapacity(chain.count - 1)
                    for snap in chain.dropFirst() {
                        let fnLoc: JSJITDeoptLocation =
                            if let fnVal = snap.liveRegisters[JSBytecode.functionRegister] {
                                deoptLocation(for: fnVal)
                            } else {
                                .undefined
                            }
                        let thisLoc: JSJITDeoptLocation =
                            if let thisVal = snap.liveRegisters[JSBytecode.thisRegister] {
                                deoptLocation(for: thisVal)
                            } else {
                                .undefined
                            }
                        var regs: [JSJITDeoptRegister] = []
                        regs.reserveCapacity(snap.liveRegisters.count)
                        for reg in snap.liveRegisters.keys.sorted() {
                            guard reg >= 0 else { continue }
                            let val = snap.liveRegisters[reg]!
                            regs.append(
                                JSJITDeoptRegister(
                                    register: Int32(reg),
                                    location: deoptLocation(for: val)
                                )
                            )
                        }
                        inlinedFrames.append(
                            JSJITInlinedFrame(
                                calleeCode: snap.calleeCode,
                                calleeFunction: fnLoc,
                                thisLocation: thisLoc,
                                resumeWord: Int32(snap.resumeWord),
                                resultReg: Int32(snap.resultReg),
                                callerStep: 0,
                                virtualRegisters: regs
                            )
                        )
                    }
                }

                return JSJITDeoptPoint(
                    resumeWord: Int32(rootSnap.resumeWord),
                    virtualRegisters: rootRegs,
                    inlinedFrames: inlinedFrames
                )
            }

            private func deoptLocation(for value: IRValue) -> JSJITDeoptLocation {
                guard let loc = alloc.locations[value.id] else {
                    return .undefined
                }
                switch loc {
                case .gpr(let reg):
                    let enc: JSJITDeoptEncoding =
                        switch value.type {
                        case .bool: .bool
                        case .borrowedObj: .object
                        default: .int32
                        }
                    return .gpr(reg.rawValue, encoding: enc)
                case .fpr(let reg):
                    return .fpr(reg.rawValue, encoding: .float64)
                case .scalarSpill(let offset):
                    let enc: JSJITDeoptEncoding =
                        switch value.type {
                        case .float64: .float64
                        case .bool: .bool
                        case .borrowedObj: .object
                        default: .int32
                        }
                    return .stackSpill(spOffset: Int32(offset), encoding: enc)
                case .taggedSpill(let offset):
                    return .stackSpill(spOffset: Int32(offset), encoding: .tagged)
                }
            }

            // MARK: - Prologue & Epilogue

            private mutating func emitPrologue() {
                emitSubSP(alloc.frameSize)
                emitSPAddress(into: .x9, spOffset: alloc.calleeSaveOffset)
                asm.stp(.fp, .lr, base: .x9, offset: 0)
                asm.mov(.fp, .x9)
                asm.stp(.x19, .x20, base: .x9, offset: 16)
                asm.stp(.x21, .x22, base: .x9, offset: 32)
                asm.stp(.x23, .x24, base: .x9, offset: 48)
                asm.stp(.x25, .x26, base: .x9, offset: 64)
                asm.stp(.x27, .x28, base: .x9, offset: 80)
                asm.stp(.d8, .d9, base: .x9, offset: 96)
                asm.stp(.d10, .d11, base: .x9, offset: 112)
                asm.stp(.d12, .d13, base: .x9, offset: 128)
                asm.stp(.d14, .d15, base: .x9, offset: 144)

                asm.mov(Self.rState, .x0)
                asm.mov(Self.rFrame, .x1)
                asm.mov(Self.rOutFrame, .x3)
                asm.mov(Self.rOutPC, .x4)
                asm.mov(Self.rRuntime, .x5)

                asm.ldr(Self.rRegs, base: Self.rFrame, offset: jitOffsets.frame.registers)
                asm.ldr(.x9, base: Self.rFrame, offset: jitOffsets.frame.code)
                asm.ldr(Self.rConsts, base: .x9, offset: jitOffsets.bytecode.constants)

                if let rSteps = cachedStepsReg {
                    asm.ldr(rSteps, base: Self.rState, offset: jitOffsets.executionState.stepsRemaining)
                }

                // Initialize all owned tagged spill slots to `JSValue.undefined` (0, 0x00C0<<48).
                if alloc.taggedSlotCount > 0 {
                    asm.movz(.x10, 0x00C0, shift: 48)
                    emitSPAddress(into: .x9, spOffset: JSJITDeoptSaveArea.byteSize)
                    if alloc.taggedSlotCount <= 6 {
                        for s in 0..<alloc.taggedSlotCount {
                            asm.stp(.xzr, .x10, base: .x9, offset: s * 16)
                        }
                    } else {
                        asm.movImmediate(.x11, Int64(alloc.taggedSlotCount))
                        let initLoop = asm.makeLabel()
                        asm.bind(initLoop)
                        asm.stp(.xzr, .x10, base: .x9, offset: 16, mode: .postIndex)
                        asm.subs(.x11, .x11, imm12: 1)
                        asm.b(.ne, initLoop)
                    }
                }
            }

            private mutating func emitEpilogue() {
                asm.bind(epilogueFalse)
                asm.movz(.x0, 0, width: .w32)
                asm.b(epiloguePreserveX0)

                asm.bind(epilogueTrue)
                asm.movz(.x0, 1, width: .w32)

                asm.bind(epiloguePreserveX0)
                if alloc.taggedSlotCount > 0 {
                    let clearTagged = asm.makeLabel()
                    let taggedDone = asm.makeLabel()
                    let tagOff = jitOffsets.valueWords.tag
                    let hiByteOff = jitOffsets.valueWords.high + 1
                    if alloc.taggedSlotCount <= 6 {
                        emitSPAddress(into: .x9, spOffset: JSJITDeoptSaveArea.byteSize)
                        for s in 0..<alloc.taggedSlotCount {
                            let nextSlot = asm.makeLabel()
                            asm.ldrb(.x10, base: .x9, offset: s * 16 + tagOff)
                            asm.add(.x11, .x10, imm12: UInt32(JSValueWords.otherTags), width: .w32)
                            asm.tst(.x11, bitmask: 0x80, width: .w32)
                            asm.b(.eq, nextSlot)
                            asm.cmp(.x10, imm12: UInt32(JSValueWords.stringTag), width: .w32)
                            asm.b(.ne, clearTagged)
                            asm.ldrb(.x11, base: .x9, offset: s * 16 + hiByteOff)
                            asm.and(.x11, .x11, bitmask: 0xC0, width: .w32)
                            asm.cmp(.x11, imm12: 0x40, width: .w32)
                            asm.b(.eq, clearTagged)
                            asm.bind(nextSlot)
                        }
                        asm.b(taggedDone)
                    }
                    asm.bind(clearTagged)
                    // Save return Bool in x19 (callee-saved, about to be restored from stack).
                    asm.mov(.x19, .x0)
                    emitSPAddress(into: .x0, spOffset: JSJITDeoptSaveArea.byteSize)
                    asm.movImmediate(.x1, Int64(alloc.taggedSlotCount))
                    asm.movz(.x2, 1)  // never matches any 16-byte aligned slot address
                    asm.ldr(.x9, base: Self.rRuntime, offset: clearFrameRegistersOffset)
                    asm.blr(.x9)
                    asm.mov(.x0, .x19)
                    asm.bind(taggedDone)
                }

                emitSPAddress(into: .x9, spOffset: alloc.calleeSaveOffset)
                asm.ldp(.d14, .d15, base: .x9, offset: 144)
                asm.ldp(.d12, .d13, base: .x9, offset: 128)
                asm.ldp(.d10, .d11, base: .x9, offset: 112)
                asm.ldp(.d8, .d9, base: .x9, offset: 96)
                asm.ldp(.x27, .x28, base: .x9, offset: 80)
                asm.ldp(.x25, .x26, base: .x9, offset: 64)
                asm.ldp(.x23, .x24, base: .x9, offset: 48)
                asm.ldp(.x21, .x22, base: .x9, offset: 32)
                asm.ldp(.x19, .x20, base: .x9, offset: 16)
                asm.ldp(.fp, .lr, base: .x9, offset: 0)
                emitAddSP(alloc.frameSize)
                asm.ret()
            }

            private mutating func emitDeoptStubs() {
                for irDeoptID in deoptStubOrder {
                    let lbl = deoptStubLabels[irDeoptID]!
                    let idx = deoptPointIndexByIRID[irDeoptID]!
                    asm.bind(lbl)
                    if irDeoptID >= 0 && irDeoptID < fn.deoptSnapshots.count {
                        let writebacks = fn.deoptSnapshots[irDeoptID].slotWritebacks
                        for wb in writebacks {
                            switch wb.value.type {
                            case .int32, .float64, .bool:
                                emitStoreOwnSlotDirectScalar(
                                    object: wb.object,
                                    slot: wb.slot,
                                    scalar: wb.value
                                )
                            case .tagged, .object, .string:
                                emitStoreOwnSlot(object: wb.object, slot: wb.slot, value: wb.value)
                            case .rawPtr, .borrowedObj:
                                preconditionFailure("slotWriteback value cannot be \(wb.value.type)")
                            }
                        }
                    }
                    asm.movImmediate(.x16, UInt64(idx))
                    asm.b(sharedDeoptExit)
                }

                asm.bind(sharedDeoptExit)
                emitFlushSteps()
                emitSaveFullDeoptArea()
                asm.mov(.x0, Self.rState)
                asm.mov(.x1, Self.rFrame)
                asm.mov(.x2, .x16, width: .w32)
                asm.mov(.x3, .sp)
                asm.mov(.x4, Self.rOutFrame)
                asm.mov(.x5, Self.rOutPC)
                asm.ldr(.x9, base: Self.rRuntime, offset: deoptExitOffset)
                asm.blr(.x9)
                asm.b(epiloguePreserveX0)
            }

            /// Populates `[sp, #0..<368]` (`JSJITDeoptSaveArea`) without touching `x16` or `x18`.
            private mutating func emitSaveFullDeoptArea() {
                asm.stp(.x0, .x1, base: .sp, offset: 0)
                asm.stp(.x2, .x3, base: .sp, offset: 16)
                asm.stp(.x4, .x5, base: .sp, offset: 32)
                asm.stp(.x6, .x7, base: .sp, offset: 48)
                asm.stp(.x8, .x9, base: .sp, offset: 64)
                asm.stp(.x10, .x11, base: .sp, offset: 80)
                asm.stp(.x12, .x13, base: .sp, offset: 96)
                asm.stp(.x14, .x15, base: .sp, offset: 112)
                asm.stp(.xzr, .x17, base: .sp, offset: 128)
                // Offset 144 = x18 (skip, write 0), 152 = x19.
                asm.stp(.xzr, .x19, base: .sp, offset: 144)
                asm.stp(.x20, .x21, base: .sp, offset: 160)
                asm.stp(.x22, .x23, base: .sp, offset: 176)
                asm.stp(.x24, .x25, base: .sp, offset: 192)
                asm.stp(.x26, .x27, base: .sp, offset: 208)
                asm.str(.x28, base: .sp, offset: 224)
                asm.add(.x0, .sp, imm12: UInt32(JSJITDeoptSaveArea.byteSize))
                asm.str(.x0, base: .sp, offset: JSJITDeoptSaveArea.spillBaseOffset)
                asm.stp(.d0, .d1, base: .sp, offset: 240)
                asm.stp(.d2, .d3, base: .sp, offset: 256)
                asm.stp(.d4, .d5, base: .sp, offset: 272)
                asm.stp(.d6, .d7, base: .sp, offset: 288)
                asm.stp(.d8, .d9, base: .sp, offset: 304)
                asm.stp(.d10, .d11, base: .sp, offset: 320)
                asm.stp(.d12, .d13, base: .sp, offset: 336)
                asm.stp(.d14, .d15, base: .sp, offset: 352)
            }

            // MARK: - Caller-Saved GPR Preservation Around C Calls

            /// Saves only the allocatable caller-saved GPR pairs (`x8..x15`) actually used in this
            /// function into the unused `JSJITDeoptSaveArea` `[sp, #64..<128]` before a C call (`blr`).
            private mutating func emitSaveCallerGPRs() {
                for (r1, r2, off) in usedCallerGPRPairs {
                    asm.stp(r1, r2, base: .sp, offset: off)
                }
            }

            /// Restores the saved caller-saved GPR pairs from `[sp, #64..<128]` after a C call returns.
            private mutating func emitRestoreCallerGPRs() {
                for (r1, r2, off) in usedCallerGPRPairs {
                    asm.ldp(r1, r2, base: .sp, offset: off)
                }
            }

            /// Flushes the cached `stepsRemaining` GPR back to `ExecutionState.stepsRemaining`.
            private mutating func emitFlushSteps() {
                if let rSteps = cachedStepsReg {
                    asm.str(rSteps, base: Self.rState, offset: jitOffsets.executionState.stepsRemaining)
                }
            }

            /// Reloads `ExecutionState.stepsRemaining` into the cached `stepsRemaining` GPR.
            private mutating func emitReloadSteps() {
                if let rSteps = cachedStepsReg {
                    asm.ldr(rSteps, base: Self.rState, offset: jitOffsets.executionState.stepsRemaining)
                }
            }

            // MARK: - Low-Level Stack / Register / Tagged Helpers

            private mutating func emitSubSP(_ bytes: Int) {
                guard bytes > 0 else { return }
                if bytes <= 4095 {
                    asm.sub(.sp, .sp, imm12: UInt32(bytes))
                } else {
                    asm.movImmediate(.x16, UInt64(bytes))
                    asm.sub(.sp, .sp, .x16)
                }
            }

            private mutating func emitAddSP(_ bytes: Int) {
                guard bytes > 0 else { return }
                if bytes <= 4095 {
                    asm.add(.sp, .sp, imm12: UInt32(bytes))
                } else {
                    asm.movImmediate(.x16, UInt64(bytes))
                    asm.add(.sp, .sp, .x16)
                }
            }

            private mutating func emitSPAddress(into dst: ARM64Reg, spOffset: Int) {
                if spOffset == 0 {
                    asm.mov(dst, .sp)
                } else if spOffset <= 4095 {
                    asm.add(dst, .sp, imm12: UInt32(spOffset))
                } else {
                    asm.movImmediate(.x17, UInt64(spOffset))
                    asm.add(dst, .sp, .x17)
                }
            }

            private mutating func emitTaggedSlotAddress(into dst: ARM64Reg, value: IRValue) {
                guard case .taggedSpill(let spillOff) = alloc.location(of: value) else {
                    preconditionFailure("expected taggedSpill for \(value)")
                }
                emitSPAddress(into: dst, spOffset: alloc.spOffset(forSpillOffset: spillOff))
            }

            private mutating func emitTaggedSlotAddress(into dst: ARM64Reg, spillOffset: Int) {
                emitSPAddress(into: dst, spOffset: alloc.spOffset(forSpillOffset: spillOffset))
            }

            /// Loads a GPR/scalar-spill `IRValue` into `scratch` (returning its actual register if
            /// already in a GPR, avoiding a redundant `mov`).
            private mutating func loadGPR(
                _ value: IRValue,
                scratch: ARM64Reg,
                width: ARM64Width = .x64
            ) -> ARM64Reg {
                switch alloc.location(of: value) {
                case .gpr(let reg):
                    return reg
                case .scalarSpill(let spillOff):
                    let spOff = alloc.spOffset(forSpillOffset: spillOff)
                    if width == .x64 {
                        emitLoad64SP(scratch, spOffset: spOff)
                    } else {
                        emitLoad32SP(scratch, spOffset: spOff)
                    }
                    return scratch
                default:
                    preconditionFailure("loadGPR on non-GPR value \(value)")
                }
            }

            /// Stores `src` into the allocated location of `dstValue`.
            private mutating func storeGPR(
                _ src: ARM64Reg,
                to dstValue: IRValue,
                width: ARM64Width = .x64
            ) {
                switch alloc.location(of: dstValue) {
                case .gpr(let reg):
                    if reg != src { asm.mov(reg, src, width: width) }
                case .scalarSpill(let spillOff):
                    let spOff = alloc.spOffset(forSpillOffset: spillOff)
                    if width == .x64 {
                        emitStore64SP(src, spOffset: spOff)
                    } else {
                        emitStore32SP(src, spOffset: spOff)
                    }
                default:
                    preconditionFailure("storeGPR on non-GPR value \(dstValue)")
                }
            }

            /// Returns the target GPR for `dstValue` if allocated to a GPR, otherwise `scratch`.
            private func preferredGPR(for dstValue: IRValue, scratch: ARM64Reg) -> ARM64Reg {
                if case .gpr(let reg) = alloc.location(of: dstValue) { return reg }
                return scratch
            }

            private mutating func loadFPR(_ value: IRValue, scratch: ARM64FPReg) -> ARM64FPReg {
                switch alloc.location(of: value) {
                case .fpr(let reg):
                    return reg
                case .scalarSpill(let spillOff):
                    emitLoadFPSP(scratch, spOffset: alloc.spOffset(forSpillOffset: spillOff))
                    return scratch
                default:
                    preconditionFailure("loadFPR on non-FPR value \(value)")
                }
            }

            private mutating func storeFPR(_ src: ARM64FPReg, to dstValue: IRValue) {
                switch alloc.location(of: dstValue) {
                case .fpr(let reg):
                    if reg != src { asm.fmov(reg, src) }
                case .scalarSpill(let spillOff):
                    emitStoreFPSP(src, spOffset: alloc.spOffset(forSpillOffset: spillOff))
                default:
                    preconditionFailure("storeFPR on non-FPR value \(dstValue)")
                }
            }

            private func preferredFPR(for dstValue: IRValue, scratch: ARM64FPReg) -> ARM64FPReg {
                if case .fpr(let reg) = alloc.location(of: dstValue) { return reg }
                return scratch
            }

            private mutating func emitLoad64SP(_ dst: ARM64Reg, spOffset: Int) {
                if spOffset >= 0 && spOffset <= 32760 && (spOffset & 7) == 0 {
                    asm.ldr(dst, base: .sp, offset: spOffset, width: .x64)
                } else {
                    emitSPAddress(into: .x17, spOffset: spOffset)
                    asm.ldr(dst, base: .x17, offset: 0, width: .x64)
                }
            }

            private mutating func emitStore64SP(_ src: ARM64Reg, spOffset: Int) {
                if spOffset >= 0 && spOffset <= 32760 && (spOffset & 7) == 0 {
                    asm.str(src, base: .sp, offset: spOffset, width: .x64)
                } else {
                    emitSPAddress(into: .x17, spOffset: spOffset)
                    asm.str(src, base: .x17, offset: 0, width: .x64)
                }
            }

            private mutating func emitLoad32SP(_ dst: ARM64Reg, spOffset: Int) {
                if spOffset >= 0 && spOffset <= 16380 && (spOffset & 3) == 0 {
                    asm.ldr(dst, base: .sp, offset: spOffset, width: .w32)
                } else {
                    emitSPAddress(into: .x17, spOffset: spOffset)
                    asm.ldr(dst, base: .x17, offset: 0, width: .w32)
                }
            }

            private mutating func emitStore32SP(_ src: ARM64Reg, spOffset: Int) {
                if spOffset >= 0 && spOffset <= 16380 && (spOffset & 3) == 0 {
                    asm.str(src, base: .sp, offset: spOffset, width: .w32)
                } else {
                    emitSPAddress(into: .x17, spOffset: spOffset)
                    asm.str(src, base: .x17, offset: 0, width: .w32)
                }
            }

            private mutating func emitLoadFPSP(_ dst: ARM64FPReg, spOffset: Int) {
                if spOffset >= 0 && spOffset <= 32760 && (spOffset & 7) == 0 {
                    asm.ldr(dst, base: .sp, offset: spOffset)
                } else {
                    emitSPAddress(into: .x17, spOffset: spOffset)
                    asm.ldr(dst, base: .x17, offset: 0)
                }
            }

            private mutating func emitStoreFPSP(_ src: ARM64FPReg, spOffset: Int) {
                if spOffset >= 0 && spOffset <= 32760 && (spOffset & 7) == 0 {
                    asm.str(src, base: .sp, offset: spOffset)
                } else {
                    emitSPAddress(into: .x17, spOffset: spOffset)
                    asm.str(src, base: .x17, offset: 0)
                }
            }

            /// ARC-safe write of a plain 16-byte `JSValue` (`low64`, `high64`) into `[dstAddr]`.
            /// Releases existing value at `[dstAddr]` via `clearValue` if it is non-plain.
            /// Clobbers `x2`, `x3`, `x4`. Preserves `dstAddr` (if not x2..x4) and `x8..x15`.
            private mutating func emitStorePlainJSValue(
                low: ARM64Reg,
                high: ARM64Reg,
                dstAddr: ARM64Reg
            ) {
                let isPlain = asm.makeLabel()
                let slowClear = asm.makeLabel()
                asm.ldrb(.x3, base: dstAddr, offset: jitOffsets.valueWords.tag)
                asm.add(.x4, .x3, imm12: UInt32(JSValueWords.otherTags), width: .w32)
                asm.tst(.x4, bitmask: 0x80, width: .w32)
                asm.b(.eq, isPlain)
                asm.cmp(.x3, imm12: UInt32(JSValueWords.stringTag), width: .w32)
                asm.b(.ne, slowClear)
                asm.ldrb(.x4, base: dstAddr, offset: jitOffsets.valueWords.high + 1)
                asm.and(.x4, .x4, bitmask: 0xC0, width: .w32)
                asm.cmp(.x4, imm12: 0x40, width: .w32)
                asm.b(.ne, isPlain)
                asm.bind(slowClear)
                // Cold release of previous heap-referenced value at dstAddr.
                emitSaveCallerGPRs()
                asm.stp(low, high, base: .sp, offset: 0)
                asm.str(dstAddr, base: .sp, offset: 16)
                asm.mov(.x0, dstAddr)
                asm.ldr(.x9, base: Self.rRuntime, offset: clearValueOffset)
                asm.blr(.x9)
                asm.ldp(low, high, base: .sp, offset: 0)
                asm.ldr(dstAddr, base: .sp, offset: 16)
                emitRestoreCallerGPRs()
                asm.bind(isPlain)
                asm.stp(low, high, base: dstAddr, offset: 0)
            }

            /// ARC-safe write of a plain number `JSValue` directly from FP register `fp` using
            /// separate 8-byte FP + 8-byte GPR stores (`str dN, [dst]; str x1, [dst, #8]`).
            /// Avoids `fmov` latency and Apple Silicon store-to-load forwarding stalls when a
            /// subsequent `ldr dM, [dst]` reads the double back immediately.
            private mutating func emitStorePlainFloatJSValue(
                fp: ARM64FPReg,
                dstAddr: ARM64Reg
            ) {
                precondition(dstAddr != .x1 && dstAddr != .x3)
                let isPlain = asm.makeLabel()
                let slowClear = asm.makeLabel()
                asm.ldrb(.x3, base: dstAddr, offset: jitOffsets.valueWords.tag)
                asm.add(.x1, .x3, imm12: UInt32(JSValueWords.otherTags), width: .w32)
                asm.tst(.x1, bitmask: 0x80, width: .w32)
                asm.b(.eq, isPlain)
                asm.cmp(.x3, imm12: UInt32(JSValueWords.stringTag), width: .w32)
                asm.b(.ne, slowClear)
                asm.ldrb(.x1, base: dstAddr, offset: jitOffsets.valueWords.high + 1)
                asm.and(.x1, .x1, bitmask: 0xC0, width: .w32)
                asm.cmp(.x1, imm12: 0x40, width: .w32)
                asm.b(.ne, isPlain)
                asm.bind(slowClear)
                emitSaveCallerGPRs()
                asm.str(fp, base: .sp, offset: 0)
                asm.str(dstAddr, base: .sp, offset: 16)
                asm.mov(.x0, dstAddr)
                asm.ldr(.x9, base: Self.rRuntime, offset: clearValueOffset)
                asm.blr(.x9)
                asm.ldr(fp, base: .sp, offset: 0)
                asm.ldr(dstAddr, base: .sp, offset: 16)
                emitRestoreCallerGPRs()
                asm.bind(isPlain)
                asm.movz(.x1, UInt16(JSValueWords.numberTag), shift: 48)
                asm.str(fp, base: dstAddr, offset: 0)
                asm.str(.x1, base: dstAddr, offset: 8)
            }

            /// ARC-safe 16-byte copy from `[srcAddr]` to `[dstAddr]`.
            /// Fast path: both reference-free (plain or inline string) -> `ldp` + `stp`.
            /// Slow path: same-bits check, then `copyValueSlow`.
            /// Preserves `x8..x15`. Clobbers `x0..x1`, `x6`, `x7`, `x16`, `x17`.
            private mutating func emitTaggedCopy(dstAddr: ARM64Reg, srcAddr: ARM64Reg) {
                precondition(
                    dstAddr != .x6 && dstAddr != .x7 && srcAddr != .x6 && srcAddr != .x7,
                    "emitTaggedCopy operands must not alias scratch x6/x7"
                )
                let dstNotPlain = asm.makeLabel()
                let srcNotPlain = asm.makeLabel()
                let fastCopy = asm.makeLabel()
                let slowCopy = asm.makeLabel()
                let done = asm.makeLabel()
                asm.ldrb(.x6, base: srcAddr, offset: jitOffsets.valueWords.tag)
                asm.ldrb(.x7, base: dstAddr, offset: jitOffsets.valueWords.tag)
                asm.add(.x16, .x6, imm12: UInt32(JSValueWords.otherTags), width: .w32)
                asm.add(.x17, .x7, imm12: UInt32(JSValueWords.otherTags), width: .w32)
                asm.orr(.x16, .x16, .x17, width: .w32)
                asm.tst(.x16, bitmask: 0x80, width: .w32)
                asm.b(.ne, dstNotPlain)

                asm.bind(fastCopy)
                asm.ldp(.x6, .x7, base: srcAddr, offset: 0)
                asm.stp(.x6, .x7, base: dstAddr, offset: 0)
                asm.b(done)

                // Check whether dst (`x7`) and src (`x6`) are reference-free (plain or inline string).
                asm.bind(dstNotPlain)
                asm.tst(.x17, bitmask: 0x80, width: .w32)
                asm.b(.eq, srcNotPlain)
                asm.cmp(.x7, imm12: UInt32(JSValueWords.stringTag), width: .w32)
                asm.b(.ne, slowCopy)
                asm.ldrb(.x17, base: dstAddr, offset: jitOffsets.valueWords.high + 1)
                asm.and(.x17, .x17, bitmask: 0xC0, width: .w32)
                asm.cmp(.x17, imm12: 0x40, width: .w32)
                asm.b(.eq, slowCopy)

                asm.bind(srcNotPlain)
                asm.add(.x16, .x6, imm12: UInt32(JSValueWords.otherTags), width: .w32)
                asm.tst(.x16, bitmask: 0x80, width: .w32)
                asm.b(.eq, fastCopy)
                asm.cmp(.x6, imm12: UInt32(JSValueWords.stringTag), width: .w32)
                asm.b(.ne, slowCopy)
                asm.ldrb(.x16, base: srcAddr, offset: jitOffsets.valueWords.high + 1)
                asm.and(.x16, .x16, bitmask: 0xC0, width: .w32)
                asm.cmp(.x16, imm12: 0x40, width: .w32)
                asm.b(.ne, fastCopy)

                asm.bind(slowCopy)
                // Same-bits short-circuit (common for repeated loads of the same JSObject/function
                // into a loop-carried or reused tagged slot): no retain/release needed.
                let doSlowCall = asm.makeLabel()
                asm.ldr(.x6, base: srcAddr, offset: 0)
                asm.ldr(.x7, base: dstAddr, offset: 0)
                asm.cmp(.x6, .x7)
                asm.b(.ne, doSlowCall)
                asm.ldr(.x6, base: srcAddr, offset: 8)
                asm.ldr(.x7, base: dstAddr, offset: 8)
                asm.cmp(.x6, .x7)
                asm.b(.eq, done)

                asm.bind(doSlowCall)
                emitSaveCallerGPRs()
                if dstAddr == .x1 && srcAddr == .x0 {
                    asm.mov(.x16, .x0)
                    asm.mov(.x0, .x1)
                    asm.mov(.x1, .x16)
                } else {
                    if dstAddr != .x0 {
                        if srcAddr == .x0 {
                            asm.mov(.x16, srcAddr)
                            asm.mov(.x0, dstAddr)
                            asm.mov(.x1, .x16)
                        } else {
                            asm.mov(.x0, dstAddr)
                            if srcAddr != .x1 { asm.mov(.x1, srcAddr) }
                        }
                    } else if srcAddr != .x1 {
                        asm.mov(.x1, srcAddr)
                    }
                }
                asm.ldr(.x9, base: Self.rRuntime, offset: copyValueSlowOffset)
                asm.blr(.x9)
                emitRestoreCallerGPRs()
                asm.bind(done)
            }

            /// Materializes any `IRValue` (unboxed or tagged) as an ARC-safe 16-byte `JSValue` at `[dstAddr]`.
            /// `dstAddr` must be `.x0` or `.x1` or `.x6` (uses `x5` for dstAddr internally).
            private mutating func emitMaterializeValue(_ value: IRValue, toDstAddr dstAddr: ARM64Reg) {
                let dReg: ARM64Reg = .x5
                if dstAddr != dReg { asm.mov(dReg, dstAddr) }
                switch value.type {
                case .int32:
                    let r = loadGPR(value, scratch: .x0, width: .w32)
                    asm.scvtf(.d0, r, width: .w32)
                    emitStorePlainFloatJSValue(fp: .d0, dstAddr: dReg)
                case .float64:
                    let d = loadFPR(value, scratch: .d0)
                    emitStorePlainFloatJSValue(fp: d, dstAddr: dReg)
                case .bool:
                    let r = loadGPR(value, scratch: .x0, width: .w32)
                    asm.uxtb(.x0, r)
                    asm.movz(.x1, UInt16(JSValueWords.booleanTag), shift: 48)
                    emitStorePlainJSValue(low: .x0, high: .x1, dstAddr: dReg)
                case .tagged, .object, .string:
                    emitTaggedSlotAddress(into: .x1, value: value)
                    emitTaggedCopy(dstAddr: dReg, srcAddr: .x1)
                case .rawPtr, .borrowedObj:
                    preconditionFailure("cannot materialize \(value.type) \(value) as JSValue")
                }
            }

            // MARK: - Phi Edge Resolution

            private mutating func emitPhiMoves(_ moves: [Tier2RegAlloc.PhiMove]) {
                for move in moves {
                    switch move {
                    case .scalarMove(let dst, let src, let isFloat):
                        if isFloat {
                            let sFP: ARM64FPReg
                            switch src {
                            case .fpr(let r): sFP = r
                            case .scalarSpill(let off):
                                emitLoadFPSP(.d6, spOffset: alloc.spOffset(forSpillOffset: off))
                                sFP = .d6
                            default: preconditionFailure("invalid FP phi src")
                            }
                            switch dst {
                            case .fpr(let r):
                                if r != sFP { asm.fmov(r, sFP) }
                            case .scalarSpill(let off):
                                emitStoreFPSP(sFP, spOffset: alloc.spOffset(forSpillOffset: off))
                            default: preconditionFailure("invalid FP phi dst")
                            }
                        } else {
                            let sGPR: ARM64Reg
                            switch src {
                            case .gpr(let r): sGPR = r
                            case .scalarSpill(let off):
                                emitLoad64SP(.x0, spOffset: alloc.spOffset(forSpillOffset: off))
                                sGPR = .x0
                            default: preconditionFailure("invalid GPR phi src")
                            }
                            switch dst {
                            case .gpr(let r):
                                if r != sGPR { asm.mov(r, sGPR, width: .x64) }
                            case .scalarSpill(let off):
                                emitStore64SP(sGPR, spOffset: alloc.spOffset(forSpillOffset: off))
                            default: preconditionFailure("invalid GPR phi dst")
                            }
                        }

                    case .taggedCopy(let dstOffset, let srcOffset):
                        emitTaggedSlotAddress(into: .x0, spillOffset: dstOffset)
                        emitTaggedSlotAddress(into: .x1, spillOffset: srcOffset)
                        emitTaggedCopy(dstAddr: .x0, srcAddr: .x1)

                    case .taggedRotateCycle(let cycle):
                        // Pure permutation cycle: slot[cycle[0]] <- slot[cycle[1]] <- ... <- slot[cycle[k-1]] <- slot[cycle[0]].
                        guard cycle.count >= 2 else { continue }
                        emitTaggedSlotAddress(into: .x4, spillOffset: cycle[0])
                        asm.ldp(.x0, .x1, base: .x4, offset: 0)
                        for idx in 0..<(cycle.count - 1) {
                            emitTaggedSlotAddress(into: .x4, spillOffset: cycle[idx])
                            emitTaggedSlotAddress(into: .x5, spillOffset: cycle[idx + 1])
                            asm.ldp(.x2, .x3, base: .x5, offset: 0)
                            asm.stp(.x2, .x3, base: .x4, offset: 0)
                        }
                        emitTaggedSlotAddress(into: .x4, spillOffset: cycle[cycle.count - 1])
                        asm.stp(.x0, .x1, base: .x4, offset: 0)
                    }
                }
            }

            private mutating func edgeTargetLabel(from fromBlockID: Int, to toBlockID: Int)
                -> ARM64Assembler.Label
            {
                let key = Tier2RegAlloc.Allocation.EdgeKey(from: fromBlockID, to: toBlockID)
                guard let moves = alloc.edgeMoves[key], !moves.isEmpty else {
                    return blockLabels[toBlockID]!
                }
                let stub = asm.makeLabel()
                edgeStubs.append(EdgeStub(label: stub, targetBlockID: toBlockID, moves: moves))
                return stub
            }

            // MARK: - Instruction Emission

            private mutating func emitInstruction(
                _ inst: IRInstruction,
                bIdx: Int,
                iIdx: Int,
                blockID: Int,
                nextBlockID: Int?,
                constIndexByInst: [Int: Int]
            ) {
                if emitConstAndGuardInstruction(
                    inst,
                    bIdx: bIdx,
                    iIdx: iIdx,
                    constIndexByInst: constIndexByInst
                ) {
                    return
                }
                if emitNumericInstruction(inst) { return }
                if emitBoxGenericAndLogicInstruction(inst) { return }
                if emitObjectAndPropertyInstruction(inst) { return }
                if emitArrayStringAndEnvInstruction(inst) { return }
                emitCallAndControlInstruction(inst, blockID: blockID, nextBlockID: nextBlockID)
            }

            @inline(never)
            private mutating func emitConstAndGuardInstruction(
                _ inst: IRInstruction,
                bIdx: Int,
                iIdx: Int,
                constIndexByInst: [Int: Int]
            ) -> Bool {
                switch inst.op {
                // MARK: Constants & Parameters
                case .constInt32(let c):
                    let dst = inst.result!
                    let r = preferredGPR(for: dst, scratch: .x0)
                    asm.movImmediate(r, Int64(c))
                    storeGPR(r, to: dst, width: .w32)

                case .constFloat64(let d):
                    let dst = inst.result!
                    let dReg = preferredFPR(for: dst, scratch: .d0)
                    asm.movImmediate(.x0, d.bitPattern)
                    asm.fmov(dReg, .x0)
                    storeFPR(dReg, to: dst)

                case .constBool(let b):
                    let dst = inst.result!
                    let r = preferredGPR(for: dst, scratch: .x0)
                    asm.movz(r, b ? 1 : 0, width: .w32)
                    storeGPR(r, to: dst, width: .w32)

                case .constUndefined:
                    let dst = inst.result!
                    emitTaggedSlotAddress(into: .x5, value: dst)
                    asm.movz(.x0, 0)
                    asm.movz(.x1, 0x00C0, shift: 48)
                    emitStorePlainJSValue(low: .x0, high: .x1, dstAddr: .x5)

                case .constNull:
                    let dst = inst.result!
                    emitTaggedSlotAddress(into: .x5, value: dst)
                    asm.movz(.x0, 1)
                    asm.movz(.x1, 0x00C0, shift: 48)
                    emitStorePlainJSValue(low: .x0, high: .x1, dstAddr: .x5)

                case .constString, .constTagged:
                    let dst = inst.result!
                    let cIdx = constIndexByInst[bIdx * 1_000_000 + iIdx]!
                    let ptr = constantPointerTable!.constantPointer(at: cIdx)
                    emitTaggedSlotAddress(into: .x0, value: dst)
                    asm.movImmediate(.x1, ptr)
                    if ptr.assumingMemoryBound(to: JSValue.self).words.pointee.isReferenceFree {
                        asm.ldp(.x6, .x7, base: .x1, offset: 0)
                        emitStorePlainJSValue(low: .x6, high: .x7, dstAddr: .x0)
                    } else {
                        emitTaggedCopy(dstAddr: .x0, srcAddr: .x1)
                    }

                case .param(let index), .loadFrameReg(let index):
                    let dst = inst.result!
                    let byteOff = index * MemoryLayout<JSValue>.stride
                    if byteOff >= 0 && byteOff <= 4095 {
                        asm.add(.x1, Self.rRegs, imm12: UInt32(byteOff))
                    } else if byteOff < 0 && -byteOff <= 4095 {
                        asm.sub(.x1, Self.rRegs, imm12: UInt32(-byteOff))
                    } else {
                        asm.movImmediate(.x1, Int64(byteOff))
                        asm.add(.x1, Self.rRegs, .x1)
                    }
                    emitTaggedSlotAddress(into: .x0, value: dst)
                    emitTaggedCopy(dstAddr: .x0, srcAddr: .x1)

                case .phi:
                    break

                // MARK: Guards
                case .guardInt32(let v, let deoptID):
                    let deopt = deoptLabel(for: deoptID)
                    switch v.type {
                    case .int32:
                        break
                    case .float64:
                        let d = loadFPR(v, scratch: .d0)
                        asm.fjcvtzs(.x0, d)
                        asm.b(.ne, deopt)
                    case .tagged, .object, .string:
                        emitTaggedSlotAddress(into: .x0, value: v)
                        asm.ldrb(.x1, base: .x0, offset: jitOffsets.valueWords.tag)
                        asm.cmp(.x1, imm12: UInt32(JSValueWords.numberTag), width: .w32)
                        asm.b(.ne, deopt)
                        asm.ldr(.d0, base: .x0, offset: 0)
                        asm.fjcvtzs(.x1, .d0)
                        asm.b(.ne, deopt)
                    default:
                        asm.b(deopt)
                    }

                case .guardNumber(let v, let deoptID):
                    let deopt = deoptLabel(for: deoptID)
                    switch v.type {
                    case .int32, .float64:
                        break
                    case .tagged, .object, .string:
                        emitTaggedSlotAddress(into: .x0, value: v)
                        asm.ldrb(.x1, base: .x0, offset: jitOffsets.valueWords.tag)
                        asm.cmp(.x1, imm12: UInt32(JSValueWords.numberTag), width: .w32)
                        asm.b(.ne, deopt)
                    default:
                        asm.b(deopt)
                    }

                case .guardBool(let v, let deoptID):
                    let deopt = deoptLabel(for: deoptID)
                    switch v.type {
                    case .bool:
                        break
                    case .tagged, .object, .string:
                        emitTaggedSlotAddress(into: .x0, value: v)
                        asm.ldrb(.x1, base: .x0, offset: jitOffsets.valueWords.tag)
                        asm.cmp(.x1, imm12: UInt32(JSValueWords.booleanTag), width: .w32)
                        asm.b(.ne, deopt)
                    default:
                        asm.b(deopt)
                    }

                case .guardObject(let v, let deoptID):
                    if v.type == .borrowedObj { break }
                    let deopt = deoptLabel(for: deoptID)
                    emitTaggedSlotAddress(into: .x0, value: v)
                    asm.ldrb(.x1, base: .x0, offset: jitOffsets.valueWords.tag)
                    asm.cmp(.x1, imm12: UInt32(JSValueWords.objectTag), width: .w32)
                    asm.b(.ne, deopt)

                case .guardString(let v, let deoptID):
                    let deopt = deoptLabel(for: deoptID)
                    emitTaggedSlotAddress(into: .x0, value: v)
                    asm.ldrb(.x1, base: .x0, offset: jitOffsets.valueWords.tag)
                    asm.cmp(.x1, imm12: UInt32(JSValueWords.stringTag), width: .w32)
                    asm.b(.ne, deopt)

                case .guardShape(let v, let shapeID, let deoptID):
                    let deopt = deoptLabel(for: deoptID)
                    emitLoadObjectPtr(into: .x0, value: v, checkTagTo: deopt)
                    asm.ldr(.x1, base: .x0, offset: jitOffsets.object.shapeID, width: .w32)
                    asm.movImmediate(.x2, UInt64(shapeID))
                    asm.cmp(.x1, .x2, width: .w32)
                    asm.b(.ne, deopt)

                case .guardProtoChain(let v, let entry, let deoptID):
                    let deopt = deoptLabel(for: deoptID)
                    emitLoadObjectPtr(into: .x0, value: v, checkTagTo: deopt)
                    asm.ldr(.x1, base: .x0, offset: jitOffsets.object.shapeID, width: .w32)
                    asm.movImmediate(.x2, UInt64(entry.receiverShapeID))
                    asm.cmp(.x1, .x2, width: .w32)
                    asm.b(.ne, deopt)
                    for hopIdx in 0..<Int(entry.depth) {
                        asm.ldr(.x0, base: .x0, offset: jitOffsets.object.prototypeRef)
                        asm.cbz(.x0, deopt)
                        asm.ldr(.x1, base: .x0, offset: jitOffsets.object.shapeID, width: .w32)
                        asm.movImmediate(.x2, UInt64(entry.hop(at: hopIdx)))
                        asm.cmp(.x1, .x2, width: .w32)
                        asm.b(.ne, deopt)
                    }
                    if entry.kind == .absent {
                        asm.ldr(.x0, base: .x0, offset: jitOffsets.object.prototypeRef)
                        asm.cbnz(.x0, deopt)
                    }

                case .guardFunction(let v, let expectedCode, let deoptID):
                    let deopt = deoptLabel(for: deoptID)
                    let guardOk = asm.makeLabel()
                    emitLoadObjectPtr(into: .x0, value: v, checkTagTo: deopt)
                    asm.ldrb(.x1, base: .x0, offset: jitOffsets.object.kind)
                    asm.cmp(.x1, imm12: UInt32(jitOffsets.object.kindFunction), width: .w32)
                    asm.b(.ne, deopt)
                    asm.ldrb(.x1, base: .x0, offset: jitOffsets.function.isNative)
                    asm.cbnz(.x1, deopt, width: .w32)
                    asm.ldr(.x1, base: .x0, offset: jitOffsets.function.code)
                    asm.movImmediate(.x2, Unmanaged.passUnretained(expectedCode).toOpaque())
                    asm.cmp(.x1, .x2)
                    asm.b(.eq, guardOk)
                    asm.cbnz(.x1, deopt)
                    emitSaveCallerGPRs()
                    asm.mov(.x1, .x2)
                    asm.ldr(.x9, base: Self.rRuntime, offset: resolveLazyFunctionCodeOffset)
                    asm.blr(.x9)
                    emitRestoreCallerGPRs()
                    asm.cbz(.x0, deopt, width: .w32)
                    asm.bind(guardOk)

                case .guardConstructTarget(let v, let expectedCode, let expectedSuperCode, let deoptID):
                    let deopt = deoptLabel(for: deoptID)
                    emitSaveCallerGPRs()
                    emitTaggedSlotAddress(into: .x0, value: v)
                    asm.movImmediate(.x1, Unmanaged.passUnretained(expectedCode).toOpaque())
                    if let expectedSuperCode {
                        asm.movImmediate(.x2, Unmanaged.passUnretained(expectedSuperCode).toOpaque())
                    } else {
                        asm.mov(.x2, .xzr)
                    }
                    asm.ldr(.x9, base: Self.rRuntime, offset: checkConstructTargetOffset)
                    asm.blr(.x9)
                    emitRestoreCallerGPRs()
                    asm.cbz(.x0, deopt, width: .w32)

                case .guardForwarding(let v, let kind, let deoptID):
                    let deopt = deoptLabel(for: deoptID)
                    emitLoadObjectPtr(into: .x0, value: v, checkTagTo: deopt)
                    asm.ldrb(.x1, base: .x0, offset: jitOffsets.object.kind)
                    asm.cmp(.x1, imm12: UInt32(jitOffsets.object.kindFunction), width: .w32)
                    asm.b(.ne, deopt)
                    asm.ldrb(.x1, base: .x0, offset: jitOffsets.function.forwarding)
                    asm.cmp(.x1, imm12: UInt32(kind), width: .w32)
                    asm.b(.ne, deopt)

                case .guardBoundFunction(let v, let expectedTargetCode, let boundArgCount, let deoptID):
                    let deopt = deoptLabel(for: deoptID)
                    emitLoadObjectPtr(into: .x0, value: v, checkTagTo: deopt)
                    asm.ldrb(.x1, base: .x0, offset: jitOffsets.object.kind)
                    asm.cmp(.x1, imm12: UInt32(jitOffsets.object.kindFunction), width: .w32)
                    asm.b(.ne, deopt)
                    asm.ldrb(.x1, base: .x0, offset: jitOffsets.function.isNative)
                    asm.cbz(.x1, deopt, width: .w32)
                    emitSaveCallerGPRs()
                    asm.movImmediate(.x1, Unmanaged.passUnretained(expectedTargetCode).toOpaque())
                    asm.movImmediate(.x2, Int64(boundArgCount))
                    asm.ldr(.x9, base: Self.rRuntime, offset: checkBoundFunctionOffset)
                    asm.blr(.x9)
                    emitRestoreCallerGPRs()
                    asm.cbz(.x0, deopt, width: .w32)

                case .guardObjectProtoShape(let shapeID, let deoptID):
                    emitSaveCallerGPRs()
                    asm.mov(.x0, Self.rState)
                    asm.movImmediate(.x1, UInt64(shapeID))
                    asm.ldr(.x9, base: Self.rRuntime, offset: checkObjectProtoShapeOffset)
                    asm.blr(.x9)
                    emitRestoreCallerGPRs()
                    asm.cbz(.x0, deoptLabel(for: deoptID), width: .w32)

                case .guardStringProtoDirect(let shapeID, let slot, let expectedDirect, let deoptID):
                    emitSaveCallerGPRs()
                    asm.mov(.x0, Self.rState)
                    asm.movImmediate(.x1, UInt64(shapeID))
                    asm.movImmediate(.x2, Int64(slot))
                    asm.movImmediate(.x3, expectedDirect)
                    asm.ldr(.x9, base: Self.rRuntime, offset: checkStringProtoDirectOffset)
                    asm.blr(.x9)
                    emitRestoreCallerGPRs()
                    asm.cbz(.x0, deoptLabel(for: deoptID), width: .w32)

                case .guardNativeDirect(let v, let expectedDirect, let deoptID):
                    let deopt = deoptLabel(for: deoptID)
                    emitLoadObjectPtr(into: .x0, value: v, checkTagTo: deopt)
                    asm.ldrb(.x1, base: .x0, offset: jitOffsets.object.kind)
                    asm.cmp(.x1, imm12: UInt32(jitOffsets.object.kindFunction), width: .w32)
                    asm.b(.ne, deopt)
                    asm.ldrb(.x1, base: .x0, offset: jitOffsets.function.isNative)
                    asm.cbz(.x1, deopt, width: .w32)
                    asm.ldr(.x1, base: .x0, offset: jitOffsets.function.nativeDirect)
                    asm.movImmediate(.x2, expectedDirect)
                    asm.cmp(.x1, .x2)
                    asm.b(.ne, deopt)

                case .guardDenseArray(let v, let deoptID):
                    let deopt = deoptLabel(for: deoptID)
                    let emptyOk = asm.makeLabel()
                    emitLoadObjectPtr(into: .x0, value: v, checkTagTo: deopt)
                    asm.ldrb(.x1, base: .x0, offset: jitOffsets.object.kind)
                    asm.cmp(.x1, imm12: UInt32(jitOffsets.object.kindArray), width: .w32)
                    asm.b(.ne, deopt)
                    // Reject Proxy or builtin-slotted objects (top 5 bits of flags != 0).
                    asm.ldrh(.x1, base: .x0, offset: jitOffsets.object.flags)
                    asm.tst(.x1, bitmask: 0xF800, width: .w32)
                    asm.b(.ne, deopt)
                    // storedLength must fit in Int32; if > 0, storage != nil and count == storedLength.
                    asm.ldr(
                        .x1,
                        base: .x0,
                        offset: jitOffsets.object.elements + jitOffsets.denseElements.storedLength,
                        width: .w32
                    )
                    asm.cmp(.x1, imm12: 0, width: .w32)
                    asm.b(.lt, deopt)
                    asm.cbz(.x1, emptyOk, width: .w32)
                    asm.ldr(
                        .x2,
                        base: .x0,
                        offset: jitOffsets.object.elements + jitOffsets.denseElements.storage
                    )
                    asm.cbz(.x2, deopt)
                    asm.ldr(.x3, base: .x2, offset: jitOffsets.denseElements.headerCount, width: .w32)
                    asm.cmp(.x1, .x3, width: .w32)
                    asm.b(.ne, deopt)
                    asm.bind(emptyOk)

                case .guardTypedArray(let v, let kind, let deoptID):
                    let deopt = deoptLabel(for: deoptID)
                    let kindIndex = UInt8(Tier2Codegen.allTypedKinds.firstIndex(of: kind)!)
                    emitLoadObjectPtr(into: .x0, value: v, checkTagTo: deopt)
                    emitSaveCallerGPRs()
                    asm.movz(.x1, UInt16(kindIndex), width: .w32)
                    asm.ldr(.x9, base: Self.rRuntime, offset: checkTypedArrayOffset)
                    asm.blr(.x9)
                    emitRestoreCallerGPRs()
                    asm.cbz(.x0, deopt, width: .w32)

                case .guardBounds(let index, let length, let deoptID):
                    let deopt = deoptLabel(for: deoptID)
                    let rIdx = loadGPR(index, scratch: .x0, width: .w32)
                    let rLen = loadGPR(length, scratch: .x1, width: .w32)
                    asm.cmp(rIdx, rLen, width: .w32)
                    asm.b(.hs, deopt)

                case .guardArrayIteratorIntact(let deoptID):
                    let deopt = deoptLabel(for: deoptID)
                    emitSaveCallerGPRs()
                    asm.mov(.x0, Self.rState)
                    asm.ldr(.x9, base: Self.rRuntime, offset: checkArrayIterIntactOffset)
                    asm.blr(.x9)
                    emitRestoreCallerGPRs()
                    asm.cbz(.x0, deopt, width: .w32)

                case .guardPristineArrayIter(let v, let deoptID):
                    let deopt = deoptLabel(for: deoptID)
                    emitLoadObjectPtr(into: .x1, value: v, checkTagTo: deopt)
                    emitSaveCallerGPRs()
                    asm.mov(.x0, Self.rState)
                    asm.ldr(.x9, base: Self.rRuntime, offset: checkPristineArrayIterOffset)
                    asm.blr(.x9)
                    emitRestoreCallerGPRs()
                    asm.cbz(.x0, deopt, width: .w32)
                default:
                    return false
                }
                return true
            }

            @inline(never)
            private mutating func emitNumericInstruction(_ inst: IRInstruction) -> Bool {
                switch inst.op {
                // MARK: Unboxed Int32 Arithmetic, Bitwise & Compare
                case .addI32(let a, let b, let deoptID):
                    let dst = inst.result!
                    // Compute into w0 BEFORE branching so deopt sees unclobbered inputs.
                    if let cB = constInt32ByID[b.id], cB >= 0 && cB <= 4095 {
                        let rA = loadGPR(a, scratch: .x1, width: .w32)
                        asm.adds(.x0, rA, imm12: UInt32(cB), width: .w32)
                    } else if let cA = constInt32ByID[a.id], cA >= 0 && cA <= 4095 {
                        let rB = loadGPR(b, scratch: .x2, width: .w32)
                        asm.adds(.x0, rB, imm12: UInt32(cA), width: .w32)
                    } else {
                        let rA = loadGPR(a, scratch: .x1, width: .w32)
                        let rB = loadGPR(b, scratch: .x2, width: .w32)
                        asm.adds(.x0, rA, rB, width: .w32)
                    }
                    asm.b(.vs, deoptLabel(for: deoptID))
                    storeGPR(.x0, to: dst, width: .w32)

                case .subI32(let a, let b, let deoptID):
                    let dst = inst.result!
                    if let cB = constInt32ByID[b.id], cB >= 0 && cB <= 4095 {
                        let rA = loadGPR(a, scratch: .x1, width: .w32)
                        asm.subs(.x0, rA, imm12: UInt32(cB), width: .w32)
                    } else {
                        let rA = loadGPR(a, scratch: .x1, width: .w32)
                        let rB = loadGPR(b, scratch: .x2, width: .w32)
                        asm.subs(.x0, rA, rB, width: .w32)
                    }
                    asm.b(.vs, deoptLabel(for: deoptID))
                    storeGPR(.x0, to: dst, width: .w32)

                case .mulI32(let a, let b, let deoptID):
                    let dst = inst.result!
                    let deopt = deoptLabel(for: deoptID)
                    let mulOk = asm.makeLabel()
                    let rA = loadGPR(a, scratch: .x1, width: .w32)
                    let rB = loadGPR(b, scratch: .x2, width: .w32)
                    asm.smull(.x0, rA, rB)
                    asm.sxtw(.x3, .x0)
                    asm.cmp(.x0, .x3)
                    asm.b(.ne, deopt)
                    asm.cbnz(.x0, mulOk, width: .w32)
                    // Check for -0.0: product == 0 && (a | b) < 0.
                    asm.orr(.x3, rA, rB, width: .w32)
                    asm.cmp(.x3, imm12: 0, width: .w32)
                    asm.b(.lt, deopt)
                    asm.bind(mulOk)
                    storeGPR(.x0, to: dst, width: .w32)

                case .addI32Wrap(let a, let b):
                    let dst = inst.result!
                    let rD = preferredGPR(for: dst, scratch: .x0)
                    if let cB = constInt32ByID[b.id], cB >= 0 && cB <= 4095 {
                        let rA = loadGPR(a, scratch: .x1, width: .w32)
                        asm.add(rD, rA, imm12: UInt32(cB), width: .w32)
                    } else if let cA = constInt32ByID[a.id], cA >= 0 && cA <= 4095 {
                        let rB = loadGPR(b, scratch: .x2, width: .w32)
                        asm.add(rD, rB, imm12: UInt32(cA), width: .w32)
                    } else {
                        let rA = loadGPR(a, scratch: .x1, width: .w32)
                        let rB = loadGPR(b, scratch: .x2, width: .w32)
                        asm.add(rD, rA, rB, width: .w32)
                    }
                    storeGPR(rD, to: dst, width: .w32)

                case .subI32Wrap(let a, let b):
                    let dst = inst.result!
                    let rD = preferredGPR(for: dst, scratch: .x0)
                    if let cB = constInt32ByID[b.id], cB >= 0 && cB <= 4095 {
                        let rA = loadGPR(a, scratch: .x1, width: .w32)
                        asm.sub(rD, rA, imm12: UInt32(cB), width: .w32)
                    } else {
                        let rA = loadGPR(a, scratch: .x1, width: .w32)
                        let rB = loadGPR(b, scratch: .x2, width: .w32)
                        asm.sub(rD, rA, rB, width: .w32)
                    }
                    storeGPR(rD, to: dst, width: .w32)

                case .mulI32Wrap(let a, let b):
                    let dst = inst.result!
                    let rA = loadGPR(a, scratch: .x1, width: .w32)
                    let rB = loadGPR(b, scratch: .x2, width: .w32)
                    let rD = preferredGPR(for: dst, scratch: .x0)
                    asm.mul(rD, rA, rB, width: .w32)
                    storeGPR(rD, to: dst, width: .w32)

                case .remI32(let a, let b, let deoptID, let ignoreNegZero):
                    let dst = inst.result!
                    let deopt = deoptLabel(for: deoptID)
                    let done = asm.makeLabel()
                    let rA = loadGPR(a, scratch: .x3, width: .w32)
                    if let d = constInt32ByID[b.id], d > 0 {
                        if d == 1 {
                            if !ignoreNegZero {
                                asm.cmp(rA, imm12: 0, width: .w32)
                                asm.b(.lt, deopt)
                            }
                            asm.movz(.x0, 0, width: .w32)
                        } else if (d & (d - 1)) == 0 {
                            let negPath = asm.makeLabel()
                            remNegStubs.append(
                                RemNegStub(
                                    label: negPath,
                                    returnLabel: done,
                                    deoptLabel: deopt,
                                    dividendReg: rA,
                                    divisor: UInt64(UInt32(bitPattern: d)),
                                    ignoreNegZero: ignoreNegZero
                                )
                            )
                            asm.cmp(rA, imm12: 0, width: .w32)
                            asm.b(.lt, negPath)
                            asm.and(.x0, rA, bitmask: UInt64(d - 1), width: .w32)
                        } else {
                            // Fast exact unsigned reciprocal multiply for non-negative `a` (`0 <= a <= Int32.max`):
                            // `p = ceil(log2(d))`, `S = 31 + p`, `M = ceil(2^S / d) <= UInt32.max`.
                            let ud = UInt64(d)
                            let p = 64 - (ud - 1).leadingZeroBitCount
                            let shift = 31 + p
                            let magic = ((UInt64(1) << shift) + ud - 1) / ud
                            let negPath = asm.makeLabel()
                            remNegStubs.append(
                                RemNegStub(
                                    label: negPath,
                                    returnLabel: done,
                                    deoptLabel: deopt,
                                    dividendReg: rA,
                                    divisor: ud,
                                    ignoreNegZero: ignoreNegZero
                                )
                            )
                            asm.cmp(rA, imm12: 0, width: .w32)
                            asm.b(.lt, negPath)
                            asm.movImmediate(.x1, magic)
                            asm.umull(.x1, rA, .x1)
                            asm.lsr(.x1, .x1, shift: shift, width: .x64)
                            asm.movImmediate(.x2, ud)
                            asm.msub(.x0, .x1, .x2, rA, width: .w32)
                        }
                    } else {
                        let rB = loadGPR(b, scratch: .x2, width: .w32)
                        asm.cbz(rB, deopt, width: .w32)
                        asm.sdiv(.x1, rA, rB, width: .w32)
                        asm.msub(.x0, .x1, rB, rA, width: .w32)
                        if !ignoreNegZero {
                            asm.cbnz(.x0, done, width: .w32)
                            asm.cmp(rA, imm12: 0, width: .w32)
                            asm.b(.lt, deopt)
                        }
                    }
                    asm.bind(done)
                    storeGPR(.x0, to: dst, width: .w32)

                case .negI32(let a, let deoptID):
                    let dst = inst.result!
                    let deopt = deoptLabel(for: deoptID)
                    let rA = loadGPR(a, scratch: .x1, width: .w32)
                    asm.cbz(rA, deopt, width: .w32)
                    asm.negs(.x0, rA, width: .w32)
                    asm.b(.vs, deopt)
                    storeGPR(.x0, to: dst, width: .w32)

                case .bitAndI32(let a, let b):
                    let dst = inst.result!
                    let rD = preferredGPR(for: dst, scratch: .x0)
                    if let cB = constInt32ByID[b.id] {
                        let u = UInt32(bitPattern: cB)
                        if u > 0 && u < UInt32.max && (u & (u &+ 1)) == 0 {
                            let rA = loadGPR(a, scratch: .x1, width: .w32)
                            asm.and(rD, rA, bitmask: UInt64(u), width: .w32)
                            storeGPR(rD, to: dst, width: .w32)
                            break
                        }
                    }
                    let rA = loadGPR(a, scratch: .x1, width: .w32)
                    let rB = loadGPR(b, scratch: .x2, width: .w32)
                    asm.and(rD, rA, rB, width: .w32)
                    storeGPR(rD, to: dst, width: .w32)

                case .bitOrI32(let a, let b):
                    let dst = inst.result!
                    let rA = loadGPR(a, scratch: .x1, width: .w32)
                    let rB = loadGPR(b, scratch: .x2, width: .w32)
                    let rD = preferredGPR(for: dst, scratch: .x0)
                    asm.orr(rD, rA, rB, width: .w32)
                    storeGPR(rD, to: dst, width: .w32)

                case .bitXorI32(let a, let b):
                    let dst = inst.result!
                    let rA = loadGPR(a, scratch: .x1, width: .w32)
                    let rB = loadGPR(b, scratch: .x2, width: .w32)
                    let rD = preferredGPR(for: dst, scratch: .x0)
                    asm.eor(rD, rA, rB, width: .w32)
                    storeGPR(rD, to: dst, width: .w32)

                case .bitNotI32(let a):
                    let dst = inst.result!
                    let rA = loadGPR(a, scratch: .x1, width: .w32)
                    let rD = preferredGPR(for: dst, scratch: .x0)
                    asm.mvn(rD, rA, width: .w32)
                    storeGPR(rD, to: dst, width: .w32)

                case .shlI32(let a, let b):
                    let dst = inst.result!
                    let rA = loadGPR(a, scratch: .x1, width: .w32)
                    let rD = preferredGPR(for: dst, scratch: .x0)
                    if let cB = constInt32ByID[b.id] {
                        let shift = Int(UInt32(bitPattern: cB) & 31)
                        if shift == 0 {
                            if rD != rA { asm.mov(rD, rA, width: .w32) }
                        } else {
                            asm.lsl(rD, rA, shift: shift, width: .w32)
                        }
                    } else {
                        let rB = loadGPR(b, scratch: .x2, width: .w32)
                        asm.lsl(rD, rA, rB, width: .w32)
                    }
                    storeGPR(rD, to: dst, width: .w32)

                case .shrI32(let a, let b):
                    let dst = inst.result!
                    let rA = loadGPR(a, scratch: .x1, width: .w32)
                    let rD = preferredGPR(for: dst, scratch: .x0)
                    if let cB = constInt32ByID[b.id] {
                        let shift = Int(UInt32(bitPattern: cB) & 31)
                        if shift == 0 {
                            if rD != rA { asm.mov(rD, rA, width: .w32) }
                        } else {
                            asm.asr(rD, rA, shift: shift, width: .w32)
                        }
                    } else {
                        let rB = loadGPR(b, scratch: .x2, width: .w32)
                        asm.asr(rD, rA, rB, width: .w32)
                    }
                    storeGPR(rD, to: dst, width: .w32)

                case .ushrI32(let a, let b, let deoptID):
                    let dst = inst.result!
                    let rA = loadGPR(a, scratch: .x1, width: .w32)
                    if let cB = constInt32ByID[b.id] {
                        let shift = Int(UInt32(bitPattern: cB) & 31)
                        if shift == 0 {
                            asm.mov(.x0, rA, width: .w32)
                        } else {
                            asm.lsr(.x0, rA, shift: shift, width: .w32)
                        }
                    } else {
                        let rB = loadGPR(b, scratch: .x2, width: .w32)
                        asm.lsr(.x0, rA, rB, width: .w32)
                    }
                    asm.cmp(.x0, imm12: 0, width: .w32)
                    asm.b(.lt, deoptLabel(for: deoptID))
                    storeGPR(.x0, to: dst, width: .w32)

                case .ushrI32Raw(let a, let b):
                    let dst = inst.result!
                    let rA = loadGPR(a, scratch: .x1, width: .w32)
                    let rD = preferredGPR(for: dst, scratch: .x0)
                    if let cB = constInt32ByID[b.id] {
                        let shift = Int(UInt32(bitPattern: cB) & 31)
                        if shift == 0 {
                            if rD != rA { asm.mov(rD, rA, width: .w32) }
                        } else {
                            asm.lsr(rD, rA, shift: shift, width: .w32)
                        }
                    } else {
                        let rB = loadGPR(b, scratch: .x2, width: .w32)
                        asm.lsr(rD, rA, rB, width: .w32)
                    }
                    storeGPR(rD, to: dst, width: .w32)

                case .cmpI32(let op, let a, let b):
                    let dst = inst.result!
                    let rD = preferredGPR(for: dst, scratch: .x0)
                    if let cB = constInt32ByID[b.id], cB >= 0 && cB <= 4095 {
                        let rA = loadGPR(a, scratch: .x1, width: .w32)
                        asm.cmp(rA, imm12: UInt32(cB), width: .w32)
                    } else {
                        let rA = loadGPR(a, scratch: .x1, width: .w32)
                        let rB = loadGPR(b, scratch: .x2, width: .w32)
                        asm.cmp(rA, rB, width: .w32)
                    }
                    asm.cset(rD, arm64IntCond(op), width: .w32)
                    storeGPR(rD, to: dst, width: .w32)

                // MARK: Unboxed Float64 Arithmetic & Compare
                case .addF64(let a, let b):
                    let dst = inst.result!
                    let dA = loadFPR(a, scratch: .d1)
                    let dB = loadFPR(b, scratch: .d2)
                    let dD = preferredFPR(for: dst, scratch: .d0)
                    asm.fadd(dD, dA, dB)
                    storeFPR(dD, to: dst)

                case .subF64(let a, let b):
                    let dst = inst.result!
                    let dA = loadFPR(a, scratch: .d1)
                    let dB = loadFPR(b, scratch: .d2)
                    let dD = preferredFPR(for: dst, scratch: .d0)
                    asm.fsub(dD, dA, dB)
                    storeFPR(dD, to: dst)

                case .mulF64(let a, let b):
                    let dst = inst.result!
                    let dA = loadFPR(a, scratch: .d1)
                    let dB = loadFPR(b, scratch: .d2)
                    let dD = preferredFPR(for: dst, scratch: .d0)
                    asm.fmul(dD, dA, dB)
                    storeFPR(dD, to: dst)

                case .divF64(let a, let b):
                    let dst = inst.result!
                    let dA = loadFPR(a, scratch: .d1)
                    let dB = loadFPR(b, scratch: .d2)
                    let dD = preferredFPR(for: dst, scratch: .d0)
                    asm.fdiv(dD, dA, dB)
                    storeFPR(dD, to: dst)

                case .remF64(let a, let b):
                    let dst = inst.result!
                    let slowFmod = asm.makeLabel()
                    let done = asm.makeLabel()
                    let dA = loadFPR(a, scratch: .d0)
                    let dD = preferredFPR(for: dst, scratch: .d0)
                    if constFloat64ByID[b.id] == 1.0 {
                        // Exact non-negative `a % 1.0 == a - trunc(a)` (sign bit 63 == 0 catches
                        // +0.0, all positive finite doubles, +Inf -> NaN, +NaN -> NaN; negative
                        // values and -0.0 fall back to `fmod` to preserve signed -0.0).
                        asm.fmov(.x0, dA)
                        asm.tbnz(.x0, bit: 63, slowFmod)
                        asm.frintz(.d1, dA)
                        asm.fsub(dD, dA, .d1)
                        storeFPR(dD, to: dst)
                        asm.b(done)
                    } else {
                        // Inline fast path for exact Int32 `a % b` with `b > 0` (preserves `-0.0`
                        // when `a < 0 && a % b == 0`).
                        asm.fjcvtzs(.x0, dA)
                        asm.b(.ne, slowFmod)
                        asm.mov(.x3, .x0, width: .w32)
                        if let constB = constFloat64ByID[b.id],
                            let divI32 = Int32(exactly: constB),
                            divI32 > 0
                        {
                            if (divI32 & (divI32 - 1)) == 0 {
                                let mask = UInt64(divI32 - 1)
                                if mask == 0 {
                                    asm.movz(.x0, 0, width: .w32)
                                } else {
                                    let negPow2 = asm.makeLabel()
                                    let pow2Done = asm.makeLabel()
                                    asm.tbnz(.x3, bit: 31, negPow2)
                                    asm.and(.x0, .x0, bitmask: mask, width: .w32)
                                    asm.b(pow2Done)
                                    asm.bind(negPow2)
                                    asm.movImmediate(.x1, UInt64(UInt32(bitPattern: divI32)))
                                    asm.sdiv(.x2, .x0, .x1, width: .w32)
                                    asm.msub(.x0, .x2, .x1, .x0, width: .w32)
                                    asm.bind(pow2Done)
                                }
                            } else {
                                asm.movImmediate(.x1, UInt64(UInt32(bitPattern: divI32)))
                                asm.sdiv(.x2, .x0, .x1, width: .w32)
                                asm.msub(.x0, .x2, .x1, .x0, width: .w32)
                            }
                        } else {
                            let dB = loadFPR(b, scratch: .d1)
                            asm.fjcvtzs(.x1, dB)
                            asm.b(.ne, slowFmod)
                            asm.cmp(.x1, imm12: 0, width: .w32)
                            asm.b(.le, slowFmod)
                            asm.sdiv(.x2, .x0, .x1, width: .w32)
                            asm.msub(.x0, .x2, .x1, .x0, width: .w32)
                        }
                        let remSignOk = asm.makeLabel()
                        asm.scvtf(dD, .x0, width: .w32)
                        asm.cbnz(.x0, remSignOk, width: .w32)
                        asm.tbz(.x3, bit: 31, remSignOk)
                        asm.fneg(dD, dD)
                        asm.bind(remSignOk)
                        storeFPR(dD, to: dst)
                        asm.b(done)
                    }

                    asm.bind(slowFmod)
                    let dAFallback = loadFPR(a, scratch: .d0)
                    let dBFallback = loadFPR(b, scratch: .d1)
                    if dAFallback != .d0 { asm.fmov(.d0, dAFallback) }
                    if dBFallback != .d1 { asm.fmov(.d1, dBFallback) }
                    emitSaveCallerGPRs()
                    asm.ldr(.x9, base: Self.rRuntime, offset: fmodF64Offset)
                    asm.blr(.x9)
                    emitRestoreCallerGPRs()
                    storeFPR(.d0, to: dst)
                    asm.bind(done)

                case .powF64(let a, let b):
                    let dst = inst.result!
                    let dA = loadFPR(a, scratch: .d0)
                    let dD = preferredFPR(for: dst, scratch: .d0)
                    if constFloat64ByID[b.id] == 1.0 {
                        if dD != dA { asm.fmov(dD, dA) }
                        storeFPR(dD, to: dst)
                        return true
                    }
                    if constFloat64ByID[b.id] == 2.0 {
                        asm.fmul(dD, dA, dA)
                        storeFPR(dD, to: dst)
                        return true
                    }
                    let dB = loadFPR(b, scratch: .d1)
                    if dA != .d0 { asm.fmov(.d0, dA) }
                    if dB != .d1 { asm.fmov(.d1, dB) }
                    emitSaveCallerGPRs()
                    asm.ldr(.x9, base: Self.rRuntime, offset: powF64Offset)
                    asm.blr(.x9)
                    emitRestoreCallerGPRs()
                    storeFPR(.d0, to: dst)

                case .negF64(let a):
                    let dst = inst.result!
                    let dA = loadFPR(a, scratch: .d1)
                    let dD = preferredFPR(for: dst, scratch: .d0)
                    asm.fneg(dD, dA)
                    storeFPR(dD, to: dst)

                case .cmpF64(let op, let a, let b):
                    let dst = inst.result!
                    let dA = loadFPR(a, scratch: .d1)
                    let dB = loadFPR(b, scratch: .d2)
                    let rD = preferredGPR(for: dst, scratch: .x0)
                    asm.fcmp(dA, dB)
                    asm.cset(rD, arm64FloatCond(op), width: .w32)
                    storeGPR(rD, to: dst, width: .w32)

                case .mathUnaryF64(let kind, let a):
                    emitMathUnaryF64(kind, a, dst: inst.result!)

                case .mathBinaryF64(let kind, let a, let b):
                    emitMathBinaryF64(kind, a, b, dst: inst.result!)

                case .mathClz32(let a):
                    let dst = inst.result!
                    let rA = loadGPR(a, scratch: .x1, width: .w32)
                    let rD = preferredGPR(for: dst, scratch: .x0)
                    asm.clz(rD, rA, width: .w32)
                    storeGPR(rD, to: dst, width: .w32)

                case .mathImul(let a, let b):
                    let dst = inst.result!
                    let rA = loadGPR(a, scratch: .x1, width: .w32)
                    let rB = loadGPR(b, scratch: .x2, width: .w32)
                    let rD = preferredGPR(for: dst, scratch: .x0)
                    asm.mul(rD, rA, rB, width: .w32)
                    storeGPR(rD, to: dst, width: .w32)

                case .mathMinMaxArray(let isMax, let array, let deoptID):
                    let dst = inst.result!
                    let deopt = deoptLabel(for: deoptID)
                    emitLoadObjectPtr(into: .x1, value: array)
                    emitSaveCallerGPRs()
                    emitSubSP(16)
                    asm.movImmediate(.x0, UInt64(isMax ? 1 : 0))
                    asm.mov(.x2, .sp)
                    asm.ldr(.x9, base: Self.rRuntime, offset: mathMinMaxArrayOffset)
                    asm.blr(.x9)
                    asm.ldr(.d0, base: .sp, offset: 0)
                    emitAddSP(16)
                    emitRestoreCallerGPRs()
                    asm.cbz(.x0, deopt, width: .w32)
                    storeFPR(.d0, to: dst)
                default:
                    return false
                }
                return true
            }

            @inline(never)
            private mutating func emitBoxGenericAndLogicInstruction(_ inst: IRInstruction) -> Bool {
                switch inst.op {
                // MARK: Box / Unbox & Numeric Conversions
                case .boxInt32(let a):
                    let dst = inst.result!
                    let rA = loadGPR(a, scratch: .x0, width: .w32)
                    asm.scvtf(.d0, rA, width: .w32)
                    emitTaggedSlotAddress(into: .x5, value: dst)
                    emitStorePlainFloatJSValue(fp: .d0, dstAddr: .x5)

                case .boxFloat64(let a):
                    let dst = inst.result!
                    let dA = loadFPR(a, scratch: .d0)
                    emitTaggedSlotAddress(into: .x5, value: dst)
                    emitStorePlainFloatJSValue(fp: dA, dstAddr: .x5)

                case .boxBool(let a):
                    let dst = inst.result!
                    let rA = loadGPR(a, scratch: .x0, width: .w32)
                    asm.uxtb(.x0, rA)
                    asm.movz(.x1, UInt16(JSValueWords.booleanTag), shift: 48)
                    emitTaggedSlotAddress(into: .x5, value: dst)
                    emitStorePlainJSValue(low: .x0, high: .x1, dstAddr: .x5)

                case .boxRawBitsI32(let a):
                    let dst = inst.result!
                    let rA = loadGPR(a, scratch: .x0, width: .w32)
                    asm.mov(.x0, rA, width: .w32)
                    asm.movz(.x1, UInt16(JSValueWords.numberTag), shift: 48)
                    emitTaggedSlotAddress(into: .x5, value: dst)
                    emitStorePlainJSValue(low: .x0, high: .x1, dstAddr: .x5)

                case .unboxInt32(let a, let deoptID):
                    let dst = inst.result!
                    let deopt = deoptLabel(for: deoptID)
                    switch a.type {
                    case .int32:
                        let rA = loadGPR(a, scratch: .x0, width: .w32)
                        storeGPR(rA, to: dst, width: .w32)
                    case .float64:
                        let dA = loadFPR(a, scratch: .d0)
                        asm.fjcvtzs(.x0, dA)
                        asm.b(.ne, deopt)
                        storeGPR(.x0, to: dst, width: .w32)
                    default:
                        emitTaggedSlotAddress(into: .x1, value: a)
                        asm.ldrb(.x2, base: .x1, offset: jitOffsets.valueWords.tag)
                        asm.cmp(.x2, imm12: UInt32(JSValueWords.numberTag), width: .w32)
                        asm.b(.ne, deopt)
                        asm.ldr(.d0, base: .x1, offset: 0)
                        asm.fjcvtzs(.x0, .d0)
                        asm.b(.ne, deopt)
                        storeGPR(.x0, to: dst, width: .w32)
                    }

                case .unboxFloat64(let a, let deoptID):
                    let dst = inst.result!
                    let deopt = deoptLabel(for: deoptID)
                    switch a.type {
                    case .float64:
                        let dA = loadFPR(a, scratch: .d0)
                        storeFPR(dA, to: dst)
                    case .int32:
                        let rA = loadGPR(a, scratch: .x0, width: .w32)
                        let dD = preferredFPR(for: dst, scratch: .d0)
                        asm.scvtf(dD, rA, width: .w32)
                        storeFPR(dD, to: dst)
                    default:
                        emitTaggedSlotAddress(into: .x1, value: a)
                        asm.ldrb(.x2, base: .x1, offset: jitOffsets.valueWords.tag)
                        asm.cmp(.x2, imm12: UInt32(JSValueWords.numberTag), width: .w32)
                        asm.b(.ne, deopt)
                        let dD = preferredFPR(for: dst, scratch: .d0)
                        asm.ldr(dD, base: .x1, offset: 0)
                        storeFPR(dD, to: dst)
                    }

                case .unboxBool(let a, let deoptID):
                    let dst = inst.result!
                    let deopt = deoptLabel(for: deoptID)
                    if a.type == .bool {
                        let rA = loadGPR(a, scratch: .x0, width: .w32)
                        storeGPR(rA, to: dst, width: .w32)
                    } else {
                        emitTaggedSlotAddress(into: .x1, value: a)
                        asm.ldrb(.x2, base: .x1, offset: jitOffsets.valueWords.tag)
                        asm.cmp(.x2, imm12: UInt32(JSValueWords.booleanTag), width: .w32)
                        asm.b(.ne, deopt)
                        asm.ldrb(.x0, base: .x1, offset: 0)
                        storeGPR(.x0, to: dst, width: .w32)
                    }

                case .unboxRawBitsI32(let a, let deoptID):
                    let dst = inst.result!
                    let deopt = deoptLabel(for: deoptID)
                    emitTaggedSlotAddress(into: .x1, value: a)
                    asm.ldrb(.x2, base: .x1, offset: jitOffsets.valueWords.tag)
                    asm.cmp(.x2, imm12: UInt32(JSValueWords.numberTag), width: .w32)
                    asm.b(.ne, deopt)
                    asm.ldr(.x0, base: .x1, offset: 0)
                    asm.lsr(.x2, .x0, shift: 31, width: .x64)
                    asm.cbnz(.x2, deopt)
                    storeGPR(.x0, to: dst, width: .w32)

                case .i32ToF64(let a):
                    let dst = inst.result!
                    let rA = loadGPR(a, scratch: .x0, width: .w32)
                    let dD = preferredFPR(for: dst, scratch: .d0)
                    asm.scvtf(dD, rA, width: .w32)
                    storeFPR(dD, to: dst)

                case .f64ToI32(let a, let deoptID):
                    let dst = inst.result!
                    let dA = loadFPR(a, scratch: .d0)
                    asm.fjcvtzs(.x0, dA)
                    asm.b(.ne, deoptLabel(for: deoptID))
                    storeGPR(.x0, to: dst, width: .w32)

                case .f64ToI32Trunc(let a):
                    let dst = inst.result!
                    let dA = loadFPR(a, scratch: .d0)
                    let rD = preferredGPR(for: dst, scratch: .x0)
                    asm.fjcvtzs(rD, dA)
                    storeGPR(rD, to: dst, width: .w32)

                // MARK: Generic Tagged Ops
                case .genericAdd(let a, let b, let deoptID):
                    emitGenericBinary(
                        .add,
                        a,
                        b,
                        dst: inst.result!,
                        word: inst.bytecodeWord,
                        deoptID: deoptID
                    )
                case .genericSub(let a, let b, let deoptID):
                    emitGenericBinary(
                        .sub,
                        a,
                        b,
                        dst: inst.result!,
                        word: inst.bytecodeWord,
                        deoptID: deoptID
                    )
                case .genericMul(let a, let b, let deoptID):
                    emitGenericBinary(
                        .mul,
                        a,
                        b,
                        dst: inst.result!,
                        word: inst.bytecodeWord,
                        deoptID: deoptID
                    )
                case .genericDiv(let a, let b, let deoptID):
                    emitGenericBinary(
                        .div,
                        a,
                        b,
                        dst: inst.result!,
                        word: inst.bytecodeWord,
                        deoptID: deoptID
                    )
                case .genericRem(let a, let b, let deoptID):
                    emitGenericBinary(
                        .rem,
                        a,
                        b,
                        dst: inst.result!,
                        word: inst.bytecodeWord,
                        deoptID: deoptID
                    )
                case .genericPow(let a, let b, let deoptID):
                    emitGenericBinary(
                        .pow,
                        a,
                        b,
                        dst: inst.result!,
                        word: inst.bytecodeWord,
                        deoptID: deoptID
                    )
                case .genericBitOp(let bitOp, let a, let b, let deoptID):
                    let binOp: JSJITTier2BinaryOp =
                        switch bitOp {
                        case .and: .bitAnd
                        case .or: .bitOr
                        case .xor: .bitXor
                        case .shl: .shl
                        case .shr: .shr
                        case .ushr: .ushr
                        }
                    emitGenericBinary(
                        binOp,
                        a,
                        b,
                        dst: inst.result!,
                        word: inst.bytecodeWord,
                        deoptID: deoptID
                    )

                case .genericNeg(let a, let deoptID):
                    emitGenericUnary(.neg, a, dst: inst.result!, word: inst.bytecodeWord, deoptID: deoptID)
                case .genericBitNot(let a, let deoptID):
                    emitGenericUnary(.bitNot, a, dst: inst.result!, word: inst.bytecodeWord, deoptID: deoptID)
                case .toNumber(let a, let deoptID):
                    emitGenericUnary(
                        .toNumber,
                        a,
                        dst: inst.result!,
                        word: inst.bytecodeWord,
                        deoptID: deoptID
                    )

                case .genericCmp(let cmpOp, let a, let b, let deoptID):
                    emitGenericCmp(cmpOp, a, b, dst: inst.result!, word: inst.bytecodeWord, deoptID: deoptID)

                case .strictEq(let a, let b):
                    emitStrictEq(a, b, dst: inst.result!, negate: false)
                case .strictNe(let a, let b):
                    emitStrictEq(a, b, dst: inst.result!, negate: true)

                case .isNullish(let a):
                    let dst = inst.result!
                    let rD = preferredGPR(for: dst, scratch: .x0)
                    if a.type.isTaggedCompatible {
                        emitTaggedSlotAddress(into: .x1, value: a)
                        asm.ldrb(.x2, base: .x1, offset: jitOffsets.valueWords.tag)
                        asm.cmp(.x2, imm12: UInt32(JSValueWords.undefinedTag), width: .w32)
                        asm.cset(rD, .eq, width: .w32)
                    } else {
                        asm.movz(rD, 0, width: .w32)
                    }
                    storeGPR(rD, to: dst, width: .w32)

                case .isUndefined(let a):
                    let dst = inst.result!
                    let rD = preferredGPR(for: dst, scratch: .x0)
                    if a.type.isTaggedCompatible {
                        let notUndef = asm.makeLabel()
                        let done = asm.makeLabel()
                        emitTaggedSlotAddress(into: .x1, value: a)
                        asm.ldrb(.x2, base: .x1, offset: jitOffsets.valueWords.tag)
                        asm.cmp(.x2, imm12: UInt32(JSValueWords.undefinedTag), width: .w32)
                        asm.b(.ne, notUndef)
                        asm.ldr(.x2, base: .x1, offset: 0)
                        asm.cmp(.x2, imm12: 0)
                        asm.cset(rD, .eq, width: .w32)
                        asm.b(done)
                        asm.bind(notUndef)
                        asm.movz(rD, 0, width: .w32)
                        asm.bind(done)
                    } else {
                        asm.movz(rD, 0, width: .w32)
                    }
                    storeGPR(rD, to: dst, width: .w32)

                case .toBool(let a):
                    emitToBool(a, dst: inst.result!)

                case .logicalNot(let a):
                    let dst = inst.result!
                    let rA = loadGPR(a, scratch: .x1, width: .w32)
                    let rD = preferredGPR(for: dst, scratch: .x0)
                    asm.cmp(rA, imm12: 0, width: .w32)
                    asm.cset(rD, .eq, width: .w32)
                    storeGPR(rD, to: dst, width: .w32)
                default:
                    return false
                }
                return true
            }

            @inline(never)
            private mutating func emitObjectAndPropertyInstruction(_ inst: IRInstruction) -> Bool {
                switch inst.op {
                // MARK: Property, Array & String Ops
                case .loadOwnSlot(let object, let slot):
                    let dst = inst.result!
                    emitLoadObjectPtr(into: .x1, value: object)
                    asm.ldr(.x1, base: .x1, offset: jitOffsets.object.slots)
                    let slotByteOff = slot * MemoryLayout<JSValue>.stride
                    if slotByteOff > 0 {
                        if slotByteOff <= 4095 {
                            asm.add(.x1, .x1, imm12: UInt32(slotByteOff))
                        } else {
                            asm.movImmediate(.x2, Int64(slotByteOff))
                            asm.add(.x1, .x1, .x2)
                        }
                    }
                    emitTaggedSlotAddress(into: .x0, value: dst)
                    emitTaggedCopy(dstAddr: .x0, srcAddr: .x1)

                case .loadOwnSlotBorrowed(let object, let slot, let deoptID):
                    let dst = inst.result!
                    emitLoadObjectPtr(into: .x1, value: object)
                    asm.ldr(.x1, base: .x1, offset: jitOffsets.object.slots)
                    let slotByteOff = slot * MemoryLayout<JSValue>.stride
                    if slotByteOff > 0 {
                        if slotByteOff <= 4095 {
                            asm.add(.x1, .x1, imm12: UInt32(slotByteOff))
                        } else {
                            asm.movImmediate(.x2, Int64(slotByteOff))
                            asm.add(.x1, .x1, .x2)
                        }
                    }
                    asm.ldrb(.x2, base: .x1, offset: jitOffsets.valueWords.tag)
                    asm.cmp(.x2, imm12: UInt32(JSValueWords.objectTag), width: .w32)
                    asm.b(.ne, deoptLabel(for: deoptID))
                    let rD = preferredGPR(for: dst, scratch: .x0)
                    asm.ldr(rD, base: .x1, offset: 0)
                    storeGPR(rD, to: dst, width: .x64)

                case .loadProtoSlot(let object, let depth, let slot):
                    let dst = inst.result!
                    emitLoadObjectPtr(into: .x1, value: object)
                    for _ in 0..<Int(depth) {
                        asm.ldr(.x1, base: .x1, offset: jitOffsets.object.prototypeRef)
                    }
                    asm.ldr(.x1, base: .x1, offset: jitOffsets.object.slots)
                    let slotByteOff = slot * MemoryLayout<JSValue>.stride
                    if slotByteOff > 0 {
                        if slotByteOff <= 4095 {
                            asm.add(.x1, .x1, imm12: UInt32(slotByteOff))
                        } else {
                            asm.movImmediate(.x2, Int64(slotByteOff))
                            asm.add(.x1, .x1, .x2)
                        }
                    }
                    emitTaggedSlotAddress(into: .x0, value: dst)
                    emitTaggedCopy(dstAddr: .x0, srcAddr: .x1)

                case .loadProtoSlotBorrowed(let object, let depth, let slot, let deoptID):
                    let dst = inst.result!
                    emitLoadObjectPtr(into: .x1, value: object)
                    for _ in 0..<Int(depth) {
                        asm.ldr(.x1, base: .x1, offset: jitOffsets.object.prototypeRef)
                    }
                    asm.ldr(.x1, base: .x1, offset: jitOffsets.object.slots)
                    let slotByteOff = slot * MemoryLayout<JSValue>.stride
                    if slotByteOff > 0 {
                        if slotByteOff <= 4095 {
                            asm.add(.x1, .x1, imm12: UInt32(slotByteOff))
                        } else {
                            asm.movImmediate(.x2, Int64(slotByteOff))
                            asm.add(.x1, .x1, .x2)
                        }
                    }
                    asm.ldrb(.x2, base: .x1, offset: jitOffsets.valueWords.tag)
                    asm.cmp(.x2, imm12: UInt32(JSValueWords.objectTag), width: .w32)
                    asm.b(.ne, deoptLabel(for: deoptID))
                    let rD = preferredGPR(for: dst, scratch: .x0)
                    asm.ldr(rD, base: .x1, offset: 0)
                    storeGPR(rD, to: dst, width: .x64)

                case .loadPolySlot(let object, let entries, let deoptID):
                    let dst = inst.result!
                    let deopt = deoptLabel(for: deoptID)
                    let slotReady = asm.makeLabel()
                    let absentLabel = asm.makeLabel()
                    let done = asm.makeLabel()
                    let hasAbsent = entries.contains { $0.kind == .absent }
                    emitPolySlotAddress(
                        object: object,
                        entries: entries,
                        deopt: deopt,
                        slotReady: slotReady,
                        absentLabel: hasAbsent ? absentLabel : nil
                    )
                    asm.bind(slotReady)
                    emitTaggedSlotAddress(into: .x0, value: dst)
                    emitTaggedCopy(dstAddr: .x0, srcAddr: .x1)
                    if hasAbsent {
                        asm.b(done)
                        asm.bind(absentLabel)
                        emitTaggedSlotAddress(into: .x5, value: dst)
                        asm.movz(.x0, 0)
                        asm.movz(.x1, 0x00C0, shift: 48)
                        emitStorePlainJSValue(low: .x0, high: .x1, dstAddr: .x5)
                        asm.bind(done)
                    }

                case .checkShape(let object, let shapeID, let protoShapeID):
                    let dst = inst.result!
                    let rD = preferredGPR(for: dst, scratch: .x0)
                    let mismatch = asm.makeLabel()
                    let done = asm.makeLabel()
                    emitLoadObjectPtr(into: .x1, value: object)
                    asm.ldr(.x2, base: .x1, offset: jitOffsets.object.shapeID, width: .w32)
                    asm.movImmediate(.x3, UInt64(shapeID))
                    asm.cmp(.x2, .x3, width: .w32)
                    if let protoShapeID {
                        asm.b(.ne, mismatch)
                        asm.ldr(.x1, base: .x1, offset: jitOffsets.object.prototypeRef)
                        asm.cbz(.x1, mismatch)
                        asm.ldr(.x2, base: .x1, offset: jitOffsets.object.shapeID, width: .w32)
                        asm.movImmediate(.x3, UInt64(protoShapeID))
                        asm.cmp(.x2, .x3, width: .w32)
                        asm.cset(rD, .eq, width: .w32)
                        asm.b(done)
                        asm.bind(mismatch)
                        asm.movz(rD, 0, width: .w32)
                        asm.bind(done)
                    } else {
                        asm.cset(rD, .eq, width: .w32)
                    }
                    storeGPR(rD, to: dst, width: .w32)

                case .loadSuperBase(let function, let deoptID):
                    let dst = inst.result!
                    let deopt = deoptLabel(for: deoptID)
                    emitLoadObjectPtr(into: .x0, value: function, checkTagTo: deopt)
                    emitTaggedSlotAddress(into: .x1, value: dst)
                    emitSaveCallerGPRs()
                    asm.ldr(.x9, base: Self.rRuntime, offset: loadSuperBaseOffset)
                    asm.blr(.x9)
                    emitRestoreCallerGPRs()
                    asm.cbz(.x0, deopt, width: .w32)

                case .loadGlobalObject(let varCode, let varOffset, let globalSlot, let deoptID):
                    let dst = inst.result!
                    let miss = deoptLabel(for: deoptID)
                    let env = jitOffsets.environmentCache
                    let scope = jitOffsets.scope
                    let state = jitOffsets.executionState
                    let obj = jitOffsets.object
                    let cachePtr = UnsafeRawPointer(varCode.variables.start) + varOffset
                    let globalOnly = varCode !== fn.rootCode
                    asm.movImmediate(.x0, cachePtr)
                    asm.ldrb(.x1, base: .x0, offset: env.isGlobal)
                    asm.cbz(.x1, miss, width: .w32)
                    asm.ldr(.x1, base: .x0, offset: env.generalLayout)
                    asm.cbz(.x1, miss)
                    asm.ldr(.x2, base: .x0, offset: env.generalEpoch)
                    asm.ldr(.x3, base: Self.rState, offset: state.bindingEpoch)
                    asm.cmp(.x2, .x3)
                    asm.b(.ne, miss)
                    if !globalOnly {
                        asm.ldr(.x2, base: Self.rFrame, offset: jitOffsets.frame.scope)
                        asm.ldr(.x3, base: .x2, offset: scope.layoutID)
                        asm.cmp(.x1, .x3)
                        asm.b(.ne, miss)
                    }
                    asm.ldr(.x2, base: Self.rState, offset: state.globalObject)
                    asm.ldr(.x3, base: .x2, offset: obj.shapeID, width: .w32)
                    asm.ldr(.x5, base: .x0, offset: env.globalWritePlaceShape, width: .w32)
                    asm.cmp(.x3, .x5, width: .w32)
                    asm.b(.ne, miss)
                    asm.ldr(.x5, base: .x0, offset: env.globalWritePlaceSlot, width: .w32)
                    if globalSlot <= 4095 {
                        asm.cmp(.x5, imm12: UInt32(globalSlot), width: .w32)
                    } else {
                        asm.movImmediate(.x3, Int64(globalSlot))
                        asm.cmp(.x5, .x3, width: .w32)
                    }
                    asm.b(.ne, miss)
                    storeGPR(.x2, to: dst, width: .x64)

                case .loadBoundTarget(let callee):
                    let dst = inst.result!
                    emitLoadObjectPtr(into: .x0, value: callee)
                    emitTaggedSlotAddress(into: .x1, value: dst)
                    emitSaveCallerGPRs()
                    asm.ldr(.x9, base: Self.rRuntime, offset: loadBoundTargetOffset)
                    asm.blr(.x9)
                    emitRestoreCallerGPRs()

                case .loadBoundThis(let callee):
                    let dst = inst.result!
                    emitLoadObjectPtr(into: .x0, value: callee)
                    emitTaggedSlotAddress(into: .x1, value: dst)
                    emitSaveCallerGPRs()
                    asm.ldr(.x9, base: Self.rRuntime, offset: loadBoundThisOffset)
                    asm.blr(.x9)
                    emitRestoreCallerGPRs()

                case .loadBoundArg(let callee, let index):
                    let dst = inst.result!
                    emitLoadObjectPtr(into: .x0, value: callee)
                    asm.movImmediate(.x1, Int64(index))
                    emitTaggedSlotAddress(into: .x2, value: dst)
                    emitSaveCallerGPRs()
                    asm.ldr(.x9, base: Self.rRuntime, offset: loadBoundArgOffset)
                    asm.blr(.x9)
                    emitRestoreCallerGPRs()

                case .loadTemplateObject(let code, let siteIndex):
                    let dst = inst.result!
                    let sitePtr = UnsafeRawPointer(code.templates[Int32(siteIndex)])
                    emitTaggedSlotAddress(into: .x2, value: dst)
                    emitSaveCallerGPRs()
                    asm.mov(.x0, Self.rState)
                    asm.movImmediate(.x1, sitePtr)
                    asm.ldr(.x9, base: Self.rRuntime, offset: loadTemplateObjectOffset)
                    asm.blr(.x9)
                    emitRestoreCallerGPRs()

                case .loadTemplateRaw(let code, let siteIndex):
                    let dst = inst.result!
                    let sitePtr = UnsafeRawPointer(code.templates[Int32(siteIndex)])
                    emitTaggedSlotAddress(into: .x2, value: dst)
                    emitSaveCallerGPRs()
                    asm.mov(.x0, Self.rState)
                    asm.movImmediate(.x1, sitePtr)
                    asm.ldr(.x9, base: Self.rRuntime, offset: loadTemplateRawOffset)
                    asm.blr(.x9)
                    emitRestoreCallerGPRs()

                case .allocObject(let code, let planIndex, let values, _):
                    let dst = inst.result!
                    if let planIndex {
                        let planPtr = UnsafeMutableRawPointer(code.plans[Int32(planIndex)])
                        let count = values.count
                        let bufBytes = max(16, (count * MemoryLayout<JSValue>.stride + 15) & ~15)
                        emitSaveCallerGPRs()
                        emitSubSP(bufBytes)
                        // Write unretained raw 16-byte `JSValue` words directly into the temp buffer
                        // (zero `undefined` pre-init, zero per-slot `copyValueSlow` C calls);
                        // `tier2AllocObjectFromPlan` copies reference-free values directly and retains
                        // heap values once into the newly allocated `slots` buffer.
                        for (k, val) in values.enumerated() {
                            emitStoreRawValueShifted(val, spDelta: bufBytes, toSPBaseOffset: k * 16)
                        }
                        guard case .taggedSpill(let dstSpillOff) = alloc.location(of: dst) else {
                            preconditionFailure("allocObject dst must be taggedSpill")
                        }
                        asm.mov(.x0, Self.rState)
                        asm.movImmediate(.x1, planPtr)
                        asm.mov(.x2, .sp)
                        asm.movImmediate(.x3, Int64(count))
                        emitSPAddress(
                            into: .x4,
                            spOffset: bufBytes + alloc.spOffset(forSpillOffset: dstSpillOff)
                        )
                        asm.ldr(.x9, base: Self.rRuntime, offset: allocObjectFromPlanOffset)
                        asm.blr(.x9)
                        emitAddSP(bufBytes)
                        emitRestoreCallerGPRs()
                    } else {
                        emitTaggedSlotAddress(into: .x1, value: dst)
                        emitSaveCallerGPRs()
                        asm.mov(.x0, Self.rState)
                        asm.ldr(.x9, base: Self.rRuntime, offset: allocEmptyObjectOffset)
                        asm.blr(.x9)
                        emitRestoreCallerGPRs()
                    }

                case .loadCtorPrototype(let ctor, let deoptID):
                    let dst = inst.result!
                    emitSaveCallerGPRs()
                    emitTaggedSlotAddress(into: .x0, value: ctor)
                    emitTaggedSlotAddress(into: .x1, value: dst)
                    asm.ldr(.x9, base: Self.rRuntime, offset: loadCtorPrototypeOffset)
                    asm.blr(.x9)
                    emitRestoreCallerGPRs()
                    asm.cbz(.x0, deoptLabel(for: deoptID), width: .w32)

                case .allocConstructed(let ctor, let proto, _, _):
                    let dst = inst.result!
                    emitSaveCallerGPRs()
                    asm.mov(.x0, Self.rState)
                    emitTaggedSlotAddress(into: .x1, value: ctor)
                    emitTaggedSlotAddress(into: .x2, value: proto)
                    emitTaggedSlotAddress(into: .x3, value: dst)
                    asm.ldr(.x9, base: Self.rRuntime, offset: allocConstructedOffset)
                    asm.blr(.x9)
                    emitRestoreCallerGPRs()

                case .selectConstructResult(let instance, let returned):
                    let dst = inst.result!
                    let useInst = asm.makeLabel()
                    let done = asm.makeLabel()
                    emitTaggedSlotAddress(into: .x0, value: dst)
                    emitTaggedSlotAddress(into: .x1, value: returned)
                    asm.ldrb(.x2, base: .x1, offset: jitOffsets.valueWords.tag)
                    asm.cmp(.x2, imm12: UInt32(JSValueWords.objectTag), width: .w32)
                    asm.b(.ne, useInst)
                    emitTaggedCopy(dstAddr: .x0, srcAddr: .x1)
                    asm.b(done)
                    asm.bind(useInst)
                    emitTaggedSlotAddress(into: .x0, value: dst)
                    emitTaggedSlotAddress(into: .x1, value: instance)
                    emitTaggedCopy(dstAddr: .x0, srcAddr: .x1)
                    asm.bind(done)

                case .instanceOf(let lhs, let rhs, let deoptID):
                    let dst = inst.result!
                    let deopt = deoptLabel(for: deoptID)
                    emitSaveCallerGPRs()
                    asm.mov(.x0, Self.rState)
                    emitTaggedSlotAddress(into: .x1, value: lhs)
                    emitTaggedSlotAddress(into: .x2, value: rhs)
                    asm.ldr(.x9, base: Self.rRuntime, offset: instanceOfOffset)
                    asm.blr(.x9)
                    emitRestoreCallerGPRs()
                    asm.tbnz(.x0, bit: 7, deopt)
                    storeGPR(.x0, to: dst, width: .w32)

                case .protoInstanceOf(let proto, let rhs, let deoptID):
                    let dst = inst.result!
                    let deopt = deoptLabel(for: deoptID)
                    emitSaveCallerGPRs()
                    asm.mov(.x0, Self.rState)
                    emitTaggedSlotAddress(into: .x1, value: proto)
                    emitTaggedSlotAddress(into: .x2, value: rhs)
                    asm.ldr(.x9, base: Self.rRuntime, offset: protoInstanceOfOffset)
                    asm.blr(.x9)
                    emitRestoreCallerGPRs()
                    asm.tbnz(.x0, bit: 7, deopt)
                    storeGPR(.x0, to: dst, width: .w32)

                case .addOwnSlot(
                    let obj,
                    let val,
                    let beforeShapeID,
                    let afterShapeID,
                    _,
                    _,
                    _,
                    _,
                    _,
                    _,
                    _,
                    _,
                    let source,
                    let deoptID
                ):
                    let deopt = deoptLabel(for: deoptID)
                    switch source {
                    case .writeCache(let cacheCode, let cacheIndex, let nameIndex):
                        let cachePtr = UnsafeMutableRawPointer(cacheCode.writeCaches.start + cacheIndex)
                        let namePtr = UnsafeRawPointer(cacheCode.names.start + Int(nameIndex))
                        let packedShapes = UInt64(beforeShapeID) | (UInt64(afterShapeID) << 32)
                        emitSaveCallerGPRs()
                        asm.mov(.x0, Self.rState)
                        emitTaggedSlotAddress(into: .x1, value: obj)
                        emitTaggedSlotAddress(into: .x2, value: val)
                        asm.movImmediate(.x3, cachePtr)
                        asm.movImmediate(.x4, namePtr)
                        asm.movImmediate(.x5, packedShapes)
                        asm.ldr(.x9, base: Self.rRuntime, offset: addOwnSlotFromCacheOffset)
                        asm.blr(.x9)
                        emitRestoreCallerGPRs()
                        asm.cbz(.x0, deopt, width: .w32)
                    case .classField(let ctorVal, let isSuper, let fieldIndex):
                        let packed = ((isSuper ? UInt64(1) : UInt64(0)) << 32) | UInt64(UInt32(fieldIndex))
                        emitSaveCallerGPRs()
                        asm.mov(.x0, Self.rState)
                        emitTaggedSlotAddress(into: .x1, value: obj)
                        emitTaggedSlotAddress(into: .x2, value: ctorVal)
                        asm.movImmediate(.x3, packed)
                        asm.ldr(.x9, base: Self.rRuntime, offset: initClassFieldOffset)
                        asm.blr(.x9)
                        emitRestoreCallerGPRs()
                        asm.cbz(.x0, deopt, width: .w32)
                    }

                case .constructSpeculative, .callSpreadDirect:
                    preconditionFailure(
                        "constructSpeculative/callSpreadDirect must be expanded or lowered before codegen"
                    )

                case .appendSubInt32(let base, let val, let code, let constantIndex):
                    let dst = inst.result!
                    let suffixPtr = UnsafeRawPointer(code.constants + constantIndex)
                    let rVal = loadGPR(val, scratch: .x1, width: .w32)
                    if rVal != .x1 { asm.mov(.x1, rVal, width: .w32) }
                    emitTaggedSlotAddress(into: .x0, value: base)
                    asm.movImmediate(.x2, suffixPtr)
                    emitTaggedSlotAddress(into: .x3, value: dst)
                    emitSaveCallerGPRs()
                    asm.ldr(.x9, base: Self.rRuntime, offset: appendSubInt32Offset)
                    asm.blr(.x9)
                    emitRestoreCallerGPRs()

                case .appendSubstitution(let base, let val, _, let constantIndex, _):
                    let dst = inst.result!
                    let packed = (UInt64(UInt32(inst.bytecodeWord)) << 32) | UInt64(UInt32(constantIndex))
                    emitFlushSteps()
                    emitSaveCallerGPRs()
                    emitTaggedSlotAddress(into: .x3, value: base)
                    emitTaggedSlotAddress(into: .x4, value: val)
                    emitTaggedSlotAddress(into: .x5, value: dst)
                    asm.mov(.x0, Self.rState)
                    asm.mov(.x1, Self.rFrame)
                    asm.movImmediate(.x2, packed)
                    asm.mov(.x6, Self.rOutFrame)
                    asm.mov(.x7, Self.rOutPC)
                    asm.ldr(.x9, base: Self.rRuntime, offset: appendSubstitutionOffset)
                    asm.blr(.x9)
                    let ok = asm.makeLabel()
                    asm.cbnz(.x0, ok, width: .w32)
                    asm.ldr(.x9, base: Self.rOutFrame, offset: 0)
                    asm.cbz(.x9, epilogueFalse)
                    asm.b(epilogueTrue)
                    asm.bind(ok)
                    emitRestoreCallerGPRs()
                    emitReloadSteps()

                case .storeOwnSlot(let object, let slot, let value, _):
                    emitStoreOwnSlot(object: object, slot: slot, value: value)
                default:
                    return false
                }
                return true
            }

            @inline(never)
            private mutating func emitArrayStringAndEnvInstruction(_ inst: IRInstruction) -> Bool {
                switch inst.op {
                case .loadArrayLength(let array):
                    let dst = inst.result!
                    if typedArrayValueIDs.contains(array.id) {
                        emitLoadObjectPtr(into: .x0, value: array)
                        emitSaveCallerGPRs()
                        asm.ldr(.x9, base: Self.rRuntime, offset: typedArrayLengthOffset)
                        asm.blr(.x9)
                        emitRestoreCallerGPRs()
                        storeGPR(.x0, to: dst, width: .w32)
                    } else {
                        emitLoadObjectPtr(into: .x1, value: array)
                        let rD = preferredGPR(for: dst, scratch: .x0)
                        asm.ldr(
                            rD,
                            base: .x1,
                            offset: jitOffsets.object.elements + jitOffsets.denseElements.storedLength,
                            width: .w32
                        )
                        storeGPR(rD, to: dst, width: .w32)
                    }

                case .loadArrayStorage(let array):
                    let dst = inst.result!
                    if typedArrayValueIDs.contains(array.id) {
                        emitLoadObjectPtr(into: .x0, value: array)
                        emitSaveCallerGPRs()
                        asm.ldr(.x9, base: Self.rRuntime, offset: typedArrayStorageOffset)
                        asm.blr(.x9)
                        emitRestoreCallerGPRs()
                        storeGPR(.x0, to: dst, width: .x64)
                    } else {
                        let done = asm.makeLabel()
                        emitLoadObjectPtr(into: .x1, value: array)
                        asm.ldr(
                            .x0,
                            base: .x1,
                            offset: jitOffsets.object.elements + jitOffsets.denseElements.storage
                        )
                        asm.cbz(.x0, done)
                        asm.ldr(.x2, base: .x0, offset: jitOffsets.denseElements.headerVacant, width: .w32)
                        asm.add(.x2, .x2, imm12: 1)
                        asm.add(.x0, .x0, .x2, shift: .lsl, amount: 4)
                        asm.bind(done)
                        storeGPR(.x0, to: dst, width: .x64)
                    }

                case .loadDenseElem(let storage, let index, _):
                    let dst = inst.result!
                    let rStor = loadGPR(storage, scratch: .x1, width: .x64)
                    let rIdx = loadGPR(index, scratch: .x2, width: .w32)
                    asm.sxtw(.x3, rIdx)
                    asm.add(.x1, rStor, .x3, shift: .lsl, amount: 4)
                    emitTaggedSlotAddress(into: .x0, value: dst)
                    emitTaggedCopy(dstAddr: .x0, srcAddr: .x1)

                case .loadDenseElemBorrowed(let storage, let index, let deoptID):
                    let dst = inst.result!
                    let rStor = loadGPR(storage, scratch: .x1, width: .x64)
                    let rIdx = loadGPR(index, scratch: .x2, width: .w32)
                    asm.sxtw(.x3, rIdx)
                    asm.add(.x1, rStor, .x3, shift: .lsl, amount: 4)
                    asm.ldrb(.x2, base: .x1, offset: jitOffsets.valueWords.tag)
                    asm.cmp(.x2, imm12: UInt32(JSValueWords.objectTag), width: .w32)
                    asm.b(.ne, deoptLabel(for: deoptID))
                    let rD = preferredGPR(for: dst, scratch: .x0)
                    asm.ldr(rD, base: .x1, offset: 0)
                    storeGPR(rD, to: dst, width: .x64)

                case .appendSpreadDense(let dstArr, let srcArr, let deoptID):
                    let deopt = deoptLabel(for: deoptID)
                    emitSaveCallerGPRs()
                    asm.mov(.x0, Self.rState)
                    emitTaggedSlotAddress(into: .x1, value: dstArr)
                    emitTaggedSlotAddress(into: .x2, value: srcArr)
                    asm.ldr(.x9, base: Self.rRuntime, offset: appendSpreadDenseOffset)
                    asm.blr(.x9)
                    emitRestoreCallerGPRs()
                    asm.cbz(.x0, deopt, width: .w32)

                case .selectTupleI32(let index, let elems):
                    let dst = inst.result!
                    precondition(!elems.isEmpty)
                    let rIdx = loadGPR(index, scratch: .x2, width: .w32)
                    let rFirst = loadGPR(elems[0], scratch: .x0, width: .w32)
                    if rFirst != .x0 { asm.mov(.x0, rFirst, width: .w32) }
                    for k in 1..<elems.count {
                        let rK = loadGPR(elems[k], scratch: .x1, width: .w32)
                        asm.cmp(rIdx, imm12: UInt32(k), width: .w32)
                        asm.csel(.x0, rK, .x0, .eq, width: .w32)
                    }
                    storeGPR(.x0, to: dst, width: .w32)

                case .selectTupleElem(let index, let elems):
                    let dst = inst.result!
                    precondition(!elems.isEmpty)
                    let rIdx = loadGPR(index, scratch: .x2, width: .w32)
                    let done = asm.makeLabel()
                    for (k, elem) in elems.enumerated() {
                        let next = (k + 1 < elems.count) ? asm.makeLabel() : nil
                        if let next {
                            asm.cmp(rIdx, imm12: UInt32(k), width: .w32)
                            asm.b(.ne, next)
                        }
                        emitTaggedSlotAddress(into: .x0, value: dst)
                        emitTaggedSlotAddress(into: .x1, value: elem)
                        emitTaggedCopy(dstAddr: .x0, srcAddr: .x1)
                        if let next {
                            asm.b(done)
                            asm.bind(next)
                        }
                    }
                    asm.bind(done)

                case .loadSpreadConcatElem(let storage, let srcLen, let extra, let index, _):
                    let dst = inst.result!
                    let rIdx = loadGPR(index, scratch: .x2, width: .w32)
                    let rLen = loadGPR(srcLen, scratch: .x3, width: .w32)
                    let useExtra = asm.makeLabel()
                    let done = asm.makeLabel()
                    asm.cmp(rIdx, rLen, width: .w32)
                    asm.b(.eq, useExtra)
                    let rStor = loadGPR(storage, scratch: .x1, width: .x64)
                    asm.sxtw(.x4, rIdx)
                    asm.add(.x1, rStor, .x4, shift: .lsl, amount: 4)
                    emitTaggedSlotAddress(into: .x0, value: dst)
                    emitTaggedCopy(dstAddr: .x0, srcAddr: .x1)
                    asm.b(done)
                    asm.bind(useExtra)
                    emitTaggedSlotAddress(into: .x0, value: dst)
                    emitTaggedSlotAddress(into: .x1, value: extra)
                    emitTaggedCopy(dstAddr: .x0, srcAddr: .x1)
                    asm.bind(done)

                case .storeDenseElem(let storage, let index, let value):
                    emitStoreDenseElem(storage: storage, index: index, value: value)

                case .loadTypedElem(let storage, let index, let kind):
                    emitLoadTypedElem(storage: storage, index: index, kind: kind, dst: inst.result!)

                case .storeTypedElem(let storage, let index, let value, let kind):
                    emitStoreTypedElem(storage: storage, index: index, value: value, kind: kind)

                case .arrayPush1(let array, let value, let deoptID):
                    let dst = inst.result!
                    emitSaveCallerGPRs()
                    emitTaggedSlotAddress(into: .x1, value: array)
                    asm.ldr(.x1, base: .x1, offset: 0)
                    emitTaggedSlotAddress(into: .x2, value: value)
                    asm.mov(.x0, Self.rState)
                    asm.ldr(.x9, base: Self.rRuntime, offset: arrayPush1Offset)
                    asm.blr(.x9)
                    emitRestoreCallerGPRs()
                    asm.cmp(.x0, imm12: 0)
                    asm.b(.lt, deoptLabel(for: deoptID))
                    storeGPR(.x0, to: dst, width: .w32)

                case .arrayPop(let array, let deoptID):
                    let dst = inst.result!
                    emitSaveCallerGPRs()
                    emitTaggedSlotAddress(into: .x1, value: array)
                    asm.ldr(.x1, base: .x1, offset: 0)
                    emitTaggedSlotAddress(into: .x2, value: dst)
                    asm.mov(.x0, Self.rState)
                    asm.ldr(.x9, base: Self.rRuntime, offset: arrayPopOffset)
                    asm.blr(.x9)
                    emitRestoreCallerGPRs()
                    asm.cbz(.x0, deoptLabel(for: deoptID), width: .w32)

                case .stringLength(let str):
                    let dst = inst.result!
                    emitTaggedSlotAddress(into: .x0, value: str)
                    emitSaveCallerGPRs()
                    asm.ldr(.x9, base: Self.rRuntime, offset: stringLengthOffset)
                    asm.blr(.x9)
                    emitRestoreCallerGPRs()
                    storeGPR(.x0, to: dst, width: .w32)

                case .int32DecimalLength(let val):
                    let dst = inst.result!
                    let rV = loadGPR(val, scratch: .x1, width: .w32)
                    let rD = preferredGPR(for: dst, scratch: .x0)
                    // Exact base-10 string length of signed 32-bit `val` (1...11).
                    // Put unsigned magnitude in x2 (64-bit so Int32.min -> 2147483648 without overflow)
                    // and sign flag (0 or 1) in x3.
                    let nonNeg = asm.makeLabel()
                    let lenDone = asm.makeLabel()
                    asm.sxtw(.x2, rV)
                    asm.movz(.x3, 0, width: .w32)
                    asm.cmp(.x2, imm12: 0)
                    asm.b(.ge, nonNeg)
                    asm.neg(.x2, .x2)
                    asm.movz(.x3, 1, width: .w32)
                    asm.bind(nonNeg)
                    // Fast ladder for common ranges (< 10, < 100, < 1000, < 10000, ...).
                    let thresholds: [(UInt64, UInt16)] = [
                        (10, 1), (100, 2), (1000, 3), (10_000, 4), (100_000, 5),
                        (1_000_000, 6), (10_000_000, 7), (100_000_000, 8), (1_000_000_000, 9),
                    ]
                    for (limit, digits) in thresholds {
                        let nextCheck = asm.makeLabel()
                        if limit <= 4095 {
                            asm.cmp(.x2, imm12: UInt32(limit))
                        } else {
                            asm.movImmediate(.x4, limit)
                            asm.cmp(.x2, .x4)
                        }
                        asm.b(.hs, nextCheck)
                        asm.add(rD, .x3, imm12: UInt32(digits), width: .w32)
                        asm.b(lenDone)
                        asm.bind(nextCheck)
                    }
                    asm.add(rD, .x3, imm12: 10, width: .w32)
                    asm.bind(lenDone)
                    storeGPR(rD, to: dst, width: .w32)

                case .loadStringNarrowBytes(let str):
                    let dst = inst.result!
                    emitTaggedSlotAddress(into: .x0, value: str)
                    emitSaveCallerGPRs()
                    asm.ldr(.x9, base: Self.rRuntime, offset: stringNarrowPtrOffset)
                    asm.blr(.x9)
                    emitRestoreCallerGPRs()
                    storeGPR(.x0, to: dst, width: .x64)

                case .loadCharCodeFast(let str, let narrowBytes, let index):
                    let dst = inst.result!
                    let slow = asm.makeLabel()
                    let done = asm.makeLabel()
                    let rNarrow = loadGPR(narrowBytes, scratch: .x1, width: .x64)
                    asm.cbz(rNarrow, slow)
                    let rIdx = loadGPR(index, scratch: .x2, width: .w32)
                    let rD = preferredGPR(for: dst, scratch: .x0)
                    asm.ldrb(rD, base: rNarrow, index: rIdx, extend: .sxtw)
                    storeGPR(rD, to: dst, width: .w32)
                    asm.b(done)
                    asm.bind(slow)
                    let rIdxSlow = loadGPR(index, scratch: .x1, width: .w32)
                    if rIdxSlow != .x1 { asm.mov(.x1, rIdxSlow, width: .w32) }
                    emitTaggedSlotAddress(into: .x0, value: str)
                    emitSaveCallerGPRs()
                    asm.ldr(.x9, base: Self.rRuntime, offset: loadCharCodeOffset)
                    asm.blr(.x9)
                    emitRestoreCallerGPRs()
                    storeGPR(.x0, to: dst, width: .w32)
                    asm.bind(done)

                case .charFromCode(let codeUnit):
                    let dst = inst.result!
                    let slow = asm.makeLabel()
                    let done = asm.makeLabel()
                    let rUnit = loadGPR(codeUnit, scratch: .x0, width: .w32)
                    asm.cmp(rUnit, imm12: 128, width: .w32)
                    asm.b(.hs, slow)
                    asm.uxtb(.x0, rUnit)
                    asm.movz(.x1, UInt16(JSValueWords.stringTag), shift: 48)
                    emitTaggedSlotAddress(into: .x5, value: dst)
                    emitStorePlainJSValue(low: .x0, high: .x1, dstAddr: .x5)
                    asm.b(done)
                    asm.bind(slow)
                    let rUnitSlow = loadGPR(codeUnit, scratch: .x0, width: .w32)
                    if rUnitSlow != .x0 { asm.mov(.x0, rUnitSlow, width: .w32) }
                    emitTaggedSlotAddress(into: .x1, value: dst)
                    emitSaveCallerGPRs()
                    asm.ldr(.x9, base: Self.rRuntime, offset: charFromCodeOffset)
                    asm.blr(.x9)
                    emitRestoreCallerGPRs()
                    asm.bind(done)

                case .loadCharCode(let str, let index):
                    let dst = inst.result!
                    let rIdx = loadGPR(index, scratch: .x1, width: .w32)
                    if rIdx != .x1 { asm.mov(.x1, rIdx, width: .w32) }
                    emitTaggedSlotAddress(into: .x0, value: str)
                    emitSaveCallerGPRs()
                    asm.ldr(.x9, base: Self.rRuntime, offset: loadCharCodeOffset)
                    asm.blr(.x9)
                    emitRestoreCallerGPRs()
                    storeGPR(.x0, to: dst, width: .w32)

                case .loadEnvVar(let varCode, let varOffset, let isGlobal, _, let owner, let deoptID):
                    emitInlineVariableLoad(
                        varCode: varCode,
                        varOffset: varOffset,
                        globalOnly: varCode !== fn.rootCode && isGlobal && owner == nil,
                        scopeOwner: owner,
                        dst: inst.result!,
                        miss: deoptLabel(for: deoptID)
                    )

                case .storeEnvVar(
                    let varCode,
                    let varOffset,
                    let isGlobal,
                    _,
                    let value,
                    let owner,
                    let deoptID
                ):
                    emitInlineVariableStore(
                        varCode: varCode,
                        varOffset: varOffset,
                        globalOnly: varCode !== fn.rootCode && isGlobal && owner == nil,
                        scopeOwner: owner,
                        value: value,
                        miss: deoptLabel(for: deoptID)
                    )

                case .getPrivate(let varCode, let varOffset, let object, let owner, let deoptID):
                    emitPrivateAccess(
                        kind: .get(dst: inst.result!),
                        varCode: varCode,
                        varOffset: varOffset,
                        object: object,
                        scopeOwner: owner,
                        deoptID: deoptID
                    )

                case .setPrivate(let varCode, let varOffset, let object, let value, let owner, let deoptID):
                    emitPrivateAccess(
                        kind: .set(value: value),
                        varCode: varCode,
                        varOffset: varOffset,
                        object: object,
                        scopeOwner: owner,
                        deoptID: deoptID
                    )

                case .hasPrivate(let varCode, let varOffset, let object, let owner, let deoptID):
                    emitPrivateAccess(
                        kind: .has(dst: inst.result!),
                        varCode: varCode,
                        varOffset: varOffset,
                        object: object,
                        scopeOwner: owner,
                        deoptID: deoptID
                    )

                case .loadNamedDynamic(let object, let nameCode, let nameIndex, let cacheSlot, let deoptID):
                    emitLoadNamedDynamic(
                        object: object,
                        nameCode: nameCode,
                        nameIndex: nameIndex,
                        cacheSlot: cacheSlot,
                        dst: inst.result!,
                        deoptID: deoptID
                    )

                case .storeNamedDynamic(
                    let object,
                    let nameCode,
                    let nameIndex,
                    let value,
                    let cacheSlot,
                    let deoptID
                ):
                    let namePtr = UnsafeRawPointer(nameCode.names[nameIndex])
                    emitSaveCallerGPRs()
                    asm.mov(.x0, Self.rState)
                    emitTaggedSlotAddress(into: .x1, value: object)
                    asm.movImmediate(.x2, UnsafeMutableRawPointer(cacheSlot))
                    asm.movImmediate(.x3, namePtr)
                    emitTaggedSlotAddress(into: .x4, value: value)
                    asm.ldr(.x9, base: Self.rRuntime, offset: storeNamedDynamicOffset)
                    asm.blr(.x9)
                    emitRestoreCallerGPRs()
                    asm.cbz(.x0, deoptLabel(for: deoptID), width: .w32)

                case .objectPlainKeyCount(let object, let deoptID):
                    let dst = inst.result!
                    emitSaveCallerGPRs()
                    emitTaggedSlotAddress(into: .x0, value: object)
                    asm.ldr(.x9, base: Self.rRuntime, offset: objectPlainKeyCountOffset)
                    asm.blr(.x9)
                    emitRestoreCallerGPRs()
                    asm.cmn(.x0, imm12: 1, width: .w32)
                    asm.b(.eq, deoptLabel(for: deoptID))
                    storeGPR(.x0, to: dst, width: .w32)

                case .getElemString(let object, let key, let deoptID):
                    let dst = inst.result!
                    emitSaveCallerGPRs()
                    asm.mov(.x0, Self.rState)
                    emitTaggedSlotAddress(into: .x1, value: object)
                    emitTaggedSlotAddress(into: .x2, value: key)
                    emitTaggedSlotAddress(into: .x3, value: dst)
                    asm.ldr(.x9, base: Self.rRuntime, offset: getElemStringOffset)
                    asm.blr(.x9)
                    emitRestoreCallerGPRs()
                    asm.cbz(.x0, deoptLabel(for: deoptID), width: .w32)

                case .setElemString(let object, let key, let value, let deoptID):
                    emitSaveCallerGPRs()
                    asm.mov(.x0, Self.rState)
                    emitTaggedSlotAddress(into: .x1, value: object)
                    emitTaggedSlotAddress(into: .x2, value: key)
                    emitTaggedSlotAddress(into: .x3, value: value)
                    asm.ldr(.x9, base: Self.rRuntime, offset: setElemStringOffset)
                    asm.blr(.x9)
                    emitRestoreCallerGPRs()
                    asm.cbz(.x0, deoptLabel(for: deoptID), width: .w32)

                case .spreadObject(let target, let source, let deoptID):
                    emitSaveCallerGPRs()
                    asm.mov(.x0, Self.rState)
                    emitTaggedSlotAddress(into: .x1, value: target)
                    emitTaggedSlotAddress(into: .x2, value: source)
                    asm.ldr(.x9, base: Self.rRuntime, offset: spreadObjectOffset)
                    asm.blr(.x9)
                    emitRestoreCallerGPRs()
                    asm.cbz(.x0, deoptLabel(for: deoptID), width: .w32)

                case .defineOwnData(let target, let code, let propIdx, let value, let deoptID):
                    let propPtr = UnsafeRawPointer(code.properties[Int32(propIdx)])
                    emitSaveCallerGPRs()
                    asm.mov(.x0, Self.rState)
                    emitTaggedSlotAddress(into: .x1, value: target)
                    asm.movImmediate(.x2, propPtr)
                    emitTaggedSlotAddress(into: .x3, value: value)
                    asm.ldr(.x9, base: Self.rRuntime, offset: defineOwnDataOffset)
                    asm.blr(.x9)
                    emitRestoreCallerGPRs()
                    asm.cbz(.x0, deoptLabel(for: deoptID), width: .w32)

                case .allocSpreadObject(
                    let source,
                    let propCode,
                    let propIndices,
                    let values,
                    let cacheSlot,
                    let deoptID
                ):
                    let dst = inst.result!
                    guard case .taggedSpill(let dstSpillOff) = alloc.location(of: dst) else {
                        preconditionFailure("allocSpreadObject dst must be taggedSpill")
                    }
                    guard case .taggedSpill(let srcSpillOff) = alloc.location(of: source) else {
                        preconditionFailure("allocSpreadObject source must be taggedSpill")
                    }
                    let count = values.count
                    // Temp stack buffer:
                    //   [sp + 0 ..< 16]              = 4 x Int32 propIndices (16 bytes)
                    //   [sp + 16 ..< 16 + count*16]  = raw unretained JSValue words
                    let bufBytes = ((16 + count * 16) + 15) & ~15
                    emitSaveCallerGPRs()
                    emitSubSP(bufBytes)
                    for (k, pIdx) in propIndices.enumerated() {
                        asm.movImmediate(.x0, Int64(pIdx))
                        asm.str(.x0, base: .sp, offset: k * 4, width: .w32)
                    }
                    for (k, val) in values.enumerated() {
                        emitStoreRawValueShifted(val, spDelta: bufBytes, toSPBaseOffset: 16 + k * 16)
                    }
                    asm.mov(.x0, Self.rState)
                    emitSPAddress(
                        into: .x1,
                        spOffset: bufBytes + alloc.spOffset(forSpillOffset: srcSpillOff)
                    )
                    asm.movImmediate(.x2, UnsafeRawPointer(propCode.properties.start))
                    asm.mov(.x3, .sp)
                    asm.add(.x4, .sp, imm12: 16)
                    asm.movImmediate(.x5, Int64(count))
                    asm.movImmediate(.x6, UnsafeMutableRawPointer(cacheSlot))
                    emitSPAddress(
                        into: .x7,
                        spOffset: bufBytes + alloc.spOffset(forSpillOffset: dstSpillOff)
                    )
                    asm.ldr(.x9, base: Self.rRuntime, offset: allocSpreadObjectOffset)
                    asm.blr(.x9)
                    emitAddSP(bufBytes)
                    emitRestoreCallerGPRs()
                    asm.cbz(.x0, deoptLabel(for: deoptID), width: .w32)

                case .restObject(let source, let excluded, let deoptID):
                    let dst = inst.result!
                    let count = excluded.count
                    guard case .taggedSpill(let dstSpillOff) = alloc.location(of: dst) else {
                        preconditionFailure("restObject dst must be taggedSpill")
                    }
                    guard case .taggedSpill(let srcSpillOff) = alloc.location(of: source) else {
                        preconditionFailure("restObject source must be taggedSpill")
                    }
                    let bufBytes = count == 0 ? 0 : ((count * 16 + 15) & ~15)
                    emitSaveCallerGPRs()
                    if bufBytes > 0 {
                        emitSubSP(bufBytes)
                        for (k, ex) in excluded.enumerated() {
                            emitStoreRawValueShifted(ex, spDelta: bufBytes, toSPBaseOffset: k * 16)
                        }
                    }
                    asm.mov(.x0, Self.rState)
                    emitSPAddress(
                        into: .x1,
                        spOffset: bufBytes + alloc.spOffset(forSpillOffset: srcSpillOff)
                    )
                    if bufBytes > 0 {
                        asm.mov(.x2, .sp)
                    } else {
                        asm.mov(.x2, .xzr)
                    }
                    asm.movImmediate(.x3, Int64(count))
                    emitSPAddress(
                        into: .x4,
                        spOffset: bufBytes + alloc.spOffset(forSpillOffset: dstSpillOff)
                    )
                    asm.ldr(.x9, base: Self.rRuntime, offset: restObjectOffset)
                    asm.blr(.x9)
                    if bufBytes > 0 {
                        emitAddSP(bufBytes)
                    }
                    emitRestoreCallerGPRs()
                    asm.cbz(.x0, deoptLabel(for: deoptID), width: .w32)

                // MARK: Un-replaced Array Literal & Destructuring / Iterator Fallbacks
                case .allocArray(let elems, _):
                    let dst = inst.result!
                    let count = elems.count
                    guard case .taggedSpill(let dstSpillOff) = alloc.location(of: dst) else {
                        preconditionFailure("allocArray dst must be taggedSpill")
                    }
                    emitSaveCallerGPRs()
                    if count == 0 {
                        asm.mov(.x0, Self.rState)
                        asm.mov(.x1, .xzr)
                        asm.mov(.x2, .xzr)
                        emitSPAddress(into: .x3, spOffset: alloc.spOffset(forSpillOffset: dstSpillOff))
                        asm.ldr(.x9, base: Self.rRuntime, offset: allocArrayOffset)
                        asm.blr(.x9)
                    } else {
                        let bufBytes = max(16, (count * MemoryLayout<JSValue>.stride + 15) & ~15)
                        emitSubSP(bufBytes)
                        for (k, val) in elems.enumerated() {
                            emitStoreRawValueShifted(val, spDelta: bufBytes, toSPBaseOffset: k * 16)
                        }
                        asm.mov(.x0, Self.rState)
                        asm.mov(.x1, .sp)
                        asm.movImmediate(.x2, Int64(count))
                        emitSPAddress(
                            into: .x3,
                            spOffset: bufBytes + alloc.spOffset(forSpillOffset: dstSpillOff)
                        )
                        asm.ldr(.x9, base: Self.rRuntime, offset: allocArrayOffset)
                        asm.blr(.x9)
                        emitAddSP(bufBytes)
                    }
                    emitRestoreCallerGPRs()

                case .iterInit(_, let deoptID),
                    .iterNextValue(_, _, let deoptID),
                    .iterRest(_, _, let deoptID),
                    .iterClose(_, let deoptID):
                    asm.b(deoptLabel(for: deoptID))

                case .iterCloseFast(let iterVal, let nextOrPos, let deoptID):
                    let deopt = deoptLabel(for: deoptID)
                    let done = asm.makeLabel()
                    if iterVal.type == .borrowedObj {
                        emitTaggedSlotAddress(into: .x3, value: nextOrPos)
                        asm.ldrb(.x4, base: .x3, offset: jitOffsets.valueWords.tag)
                        asm.cmp(.x4, imm12: UInt32(JSValueWords.numberTag), width: .w32)
                        asm.b(.ne, deopt)
                        emitLoadObjectPtr(into: .x1, value: iterVal)
                    } else {
                        emitTaggedSlotAddress(into: .x1, value: iterVal)
                        asm.ldrb(.x2, base: .x1, offset: jitOffsets.valueWords.tag)
                        asm.cmp(.x2, imm12: UInt32(JSValueWords.undefinedTag), width: .w32)
                        asm.b(.eq, done)
                        asm.cmp(.x2, imm12: UInt32(JSValueWords.objectTag), width: .w32)
                        asm.b(.ne, deopt)
                        emitTaggedSlotAddress(into: .x3, value: nextOrPos)
                        asm.ldrb(.x4, base: .x3, offset: jitOffsets.valueWords.tag)
                        asm.cmp(.x4, imm12: UInt32(JSValueWords.numberTag), width: .w32)
                        asm.b(.ne, deopt)
                        asm.ldr(.x1, base: .x1, offset: 0)
                    }
                    emitSaveCallerGPRs()
                    asm.mov(.x0, Self.rState)
                    asm.ldr(.x9, base: Self.rRuntime, offset: checkPristineArrayIterOffset)
                    asm.blr(.x9)
                    emitRestoreCallerGPRs()
                    asm.cbz(.x0, deopt, width: .w32)
                    asm.bind(done)
                default:
                    return false
                }
                return true
            }

            @inline(never)
            private mutating func emitCallAndControlInstruction(
                _ inst: IRInstruction,
                blockID: Int,
                nextBlockID: Int?
            ) {
                switch inst.op {
                // MARK: Calls, Fallbacks & Loop Checks
                case .callDirect(
                    let callee,
                    let calleeValue,
                    let receiver,
                    let args,
                    let resultReg,
                    let resumeWord,
                    let deoptID
                ):
                    emitCallDirect(
                        callee: callee,
                        calleeValue: calleeValue,
                        receiver: receiver,
                        args: args,
                        resultReg: resultReg,
                        callWord: inst.bytecodeWord,
                        resumeWord: resumeWord,
                        deoptID: deoptID,
                        dst: inst.result!
                    )

                case .callNativeDirect(let directPtr, let receiver, let args, let deoptID):
                    emitCallNativeDirect(
                        directPtr: directPtr,
                        receiver: receiver,
                        args: args,
                        deoptID: deoptID,
                        dst: inst.result!
                    )

                case .callGeneric(
                    let callee,
                    let receiver,
                    let args,
                    let isMethod,
                    let nameIndex,
                    let readCacheIndex,
                    _,
                    _,
                    let deoptID
                ):
                    emitCallGeneric(
                        callee: callee,
                        receiver: receiver,
                        args: args,
                        isMethod: isMethod,
                        nameIndex: nameIndex,
                        readCacheIndex: readCacheIndex,
                        callWord: inst.bytecodeWord,
                        deoptID: deoptID,
                        dst: inst.result!
                    )

                case .runtimeFallback(let bcWord, let operands, let deoptID):
                    emitRuntimeFallback(
                        bytecodeWord: bcWord,
                        operands: operands,
                        deoptID: deoptID,
                        dst: inst.result
                    )

                case .osrEntry:
                    break

                case .stepCheck(let cost, _):
                    let slow = asm.makeLabel()
                    let cont = asm.makeLabel()
                    stepCheckStubs.append(
                        StepCheckStub(
                            label: slow,
                            returnLabel: cont,
                            bytecodeWord: inst.bytecodeWord,
                            cost: cost
                        )
                    )
                    if let rSteps = cachedStepsReg {
                        asm.and(.x1, rSteps, bitmask: 63)
                        if cost <= 4095 {
                            asm.cmp(.x1, imm12: UInt32(cost))
                        } else {
                            asm.movImmediate(.x2, Int64(cost))
                            asm.cmp(.x1, .x2)
                        }
                        asm.b(.lo, slow)
                        if cost <= 4095 {
                            asm.sub(rSteps, rSteps, imm12: UInt32(cost))
                        } else {
                            asm.movImmediate(.x2, Int64(cost))
                            asm.sub(rSteps, rSteps, .x2)
                        }
                    } else {
                        asm.ldr(.x0, base: Self.rState, offset: jitOffsets.executionState.stepsRemaining)
                        asm.and(.x1, .x0, bitmask: 63)
                        if cost <= 4095 {
                            asm.cmp(.x1, imm12: UInt32(cost))
                        } else {
                            asm.movImmediate(.x2, Int64(cost))
                            asm.cmp(.x1, .x2)
                        }
                        asm.b(.lo, slow)
                        if cost <= 4095 {
                            asm.sub(.x0, .x0, imm12: UInt32(cost))
                        } else {
                            asm.movImmediate(.x2, Int64(cost))
                            asm.sub(.x0, .x0, .x2)
                        }
                        asm.str(.x0, base: Self.rState, offset: jitOffsets.executionState.stepsRemaining)
                    }
                    asm.bind(cont)

                // MARK: Terminators
                case .jump(let target):
                    let key = Tier2RegAlloc.Allocation.EdgeKey(from: blockID, to: target)
                    if let moves = alloc.edgeMoves[key], !moves.isEmpty {
                        emitPhiMoves(moves)
                    }
                    if target != nextBlockID {
                        asm.b(blockLabels[target]!)
                    }

                case .branch(let condition, let trueTarget, let falseTarget):
                    let rCond = loadGPR(condition, scratch: .x0, width: .w32)
                    if falseTarget == nextBlockID {
                        let tLbl = edgeTargetLabel(from: blockID, to: trueTarget)
                        asm.cbnz(rCond, tLbl, width: .w32)
                        let fKey = Tier2RegAlloc.Allocation.EdgeKey(from: blockID, to: falseTarget)
                        if let fMoves = alloc.edgeMoves[fKey], !fMoves.isEmpty {
                            emitPhiMoves(fMoves)
                        }
                    } else if trueTarget == nextBlockID {
                        let fLbl = edgeTargetLabel(from: blockID, to: falseTarget)
                        asm.cbz(rCond, fLbl, width: .w32)
                        let tKey = Tier2RegAlloc.Allocation.EdgeKey(from: blockID, to: trueTarget)
                        if let tMoves = alloc.edgeMoves[tKey], !tMoves.isEmpty {
                            emitPhiMoves(tMoves)
                        }
                    } else {
                        let tLbl = edgeTargetLabel(from: blockID, to: trueTarget)
                        let fLbl = edgeTargetLabel(from: blockID, to: falseTarget)
                        asm.cbnz(rCond, tLbl, width: .w32)
                        asm.b(fLbl)
                    }

                case .switchI32(let value, let low, let targets, let defaultTarget):
                    emitSwitchI32(
                        value: value,
                        low: low,
                        targets: targets,
                        defaultTarget: defaultTarget,
                        fromBlockID: blockID
                    )

                case .returnVal(let value):
                    emitReturnVal(value, bytecodeWord: inst.bytecodeWord)

                case .throwVal(_, let deoptID):
                    asm.b(deoptLabel(for: deoptID))

                case .unreachable:
                    asm.brk(1)
                default:
                    preconditionFailure("unhandled Tier-2 IR opcode: \(inst.op)")
                }
            }

            // MARK: - Fused Compare + Branch

            private mutating func emitFusedBranch(
                cmpOp: IROp,
                branchOp: IROp,
                fromBlockID: Int,
                nextBlockID: Int?
            ) {
                guard case .branch(_, let trueTarget, let falseTarget) = branchOp else {
                    preconditionFailure("expected branch")
                }

                // Fast zero-comparison fusion (`cbz`/`cbnz`) for `cmpI32(.eq/.ne, x, 0)`.
                if case .cmpI32(let op, let a, let b) = cmpOp, op == .eq || op == .ne {
                    let zeroSubject: IRValue? =
                        if constInt32ByID[b.id] == 0 {
                            a
                        } else if constInt32ByID[a.id] == 0 {
                            b
                        } else {
                            nil
                        }
                    if let subj = zeroSubject {
                        let rSubj = loadGPR(subj, scratch: .x1, width: .w32)
                        let branchOnZero = (op == .eq)
                        if falseTarget == nextBlockID {
                            let tLbl = edgeTargetLabel(from: fromBlockID, to: trueTarget)
                            if branchOnZero {
                                asm.cbz(rSubj, tLbl, width: .w32)
                            } else {
                                asm.cbnz(rSubj, tLbl, width: .w32)
                            }
                            let fKey = Tier2RegAlloc.Allocation.EdgeKey(from: fromBlockID, to: falseTarget)
                            if let fMoves = alloc.edgeMoves[fKey], !fMoves.isEmpty {
                                emitPhiMoves(fMoves)
                            }
                        } else if trueTarget == nextBlockID {
                            let fLbl = edgeTargetLabel(from: fromBlockID, to: falseTarget)
                            if branchOnZero {
                                asm.cbnz(rSubj, fLbl, width: .w32)
                            } else {
                                asm.cbz(rSubj, fLbl, width: .w32)
                            }
                            let tKey = Tier2RegAlloc.Allocation.EdgeKey(from: fromBlockID, to: trueTarget)
                            if let tMoves = alloc.edgeMoves[tKey], !tMoves.isEmpty {
                                emitPhiMoves(tMoves)
                            }
                        } else {
                            let tLbl = edgeTargetLabel(from: fromBlockID, to: trueTarget)
                            let fLbl = edgeTargetLabel(from: fromBlockID, to: falseTarget)
                            if branchOnZero {
                                asm.cbz(rSubj, tLbl, width: .w32)
                            } else {
                                asm.cbnz(rSubj, tLbl, width: .w32)
                            }
                            asm.b(fLbl)
                        }
                        return
                    }
                }

                let cond: ARM64Cond
                switch cmpOp {
                case .cmpI32(let op, let a, let b):
                    if let cB = constInt32ByID[b.id], cB >= 0 && cB <= 4095 {
                        let rA = loadGPR(a, scratch: .x1, width: .w32)
                        asm.cmp(rA, imm12: UInt32(cB), width: .w32)
                        cond = arm64IntCond(op)
                    } else if let cA = constInt32ByID[a.id], cA >= 0 && cA <= 4095 {
                        let rB = loadGPR(b, scratch: .x1, width: .w32)
                        asm.cmp(rB, imm12: UInt32(cA), width: .w32)
                        let swapped: IRCompareOp =
                            switch op {
                            case .lt: .gt
                            case .le: .ge
                            case .gt: .lt
                            case .ge: .le
                            case .eq: .eq
                            case .ne: .ne
                            }
                        cond = arm64IntCond(swapped)
                    } else {
                        let rA = loadGPR(a, scratch: .x1, width: .w32)
                        let rB = loadGPR(b, scratch: .x2, width: .w32)
                        asm.cmp(rA, rB, width: .w32)
                        cond = arm64IntCond(op)
                    }
                case .cmpF64(let op, let a, let b):
                    let dA = loadFPR(a, scratch: .d1)
                    let dB = loadFPR(b, scratch: .d2)
                    asm.fcmp(dA, dB)
                    cond = arm64FloatCond(op)
                case .checkShape(let obj, let shapeID, let protoShapeID):
                    emitLoadObjectPtr(into: .x0, value: obj)
                    asm.ldr(.x1, base: .x0, offset: jitOffsets.object.shapeID, width: .w32)
                    asm.movImmediate(.x2, UInt64(shapeID))
                    asm.cmp(.x1, .x2, width: .w32)
                    if let protoShapeID {
                        let fLbl = edgeTargetLabel(from: fromBlockID, to: falseTarget)
                        let tLbl = edgeTargetLabel(from: fromBlockID, to: trueTarget)
                        asm.b(.ne, fLbl)
                        asm.ldr(.x0, base: .x0, offset: jitOffsets.object.prototypeRef)
                        asm.cbz(.x0, fLbl)
                        asm.ldr(.x1, base: .x0, offset: jitOffsets.object.shapeID, width: .w32)
                        asm.movImmediate(.x2, UInt64(protoShapeID))
                        asm.cmp(.x1, .x2, width: .w32)
                        if trueTarget == nextBlockID {
                            asm.b(.ne, fLbl)
                            let tKey = Tier2RegAlloc.Allocation.EdgeKey(from: fromBlockID, to: trueTarget)
                            if let tMoves = alloc.edgeMoves[tKey], !tMoves.isEmpty {
                                emitPhiMoves(tMoves)
                            }
                        } else if falseTarget == nextBlockID {
                            asm.b(.eq, tLbl)
                            let fKey = Tier2RegAlloc.Allocation.EdgeKey(from: fromBlockID, to: falseTarget)
                            if let fMoves = alloc.edgeMoves[fKey], !fMoves.isEmpty {
                                emitPhiMoves(fMoves)
                            }
                        } else {
                            asm.b(.eq, tLbl)
                            asm.b(fLbl)
                        }
                        return
                    }
                    cond = .eq
                case .strictEq(let a, let b), .strictNe(let a, let b):
                    let negate: Bool = if case .strictNe = cmpOp { true } else { false }
                    let (dynVal, expected): (IRValue, (low: UInt64, high15: UInt64)) =
                        if let e = constInlineStringByID[b.id] {
                            (a, e)
                        } else {
                            (b, constInlineStringByID[a.id]!)
                        }
                    emitTaggedSlotAddress(into: .x1, value: dynVal)
                    asm.ldp(.x3, .x4, base: .x1, offset: 0)
                    asm.movImmediate(.x5, expected.low)
                    let eqFail = asm.makeLabel()
                    let matchLbl = edgeTargetLabel(
                        from: fromBlockID,
                        to: negate ? falseTarget : trueTarget
                    )
                    let missLbl = edgeTargetLabel(
                        from: fromBlockID,
                        to: negate ? trueTarget : falseTarget
                    )
                    let matchIsNext = (negate ? falseTarget : trueTarget) == nextBlockID
                    let missIsNext = (negate ? trueTarget : falseTarget) == nextBlockID
                    asm.cmp(.x3, .x5)
                    if missIsNext {
                        asm.b(.ne, eqFail)
                        asm.and(.x4, .x4, bitmask: 0x00FF_FFFF_FFFF_FFFF, width: .x64)
                        asm.movImmediate(.x6, expected.high15)
                        asm.cmp(.x4, .x6)
                        asm.b(.eq, matchLbl)
                        asm.bind(eqFail)
                        let mKey = Tier2RegAlloc.Allocation.EdgeKey(
                            from: fromBlockID,
                            to: negate ? trueTarget : falseTarget
                        )
                        if let mMoves = alloc.edgeMoves[mKey], !mMoves.isEmpty {
                            emitPhiMoves(mMoves)
                        }
                    } else if matchIsNext {
                        asm.b(.ne, missLbl)
                        asm.and(.x4, .x4, bitmask: 0x00FF_FFFF_FFFF_FFFF, width: .x64)
                        asm.movImmediate(.x6, expected.high15)
                        asm.cmp(.x4, .x6)
                        asm.b(.ne, missLbl)
                        let mKey = Tier2RegAlloc.Allocation.EdgeKey(
                            from: fromBlockID,
                            to: negate ? falseTarget : trueTarget
                        )
                        if let mMoves = alloc.edgeMoves[mKey], !mMoves.isEmpty {
                            emitPhiMoves(mMoves)
                        }
                    } else {
                        asm.b(.ne, missLbl)
                        asm.and(.x4, .x4, bitmask: 0x00FF_FFFF_FFFF_FFFF, width: .x64)
                        asm.movImmediate(.x6, expected.high15)
                        asm.cmp(.x4, .x6)
                        asm.b(.eq, matchLbl)
                        asm.b(missLbl)
                    }
                    return
                default:
                    preconditionFailure("expected cmpI32/cmpF64/checkShape/strictEq/strictNe")
                }

                if falseTarget == nextBlockID {
                    let tLbl = edgeTargetLabel(from: fromBlockID, to: trueTarget)
                    asm.b(cond, tLbl)
                    let fKey = Tier2RegAlloc.Allocation.EdgeKey(from: fromBlockID, to: falseTarget)
                    if let fMoves = alloc.edgeMoves[fKey], !fMoves.isEmpty {
                        emitPhiMoves(fMoves)
                    }
                } else if trueTarget == nextBlockID {
                    let fLbl = edgeTargetLabel(from: fromBlockID, to: falseTarget)
                    asm.b(cond.inverted, fLbl)
                    let tKey = Tier2RegAlloc.Allocation.EdgeKey(from: fromBlockID, to: trueTarget)
                    if let tMoves = alloc.edgeMoves[tKey], !tMoves.isEmpty {
                        emitPhiMoves(tMoves)
                    }
                } else {
                    let tLbl = edgeTargetLabel(from: fromBlockID, to: trueTarget)
                    let fLbl = edgeTargetLabel(from: fromBlockID, to: falseTarget)
                    asm.b(cond, tLbl)
                    asm.b(fLbl)
                }
            }

            // MARK: - Generic Operations Emission

            private mutating func emitGenericBinary(
                _ op: JSJITTier2BinaryOp,
                _ a: IRValue,
                _ b: IRValue,
                dst: IRValue,
                word: Int,
                deoptID: Int
            ) {
                let opAndWord = (UInt64(word) << 8) | UInt64(op.rawValue)
                emitTaggedSlotAddress(into: .x3, value: a)
                emitTaggedSlotAddress(into: .x4, value: b)
                emitTaggedSlotAddress(into: .x5, value: dst)

                // Inline number fast path for unprofiled/polymorphic numeric arithmetic (`add`,
                // `sub`, `mul`, `div`), avoiding a C call when both operands are numbers.
                let slowPath = asm.makeLabel()
                let done = asm.makeLabel()
                if op == .add || op == .sub || op == .mul || op == .div {
                    asm.ldrb(.x0, base: .x3, offset: jitOffsets.valueWords.tag)
                    asm.ldrb(.x1, base: .x4, offset: jitOffsets.valueWords.tag)
                    asm.cmp(.x0, imm12: UInt32(JSValueWords.numberTag), width: .w32)
                    asm.b(.ne, slowPath)
                    asm.cmp(.x1, imm12: UInt32(JSValueWords.numberTag), width: .w32)
                    asm.b(.ne, slowPath)
                    asm.ldr(.d0, base: .x3, offset: 0)
                    asm.ldr(.d1, base: .x4, offset: 0)
                    switch op {
                    case .add: asm.fadd(.d0, .d0, .d1)
                    case .sub: asm.fsub(.d0, .d0, .d1)
                    case .mul: asm.fmul(.d0, .d0, .d1)
                    case .div: asm.fdiv(.d0, .d0, .d1)
                    default: break
                    }
                    emitStorePlainFloatJSValue(fp: .d0, dstAddr: .x5)
                    asm.b(done)
                }

                asm.bind(slowPath)
                emitFlushSteps()
                emitSaveCallerGPRs()
                asm.mov(.x0, Self.rState)
                asm.mov(.x1, Self.rFrame)
                asm.movImmediate(.x2, opAndWord)
                asm.mov(.x6, Self.rOutFrame)
                asm.mov(.x7, Self.rOutPC)
                asm.ldr(.x9, base: Self.rRuntime, offset: genericBinaryOffset)
                asm.blr(.x9)
                let ok = asm.makeLabel()
                asm.cbnz(.x0, ok, width: .w32)
                asm.ldr(.x9, base: Self.rOutFrame, offset: 0)
                asm.cbz(.x9, epilogueFalse)
                asm.b(epilogueTrue)
                asm.bind(ok)
                emitRestoreCallerGPRs()
                emitReloadSteps()
                asm.bind(done)
            }

            private mutating func emitGenericUnary(
                _ op: JSJITTier2UnaryOp,
                _ a: IRValue,
                dst: IRValue,
                word: Int,
                deoptID: Int
            ) {
                let opAndWord = (UInt64(word) << 8) | UInt64(op.rawValue)
                emitTaggedSlotAddress(into: .x3, value: a)
                emitTaggedSlotAddress(into: .x4, value: dst)
                emitFlushSteps()
                emitSaveCallerGPRs()
                asm.mov(.x0, Self.rState)
                asm.mov(.x1, Self.rFrame)
                asm.movImmediate(.x2, opAndWord)
                asm.mov(.x5, Self.rOutFrame)
                asm.mov(.x6, Self.rOutPC)
                asm.ldr(.x9, base: Self.rRuntime, offset: genericUnaryOffset)
                asm.blr(.x9)
                let ok = asm.makeLabel()
                asm.cbnz(.x0, ok, width: .w32)
                asm.ldr(.x9, base: Self.rOutFrame, offset: 0)
                asm.cbz(.x9, epilogueFalse)
                asm.b(epilogueTrue)
                asm.bind(ok)
                emitRestoreCallerGPRs()
                emitReloadSteps()
            }

            private mutating func emitGenericCmp(
                _ cmpOp: IRCompareOp,
                _ a: IRValue,
                _ b: IRValue,
                dst: IRValue,
                word: Int,
                deoptID: Int
            ) {
                let opAndWord = (UInt64(word) << 8) | UInt64(cmpOp.rawValue)
                emitTaggedSlotAddress(into: .x3, value: a)
                emitTaggedSlotAddress(into: .x4, value: b)

                // Inline number fast path for unprofiled/polymorphic numeric comparisons.
                let slowPath = asm.makeLabel()
                let done = asm.makeLabel()
                let rD = preferredGPR(for: dst, scratch: .x0)
                asm.ldrb(.x0, base: .x3, offset: jitOffsets.valueWords.tag)
                asm.ldrb(.x1, base: .x4, offset: jitOffsets.valueWords.tag)
                asm.cmp(.x0, imm12: UInt32(JSValueWords.numberTag), width: .w32)
                asm.b(.ne, slowPath)
                asm.cmp(.x1, imm12: UInt32(JSValueWords.numberTag), width: .w32)
                asm.b(.ne, slowPath)
                asm.ldr(.d0, base: .x3, offset: 0)
                asm.ldr(.d1, base: .x4, offset: 0)
                asm.fcmp(.d0, .d1)
                asm.cset(rD, arm64FloatCond(cmpOp), width: .w32)
                storeGPR(rD, to: dst, width: .w32)
                asm.b(done)

                asm.bind(slowPath)
                emitFlushSteps()
                emitSaveCallerGPRs()
                asm.mov(.x0, Self.rState)
                asm.mov(.x1, Self.rFrame)
                asm.movImmediate(.x2, opAndWord)
                // Write 1-byte Bool result into unused saveArea slot `[sp, #0]`.
                asm.mov(.x5, .sp)
                asm.mov(.x6, Self.rOutFrame)
                asm.mov(.x7, Self.rOutPC)
                asm.ldr(.x9, base: Self.rRuntime, offset: genericCmpOffset)
                asm.blr(.x9)
                let ok = asm.makeLabel()
                asm.cbnz(.x0, ok, width: .w32)
                asm.ldr(.x9, base: Self.rOutFrame, offset: 0)
                asm.cbz(.x9, epilogueFalse)
                asm.b(epilogueTrue)
                asm.bind(ok)
                emitRestoreCallerGPRs()
                emitReloadSteps()
                asm.ldrb(rD, base: .sp, offset: 0)
                storeGPR(rD, to: dst, width: .w32)
                asm.bind(done)
            }

            // MARK: - Math.* Intrinsic Emission

            private mutating func emitMathUnaryF64(
                _ kind: IRMathIntrinsic,
                _ a: IRValue,
                dst: IRValue
            ) {
                let dA = loadFPR(a, scratch: .d1)
                let dD = preferredFPR(for: dst, scratch: .d0)
                switch kind {
                case .sqrt:
                    asm.fsqrt(dD, dA)
                    storeFPR(dD, to: dst)
                case .abs:
                    asm.fabs(dD, dA)
                    storeFPR(dD, to: dst)
                case .floor:
                    asm.frintm(dD, dA)
                    storeFPR(dD, to: dst)
                case .ceil:
                    asm.frintp(dD, dA)
                    storeFPR(dD, to: dst)
                case .trunc:
                    asm.frintz(dD, dA)
                    storeFPR(dD, to: dst)
                case .fround:
                    asm.fcvtDoubleToSingle(.d0, dA)
                    asm.fcvtSingleToDouble(dD, .d0)
                    storeFPR(dD, to: dst)
                case .sign:
                    let keepSelf = asm.makeLabel()
                    let negOne = asm.makeLabel()
                    let done = asm.makeLabel()
                    asm.fcmpZero(dA)
                    asm.b(.vs, keepSelf)
                    asm.b(.eq, keepSelf)
                    asm.b(.mi, negOne)
                    asm.movImmediate(.x0, (1.0 as Double).bitPattern)
                    asm.fmov(dD, .x0)
                    asm.b(done)
                    asm.bind(negOne)
                    asm.movImmediate(.x0, (-1.0 as Double).bitPattern)
                    asm.fmov(dD, .x0)
                    asm.b(done)
                    asm.bind(keepSelf)
                    if dD != dA { asm.fmov(dD, dA) }
                    asm.bind(done)
                    storeFPR(dD, to: dst)
                case .round, .sin, .cos, .log, .log2, .exp, .cbrt:
                    let helperOff: Int =
                        switch kind {
                        case .round: roundF64Offset
                        case .sin: sinF64Offset
                        case .cos: cosF64Offset
                        case .log: logF64Offset
                        case .log2: log2F64Offset
                        case .exp: expF64Offset
                        case .cbrt: cbrtF64Offset
                        default: preconditionFailure("unexpected math unary helper \(kind)")
                        }
                    if dA != .d0 { asm.fmov(.d0, dA) }
                    emitSaveCallerGPRs()
                    asm.ldr(.x9, base: Self.rRuntime, offset: helperOff)
                    asm.blr(.x9)
                    emitRestoreCallerGPRs()
                    storeFPR(.d0, to: dst)
                default:
                    preconditionFailure("unexpected mathUnaryF64 kind \(kind)")
                }
            }

            private mutating func emitMathBinaryF64(
                _ kind: IRMathIntrinsic,
                _ a: IRValue,
                _ b: IRValue,
                dst: IRValue
            ) {
                switch kind {
                case .min2, .max2:
                    let isMax = kind == .max2
                    let dA = loadFPR(a, scratch: .d1)
                    let dB = loadFPR(b, scratch: .d2)
                    let dD = preferredFPR(for: dst, scratch: .d0)
                    let isNaN = asm.makeLabel()
                    let isEq = asm.makeLabel()
                    let pickA = asm.makeLabel()
                    let done = asm.makeLabel()
                    asm.fcmp(dA, dB)
                    asm.b(.vs, isNaN)
                    asm.b(.eq, isEq)
                    asm.b(isMax ? .gt : .mi, pickA)
                    if dD != dB { asm.fmov(dD, dB) }
                    asm.b(done)
                    asm.bind(pickA)
                    if dD != dA { asm.fmov(dD, dA) }
                    asm.b(done)
                    asm.bind(isEq)
                    // Handle -0.0 vs +0.0: min(-0,+0) = -0 (ORR bits), max(-0,+0) = +0 (AND bits).
                    asm.fmov(.x0, dA)
                    asm.fmov(.x1, dB)
                    if isMax {
                        asm.and(.x0, .x0, .x1)
                    } else {
                        asm.orr(.x0, .x0, .x1)
                    }
                    asm.fmov(dD, .x0)
                    asm.b(done)
                    asm.bind(isNaN)
                    asm.fadd(dD, dA, dB)
                    asm.bind(done)
                    storeFPR(dD, to: dst)

                case .hypot2:
                    let dA = loadFPR(a, scratch: .d0)
                    let dB = loadFPR(b, scratch: .d1)
                    if dA != .d0 { asm.fmov(.d0, dA) }
                    if dB != .d1 { asm.fmov(.d1, dB) }
                    emitSaveCallerGPRs()
                    asm.ldr(.x9, base: Self.rRuntime, offset: hypotF64Offset)
                    asm.blr(.x9)
                    emitRestoreCallerGPRs()
                    storeFPR(.d0, to: dst)

                default:
                    preconditionFailure("unexpected mathBinaryF64 kind \(kind)")
                }
            }

            private mutating func emitStrictEq(_ a: IRValue, _ b: IRValue, dst: IRValue, negate: Bool) {
                let rD = preferredGPR(for: dst, scratch: .x0)
                // Fast inline bit-exact compare when one side is a compile-time inline string.
                // No heap string can equal an inline string, and byte 15 is masked off.
                if let expected = constInlineStringByID[b.id] ?? constInlineStringByID[a.id] {
                    let dynVal = constInlineStringByID[b.id] != nil ? a : b
                    let done = asm.makeLabel()
                    emitTaggedSlotAddress(into: .x1, value: dynVal)
                    asm.ldp(.x3, .x4, base: .x1, offset: 0)
                    asm.movImmediate(.x5, expected.low)
                    asm.cmp(.x3, .x5)
                    asm.movz(rD, negate ? 1 : 0, width: .w32)
                    asm.b(.ne, done)
                    asm.and(.x4, .x4, bitmask: 0x00FF_FFFF_FFFF_FFFF, width: .x64)
                    asm.movImmediate(.x6, expected.high15)
                    asm.cmp(.x4, .x6)
                    asm.cset(rD, negate ? .ne : .eq, width: .w32)
                    asm.bind(done)
                    storeGPR(rD, to: dst, width: .w32)
                    return
                }
                let slow = asm.makeLabel()
                let done = asm.makeLabel()

                emitTaggedSlotAddress(into: .x1, value: a)
                emitTaggedSlotAddress(into: .x2, value: b)
                asm.ldrb(.x3, base: .x1, offset: jitOffsets.valueWords.tag)
                asm.ldrb(.x4, base: .x2, offset: jitOffsets.valueWords.tag)
                asm.cmp(.x3, .x4, width: .w32)
                let tagsDiffer = asm.makeLabel()
                asm.b(.ne, tagsDiffer)

                // Same tag: fast path for number (0x20), boolean (0x00), object (0x80), null/undef (0xC0).
                let notNum = asm.makeLabel()
                asm.cmp(.x3, imm12: UInt32(JSValueWords.numberTag), width: .w32)
                asm.b(.ne, notNum)
                asm.ldr(.d0, base: .x1, offset: 0)
                asm.ldr(.d1, base: .x2, offset: 0)
                asm.fcmp(.d0, .d1)
                asm.cset(rD, negate ? .ne : .eq, width: .w32)
                asm.b(done)

                asm.bind(notNum)
                let notSimple = asm.makeLabel()
                let checkString = asm.makeLabel()
                asm.cmp(.x3, imm12: UInt32(JSValueWords.stringTag), width: .w32)
                asm.b(.eq, checkString)
                asm.cmp(.x3, imm12: UInt32(JSValueWords.smallBigIntTag), width: .w32)
                asm.b(.eq, slow)
                asm.cmp(.x3, imm12: UInt32(JSValueWords.smallBigIntTag + 1), width: .w32)
                asm.b(.eq, slow)
                // Boolean / Object / Symbol / Undefined / Null: compare 64-bit payload.
                asm.cmp(.x3, imm12: UInt32(JSValueWords.booleanTag), width: .w32)
                let cmpFull64 = asm.makeLabel()
                asm.b(.ne, cmpFull64)
                asm.ldrb(.x3, base: .x1, offset: 0)
                asm.ldrb(.x4, base: .x2, offset: 0)
                asm.cmp(.x3, .x4, width: .w32)
                asm.cset(rD, negate ? .ne : .eq, width: .w32)
                asm.b(done)

                asm.bind(cmpFull64)
                asm.ldr(.x3, base: .x1, offset: 0)
                asm.ldr(.x4, base: .x2, offset: 0)
                asm.cmp(.x3, .x4)
                asm.cset(rD, negate ? .ne : .eq, width: .w32)
                asm.b(done)

                // Inline small-string & identical-slice heap-string strict equality fast path.
                asm.bind(checkString)
                let strNotEqual = asm.makeLabel()
                let checkHeapSame = asm.makeLabel()
                let highOff = jitOffsets.valueWords.high
                let upperOff = jitOffsets.valueWords.upper
                asm.ldrh(.x3, base: .x1, offset: highOff)
                asm.and(.x5, .x3, bitmask: 0xC000, width: .w32)
                asm.movz(.x6, 0x4000, width: .w32)
                asm.cmp(.x5, .x6, width: .w32)
                asm.b(.eq, checkHeapSame)
                // `a` is an inline or empty string: equal iff `high`, `payload`, and `upper` match.
                asm.ldrh(.x4, base: .x2, offset: highOff)
                asm.cmp(.x3, .x4, width: .w32)
                asm.b(.ne, strNotEqual)
                asm.ldr(.x3, base: .x1, offset: 0)
                asm.ldr(.x4, base: .x2, offset: 0)
                asm.cmp(.x3, .x4)
                asm.b(.ne, strNotEqual)
                asm.ldr(.x3, base: .x1, offset: upperOff, width: .w32)
                asm.ldr(.x4, base: .x2, offset: upperOff, width: .w32)
                asm.cmp(.x3, .x4, width: .w32)
                asm.cset(rD, negate ? .ne : .eq, width: .w32)
                asm.b(done)

                asm.bind(checkHeapSame)
                // `a` is a heap string: if `b` is inline/empty they cannot be equal; if identical bits, equal!
                asm.ldrh(.x4, base: .x2, offset: highOff)
                asm.and(.x5, .x4, bitmask: 0xC000, width: .w32)
                asm.cmp(.x5, .x6, width: .w32)
                asm.b(.ne, strNotEqual)
                asm.cmp(.x3, .x4, width: .w32)
                asm.b(.ne, slow)
                asm.ldr(.x3, base: .x1, offset: 0)
                asm.ldr(.x4, base: .x2, offset: 0)
                asm.cmp(.x3, .x4)
                asm.b(.ne, slow)
                asm.ldr(.x3, base: .x1, offset: upperOff, width: .w32)
                asm.ldr(.x4, base: .x2, offset: upperOff, width: .w32)
                asm.cmp(.x3, .x4, width: .w32)
                asm.b(.ne, slow)
                asm.movz(rD, negate ? 0 : 1, width: .w32)
                asm.b(done)

                asm.bind(strNotEqual)
                asm.movz(rD, negate ? 1 : 0, width: .w32)
                asm.b(done)

                asm.bind(notSimple)
                asm.bind(tagsDiffer)
                // Different tags can never be strictly equal UNLESS both are BigInt (inline vs heap).
                // For safety and simplicity, check if neither is BigInt (0x40/0x41) -> immediately false/true!
                asm.and(.x5, .x3, bitmask: 0xE0, width: .w32)
                asm.cmp(.x5, imm12: UInt32(JSValueWords.smallBigIntTag), width: .w32)
                asm.b(.eq, slow)
                asm.movz(rD, negate ? 1 : 0, width: .w32)
                asm.b(done)

                asm.bind(slow)
                emitSaveCallerGPRs()
                asm.mov(.x0, .x1)
                asm.mov(.x1, .x2)
                asm.ldr(.x9, base: Self.rRuntime, offset: strictEqualOffset)
                asm.blr(.x9)
                emitRestoreCallerGPRs()
                if negate {
                    asm.cmp(.x0, imm12: 0, width: .w32)
                    asm.cset(rD, .eq, width: .w32)
                } else if rD != .x0 {
                    asm.mov(rD, .x0, width: .w32)
                }

                asm.bind(done)
                storeGPR(rD, to: dst, width: .w32)
            }

            private mutating func emitToBool(_ a: IRValue, dst: IRValue) {
                let rD = preferredGPR(for: dst, scratch: .x0)
                switch a.type {
                case .bool:
                    let rA = loadGPR(a, scratch: .x0, width: .w32)
                    if rD != rA { asm.mov(rD, rA, width: .w32) }
                    storeGPR(rD, to: dst, width: .w32)
                case .int32:
                    let rA = loadGPR(a, scratch: .x0, width: .w32)
                    asm.cmp(rA, imm12: 0, width: .w32)
                    asm.cset(rD, .ne, width: .w32)
                    storeGPR(rD, to: dst, width: .w32)
                case .float64:
                    let dA = loadFPR(a, scratch: .d0)
                    let isFalse = asm.makeLabel()
                    let done = asm.makeLabel()
                    asm.fcmp(dA, dA)
                    asm.b(.vs, isFalse)  // NaN -> false
                    asm.fcmpZero(dA)
                    asm.cset(rD, .ne, width: .w32)
                    asm.b(done)
                    asm.bind(isFalse)
                    asm.movz(rD, 0, width: .w32)
                    asm.bind(done)
                    storeGPR(rD, to: dst, width: .w32)
                default:
                    let slow = asm.makeLabel()
                    let done = asm.makeLabel()
                    let notBool = asm.makeLabel()
                    let notNum = asm.makeLabel()
                    emitTaggedSlotAddress(into: .x1, value: a)
                    asm.ldrb(.x2, base: .x1, offset: jitOffsets.valueWords.tag)
                    // Boolean (0x00)
                    asm.cbnz(.x2, notBool, width: .w32)
                    asm.ldrb(rD, base: .x1, offset: 0)
                    asm.b(done)
                    // Number (0x20)
                    asm.bind(notBool)
                    asm.cmp(.x2, imm12: UInt32(JSValueWords.numberTag), width: .w32)
                    asm.b(.ne, notNum)
                    asm.ldr(.d0, base: .x1, offset: 0)
                    let numFalse = asm.makeLabel()
                    asm.fcmp(.d0, .d0)
                    asm.b(.vs, numFalse)
                    asm.fcmpZero(.d0)
                    asm.cset(rD, .ne, width: .w32)
                    asm.b(done)
                    asm.bind(numFalse)
                    asm.movz(rD, 0, width: .w32)
                    asm.b(done)
                    // Null / Undefined (0xC0)
                    asm.bind(notNum)
                    asm.cmp(.x2, imm12: UInt32(JSValueWords.undefinedTag), width: .w32)
                    asm.b(.ne, slow)
                    asm.movz(rD, 0, width: .w32)
                    asm.b(done)
                    // String / Object / BigInt / Symbol -> helper
                    asm.bind(slow)
                    emitSaveCallerGPRs()
                    asm.mov(.x0, .x1)
                    asm.ldr(.x9, base: Self.rRuntime, offset: toBoolOffset)
                    asm.blr(.x9)
                    emitRestoreCallerGPRs()
                    if rD != .x0 { asm.mov(rD, .x0, width: .w32) }
                    asm.bind(done)
                    storeGPR(rD, to: dst, width: .w32)
                }
            }

            // MARK: - Property & Element Store Helpers

            /// Resolves a polymorphic `loadPolySlot` receiver to its matching heap `JSValue*` in `x1`,
            /// branching to `slotReady` for data entries, `absentLabel` for absent entries, or `deopt`
            private mutating func emitLoadObjectPtr(
                into dstReg: ARM64Reg,
                value: IRValue,
                checkTagTo deopt: ARM64Assembler.Label? = nil
            ) {
                if value.type == .borrowedObj {
                    let r = loadGPR(value, scratch: dstReg, width: .x64)
                    if r != dstReg { asm.mov(dstReg, r, width: .x64) }
                    return
                }
                emitTaggedSlotAddress(into: dstReg, value: value)
                if let deopt {
                    asm.ldrb(.x16, base: dstReg, offset: jitOffsets.valueWords.tag)
                    asm.cmp(.x16, imm12: UInt32(JSValueWords.objectTag), width: .w32)
                    asm.b(.ne, deopt)
                }
                asm.ldr(dstReg, base: dstReg, offset: 0)
            }

            /// on non-object/shape/prototype mismatch.
            private mutating func emitPolySlotAddress(
                object: IRValue,
                entries: [IRReadCacheEntry],
                deopt: ARM64Assembler.Label,
                slotReady: ARM64Assembler.Label,
                absentLabel: ARM64Assembler.Label?
            ) {
                emitLoadObjectPtr(into: .x0, value: object, checkTagTo: deopt)
                asm.ldr(.x3, base: .x0, offset: jitOffsets.object.shapeID, width: .w32)

                for (idx, entry) in entries.enumerated() {
                    let isLast = idx == entries.count - 1
                    let missTarget = isLast ? deopt : asm.makeLabel()
                    asm.movImmediate(.x2, UInt64(entry.receiverShapeID))
                    asm.cmp(.x3, .x2, width: .w32)
                    asm.b(.ne, missTarget)

                    if entry.depth == 0 {
                        if entry.kind == .data {
                            asm.ldr(.x1, base: .x0, offset: jitOffsets.object.slots)
                            let slotByteOff = entry.slot * MemoryLayout<JSValue>.stride
                            if slotByteOff > 0 {
                                if slotByteOff <= 4095 {
                                    asm.add(.x1, .x1, imm12: UInt32(slotByteOff))
                                } else {
                                    asm.movImmediate(.x2, Int64(slotByteOff))
                                    asm.add(.x1, .x1, .x2)
                                }
                            }
                            if !isLast { asm.b(slotReady) }
                        } else if let absentLabel {
                            asm.ldr(.x4, base: .x0, offset: jitOffsets.object.prototypeRef)
                            asm.cbnz(.x4, deopt)
                            asm.b(absentLabel)
                        } else {
                            asm.b(deopt)
                        }
                    } else {
                        asm.mov(.x4, .x0)
                        for hopIdx in 0..<Int(entry.depth) {
                            asm.ldr(.x4, base: .x4, offset: jitOffsets.object.prototypeRef)
                            asm.cbz(.x4, missTarget)
                            asm.ldr(.x5, base: .x4, offset: jitOffsets.object.shapeID, width: .w32)
                            asm.movImmediate(.x2, UInt64(entry.hop(at: hopIdx)))
                            asm.cmp(.x5, .x2, width: .w32)
                            asm.b(.ne, missTarget)
                        }
                        if entry.kind == .data {
                            asm.ldr(.x1, base: .x4, offset: jitOffsets.object.slots)
                            let slotByteOff = entry.slot * MemoryLayout<JSValue>.stride
                            if slotByteOff > 0 {
                                if slotByteOff <= 4095 {
                                    asm.add(.x1, .x1, imm12: UInt32(slotByteOff))
                                } else {
                                    asm.movImmediate(.x2, Int64(slotByteOff))
                                    asm.add(.x1, .x1, .x2)
                                }
                            }
                            if !isLast { asm.b(slotReady) }
                        } else if let absentLabel {
                            asm.ldr(.x4, base: .x4, offset: jitOffsets.object.prototypeRef)
                            asm.cbnz(.x4, deopt)
                            asm.b(absentLabel)
                        } else {
                            asm.b(deopt)
                        }
                    }

                    if !isLast {
                        asm.bind(missTarget)
                    }
                }
            }

            /// Emits fused `loadOwnSlot` / `loadProtoSlot` / `loadPolySlot` / `loadDenseElem` directly
            /// into an unboxed Int32 GPR or Float64 FPR without copying through a tagged stack spill.
            private mutating func emitFusedLoadUnbox(loadOp: IROp, unboxInst: IRInstruction) {
                switch loadOp {
                case .loadOwnSlot(let object, let slot):
                    emitLoadObjectPtr(into: .x1, value: object)
                    asm.ldr(.x1, base: .x1, offset: jitOffsets.object.slots)
                    let slotByteOff = slot * MemoryLayout<JSValue>.stride
                    if slotByteOff > 0 {
                        if slotByteOff <= 4095 {
                            asm.add(.x1, .x1, imm12: UInt32(slotByteOff))
                        } else {
                            asm.movImmediate(.x2, Int64(slotByteOff))
                            asm.add(.x1, .x1, .x2)
                        }
                    }
                case .loadProtoSlot(let object, let depth, let slot):
                    emitLoadObjectPtr(into: .x1, value: object)
                    for _ in 0..<Int(depth) {
                        asm.ldr(.x1, base: .x1, offset: jitOffsets.object.prototypeRef)
                    }
                    asm.ldr(.x1, base: .x1, offset: jitOffsets.object.slots)
                    let slotByteOff = slot * MemoryLayout<JSValue>.stride
                    if slotByteOff > 0 {
                        if slotByteOff <= 4095 {
                            asm.add(.x1, .x1, imm12: UInt32(slotByteOff))
                        } else {
                            asm.movImmediate(.x2, Int64(slotByteOff))
                            asm.add(.x1, .x1, .x2)
                        }
                    }
                case .loadPolySlot(let object, let entries, let loadDeoptID):
                    let slotReady = asm.makeLabel()
                    emitPolySlotAddress(
                        object: object,
                        entries: entries,
                        deopt: deoptLabel(for: loadDeoptID),
                        slotReady: slotReady,
                        absentLabel: nil
                    )
                    asm.bind(slotReady)
                case .loadDenseElem(let storage, let index, _):
                    let rStor = loadGPR(storage, scratch: .x1, width: .x64)
                    let rIdx = loadGPR(index, scratch: .x2, width: .w32)
                    asm.sxtw(.x3, rIdx)
                    asm.add(.x1, rStor, .x3, shift: .lsl, amount: 4)
                default:
                    preconditionFailure("unexpected fused loadOp")
                }

                // `x1` now points directly at the 16-byte `JSValue` slot in heap memory.
                let dst = unboxInst.result!
                switch unboxInst.op {
                case .unboxInt32(_, let deoptID):
                    let deopt = deoptLabel(for: deoptID)
                    asm.ldrb(.x2, base: .x1, offset: jitOffsets.valueWords.tag)
                    asm.cmp(.x2, imm12: UInt32(JSValueWords.numberTag), width: .w32)
                    asm.b(.ne, deopt)
                    asm.ldr(.d0, base: .x1, offset: 0)
                    asm.fjcvtzs(.x0, .d0)
                    asm.b(.ne, deopt)
                    storeGPR(.x0, to: dst, width: .w32)
                case .unboxFloat64(_, let deoptID):
                    let deopt = deoptLabel(for: deoptID)
                    asm.ldrb(.x2, base: .x1, offset: jitOffsets.valueWords.tag)
                    asm.cmp(.x2, imm12: UInt32(JSValueWords.numberTag), width: .w32)
                    asm.b(.ne, deopt)
                    let dD = preferredFPR(for: dst, scratch: .d0)
                    asm.ldr(dD, base: .x1, offset: 0)
                    storeFPR(dD, to: dst)
                default:
                    preconditionFailure("unexpected fused unboxInst")
                }
            }

            /// Directly stores an unboxed scalar (`int32`/`float64`/`bool`) into `object.slots[slot]`
            /// without writing through a temporary stack spill.
            private mutating func emitStoreOwnSlotDirectScalar(
                object: IRValue,
                slot: Int,
                scalar: IRValue
            ) {
                emitLoadObjectPtr(into: .x5, value: object)
                asm.ldr(.x5, base: .x5, offset: jitOffsets.object.slots)
                let slotByteOff = slot * MemoryLayout<JSValue>.stride
                if slotByteOff > 0 {
                    if slotByteOff <= 4095 {
                        asm.add(.x5, .x5, imm12: UInt32(slotByteOff))
                    } else {
                        asm.movImmediate(.x2, Int64(slotByteOff))
                        asm.add(.x5, .x5, .x2)
                    }
                }
                emitMaterializeValue(scalar, toDstAddr: .x5)
            }

            /// Directly stores an unboxed scalar (`int32`/`float64`/`bool`) into dense `storage[index]`
            /// without writing through a temporary stack spill.
            private mutating func emitStoreDenseElemDirectScalar(
                storage: IRValue,
                index: IRValue,
                scalar: IRValue
            ) {
                let rStor = loadGPR(storage, scratch: .x2, width: .x64)
                let rIdx = loadGPR(index, scratch: .x3, width: .w32)
                asm.sxtw(.x3, rIdx)
                asm.add(.x5, rStor, .x3, shift: .lsl, amount: 4)
                emitMaterializeValue(scalar, toDstAddr: .x5)
            }

            private mutating func emitStoreOwnSlot(object: IRValue, slot: Int, value: IRValue) {
                emitLoadObjectPtr(into: .x0, value: object)
                asm.ldr(.x1, base: .x0, offset: jitOffsets.object.slots)
                let slotByteOff = slot * MemoryLayout<JSValue>.stride
                if slotByteOff > 0 {
                    if slotByteOff <= 4095 {
                        asm.add(.x1, .x1, imm12: UInt32(slotByteOff))
                    } else {
                        asm.movImmediate(.x2, Int64(slotByteOff))
                        asm.add(.x1, .x1, .x2)
                    }
                }
                // x0 = objPtr, x1 = &slots[slot]
                emitStoreIntoObjectMemory(objReg: .x0, dstAddrReg: .x1, value: value)
            }

            private mutating func emitStoreDenseElem(storage: IRValue, index: IRValue, value: IRValue) {
                let rStor = loadGPR(storage, scratch: .x2, width: .x64)
                let rIdx = loadGPR(index, scratch: .x3, width: .w32)
                asm.sxtw(.x3, rIdx)
                asm.add(.x1, rStor, .x3, shift: .lsl, amount: 4)  // x1 = &elements[index]
                let ownerArray = storageOwnerArray[storage.id]!
                emitLoadObjectPtr(into: .x0, value: ownerArray)  // x0 = arrayObjPtr
                emitStoreIntoObjectMemory(objReg: .x0, dstAddrReg: .x1, value: value)
            }

            /// Stores `value` into `[dstAddrReg]` owned by `JSObject*` in `objReg`, keeping
            /// `JSObject.Flags.holdsObjects` and ARC counts 100% consistent.
            private mutating func emitStoreIntoObjectMemory(
                objReg: ARM64Reg,
                dstAddrReg: ARM64Reg,
                value: IRValue
            ) {
                let slowStore = asm.makeLabel()
                let done = asm.makeLabel()

                emitTaggedSlotAddress(into: .x2, value: value)
                // Fast path: both src and dst are plain -> direct 16-byte copy (zero ARC, no holdsObjects).
                asm.ldrb(.x3, base: .x2, offset: jitOffsets.valueWords.tag)
                asm.add(.x3, .x3, imm12: UInt32(JSValueWords.otherTags), width: .w32)
                asm.ldrb(.x4, base: dstAddrReg, offset: jitOffsets.valueWords.tag)
                asm.add(.x4, .x4, imm12: UInt32(JSValueWords.otherTags), width: .w32)
                asm.orr(.x3, .x3, .x4, width: .w32)
                asm.tst(.x3, bitmask: 0x80, width: .w32)
                asm.b(.ne, slowStore)
                asm.ldp(.x3, .x4, base: .x2, offset: 0)
                asm.stp(.x3, .x4, base: dstAddrReg, offset: 0)
                asm.b(done)

                asm.bind(slowStore)
                emitSaveCallerGPRs()
                if objReg != .x0 { asm.mov(.x0, objReg) }
                if dstAddrReg != .x1 { asm.mov(.x1, dstAddrReg) }
                // x2 already holds srcAddr.
                asm.ldr(.x9, base: Self.rRuntime, offset: storeObjectSlotOffset)
                asm.blr(.x9)
                emitRestoreCallerGPRs()
                asm.bind(done)
            }

            // MARK: - TypedArray Element Load & Store

            private mutating func emitLoadTypedElem(
                storage: IRValue,
                index: IRValue,
                kind: JSTypedElementKind,
                dst: IRValue
            ) {
                let rStor = loadGPR(storage, scratch: .x1, width: .x64)
                let rIdx = loadGPR(index, scratch: .x2, width: .w32)
                switch kind {
                case .int8:
                    let rD = preferredGPR(for: dst, scratch: .x0)
                    asm.ldrsb(rD, base: rStor, index: rIdx, extend: .sxtw, width: .w32)
                    storeGPR(rD, to: dst, width: .w32)
                case .uint8, .uint8Clamped:
                    let rD = preferredGPR(for: dst, scratch: .x0)
                    asm.ldrb(rD, base: rStor, index: rIdx, extend: .sxtw)
                    storeGPR(rD, to: dst, width: .w32)
                case .int16:
                    let rD = preferredGPR(for: dst, scratch: .x0)
                    asm.ldrsh(rD, base: rStor, index: rIdx, extend: .sxtw, scaled: true, width: .w32)
                    storeGPR(rD, to: dst, width: .w32)
                case .uint16:
                    let rD = preferredGPR(for: dst, scratch: .x0)
                    asm.ldrh(rD, base: rStor, index: rIdx, extend: .sxtw, scaled: true)
                    storeGPR(rD, to: dst, width: .w32)
                case .int32:
                    let rD = preferredGPR(for: dst, scratch: .x0)
                    asm.ldr(rD, base: rStor, index: rIdx, extend: .sxtw, scaled: true, width: .w32)
                    storeGPR(rD, to: dst, width: .w32)
                case .uint32:
                    // Zero-extended 32-bit load into x0, then signed 64-bit int -> f64 (exact for 0..<2^32).
                    asm.ldr(.x0, base: rStor, index: rIdx, extend: .sxtw, scaled: true, width: .w32)
                    let dD = preferredFPR(for: dst, scratch: .d0)
                    asm.scvtf(dD, .x0, width: .x64)
                    storeFPR(dD, to: dst)
                case .float32:
                    asm.ldrSingle(.d0, base: rStor, index: rIdx, extend: .sxtw, scaled: true)
                    let dD = preferredFPR(for: dst, scratch: .d0)
                    asm.fcvtSingleToDouble(dD, .d0)
                    storeFPR(dD, to: dst)
                case .float64:
                    let dD = preferredFPR(for: dst, scratch: .d0)
                    asm.ldr(dD, base: rStor, index: rIdx, extend: .sxtw, scaled: true)
                    storeFPR(dD, to: dst)
                case .float16:
                    asm.ldrh(.x0, base: rStor, index: rIdx, extend: .sxtw, scaled: true)
                    emitSaveCallerGPRs()
                    asm.ldr(.x9, base: Self.rRuntime, offset: float16DecodeOffset)
                    asm.blr(.x9)
                    emitRestoreCallerGPRs()
                    storeFPR(.d0, to: dst)
                case .bigInt64, .bigUint64:
                    preconditionFailure("BigInt TypedArray not lowered to loadTypedElem")
                }
            }

            private mutating func emitStoreTypedElem(
                storage: IRValue,
                index: IRValue,
                value: IRValue,
                kind: JSTypedElementKind
            ) {
                let rStor = loadGPR(storage, scratch: .x1, width: .x64)
                let rIdx = loadGPR(index, scratch: .x2, width: .w32)
                switch kind {
                case .int8, .uint8:
                    let rVal = loadGPR(value, scratch: .x0, width: .w32)
                    asm.strb(rVal, base: rStor, index: rIdx, extend: .sxtw)
                case .uint8Clamped:
                    let rVal = loadGPR(value, scratch: .x0, width: .w32)
                    asm.cmp(rVal, imm12: 0, width: .w32)
                    asm.csel(.x0, .xzr, rVal, .lt, width: .w32)
                    asm.movz(.x3, 255, width: .w32)
                    asm.cmp(.x0, .x3, width: .w32)
                    asm.csel(.x0, .x3, .x0, .gt, width: .w32)
                    asm.strb(.x0, base: rStor, index: rIdx, extend: .sxtw)
                case .int16, .uint16:
                    let rVal = loadGPR(value, scratch: .x0, width: .w32)
                    asm.strh(rVal, base: rStor, index: rIdx, extend: .sxtw, scaled: true)
                case .int32:
                    let rVal = loadGPR(value, scratch: .x0, width: .w32)
                    asm.str(rVal, base: rStor, index: rIdx, extend: .sxtw, scaled: true, width: .w32)
                case .uint32:
                    let dVal = loadFPR(value, scratch: .d0)
                    asm.fjcvtzs(.x0, dVal)
                    asm.str(.x0, base: rStor, index: rIdx, extend: .sxtw, scaled: true, width: .w32)
                case .float32:
                    let dVal = loadFPR(value, scratch: .d0)
                    asm.fcvtDoubleToSingle(.d1, dVal)
                    asm.strSingle(.d1, base: rStor, index: rIdx, extend: .sxtw, scaled: true)
                case .float64:
                    let dVal = loadFPR(value, scratch: .d0)
                    asm.str(dVal, base: rStor, index: rIdx, extend: .sxtw, scaled: true)
                case .float16:
                    let dVal = loadFPR(value, scratch: .d0)
                    if dVal != .d0 { asm.fmov(.d0, dVal) }
                    emitSaveCallerGPRs()
                    asm.stp(rStor, rIdx, base: .sp, offset: 0)
                    asm.ldr(.x9, base: Self.rRuntime, offset: float16EncodeOffset)
                    asm.blr(.x9)
                    asm.ldp(.x1, .x2, base: .sp, offset: 0)
                    emitRestoreCallerGPRs()
                    asm.strh(.x0, base: .x1, index: .x2, extend: .sxtw, scaled: true)
                case .bigInt64, .bigUint64:
                    preconditionFailure("BigInt TypedArray not lowered to storeTypedElem")
                }
            }

            // MARK: - Calls & Fallbacks

            @inline(never)
            private mutating func emitCallNativeDirect(
                directPtr: UInt64,
                receiver: IRValue,
                args: [IRValue],
                deoptID: Int,
                dst: IRValue
            ) {
                guard case .taggedSpill(let dstSpillOff) = alloc.location(of: dst) else {
                    preconditionFailure("callNativeDirect dst must be taggedSpill")
                }
                // Stack buffer layout:
                //   [sp + 0]          = tmpResult (16B, initialized to .undefined)
                //   [sp + 16]         = receiver (16B, unretained raw JSValue)
                //   [sp + 32 + k*16]  = args[k]  (16B, unretained raw JSValue)
                let totalSlots = 2 + args.count
                let bufBytes = (totalSlots * 16 + 15) & ~15
                emitFlushSteps()
                emitSaveCallerGPRs()
                emitSubSP(bufBytes)

                // Initialize tmpResult at [sp + 0] to `.undefined` (plain data).
                asm.movz(.x16, 0x00C0, shift: 48)
                asm.stp(.xzr, .x16, base: .sp, offset: 0)

                // Populate raw unretained receiver and args.
                emitStoreRawValueShifted(receiver, spDelta: bufBytes, toSPBaseOffset: 16)
                for (k, arg) in args.enumerated() {
                    emitStoreRawValueShifted(arg, spDelta: bufBytes, toSPBaseOffset: 32 + k * 16)
                }

                // Invoke `@convention(c) JSDirectBody(argsPtr: sp+32, argc, resultPtr: sp, interpreter)`.
                asm.add(.x0, .sp, imm12: 32)
                asm.movImmediate(.x1, Int64(args.count))
                asm.mov(.x2, .sp)
                asm.ldr(.x3, base: Self.rState, offset: jitOffsets.executionState.interpreter)
                asm.movImmediate(.x9, directPtr)
                asm.blr(.x9)

                let okLabel = asm.makeLabel()
                asm.cbnz(.x0, okLabel, width: .w32)
                // Cold retry path: if `stepsRemaining & 63` was low, refill periodic steps and retry once.
                asm.mov(.x0, Self.rState)
                asm.movImmediate(.x1, directPtr)
                asm.add(.x2, .sp, imm12: 32)
                asm.movImmediate(.x3, Int64(args.count))
                asm.mov(.x4, .sp)
                asm.ldr(.x9, base: Self.rRuntime, offset: retryNativeDirectOffset)
                asm.blr(.x9)
                asm.cbnz(.x0, okLabel, width: .w32)
                emitAddSP(bufBytes)
                emitRestoreCallerGPRs()
                emitReloadSteps()
                asm.b(deoptLabel(for: deoptID))

                asm.bind(okLabel)
                // Release previous `dst` value if non-plain (`Int8(tag &+ 0x40) < 0`), then move tmpResult.
                let dstFromShiftedSP = bufBytes + alloc.spOffset(forSpillOffset: dstSpillOff)
                emitSPAddress(into: .x0, spOffset: dstFromShiftedSP)
                asm.ldrb(.x1, base: .x0, offset: jitOffsets.valueWords.tag)
                asm.add(.x1, .x1, imm12: UInt32(JSValueWords.otherTags), width: .w32)
                asm.tst(.x1, bitmask: 0x80, width: .w32)
                let skipClear = asm.makeLabel()
                asm.b(.eq, skipClear)
                asm.ldr(.x9, base: Self.rRuntime, offset: clearValueOffset)
                asm.blr(.x9)
                emitSPAddress(into: .x0, spOffset: dstFromShiftedSP)
                asm.bind(skipClear)
                asm.ldp(.x1, .x2, base: .sp, offset: 0)
                asm.stp(.x1, .x2, base: .x0, offset: 0)

                emitAddSP(bufBytes)
                emitRestoreCallerGPRs()
                emitReloadSteps()
            }

            private mutating func emitCallDirect(
                callee: JSBytecode,
                calleeValue: IRValue?,
                receiver: IRValue,
                args: [IRValue],
                resultReg: Int,
                callWord: Int,
                resumeWord: Int,
                deoptID: Int,
                dst: IRValue
            ) {
                let slowCall = asm.makeLabel()
                let done = asm.makeLabel()
                let snap = fn.deoptSnapshots[deoptID]

                // Direct native Tier-2-to-Tier-2 call fast path (zero allocation, handles recursion like fib!).
                let callerStep = resumeWord - callWord
                if let calleeVal = calleeValue,
                    resultReg >= 0,
                    snap.inlineDepth == 0,
                    callee.isCalledPlainlyOnObjects,
                    callerStep >= 0 && callerStep <= 255
                {
                    let fr = jitOffsets.frame
                    let st = jitOffsets.executionState
                    let fs = jitOffsets.frameStack
                    let bc = jitOffsets.bytecode
                    let fnOff = jitOffsets.function
                    let calleeRegCount = callee.registerCount
                    let calleeParamCount = callee.parameterCount
                    let entrySteps = callee.entrySteps &+ 2
                    let totalWindowRegs = calleeRegCount + 2

                    // Load callee object & resolve native entry: prefer Tier-2 (`jitTier2Entry`),
                    // else fall back to Tier-1 (`jitEntry` + `jitOffsets[0]`).
                    if !callee.isCalledPlainly {
                        // Sloppy callees that use `this` require an `.object` receiver on the plain path.
                        switch receiver.type {
                        case .object:
                            break
                        case .tagged:
                            emitTaggedSlotAddress(into: .x3, value: receiver)
                            asm.ldrb(.x3, base: .x3, offset: jitOffsets.valueWords.tag)
                            asm.cmp(.x3, imm12: UInt32(JSValueWords.objectTag), width: .w32)
                            asm.b(.ne, slowCall)
                        default:
                            asm.b(slowCall)
                        }
                    }
                    emitTaggedSlotAddress(into: .x0, value: calleeVal)
                    asm.ldr(.x0, base: .x0, offset: 0)  // x0 = calleeObj
                    asm.ldr(.x1, base: .x0, offset: fnOff.code)  // x1 = calleeCode
                    let haveNativeTarget = asm.makeLabel()
                    asm.ldr(.x2, base: .x1, offset: bc.jitTier2Entry)  // x2 = targetAddr
                    asm.mov(.x16, .x2)  // x16 = trampolineEntry
                    asm.cbnz(.x2, haveNativeTarget)
                    asm.ldr(.x16, base: .x1, offset: bc.jitEntry)
                    asm.cbz(.x16, slowCall)
                    asm.ldr(.x3, base: .x1, offset: bc.jitOffsets)
                    asm.cbz(.x3, slowCall)
                    asm.ldr(.x3, base: .x3, offset: 0, width: .w32)
                    asm.cmn(.x3, imm12: 1, width: .w32)
                    asm.b(.eq, slowCall)
                    asm.add(.x2, .x16, .x3)
                    asm.bind(haveNativeTarget)
                    // Save `x16 = trampolineEntry` into `[sp+200]` before subsequent checks reuse `x16`.
                    asm.str(.x16, base: .sp, offset: 200)

                    // Check callDepth < maximumCallDepth.
                    asm.ldr(.x3, base: Self.rState, offset: st.callDepth)
                    asm.ldr(.x4, base: Self.rState, offset: st.maximumCallDepth)
                    asm.cmp(.x3, .x4)
                    asm.b(.ge, slowCall)

                    // Check stepsRemaining & 63 >= entrySteps.
                    emitFlushSteps()
                    asm.ldr(.x4, base: Self.rState, offset: st.stepsRemaining)
                    asm.and(.x5, .x4, bitmask: 63)
                    if entrySteps <= 4095 {
                        asm.cmp(.x5, imm12: UInt32(entrySteps))
                    } else {
                        asm.movImmediate(.x6, Int64(entrySteps))
                        asm.cmp(.x5, .x6)
                    }
                    asm.b(.lo, slowCall)

                    // Check frameStack has room for `totalWindowRegs` JSValues and 1 JSFrame.
                    asm.ldr(.x5, base: Self.rState, offset: st.frameStack + fs.registersTop)  // window = oldTop
                    let windowBytes = totalWindowRegs * MemoryLayout<JSValue>.stride
                    if windowBytes <= 4095 {
                        asm.add(.x6, .x5, imm12: UInt32(windowBytes))
                    } else {
                        asm.movImmediate(.x6, Int64(windowBytes))
                        asm.add(.x6, .x5, .x6)
                    }
                    asm.ldr(.x7, base: Self.rState, offset: st.frameStack + fs.registersEnd)
                    asm.cmp(.x6, .x7)
                    asm.b(.hi, slowCall)

                    asm.ldr(.x7, base: Self.rState, offset: st.frameStack + fs.framesTop)
                    asm.ldr(.x16, base: Self.rState, offset: st.frameStack + fs.framesEnd)
                    asm.cmp(.x7, .x16)
                    asm.b(.hs, slowCall)

                    // Fast path committed! Charge steps, update frameStack, populate callee window.
                    if entrySteps <= 4095 {
                        asm.sub(.x4, .x4, imm12: UInt32(entrySteps))
                    } else {
                        asm.movImmediate(.x16, Int64(entrySteps))
                        asm.sub(.x4, .x4, .x16)
                    }
                    asm.str(.x4, base: Self.rState, offset: st.stepsRemaining)

                    // Advance registersTop and framesTop.
                    asm.str(.x6, base: Self.rState, offset: st.frameStack + fs.registersTop)
                    asm.add(.x16, .x7, imm12: UInt32(fr.stride))
                    asm.str(.x16, base: Self.rState, offset: st.frameStack + fs.framesTop)

                    // Initialize all window slots to `undefined` first so ARC copies are safe.
                    asm.movz(.x16, 0x00C0, shift: 48)
                    asm.mov(.x17, .x5)
                    for i in 0..<totalWindowRegs {
                        if i * 16 <= 504 {
                            asm.stp(.xzr, .x16, base: .x17, offset: i * 16)
                        } else {
                            asm.movImmediate(.x4, Int64(i * 16))
                            asm.add(.x4, .x17, .x4)
                            asm.stp(.xzr, .x16, base: .x4, offset: 0)
                        }
                    }

                    // Preserve `x0=calleeObj, x1=calleeCode, x2=targetAddr, x5=window, x7=entered`
                    // in saveArea offsets `[sp+160..<200]` (`[sp+200]` already holds `trampolineEntry`).
                    asm.stp(.x0, .x1, base: .sp, offset: 160)
                    asm.stp(.x2, .x5, base: .sp, offset: 176)
                    asm.str(.x7, base: .sp, offset: 192)

                    // Populate callee window: window[0] = calleeVal, window[1] = receiver, window[2+k] = args[k].
                    // (`emitTaggedCopy` saves/restores `x8..x15` internally.)
                    emitTaggedSlotAddress(into: .x1, value: calleeVal)
                    asm.mov(.x0, .x5)
                    emitTaggedCopy(dstAddr: .x0, srcAddr: .x1)

                    asm.ldr(.x5, base: .sp, offset: 184)  // reload window
                    asm.add(.x6, .x5, imm12: 16)
                    emitMaterializeValue(receiver, toDstAddr: .x6)

                    let copyCount = min(args.count, calleeParamCount)
                    for k in 0..<copyCount {
                        asm.ldr(.x5, base: .sp, offset: 184)
                        let off = (2 + k) * 16
                        if off <= 4095 {
                            asm.add(.x6, .x5, imm12: UInt32(off))
                        } else {
                            asm.movImmediate(.x6, Int64(off))
                            asm.add(.x6, .x5, .x6)
                        }
                        emitMaterializeValue(args[k], toDstAddr: .x6)
                    }

                    // Reload saved pointers and fill `entered` JSFrame (`flags = .isGetter` so it owns
                    // its full `[fn, this, regs...]` window above callerTop).
                    asm.ldp(.x0, .x1, base: .sp, offset: 160)  // x0=calleeObj, x1=calleeCode
                    asm.ldp(.x2, .x5, base: .sp, offset: 176)  // x2=targetAddr, x5=window
                    asm.ldr(.x7, base: .sp, offset: 192)  // x7=entered

                    // caller->instruction = rootCode.words + callWord
                    asm.ldr(.x4, base: Self.rFrame, offset: fr.code)
                    asm.ldr(.x4, base: .x4, offset: bc.words)
                    let callByteOff = callWord * MemoryLayout<Int32>.stride
                    if callByteOff <= 4095 {
                        asm.add(.x4, .x4, imm12: UInt32(callByteOff))
                    } else {
                        asm.movImmediate(.x16, Int64(callByteOff))
                        asm.add(.x4, .x4, .x16)
                    }
                    asm.str(.x4, base: Self.rFrame, offset: fr.instruction)

                    // entered->registers = window + 32 (window - functionRegister)
                    asm.add(.x6, .x5, imm12: 32)
                    asm.str(.x6, base: .x7, offset: fr.registers)
                    // entered->scope = calleeObj.closureRef
                    asm.ldr(.x6, base: .x0, offset: fnOff.closureRef)
                    asm.str(.x6, base: .x7, offset: fr.scope)
                    // entered->instruction = calleeCode.words
                    asm.ldr(.x6, base: .x1, offset: bc.words)
                    asm.str(.x6, base: .x7, offset: fr.instruction)
                    // entered->scopeDepth = 0
                    asm.str(.xzr, base: .x7, offset: fr.scopeDepth, width: .w32)
                    // entered->flags = .isGetter (128)
                    asm.movz(.x6, UInt16(JSFrame.Flags.isGetter.rawValue), width: .w32)
                    asm.strh(.x6, base: .x7, offset: fr.flags)
                    // entered->callerIsStrict = state->strict
                    asm.ldrb(.x6, base: Self.rState, offset: st.strict)
                    asm.strb(.x6, base: .x7, offset: fr.callerIsStrict)
                    // entered->callerStep = callerStep
                    asm.movz(.x6, UInt16(callerStep), width: .w32)
                    asm.strb(.x6, base: .x7, offset: fr.callerStep)
                    // entered->callerTop = window
                    asm.str(.x5, base: .x7, offset: fr.callerTop)
                    // entered->result = rRegs + resultReg * 16
                    let resByteOff = resultReg * MemoryLayout<JSValue>.stride
                    if resByteOff <= 4095 {
                        asm.add(.x6, Self.rRegs, imm12: UInt32(resByteOff))
                    } else {
                        asm.movImmediate(.x6, Int64(resByteOff))
                        asm.add(.x6, Self.rRegs, .x6)
                    }
                    asm.str(.x6, base: .x7, offset: fr.result)
                    // entered->code = calleeCode
                    asm.str(.x1, base: .x7, offset: fr.code)
                    // entered->caller = rFrame
                    asm.str(Self.rFrame, base: .x7, offset: fr.caller)
                    // entered->sourceDepth = state->sourceDepth
                    asm.ldr(.x6, base: Self.rState, offset: st.sourceDepth)
                    asm.str(.x6, base: .x7, offset: fr.sourceDepth)
                    // entered->callerNativeResume = nil
                    asm.str(.xzr, base: .x7, offset: fr.callerNativeResume)

                    // Update ExecutionState: callDepth += 1, strict = calleeCode.strict, frame = entered.
                    asm.ldr(.x6, base: Self.rState, offset: st.callDepth)
                    asm.add(.x6, .x6, imm12: 1)
                    asm.str(.x6, base: Self.rState, offset: st.callDepth)
                    asm.ldrb(.x6, base: .x1, offset: bc.strict)
                    asm.strb(.x6, base: Self.rState, offset: st.strict)
                    asm.str(.x7, base: Self.rState, offset: st.frame)

                    // Invoke callee's Tier-2 entry directly for shallow recursion (`callDepth <= 24`);
                    // for deeper calls, hand off flatly to `executeJITLoop` to preserve O(1) native stack.
                    emitSaveCallerGPRs()
                    let flatHandoff = asm.makeLabel()
                    let nonNormalReturn = asm.makeLabel()
                    asm.ldr(.x6, base: Self.rState, offset: st.callDepth)
                    asm.cmp(.x6, imm12: 24)
                    asm.b(.gt, flatHandoff)

                    asm.ldr(.x16, base: .sp, offset: 200)  // trampolineEntry (Tier-2 or Tier-1)
                    asm.mov(.x0, Self.rState)
                    asm.mov(.x1, .x7)  // entered frame
                    // x2 already holds targetAddr
                    asm.mov(.x3, Self.rOutFrame)
                    asm.mov(.x4, Self.rOutPC)
                    asm.mov(.x5, Self.rRuntime)
                    asm.blr(.x16)

                    // Check normal return to THIS caller at `resumeWord`:
                    // `w0 != 0 && *outFrame == rFrame && *outPC == rootCode.words + resumeWord`.
                    asm.cbz(.x0, nonNormalReturn, width: .w32)
                    asm.ldr(.x1, base: Self.rOutFrame, offset: 0)
                    asm.cmp(.x1, Self.rFrame)
                    asm.b(.ne, nonNormalReturn)
                    asm.ldr(.x1, base: Self.rOutPC, offset: 0)
                    asm.ldr(.x2, base: Self.rFrame, offset: fr.code)
                    asm.ldr(.x2, base: .x2, offset: bc.words)
                    let resumeByteOff = resumeWord * MemoryLayout<Int32>.stride
                    if resumeByteOff <= 4095 {
                        asm.add(.x2, .x2, imm12: UInt32(resumeByteOff))
                    } else {
                        asm.movImmediate(.x3, Int64(resumeByteOff))
                        asm.add(.x2, .x2, .x3)
                    }
                    asm.cmp(.x1, .x2)
                    asm.b(.ne, nonNormalReturn)

                    // Fast normal return! Restore x8..x15 BEFORE `emitTaggedCopy` (which saves/restores
                    // `x8..x15` internally around `copyValueSlow`), then copy `rRegs[resultReg]` -> `dst`.
                    emitRestoreCallerGPRs()
                    emitReloadSteps()
                    if resByteOff <= 4095 {
                        asm.add(.x1, Self.rRegs, imm12: UInt32(resByteOff))
                    } else {
                        asm.movImmediate(.x1, Int64(resByteOff))
                        asm.add(.x1, Self.rRegs, .x1)
                    }
                    emitTaggedSlotAddress(into: .x0, value: dst)
                    emitTaggedCopy(dstAddr: .x0, srcAddr: .x1)
                    asm.b(done)

                    // Deep-call flat handoff: return `(entered, calleeCode.words)` to `executeJITLoop`
                    // after materializing caller's live registers into `rFrame->registers`.
                    asm.bind(flatHandoff)
                    asm.str(.x7, base: Self.rOutFrame, offset: 0)
                    asm.ldr(.x2, base: .x1, offset: bc.words)
                    asm.str(.x2, base: Self.rOutPC, offset: 0)
                    asm.movz(.x0, 1, width: .w32)

                    // Cold non-normal return (callee deopted, suspended, threw, or deep flat handoff):
                    // If `*outFrame != nil`, materialize caller's live registers into `rFrame->registers`
                    // (skipping `resultReg` which the suspended callee will populate upon return!) before
                    // unwinding back to `executeJITLoop`.
                    asm.bind(nonNormalReturn)
                    let skipMat = asm.makeLabel()
                    // Save return Bool in callee-saved x19 (`rState`, no longer needed on exit).
                    asm.mov(.x19, .x0)
                    asm.ldr(.x1, base: Self.rOutFrame, offset: 0)
                    asm.cbz(.x1, skipMat)
                    // Populate remaining saveArea fields (x8..x15 are already saved in [sp+64..<128]!).
                    asm.stp(.x20, .x21, base: .sp, offset: 160)
                    asm.stp(.x22, .x23, base: .sp, offset: 176)
                    asm.stp(.x24, .x25, base: .sp, offset: 192)
                    asm.stp(.x26, .x27, base: .sp, offset: 208)
                    asm.add(.x2, .sp, imm12: UInt32(JSJITDeoptSaveArea.byteSize))
                    asm.str(.x2, base: .sp, offset: JSJITDeoptSaveArea.spillBaseOffset)
                    asm.stp(.d8, .d9, base: .sp, offset: 304)
                    asm.stp(.d10, .d11, base: .sp, offset: 320)
                    asm.stp(.d12, .d13, base: .sp, offset: 336)
                    asm.stp(.d14, .d15, base: .sp, offset: 352)
                    asm.mov(.x0, Self.rFrame)
                    asm.movImmediate(.x1, UInt64(deoptPointIndex(for: deoptID)))
                    asm.mov(.x2, .sp)
                    asm.movImmediate(.x3, Int64(resultReg))
                    asm.ldr(.x9, base: Self.rRuntime, offset: materializeCallerOffset)
                    asm.blr(.x9)
                    asm.bind(skipMat)
                    asm.mov(.x0, .x19)
                    asm.b(epiloguePreserveX0)
                }

                // Slow / general call path via `tier2CallGeneric`.
                asm.bind(slowCall)
                if let calleeVal = calleeValue {
                    emitCallGeneric(
                        callee: calleeVal,
                        receiver: receiver,
                        args: args,
                        isMethod: true,
                        nameIndex: nil,
                        readCacheIndex: nil,
                        callWord: callWord,
                        deoptID: deoptID,
                        dst: dst
                    )
                } else {
                    // Getter `callDirect` without an explicit `calleeValue` -> deopt cleanly to interpreter.
                    asm.b(deoptLabel(for: deoptID))
                }
                asm.bind(done)
            }

            private mutating func emitCallGeneric(
                callee: IRValue,
                receiver: IRValue,
                args: [IRValue],
                isMethod: Bool,
                nameIndex: Int?,
                readCacheIndex: Int?,
                callWord: Int,
                deoptID: Int,
                dst: IRValue
            ) {
                let snap = fn.deoptSnapshots[deoptID]
                if snap.inlineDepth > 0 {
                    // Call inside an inlined callee: deopt cleanly so callee frame is materialized.
                    asm.b(deoptLabel(for: deoptID))
                    return
                }

                // Avoid unbounded native stack growth via synchronous `interpreter.call` during deep recursion.
                asm.ldr(.x0, base: Self.rState, offset: jitOffsets.executionState.callDepth)
                asm.cmp(.x0, imm12: 24)
                asm.b(.ge, deoptLabel(for: deoptID))

                // Allocate temporary stack buffer: `[JSJITTier2CallDesc (48B padded to 48B), window ((args.count + 2) * 16B)]`.
                let descSize = (MemoryLayout<JSJITTier2CallDesc>.stride + 15) & ~15
                let windowCount = args.count + 2
                let windowBytes = windowCount * MemoryLayout<JSValue>.stride
                let tempBytes = (descSize + windowBytes + 15) & ~15

                // Save x8..x15 BEFORE adjusting sp!
                emitFlushSteps()
                emitSaveCallerGPRs()

                // Materialize pointers into saveArea scratch before moving sp!
                // Actually: we can materialize values from sp + tempBytes, OR much cleaner:
                // Save `origSP` in `x14` (already saved in saveArea!) — no, x14 could be needed if
                // an operand is in x14! Instead: load operands FIRST or use `rFrame`?
                // Wait: every `emitMaterializeValue` reads from `alloc.spOffset` relative to `sp`!
                // If we sub `sp`, `alloc.spOffset` shifts by `tempBytes`!
                // Even simpler: use `x15`? NO! `x15` is allocatable!
                // Wait: `emitSaveCallerGPRs()` ALREADY saved `x8..x15` into `[sp, #64..<128]`.
                // What about `x16`, `x17`, `x0..x7`? Better yet: we have `fp` (`x29`) pointing at
                // `origSP + calleeSaveOffset`!! Wait — our `emitTaggedSlotAddress` uses `sp`, NOT `fp`!
                // So just copy `callee`, `receiver`, `args` into a scratch stack area ONLY after
                // saving nothing? No! Just compute every arg's `JSValue` BEFORE `sub sp`, OR write
                // directly into `sp - tempBytes`? No, on ARM64 macOS NEVER write below `sp` (red zone is 128B, not safe across calls!).
                // Instead, allocate a small temporary `sp` frame AND read from `sp + tempBytes`?
                // Wait: `alloc.locations` ONLY stores `spOffset` relative to `origSP`. If we restore
                // `x8..x15` before copying args — NO, we only need to copy values from `origSP` into
                // `[newSP + descSize + k*16]`! Look how easy that is:
                // 1. Copy `callee`, `receiver`, `args` into `newSP` by using a tiny helper `emitMaterializeFromOrigSP`
                //    where `origSP = sp + tempBytes` (pass `spDelta: tempBytes`)!
                //    Since `x8..x15` are STILL INTACT until we actually do `blr`, we save `x8..x15`
                //    into `[origSP + 64..<128]` right before `blr`!
                emitSubSP(tempBytes)
                // Initialize window slots `[sp + descSize ..< sp + descSize + windowBytes]` to `undefined`.
                asm.movz(.x16, 0x00C0, shift: 48)
                if descSize <= 4095 {
                    asm.add(.x6, .sp, imm12: UInt32(descSize))
                } else {
                    asm.movImmediate(.x6, Int64(descSize))
                    asm.add(.x6, .sp, .x6)
                }
                for k in 0..<windowCount {
                    if k * 16 <= 504 {
                        asm.stp(.xzr, .x16, base: .x6, offset: k * 16)
                    } else {
                        asm.movImmediate(.x7, Int64(k * 16))
                        asm.add(.x7, .x6, .x7)
                        asm.stp(.xzr, .x16, base: .x7, offset: 0)
                    }
                }

                // Populate window[0] = callee, window[1] = receiver, window[2+k] = args[k].
                emitMaterializeValueShifted(callee, spDelta: tempBytes, toSPBaseOffset: descSize)
                emitMaterializeValueShifted(receiver, spDelta: tempBytes, toSPBaseOffset: descSize + 16)
                for (k, arg) in args.enumerated() {
                    emitMaterializeValueShifted(
                        arg,
                        spDelta: tempBytes,
                        toSPBaseOffset: descSize + (2 + k) * 16
                    )
                }

                // Fill `JSJITTier2CallDesc` at `[sp + 0]`.
                let windowPtrOff = MemoryLayout<JSJITTier2CallDesc>.offset(of: \.windowPtr)!
                let dstPtrOff = MemoryLayout<JSJITTier2CallDesc>.offset(of: \.dstPtr)!
                let pcOff = MemoryLayout<JSJITTier2CallDesc>.offset(of: \.pc)!
                let argCountOff = MemoryLayout<JSJITTier2CallDesc>.offset(of: \.argCount)!
                let nameIndexOff = MemoryLayout<JSJITTier2CallDesc>.offset(of: \.nameIndex)!
                let readCacheIndexOff = MemoryLayout<JSJITTier2CallDesc>.offset(of: \.readCacheIndex)!
                let isMethodOff = MemoryLayout<JSJITTier2CallDesc>.offset(of: \.isMethod)!

                // windowPtr = sp + descSize
                emitSPAddress(into: .x0, spOffset: descSize)
                asm.str(.x0, base: .sp, offset: windowPtrOff)
                // dstPtr = origSP + dstSpOffset = sp + tempBytes + dstSpOffset
                guard case .taggedSpill(let dstSpillOff) = alloc.location(of: dst) else {
                    preconditionFailure("callGeneric dst must be taggedSpill")
                }
                emitSPAddress(into: .x0, spOffset: tempBytes + alloc.spOffset(forSpillOffset: dstSpillOff))
                asm.str(.x0, base: .sp, offset: dstPtrOff)
                // pc = rootCode.words + callWord
                asm.ldr(.x0, base: Self.rFrame, offset: jitOffsets.frame.code)
                asm.ldr(.x0, base: .x0, offset: jitOffsets.bytecode.words)
                let callByteOff = callWord * MemoryLayout<Int32>.stride
                if callByteOff <= 4095 {
                    asm.add(.x0, .x0, imm12: UInt32(callByteOff))
                } else {
                    asm.movImmediate(.x1, Int64(callByteOff))
                    asm.add(.x0, .x0, .x1)
                }
                asm.str(.x0, base: .sp, offset: pcOff)
                asm.movImmediate(.x0, Int64(args.count))
                asm.str(.x0, base: .sp, offset: argCountOff, width: .w32)
                asm.movImmediate(.x0, Int64(nameIndex ?? -1))
                asm.str(.x0, base: .sp, offset: nameIndexOff, width: .w32)
                asm.movImmediate(.x0, Int64(readCacheIndex ?? -1))
                asm.str(.x0, base: .sp, offset: readCacheIndexOff, width: .w32)
                asm.movz(.x0, isMethod ? 1 : 0, width: .w32)
                asm.strb(.x0, base: .sp, offset: isMethodOff)

                // Call `tier2CallGeneric(state, frame, &desc, outFrame, outPC)`.
                // `tier2CallGeneric` releases all non-plain slots in `window` via `defer` before returning.
                asm.mov(.x0, Self.rState)
                asm.mov(.x1, Self.rFrame)
                asm.mov(.x2, .sp)
                asm.mov(.x3, Self.rOutFrame)
                asm.mov(.x4, Self.rOutPC)
                asm.ldr(.x9, base: Self.rRuntime, offset: callGenericOffset)
                asm.blr(.x9)

                emitAddSP(tempBytes)

                let ok = asm.makeLabel()
                asm.cbnz(.x0, ok, width: .w32)
                asm.ldr(.x9, base: Self.rOutFrame, offset: 0)
                asm.cbz(.x9, epilogueFalse)
                asm.b(epilogueTrue)
                asm.bind(ok)
                emitRestoreCallerGPRs()
                emitReloadSteps()
            }

            /// Stores raw unretained 16-byte `JSValue` words of `value` into `[sp + dstOffset]`
            /// when `sp` is temporarily shifted down by `spDelta`. Used by `allocObject` where the
            /// runtime helper copies reference-free values directly and retains heap values once
            /// while all caller operands remain live.
            private mutating func emitStoreRawValueShifted(
                _ value: IRValue,
                spDelta: Int,
                toSPBaseOffset dstOffset: Int
            ) {
                emitSPAddress(into: .x5, spOffset: dstOffset)
                switch value.type {
                case .int32:
                    let r: ARM64Reg
                    switch alloc.location(of: value) {
                    case .gpr(let reg): r = reg
                    case .scalarSpill(let off):
                        emitLoad32SP(.x0, spOffset: spDelta + alloc.spOffset(forSpillOffset: off))
                        r = .x0
                    default: preconditionFailure("invalid int32 loc")
                    }
                    asm.scvtf(.d0, r, width: .w32)
                    asm.movz(.x1, UInt16(JSValueWords.numberTag), shift: 48)
                    asm.str(.d0, base: .x5, offset: 0)
                    asm.str(.x1, base: .x5, offset: 8)
                case .float64:
                    let d: ARM64FPReg
                    switch alloc.location(of: value) {
                    case .fpr(let reg): d = reg
                    case .scalarSpill(let off):
                        emitLoadFPSP(.d0, spOffset: spDelta + alloc.spOffset(forSpillOffset: off))
                        d = .d0
                    default: preconditionFailure("invalid f64 loc")
                    }
                    asm.movz(.x1, UInt16(JSValueWords.numberTag), shift: 48)
                    asm.str(d, base: .x5, offset: 0)
                    asm.str(.x1, base: .x5, offset: 8)
                case .bool:
                    let r: ARM64Reg
                    switch alloc.location(of: value) {
                    case .gpr(let reg): r = reg
                    case .scalarSpill(let off):
                        emitLoad32SP(.x0, spOffset: spDelta + alloc.spOffset(forSpillOffset: off))
                        r = .x0
                    default: preconditionFailure("invalid bool loc")
                    }
                    asm.uxtb(.x0, r)
                    asm.movz(.x1, UInt16(JSValueWords.booleanTag), shift: 48)
                    asm.stp(.x0, .x1, base: .x5, offset: 0)
                case .tagged, .object, .string:
                    guard case .taggedSpill(let off) = alloc.location(of: value) else {
                        preconditionFailure("expected taggedSpill")
                    }
                    emitSPAddress(into: .x1, spOffset: spDelta + alloc.spOffset(forSpillOffset: off))
                    asm.ldp(.x3, .x4, base: .x1, offset: 0)
                    asm.stp(.x3, .x4, base: .x5, offset: 0)
                case .borrowedObj:
                    let r: ARM64Reg
                    switch alloc.location(of: value) {
                    case .gpr(let reg): r = reg
                    case .scalarSpill(let off):
                        emitLoad64SP(.x0, spOffset: spDelta + alloc.spOffset(forSpillOffset: off))
                        r = .x0
                    default: preconditionFailure("invalid borrowedObj loc")
                    }
                    asm.movz(.x1, UInt16(JSValueWords.objectTag), shift: 48)
                    asm.stp(r, .x1, base: .x5, offset: 0)
                case .rawPtr:
                    preconditionFailure("cannot materialize rawPtr \(value)")
                }
            }

            /// Materializes `value` into `[sp + dstOffset]` when `sp` is temporarily shifted down by `spDelta`.
            /// Reads GPRs from their live registers (or `[sp + spDelta + spillOff]`) and tagged values
            /// from `[sp + spDelta + taggedSpOff]`.
            private mutating func emitMaterializeValueShifted(
                _ value: IRValue,
                spDelta: Int,
                toSPBaseOffset dstOffset: Int
            ) {
                emitSPAddress(into: .x5, spOffset: dstOffset)
                switch value.type {
                case .int32:
                    let r: ARM64Reg
                    switch alloc.location(of: value) {
                    case .gpr(let reg): r = reg
                    case .scalarSpill(let off):
                        emitLoad32SP(.x0, spOffset: spDelta + alloc.spOffset(forSpillOffset: off))
                        r = .x0
                    default: preconditionFailure("invalid int32 loc")
                    }
                    asm.scvtf(.d0, r, width: .w32)
                    asm.movz(.x1, UInt16(JSValueWords.numberTag), shift: 48)
                    asm.str(.d0, base: .x5, offset: 0)
                    asm.str(.x1, base: .x5, offset: 8)
                case .float64:
                    let d: ARM64FPReg
                    switch alloc.location(of: value) {
                    case .fpr(let reg): d = reg
                    case .scalarSpill(let off):
                        emitLoadFPSP(.d0, spOffset: spDelta + alloc.spOffset(forSpillOffset: off))
                        d = .d0
                    default: preconditionFailure("invalid f64 loc")
                    }
                    asm.movz(.x1, UInt16(JSValueWords.numberTag), shift: 48)
                    asm.str(d, base: .x5, offset: 0)
                    asm.str(.x1, base: .x5, offset: 8)
                case .bool:
                    let r: ARM64Reg
                    switch alloc.location(of: value) {
                    case .gpr(let reg): r = reg
                    case .scalarSpill(let off):
                        emitLoad32SP(.x0, spOffset: spDelta + alloc.spOffset(forSpillOffset: off))
                        r = .x0
                    default: preconditionFailure("invalid bool loc")
                    }
                    asm.uxtb(.x0, r)
                    asm.movz(.x1, UInt16(JSValueWords.booleanTag), shift: 48)
                    asm.stp(.x0, .x1, base: .x5, offset: 0)
                case .tagged, .object, .string:
                    guard case .taggedSpill(let off) = alloc.location(of: value) else {
                        preconditionFailure("expected taggedSpill")
                    }
                    emitSPAddress(into: .x1, spOffset: spDelta + alloc.spOffset(forSpillOffset: off))
                    // Window slot at [x5] is already initialized to undefined (plain).
                    // Note: x8..x15 are already saved in [origSP + 64..<128] by caller, so if we
                    // call `copyValueSlow`, we must NOT clobber live x8..x15 that haven't been read yet!
                    // Simply save/restore x8..x15 around copyValueSlow in `[sp + spDelta + 64..<128]`?
                    // Better: only call `copyValueSlow` if src is non-plain, and reload x8..x15 from
                    // `[sp + spDelta + 64..<128]` immediately after!
                    let slowCopy = asm.makeLabel()
                    let done = asm.makeLabel()
                    asm.ldrb(.x4, base: .x1, offset: jitOffsets.valueWords.tag)
                    asm.add(.x4, .x4, imm12: UInt32(JSValueWords.otherTags), width: .w32)
                    asm.tst(.x4, bitmask: 0x80, width: .w32)
                    asm.b(.ne, slowCopy)
                    asm.ldp(.x3, .x4, base: .x1, offset: 0)
                    asm.stp(.x3, .x4, base: .x5, offset: 0)
                    asm.b(done)
                    asm.bind(slowCopy)
                    asm.mov(.x0, .x5)
                    asm.ldr(.x9, base: Self.rRuntime, offset: copyValueSlowOffset)
                    asm.blr(.x9)
                    // Restore saved caller-saved GPRs from origSP saveArea so subsequent args in GPRs remain intact!
                    if !usedCallerGPRPairs.isEmpty {
                        emitSPAddress(into: .x16, spOffset: spDelta)
                        for (r1, r2, off) in usedCallerGPRPairs {
                            asm.ldp(r1, r2, base: .x16, offset: off)
                        }
                    }
                    asm.bind(done)
                case .rawPtr, .borrowedObj:
                    preconditionFailure("cannot materialize \(value.type)")
                }
            }

            /// Inline cached lookup for `.getVariable` / `.getCallVariable` (fixed lexical binding or
            /// cached global slot), copying the found `JSValue` directly into `dst` without calling
            /// `performOne`. Branches to `miss` on cache miss or uninitialized binding.
            private mutating func emitInlineVariableLoad(
                varCode: JSBytecode? = nil,
                varOffset: Int,
                globalOnly: Bool = false,
                scopeOwner: IRValue? = nil,
                dst: IRValue,
                miss: ARM64Assembler.Label
            ) {
                let env = jitOffsets.environmentCache
                let scope = jitOffsets.scope
                let state = jitOffsets.executionState
                let obj = jitOffsets.object
                let sourceCode = varCode ?? fn.rootCode
                let cachePtr = UnsafeRawPointer(sourceCode.variables.start) + varOffset
                let checkTarget = asm.makeLabel()
                let walkLoop = asm.makeLabel()
                let tryGlobal = asm.makeLabel()
                let copyValue = asm.makeLabel()

                asm.movImmediate(.x0, cachePtr)

                if !globalOnly {
                    // 1. Fixed lexical binding lookup -> x4 = &binding.value
                    asm.ldr(.x1, base: .x0, offset: env.fixedStart)
                    asm.cbz(.x1, tryGlobal)
                    if let owner = scopeOwner {
                        emitLoadObjectPtr(into: .x2, value: owner)
                        asm.ldr(.x2, base: .x2, offset: jitOffsets.function.closureRef)
                    } else {
                        asm.ldr(.x2, base: Self.rFrame, offset: jitOffsets.frame.scope)
                    }
                    asm.cbz(.x2, tryGlobal)
                    asm.ldr(.x3, base: .x0, offset: env.distance, width: .w32)
                    asm.cmp(.x3, imm12: 0, width: .w32)
                    asm.b(.le, checkTarget)
                    asm.ldr(.x4, base: .x2, offset: scope.layoutID)
                    asm.cmp(.x4, .x1)
                    asm.b(.ne, tryGlobal)
                    asm.bind(walkLoop)
                    asm.ldr(.x2, base: .x2, offset: scope.parentRef)
                    asm.cbz(.x2, tryGlobal)
                    asm.subs(.x3, .x3, imm12: 1, width: .w32)
                    asm.b(.gt, walkLoop)
                    asm.bind(checkTarget)
                    asm.ldr(.x4, base: .x2, offset: scope.layoutID)
                    asm.ldr(.x5, base: .x0, offset: env.targetLayout)
                    asm.cmp(.x4, .x5)
                    asm.b(.ne, tryGlobal)
                    asm.ldrb(.x4, base: .x2, offset: scope.bindingsIsFixed)
                    asm.cbz(.x4, tryGlobal, width: .w32)
                    asm.ldr(.x4, base: .x2, offset: scope.bindingsValues)
                    asm.cbz(.x4, tryGlobal)
                    asm.ldr(.x5, base: .x0, offset: env.slot, width: .w32)
                    asm.add(.x4, .x4, .x5, shift: .lsl, amount: 4)
                    asm.ldrb(.x1, base: .x4, offset: jitOffsets.binding.flags)
                    asm.tst(.x1, bitmask: UInt64(JSScope.Binding.Flags.initialized.rawValue), width: .w32)
                    asm.b(.eq, miss)
                    asm.b(copyValue)
                }

                // 2. Cached global-object property slot -> x4 = &global.slots[slot]
                asm.bind(tryGlobal)
                asm.ldrb(.x1, base: .x0, offset: env.isGlobal)
                asm.cbz(.x1, miss, width: .w32)
                asm.ldr(.x1, base: .x0, offset: env.generalLayout)
                asm.cbz(.x1, miss)
                asm.ldr(.x2, base: .x0, offset: env.generalEpoch)
                asm.ldr(.x3, base: Self.rState, offset: state.bindingEpoch)
                asm.cmp(.x2, .x3)
                asm.b(.ne, miss)
                if !globalOnly {
                    asm.ldr(.x2, base: Self.rFrame, offset: jitOffsets.frame.scope)
                    asm.ldr(.x3, base: .x2, offset: scope.layoutID)
                    asm.cmp(.x1, .x3)
                    asm.b(.ne, miss)
                }
                asm.ldr(.x2, base: Self.rState, offset: state.globalObject)
                asm.ldr(.x3, base: .x2, offset: obj.shapeID, width: .w32)
                asm.ldr(.x5, base: .x0, offset: env.globalPlaceShape, width: .w32)
                asm.cmp(.x3, .x5, width: .w32)
                asm.b(.ne, miss)
                asm.ldr(.x5, base: .x0, offset: env.globalPlaceSlot, width: .w32)
                asm.ldr(.x4, base: .x2, offset: obj.slots)
                asm.add(.x4, .x4, .x5, shift: .lsl, amount: 4)

                // 3. Copy `JSValue` from [x4] into `dst` tagged slot.
                asm.bind(copyValue)
                emitTaggedSlotAddress(into: .x5, value: dst)
                emitTaggedCopy(dstAddr: .x5, srcAddr: .x4)
            }

            private mutating func emitInlineVariableStore(
                varCode: JSBytecode? = nil,
                varOffset: Int,
                globalOnly: Bool = false,
                scopeOwner: IRValue? = nil,
                value: IRValue,
                miss: ARM64Assembler.Label
            ) {
                let env = jitOffsets.environmentCache
                let scope = jitOffsets.scope
                let state = jitOffsets.executionState
                let obj = jitOffsets.object
                let sourceCode = varCode ?? fn.rootCode
                let cachePtr = UnsafeRawPointer(sourceCode.variables.start) + varOffset
                let checkTarget = asm.makeLabel()
                let walkLoop = asm.makeLabel()
                let tryGlobal = asm.makeLabel()
                let writeGlobal = asm.makeLabel()
                let doneStore = asm.makeLabel()

                asm.movImmediate(.x0, cachePtr)

                if !globalOnly {
                    // 1. Fixed lexical binding lookup -> x4 = &binding.value
                    asm.ldr(.x1, base: .x0, offset: env.fixedStart)
                    asm.cbz(.x1, tryGlobal)
                    if let owner = scopeOwner {
                        emitLoadObjectPtr(into: .x2, value: owner)
                        asm.ldr(.x2, base: .x2, offset: jitOffsets.function.closureRef)
                    } else {
                        asm.ldr(.x2, base: Self.rFrame, offset: jitOffsets.frame.scope)
                    }
                    asm.cbz(.x2, tryGlobal)
                    asm.ldr(.x3, base: .x0, offset: env.distance, width: .w32)
                    asm.cmp(.x3, imm12: 0, width: .w32)
                    asm.b(.le, checkTarget)
                    asm.ldr(.x4, base: .x2, offset: scope.layoutID)
                    asm.cmp(.x4, .x1)
                    asm.b(.ne, tryGlobal)
                    asm.bind(walkLoop)
                    asm.ldr(.x2, base: .x2, offset: scope.parentRef)
                    asm.cbz(.x2, tryGlobal)
                    asm.subs(.x3, .x3, imm12: 1, width: .w32)
                    asm.b(.gt, walkLoop)
                    asm.bind(checkTarget)
                    asm.ldr(.x4, base: .x2, offset: scope.layoutID)
                    asm.ldr(.x5, base: .x0, offset: env.targetLayout)
                    asm.cmp(.x4, .x5)
                    asm.b(.ne, tryGlobal)
                    asm.ldrb(.x4, base: .x2, offset: scope.bindingsIsFixed)
                    asm.cbz(.x4, tryGlobal, width: .w32)
                    asm.ldr(.x4, base: .x2, offset: scope.bindingsValues)
                    asm.cbz(.x4, tryGlobal)
                    asm.ldr(.x5, base: .x0, offset: env.slot, width: .w32)
                    asm.add(.x4, .x4, .x5, shift: .lsl, amount: 4)
                    // Writable iff initialized (bit 0) AND mutable (bit 1) -> `(flags & 3) == 3`.
                    // Note: `JSScope.Binding.flags` lives in byte 15 of the 16-byte binding, so
                    // preserve and restore byte 15 across `emitMaterializeValue`.
                    asm.ldrb(.x1, base: .x4, offset: jitOffsets.binding.flags)
                    asm.and(.x2, .x1, bitmask: 3, width: .w32)
                    asm.cmp(.x2, imm12: 3, width: .w32)
                    asm.b(.ne, miss)
                    asm.stp(.x4, .x1, base: .sp, offset: 160)
                    asm.mov(.x6, .x4)
                    emitMaterializeValue(value, toDstAddr: .x6)
                    asm.ldp(.x4, .x1, base: .sp, offset: 160)
                    asm.strb(.x1, base: .x4, offset: jitOffsets.binding.flags)
                    asm.b(doneStore)
                }

                // 2. Cached global-object write slot -> x4 = &global.slots[slot]
                asm.bind(tryGlobal)
                asm.ldrb(.x1, base: .x0, offset: env.isGlobal)
                asm.cbz(.x1, miss, width: .w32)
                asm.ldr(.x1, base: .x0, offset: env.generalLayout)
                asm.cbz(.x1, miss)
                asm.ldr(.x2, base: .x0, offset: env.generalEpoch)
                asm.ldr(.x3, base: Self.rState, offset: state.bindingEpoch)
                asm.cmp(.x2, .x3)
                asm.b(.ne, miss)
                if !globalOnly && scopeOwner == nil {
                    asm.ldr(.x2, base: Self.rFrame, offset: jitOffsets.frame.scope)
                    asm.ldr(.x3, base: .x2, offset: scope.layoutID)
                    asm.cmp(.x1, .x3)
                    asm.b(.ne, miss)
                }
                asm.ldr(.x2, base: Self.rState, offset: state.globalObject)
                asm.ldr(.x3, base: .x2, offset: obj.shapeID, width: .w32)
                asm.ldr(.x5, base: .x0, offset: env.globalWritePlaceShape, width: .w32)
                asm.cmp(.x3, .x5, width: .w32)
                asm.b(.ne, miss)
                asm.ldr(.x5, base: .x0, offset: env.globalWritePlaceSlot, width: .w32)
                asm.ldr(.x4, base: .x2, offset: obj.slots)
                asm.add(.x4, .x4, .x5, shift: .lsl, amount: 4)

                // 3. Store `value` into global slot [x4] (full 16-byte JSValue, no flags byte).
                asm.bind(writeGlobal)
                asm.mov(.x6, .x4)
                emitMaterializeValue(value, toDstAddr: .x6)
                asm.bind(doneStore)
            }

            private enum PrivateAccessKind {
                case get(dst: IRValue)
                case set(value: IRValue)
                case has(dst: IRValue)
            }

            private mutating func emitPrivateAccess(
                kind: PrivateAccessKind,
                varCode: JSBytecode,
                varOffset: Int,
                object: IRValue,
                scopeOwner: IRValue?,
                deoptID: Int
            ) {
                let env = jitOffsets.environmentCache
                let scope = jitOffsets.scope
                let obj = jitOffsets.object
                let cachePtr = UnsafeRawPointer(varCode.variables.start) + varOffset
                let deopt = deoptLabel(for: deoptID)
                let checkTarget = asm.makeLabel()
                let walkLoop = asm.makeLabel()
                let slow = asm.makeLabel()
                let done = asm.makeLabel()

                asm.movImmediate(.x0, cachePtr)
                asm.ldr(.x1, base: .x0, offset: env.fixedStart)
                asm.cbz(.x1, slow)
                if let owner = scopeOwner {
                    emitLoadObjectPtr(into: .x2, value: owner)
                    asm.ldr(.x2, base: .x2, offset: jitOffsets.function.closureRef)
                } else {
                    asm.ldr(.x2, base: Self.rFrame, offset: jitOffsets.frame.scope)
                }
                asm.cbz(.x2, deopt)
                asm.ldr(.x3, base: .x0, offset: env.distance, width: .w32)
                asm.cmp(.x3, imm12: 0, width: .w32)
                asm.b(.le, checkTarget)
                asm.ldr(.x4, base: .x2, offset: scope.layoutID)
                asm.cmp(.x4, .x1)
                asm.b(.ne, slow)
                asm.bind(walkLoop)
                asm.ldr(.x2, base: .x2, offset: scope.parentRef)
                asm.cbz(.x2, slow)
                asm.subs(.x3, .x3, imm12: 1, width: .w32)
                asm.b(.gt, walkLoop)
                asm.bind(checkTarget)
                asm.ldr(.x4, base: .x2, offset: scope.layoutID)
                asm.ldr(.x5, base: .x0, offset: env.targetLayout)
                asm.cmp(.x4, .x5)
                asm.b(.ne, slow)
                asm.ldrb(.x4, base: .x2, offset: scope.bindingsIsFixed)
                asm.cbz(.x4, slow, width: .w32)
                asm.ldr(.x4, base: .x2, offset: scope.bindingsValues)
                asm.cbz(.x4, slow)
                asm.ldr(.x5, base: .x0, offset: env.slot, width: .w32)
                asm.add(.x4, .x4, .x5, shift: .lsl, amount: 4)
                // Compare live binding privateName (offset 0) with cached privateName.
                asm.ldr(.x5, base: .x4, offset: 0)
                asm.ldr(.x6, base: .x0, offset: env.privateName)
                asm.cmp(.x5, .x6)
                asm.b(.ne, slow)

                // Check receiver is a JSObject and matches cached private place shape.
                emitLoadObjectPtr(into: .x4, value: object, checkTagTo: slow)
                asm.ldr(.x5, base: .x4, offset: obj.shapeID, width: .w32)
                switch kind {
                case .get(let dst):
                    asm.ldr(.x6, base: .x0, offset: env.globalPlaceShape, width: .w32)
                    asm.cmp(.x5, .x6, width: .w32)
                    asm.b(.ne, slow)
                    asm.ldr(.x3, base: .x0, offset: env.globalPlaceSlot, width: .w32)
                    asm.ldr(.x4, base: .x4, offset: obj.slots)
                    asm.add(.x4, .x4, .x3, shift: .lsl, amount: 4)
                    if dst.type == .borrowedObj {
                        asm.ldrb(.x6, base: .x4, offset: jitOffsets.valueWords.tag)
                        asm.cmp(.x6, imm12: UInt32(JSValueWords.objectTag), width: .w32)
                        asm.b(.ne, deopt)
                        let rD = preferredGPR(for: dst, scratch: .x0)
                        asm.ldr(rD, base: .x4, offset: 0)
                        storeGPR(rD, to: dst, width: .x64)
                    } else {
                        emitTaggedSlotAddress(into: .x5, value: dst)
                        emitTaggedCopy(dstAddr: .x5, srcAddr: .x4)
                    }
                    asm.b(done)
                case .set(let value):
                    asm.ldr(.x6, base: .x0, offset: env.globalWritePlaceShape, width: .w32)
                    asm.cmp(.x5, .x6, width: .w32)
                    asm.b(.ne, slow)
                    asm.ldr(.x3, base: .x0, offset: env.globalWritePlaceSlot, width: .w32)
                    asm.mov(.x0, .x4)
                    asm.ldr(.x1, base: .x4, offset: obj.slots)
                    asm.add(.x1, .x1, .x3, shift: .lsl, amount: 4)
                    emitStoreIntoObjectMemory(objReg: .x0, dstAddrReg: .x1, value: value)
                    asm.b(done)
                case .has(let dst):
                    asm.ldr(.x6, base: .x0, offset: env.globalPlaceShape, width: .w32)
                    asm.cmp(.x5, .x6, width: .w32)
                    asm.b(.ne, slow)
                    asm.movz(.x0, 1, width: .w32)
                    storeGPR(.x0, to: dst, width: .w32)
                    asm.b(done)
                }

                asm.bind(slow)
                emitSaveCallerGPRs()
                if let owner = scopeOwner {
                    emitLoadObjectPtr(into: .x1, value: owner)
                    asm.ldr(.x1, base: .x1, offset: jitOffsets.function.closureRef)
                } else {
                    asm.ldr(.x1, base: Self.rFrame, offset: jitOffsets.frame.scope)
                }
                asm.mov(.x0, Self.rState)
                asm.movImmediate(.x2, cachePtr)
                emitTaggedSlotAddress(into: .x3, value: object)
                switch kind {
                case .get(let dst):
                    if dst.type == .borrowedObj {
                        // Materialize into a 16-byte stack temp, extract borrowed JSObject*, release temp.
                        let badTemp = asm.makeLabel()
                        emitSubSP(32)
                        asm.movz(.x16, 0x00C0, shift: 48)
                        asm.stp(.xzr, .x16, base: .sp, offset: 0)
                        asm.mov(.x4, .sp)
                        asm.ldr(.x9, base: Self.rRuntime, offset: getPrivateOffset)
                        asm.blr(.x9)
                        asm.cbz(.x0, badTemp, width: .w32)
                        asm.ldrb(.x1, base: .sp, offset: jitOffsets.valueWords.tag)
                        asm.cmp(.x1, imm12: UInt32(JSValueWords.objectTag), width: .w32)
                        asm.b(.ne, badTemp)
                        asm.ldr(.x2, base: .sp, offset: 0)
                        asm.str(.x2, base: .sp, offset: 16)
                        asm.mov(.x0, .sp)
                        asm.ldr(.x9, base: Self.rRuntime, offset: clearValueOffset)
                        asm.blr(.x9)
                        asm.ldr(.x0, base: .sp, offset: 16)
                        emitAddSP(32)
                        emitRestoreCallerGPRs()
                        storeGPR(.x0, to: dst, width: .x64)
                        asm.b(done)

                        asm.bind(badTemp)
                        asm.mov(.x0, .sp)
                        asm.ldr(.x9, base: Self.rRuntime, offset: clearValueOffset)
                        asm.blr(.x9)
                        emitAddSP(32)
                        emitRestoreCallerGPRs()
                        asm.b(deopt)
                    } else {
                        emitTaggedSlotAddress(into: .x4, value: dst)
                        asm.ldr(.x9, base: Self.rRuntime, offset: getPrivateOffset)
                        asm.blr(.x9)
                        emitRestoreCallerGPRs()
                        asm.cbz(.x0, deopt, width: .w32)
                    }
                case .set(let value):
                    emitTaggedSlotAddress(into: .x4, value: value)
                    asm.ldr(.x9, base: Self.rRuntime, offset: setPrivateOffset)
                    asm.blr(.x9)
                    emitRestoreCallerGPRs()
                    asm.cbz(.x0, deopt, width: .w32)
                case .has(let dst):
                    asm.ldr(.x9, base: Self.rRuntime, offset: hasPrivateOffset)
                    asm.blr(.x9)
                    emitRestoreCallerGPRs()
                    asm.sxtb(.x0, .x0, width: .w32)
                    asm.cmp(.x0, imm12: 0, width: .w32)
                    asm.b(.lt, deopt)
                    storeGPR(.x0, to: dst, width: .w32)
                }
                asm.bind(done)
            }

            private mutating func emitLoadNamedDynamic(
                object: IRValue,
                nameCode: JSBytecode,
                nameIndex: Int32,
                cacheSlot: UnsafeMutablePointer<JSTier2DynamicNamedSlot>,
                dst: IRValue,
                deoptID: Int
            ) {
                let obj = jitOffsets.object
                let deopt = deoptLabel(for: deoptID)
                let ownHit = asm.makeLabel()
                let slow = asm.makeLabel()
                let done = asm.makeLabel()

                asm.movImmediate(.x0, UnsafeRawPointer(cacheSlot))
                emitLoadObjectPtr(into: .x1, value: object, checkTagTo: slow)
                asm.ldr(.x2, base: .x1, offset: obj.shapeID, width: .w32)
                asm.ldr(.x3, base: .x0, offset: 0, width: .w32)  // receiverShape
                asm.cmp(.x2, .x3, width: .w32)
                asm.b(.ne, slow)
                asm.ldr(.x4, base: .x0, offset: 12, width: .w32)  // depth
                asm.cbz(.x4, ownHit, width: .w32)
                asm.cmp(.x4, imm12: 1, width: .w32)
                let checkDepth2 = asm.makeLabel()
                asm.b(.ne, checkDepth2)
                asm.ldr(.x1, base: .x1, offset: obj.prototypeRef)
                asm.cbz(.x1, slow)
                asm.ldr(.x2, base: .x1, offset: obj.shapeID, width: .w32)
                asm.ldr(.x3, base: .x0, offset: 4, width: .w32)  // protoShape
                asm.cmp(.x2, .x3, width: .w32)
                asm.b(.ne, slow)
                asm.b(ownHit)

                asm.bind(checkDepth2)
                asm.cmp(.x4, imm12: 2, width: .w32)
                asm.b(.ne, slow)
                asm.ldr(.x1, base: .x1, offset: obj.prototypeRef)
                asm.cbz(.x1, slow)
                asm.ldr(.x2, base: .x1, offset: obj.shapeID, width: .w32)
                asm.ldr(.x3, base: .x0, offset: 4, width: .w32)  // protoShape (depth 1)
                asm.cmp(.x2, .x3, width: .w32)
                asm.b(.ne, slow)
                asm.ldr(.x1, base: .x1, offset: obj.prototypeRef)
                asm.cbz(.x1, slow)
                asm.ldr(.x2, base: .x1, offset: obj.shapeID, width: .w32)
                asm.ldr(.x3, base: .x0, offset: 16, width: .w32)  // protoShape2 (depth 2)
                asm.cmp(.x2, .x3, width: .w32)
                asm.b(.ne, slow)

                asm.bind(ownHit)
                asm.ldr(.x3, base: .x0, offset: 8, width: .w32)  // slot
                asm.ldr(.x4, base: .x1, offset: obj.slots)
                asm.add(.x4, .x4, .x3, shift: .lsl, amount: 4)
                if dst.type == .borrowedObj {
                    asm.ldrb(.x6, base: .x4, offset: jitOffsets.valueWords.tag)
                    asm.cmp(.x6, imm12: UInt32(JSValueWords.objectTag), width: .w32)
                    asm.b(.ne, deopt)
                    let rD = preferredGPR(for: dst, scratch: .x0)
                    asm.ldr(rD, base: .x4, offset: 0)
                    storeGPR(rD, to: dst, width: .x64)
                } else {
                    emitTaggedSlotAddress(into: .x5, value: dst)
                    emitTaggedCopy(dstAddr: .x5, srcAddr: .x4)
                }
                asm.b(done)

                asm.bind(slow)
                emitSaveCallerGPRs()
                asm.mov(.x0, Self.rState)
                emitTaggedSlotAddress(into: .x1, value: object)
                asm.movImmediate(.x2, UnsafeRawPointer(cacheSlot))
                asm.movImmediate(.x3, UnsafeRawPointer(nameCode.names.start + Int(nameIndex)))
                if dst.type == .borrowedObj {
                    let badTemp = asm.makeLabel()
                    emitSubSP(32)
                    asm.movz(.x16, 0x00C0, shift: 48)
                    asm.stp(.xzr, .x16, base: .sp, offset: 0)
                    asm.mov(.x4, .sp)
                    asm.ldr(.x9, base: Self.rRuntime, offset: loadNamedDynamicOffset)
                    asm.blr(.x9)
                    asm.cbz(.x0, badTemp, width: .w32)
                    asm.ldrb(.x1, base: .sp, offset: jitOffsets.valueWords.tag)
                    asm.cmp(.x1, imm12: UInt32(JSValueWords.objectTag), width: .w32)
                    asm.b(.ne, badTemp)
                    asm.ldr(.x2, base: .sp, offset: 0)
                    asm.str(.x2, base: .sp, offset: 16)
                    asm.mov(.x0, .sp)
                    asm.ldr(.x9, base: Self.rRuntime, offset: clearValueOffset)
                    asm.blr(.x9)
                    asm.ldr(.x0, base: .sp, offset: 16)
                    emitAddSP(32)
                    emitRestoreCallerGPRs()
                    storeGPR(.x0, to: dst, width: .x64)
                    asm.b(done)

                    asm.bind(badTemp)
                    asm.mov(.x0, .sp)
                    asm.ldr(.x9, base: Self.rRuntime, offset: clearValueOffset)
                    asm.blr(.x9)
                    emitAddSP(32)
                    emitRestoreCallerGPRs()
                    asm.b(deopt)
                } else {
                    emitTaggedSlotAddress(into: .x4, value: dst)
                    asm.ldr(.x9, base: Self.rRuntime, offset: loadNamedDynamicOffset)
                    asm.blr(.x9)
                    emitRestoreCallerGPRs()
                    asm.cbz(.x0, deopt, width: .w32)
                }
                asm.bind(done)
            }

            private mutating func emitRuntimeFallback(
                bytecodeWord: Int,
                operands: [IRValue],
                deoptID: Int,
                dst: IRValue?
            ) {
                let snap = fn.deoptSnapshots[deoptID]
                if snap.inlineDepth > 0 {
                    asm.b(deoptLabel(for: deoptID))
                    return
                }
                guard let bcInsn = fn.rootCode.instruction(at: bytecodeWord) else {
                    asm.b(deoptLabel(for: deoptID))
                    return
                }
                if bcInsn.opcode == .getVariable || bcInsn.opcode == .getCallVariable,
                    let dstVal = dst, dstVal.type.isTaggedCompatible
                {
                    let varOperandIdx = bcInsn.opcode == .getCallVariable ? 2 : 1
                    let varOffset = Int(bcInsn.operands[varOperandIdx].word)
                    let miss = asm.makeLabel()
                    let done = asm.makeLabel()
                    emitInlineVariableLoad(varOffset: varOffset, dst: dstVal, miss: miss)
                    asm.b(done)
                    asm.bind(miss)
                    emitRuntimeFallbackSlow(
                        bcInsn: bcInsn,
                        bytecodeWord: bytecodeWord,
                        operands: operands,
                        deoptID: deoptID,
                        dst: dst
                    )
                    asm.bind(done)
                    return
                }
                switch bcInsn.opcode {
                case .newObject:
                    emitVoidRuntimeHelper(
                        bcInsn: bcInsn,
                        bytecodeWord: bytecodeWord,
                        operands: operands,
                        helperOffset: newObjectOffset,
                        passPC: true,
                        dst: dst
                    )
                    return
                case .newArray:
                    emitVoidRuntimeHelper(
                        bcInsn: bcInsn,
                        bytecodeWord: bytecodeWord,
                        operands: operands,
                        helperOffset: newArrayOffset,
                        passPC: true,
                        dst: dst
                    )
                    return
                case .newObjectFromPlan:
                    emitVoidRuntimeHelper(
                        bcInsn: bcInsn,
                        bytecodeWord: bytecodeWord,
                        operands: operands,
                        helperOffset: newObjectFromPlanOffset,
                        passPC: true,
                        dst: dst
                    )
                    return
                case .newFunction:
                    if let dstVal = dst, dstVal.type.isTaggedCompatible, bcInsn.operands.count >= 2 {
                        let funcIdx = Int64(bcInsn.operands[1].word)
                        emitSaveCallerGPRs()
                        asm.mov(.x0, Self.rState)
                        asm.mov(.x1, Self.rFrame)
                        asm.movImmediate(.x2, funcIdx)
                        emitTaggedSlotAddress(into: .x3, value: dstVal)
                        asm.ldr(.x9, base: Self.rRuntime, offset: tier2NewFunctionOffset)
                        asm.blr(.x9)
                        emitRestoreCallerGPRs()
                    } else {
                        emitVoidRuntimeHelper(
                            bcInsn: bcInsn,
                            bytecodeWord: bytecodeWord,
                            operands: operands,
                            helperOffset: newFunctionOffset,
                            passPC: true,
                            dst: dst
                        )
                    }
                    return
                case .copyScope:
                    emitSaveCallerGPRs()
                    asm.mov(.x0, Self.rState)
                    asm.mov(.x1, Self.rFrame)
                    asm.ldr(.x9, base: Self.rRuntime, offset: copyScopeOffset)
                    asm.blr(.x9)
                    emitRestoreCallerGPRs()
                    return
                case .pushScope:
                    emitVoidRuntimeHelper(
                        bcInsn: bcInsn,
                        bytecodeWord: bytecodeWord,
                        operands: operands,
                        helperOffset: pushScopeOffset,
                        passPC: true,
                        dst: dst
                    )
                    return
                case .popScope:
                    emitVoidRuntimeHelper(
                        bcInsn: bcInsn,
                        bytecodeWord: bytecodeWord,
                        operands: operands,
                        helperOffset: popScopeOffset,
                        passPC: false,
                        dst: dst
                    )
                    return
                default:
                    break
                }
                emitRuntimeFallbackSlow(
                    bcInsn: bcInsn,
                    bytecodeWord: bytecodeWord,
                    operands: operands,
                    deoptID: deoptID,
                    dst: dst
                )
            }

            /// Fast non-throwing void runtime helper call matching Tier-1's `emitVoidPCHelper`
            /// (`.newObject`, `.newArray`, `.newObjectFromPlan`, `.newFunction`, `.pushScope`, `.popScope`).
            private mutating func emitVoidRuntimeHelper(
                bcInsn: JSInstruction,
                bytecodeWord: Int,
                operands: [IRValue],
                helperOffset: Int,
                passPC: Bool,
                dst: IRValue?
            ) {
                let (usedRegs, defRegs) = bytecodeUsesAndDefs(of: bcInsn)
                let pairCount = min(usedRegs.count, operands.count)
                for idx in 0..<pairCount {
                    let reg = usedRegs[idx]
                    let off = reg * MemoryLayout<JSValue>.stride
                    if off >= 0 && off <= 4095 {
                        asm.add(.x6, Self.rRegs, imm12: UInt32(off))
                    } else if off < 0 && -off <= 4095 {
                        asm.sub(.x6, Self.rRegs, imm12: UInt32(-off))
                    } else {
                        asm.movImmediate(.x6, Int64(off))
                        asm.add(.x6, Self.rRegs, .x6)
                    }
                    emitMaterializeValue(operands[idx], toDstAddr: .x6)
                }

                emitSaveCallerGPRs()
                asm.mov(.x0, Self.rState)
                asm.mov(.x1, Self.rFrame)
                if passPC {
                    asm.ldr(.x2, base: Self.rFrame, offset: jitOffsets.frame.code)
                    asm.ldr(.x2, base: .x2, offset: jitOffsets.bytecode.words)
                    let bcByteOff = bytecodeWord * MemoryLayout<Int32>.stride
                    if bcByteOff <= 4095 {
                        asm.add(.x2, .x2, imm12: UInt32(bcByteOff))
                    } else {
                        asm.movImmediate(.x3, Int64(bcByteOff))
                        asm.add(.x2, .x2, .x3)
                    }
                }
                asm.ldr(.x9, base: Self.rRuntime, offset: helperOffset)
                asm.blr(.x9)
                emitRestoreCallerGPRs()

                if let dstVal = dst, let defReg = defRegs.first {
                    let off = defReg * MemoryLayout<JSValue>.stride
                    if off >= 0 && off <= 4095 {
                        asm.add(.x1, Self.rRegs, imm12: UInt32(off))
                    } else if off < 0 && -off <= 4095 {
                        asm.sub(.x1, Self.rRegs, imm12: UInt32(-off))
                    } else {
                        asm.movImmediate(.x1, Int64(off))
                        asm.add(.x1, Self.rRegs, .x1)
                    }
                    emitTaggedSlotAddress(into: .x0, value: dstVal)
                    emitTaggedCopy(dstAddr: .x0, srcAddr: .x1)
                }
            }

            private mutating func emitRuntimeFallbackSlow(
                bcInsn: JSInstruction,
                bytecodeWord: Int,
                operands: [IRValue],
                deoptID: Int,
                dst: IRValue?
            ) {
                let (usedRegs, defRegs) = bytecodeUsesAndDefs(of: bcInsn)
                // Materialize all operand values into `frame->registers[reg]`.
                let pairCount = min(usedRegs.count, operands.count)
                for idx in 0..<pairCount {
                    let reg = usedRegs[idx]
                    let off = reg * MemoryLayout<JSValue>.stride
                    if off >= 0 && off <= 4095 {
                        asm.add(.x6, Self.rRegs, imm12: UInt32(off))
                    } else if off < 0 && -off <= 4095 {
                        asm.sub(.x6, Self.rRegs, imm12: UInt32(-off))
                    } else {
                        asm.movImmediate(.x6, Int64(off))
                        asm.add(.x6, Self.rRegs, .x6)
                    }
                    emitMaterializeValue(operands[idx], toDstAddr: .x6)
                }

                // Invoke `performOne(state, frame, words + bytecodeWord, outFrame, outPC)`.
                emitFlushSteps()
                emitSaveCallerGPRs()
                asm.mov(.x0, Self.rState)
                asm.mov(.x1, Self.rFrame)
                asm.ldr(.x2, base: Self.rFrame, offset: jitOffsets.frame.code)
                asm.ldr(.x2, base: .x2, offset: jitOffsets.bytecode.words)
                let bcByteOff = bytecodeWord * MemoryLayout<Int32>.stride
                if bcByteOff <= 4095 {
                    asm.add(.x2, .x2, imm12: UInt32(bcByteOff))
                } else {
                    asm.movImmediate(.x3, Int64(bcByteOff))
                    asm.add(.x2, .x2, .x3)
                }
                asm.mov(.x3, Self.rOutFrame)
                asm.mov(.x4, Self.rOutPC)
                let helperOff =
                    bcInsn.opcode == .construct ? constructFallbackOffset : performOneOffset
                asm.ldr(.x9, base: Self.rRuntime, offset: helperOff)
                asm.blr(.x9)

                // Check if `performOne` completed in-frame at `bcInsn.end`.
                let exitFallback = asm.makeLabel()
                asm.cbz(.x0, exitFallback, width: .w32)
                asm.ldr(.x1, base: Self.rOutFrame, offset: 0)
                asm.cmp(.x1, Self.rFrame)
                asm.b(.ne, exitFallback)
                asm.ldr(.x1, base: Self.rOutPC, offset: 0)
                asm.ldr(.x2, base: Self.rFrame, offset: jitOffsets.frame.code)
                asm.ldr(.x2, base: .x2, offset: jitOffsets.bytecode.words)
                let nextByteOff = bcInsn.end * MemoryLayout<Int32>.stride
                if nextByteOff <= 4095 {
                    asm.add(.x2, .x2, imm12: UInt32(nextByteOff))
                } else {
                    asm.movImmediate(.x3, Int64(nextByteOff))
                    asm.add(.x2, .x2, .x3)
                }
                asm.cmp(.x1, .x2)
                asm.b(.ne, exitFallback)

                // In-frame completion: restore x8..x15 and copy result from `frame->registers[defRegs[0]]`.
                emitRestoreCallerGPRs()
                emitReloadSteps()
                if let dstVal = dst, let defReg = defRegs.first {
                    let off = defReg * MemoryLayout<JSValue>.stride
                    if off >= 0 && off <= 4095 {
                        asm.add(.x1, Self.rRegs, imm12: UInt32(off))
                    } else if off < 0 && -off <= 4095 {
                        asm.sub(.x1, Self.rRegs, imm12: UInt32(-off))
                    } else {
                        asm.movImmediate(.x1, Int64(off))
                        asm.add(.x1, Self.rRegs, .x1)
                    }
                    emitTaggedSlotAddress(into: .x0, value: dstVal)
                    emitTaggedCopy(dstAddr: .x0, srcAddr: .x1)
                }
                let done = asm.makeLabel()
                asm.b(done)

                // Cold exit (pushed getter/setter frame or threw exception):
                // If `*outFrame != nil && *outFrame != rFrame`, materialize live caller registers
                // (skipping `defRegs[0]`) so when the pushed frame returns, caller state is intact!
                asm.bind(exitFallback)
                let skipMat = asm.makeLabel()
                // Save return Bool in callee-saved x19 (`rState`, no longer needed on exit).
                asm.mov(.x19, .x0)
                asm.ldr(.x1, base: Self.rOutFrame, offset: 0)
                asm.cbz(.x1, skipMat)
                asm.cmp(.x1, Self.rFrame)
                asm.b(.eq, skipMat)
                asm.stp(.x20, .x21, base: .sp, offset: 160)
                asm.stp(.x22, .x23, base: .sp, offset: 176)
                asm.stp(.x24, .x25, base: .sp, offset: 192)
                asm.stp(.x26, .x27, base: .sp, offset: 208)
                asm.add(.x2, .sp, imm12: UInt32(JSJITDeoptSaveArea.byteSize))
                asm.str(.x2, base: .sp, offset: JSJITDeoptSaveArea.spillBaseOffset)
                asm.stp(.d8, .d9, base: .sp, offset: 304)
                asm.stp(.d10, .d11, base: .sp, offset: 320)
                asm.stp(.d12, .d13, base: .sp, offset: 336)
                asm.stp(.d14, .d15, base: .sp, offset: 352)
                asm.mov(.x0, Self.rFrame)
                asm.movImmediate(.x1, UInt64(deoptPointIndex(for: deoptID)))
                asm.mov(.x2, .sp)
                asm.movImmediate(.x3, Int64(defRegs.first ?? -1))
                asm.ldr(.x9, base: Self.rRuntime, offset: materializeCallerOffset)
                asm.blr(.x9)
                asm.bind(skipMat)
                asm.mov(.x0, .x19)
                asm.b(epiloguePreserveX0)

                asm.bind(done)
            }

            // MARK: - Switch & Return

            private mutating func emitSwitchI32(
                value: IRValue,
                low: Int32,
                targets: [Int],
                defaultTarget: Int,
                fromBlockID: Int
            ) {
                let defLbl = edgeTargetLabel(from: fromBlockID, to: defaultTarget)
                let rVal = loadGPR(value, scratch: .x0, width: .w32)
                if low == 0 {
                    if rVal != .x0 { asm.mov(.x0, rVal, width: .w32) }
                } else if low > 0 && low <= 4095 {
                    asm.sub(.x0, rVal, imm12: UInt32(low), width: .w32)
                } else if low < 0 && Int64(-Int64(low)) <= 4095 {
                    asm.add(.x0, rVal, imm12: UInt32(-Int64(low)), width: .w32)
                } else {
                    asm.movImmediate(.x1, Int64(low))
                    asm.sub(.x0, rVal, .x1, width: .w32)
                }
                if targets.count <= 4095 {
                    asm.cmp(.x0, imm12: UInt32(targets.count), width: .w32)
                } else {
                    asm.movImmediate(.x1, Int64(targets.count))
                    asm.cmp(.x0, .x1, width: .w32)
                }
                asm.b(.hs, defLbl)

                // Emit compact branch table: `adr x1, table; add x1, x1, x0, uxtw #2; br x1`
                // where each entry is a single 4-byte `b targetEdgeLabel`!
                let tableLbl = asm.makeLabel()
                asm.adr(.x1, tableLbl)
                asm.add(.x1, .x1, .x0, shift: .lsl, amount: 2)
                asm.br(.x1)
                asm.bind(tableLbl)
                for target in targets {
                    asm.b(edgeTargetLabel(from: fromBlockID, to: target))
                }
            }

            private mutating func emitReturnVal(_ value: IRValue, bytecodeWord: Int) {
                emitFlushSteps()
                let fr = jitOffsets.frame
                let regCount = fn.rootCode.registerCount

                let slowReturn = asm.makeLabel()
                let isEntryReturn = asm.makeLabel()
                let isGetterReturn = asm.makeLabel()
                let clearRegisters = asm.makeLabel()

                // Handle `.none (0)`, `.isEntry (1)`, `.isGetter (128)` natively when `scopeDepth == 0`.
                asm.ldr(.x0, base: Self.rFrame, offset: fr.scopeDepth, width: .w32)
                asm.cbnz(.x0, slowReturn, width: .w32)
                asm.ldrh(.x0, base: Self.rFrame, offset: fr.flags)
                asm.cbz(.x0, clearRegisters, width: .w32)
                asm.cmp(.x0, imm12: UInt32(JSFrame.Flags.isEntry.rawValue), width: .w32)
                asm.b(.eq, isEntryReturn)
                asm.cmp(.x0, imm12: UInt32(JSFrame.Flags.isGetter.rawValue), width: .w32)
                asm.b(.eq, isGetterReturn)
                asm.b(slowReturn)

                // `.isGetter`: release `registers[-2]` (`fn`) and `registers[-1]` (`this`), then continue.
                asm.bind(isGetterReturn)
                asm.ldr(.x6, base: Self.rFrame, offset: fr.result)
                emitMaterializeValue(value, toDstAddr: .x6)
                emitClearFrameSlotIfNonPlain(regOffset: JSBytecode.functionRegister * 16)
                emitClearFrameSlotIfNonPlain(regOffset: JSBytecode.thisRegister * 16)
                emitClearFrameRegistersRange(count: regCount)
                emitPopFrameAndReturn(isEntry: false)

                // `.isEntry`: release `registers[-1]` (`this`), write result, pop frame, return `false`.
                asm.bind(isEntryReturn)
                asm.ldr(.x6, base: Self.rFrame, offset: fr.result)
                emitMaterializeValue(value, toDstAddr: .x6)
                emitClearFrameSlotIfNonPlain(regOffset: JSBytecode.thisRegister * 16)
                emitClearFrameRegistersRange(count: regCount)
                emitPopFrameAndReturn(isEntry: true)

                // `.none`: write result, clear `registers[0..<regCount]`, pop frame, return `true`.
                asm.bind(clearRegisters)
                asm.ldr(.x6, base: Self.rFrame, offset: fr.result)
                emitMaterializeValue(value, toDstAddr: .x6)
                emitClearFrameRegistersRange(count: regCount)
                emitPopFrameAndReturn(isEntry: false)

                // Slow return (`.constructs`, `.isSetter`, `.isProxy`, non-zero scopeDepth):
                // materialize `value` into the `.return` bytecode's source register and delegate to `performOne`.
                asm.bind(slowReturn)
                if let retInsn = fn.rootCode.instruction(at: bytecodeWord),
                    retInsn.opcode == .return,
                    let srcReg = JSBytecode.value(ofOperand: retInsn.operands[0].word)
                {
                    let off = srcReg * MemoryLayout<JSValue>.stride
                    if off >= 0 && off <= 4095 {
                        asm.add(.x6, Self.rRegs, imm12: UInt32(off))
                    } else if off < 0 && -off <= 4095 {
                        asm.sub(.x6, Self.rRegs, imm12: UInt32(-off))
                    } else {
                        asm.movImmediate(.x6, Int64(off))
                        asm.add(.x6, Self.rRegs, .x6)
                    }
                    emitMaterializeValue(value, toDstAddr: .x6)
                }
                asm.mov(.x0, Self.rState)
                asm.mov(.x1, Self.rFrame)
                asm.ldr(.x2, base: Self.rFrame, offset: fr.code)
                asm.ldr(.x2, base: .x2, offset: jitOffsets.bytecode.words)
                let retByteOff = bytecodeWord * MemoryLayout<Int32>.stride
                if retByteOff <= 4095 {
                    asm.add(.x2, .x2, imm12: UInt32(retByteOff))
                } else {
                    asm.movImmediate(.x3, Int64(retByteOff))
                    asm.add(.x2, .x2, .x3)
                }
                asm.mov(.x3, Self.rOutFrame)
                asm.mov(.x4, Self.rOutPC)
                asm.ldr(.x9, base: Self.rRuntime, offset: performOneOffset)
                asm.blr(.x9)
                asm.b(epiloguePreserveX0)
            }

            private mutating func emitClearFrameSlotIfNonPlain(regOffset: Int) {
                let skip = asm.makeLabel()
                let doClear = asm.makeLabel()
                if regOffset >= 0 && regOffset <= 4095 {
                    asm.add(.x0, Self.rRegs, imm12: UInt32(regOffset))
                } else if regOffset < 0 && -regOffset <= 4095 {
                    asm.sub(.x0, Self.rRegs, imm12: UInt32(-regOffset))
                } else {
                    asm.movImmediate(.x0, Int64(regOffset))
                    asm.add(.x0, Self.rRegs, .x0)
                }
                asm.ldrb(.x1, base: .x0, offset: jitOffsets.valueWords.tag)
                asm.add(.x2, .x1, imm12: UInt32(JSValueWords.otherTags), width: .w32)
                asm.tst(.x2, bitmask: 0x80, width: .w32)
                asm.b(.eq, skip)
                asm.cmp(.x1, imm12: UInt32(JSValueWords.stringTag), width: .w32)
                asm.b(.ne, doClear)
                asm.ldrb(.x2, base: .x0, offset: jitOffsets.valueWords.high + 1)
                asm.and(.x2, .x2, bitmask: 0xC0, width: .w32)
                asm.cmp(.x2, imm12: 0x40, width: .w32)
                asm.b(.ne, skip)
                asm.bind(doClear)
                asm.ldr(.x9, base: Self.rRuntime, offset: clearValueOffset)
                asm.blr(.x9)
                asm.bind(skip)
            }

            private mutating func emitClearFrameRegistersRange(count: Int) {
                guard count > 0 else { return }
                let clearAll = asm.makeLabel()
                let done = asm.makeLabel()
                let tagOff = jitOffsets.valueWords.tag
                let hiByteOff = jitOffsets.valueWords.high + 1

                // Fast scan: if all `count` frame registers are reference-free, skip C call!
                if count <= 6 {
                    for i in 0..<count {
                        let nextSlot = asm.makeLabel()
                        asm.ldrb(.x1, base: Self.rRegs, offset: i * 16 + tagOff)
                        asm.add(.x2, .x1, imm12: UInt32(JSValueWords.otherTags), width: .w32)
                        asm.tst(.x2, bitmask: 0x80, width: .w32)
                        asm.b(.eq, nextSlot)
                        asm.cmp(.x1, imm12: UInt32(JSValueWords.stringTag), width: .w32)
                        asm.b(.ne, clearAll)
                        asm.ldrb(.x2, base: Self.rRegs, offset: i * 16 + hiByteOff)
                        asm.and(.x2, .x2, bitmask: 0xC0, width: .w32)
                        asm.cmp(.x2, imm12: 0x40, width: .w32)
                        asm.b(.eq, clearAll)
                        asm.bind(nextSlot)
                    }
                    asm.b(done)
                } else {
                    let scanLoop = asm.makeLabel()
                    let scanNext = asm.makeLabel()
                    asm.mov(.x0, Self.rRegs)
                    let endOff = count * 16
                    if endOff <= 4095 {
                        asm.add(.x2, Self.rRegs, imm12: UInt32(endOff))
                    } else {
                        asm.movImmediate(.x2, Int64(endOff))
                        asm.add(.x2, Self.rRegs, .x2)
                    }
                    asm.bind(scanLoop)
                    asm.ldrb(.x1, base: .x0, offset: tagOff)
                    asm.add(.x3, .x1, imm12: UInt32(JSValueWords.otherTags), width: .w32)
                    asm.tst(.x3, bitmask: 0x80, width: .w32)
                    asm.b(.eq, scanNext)
                    asm.cmp(.x1, imm12: UInt32(JSValueWords.stringTag), width: .w32)
                    asm.b(.ne, clearAll)
                    asm.ldrb(.x3, base: .x0, offset: hiByteOff)
                    asm.and(.x3, .x3, bitmask: 0xC0, width: .w32)
                    asm.cmp(.x3, imm12: 0x40, width: .w32)
                    asm.b(.eq, clearAll)
                    asm.bind(scanNext)
                    asm.add(.x0, .x0, imm12: 16)
                    asm.cmp(.x0, .x2)
                    asm.b(.lo, scanLoop)
                    asm.b(done)
                }

                asm.bind(clearAll)
                asm.mov(.x0, Self.rRegs)
                asm.movImmediate(.x1, Int64(count))
                asm.movz(.x2, 1)  // skip nothing
                asm.ldr(.x9, base: Self.rRuntime, offset: clearFrameRegistersOffset)
                asm.blr(.x9)
                asm.bind(done)
            }

            private mutating func emitPopFrameAndReturn(isEntry: Bool) {
                let fr = jitOffsets.frame
                let st = jitOffsets.executionState
                let fs = jitOffsets.frameStack

                asm.ldr(.x0, base: Self.rFrame, offset: fr.caller)
                asm.ldr(.x1, base: Self.rFrame, offset: fr.callerTop)
                asm.ldr(.x2, base: Self.rState, offset: st.callDepth)
                asm.ldrb(.x3, base: Self.rFrame, offset: fr.callerIsStrict)
                asm.str(.x1, base: Self.rState, offset: st.frameStack + fs.registersTop)
                asm.sub(.x2, .x2, imm12: 1)
                asm.str(.x2, base: Self.rState, offset: st.callDepth)
                asm.strb(.x3, base: Self.rState, offset: st.strict)
                asm.str(.x0, base: Self.rState, offset: st.frame)
                asm.str(Self.rFrame, base: Self.rState, offset: st.frameStack + fs.framesTop)

                if isEntry {
                    asm.str(.xzr, base: Self.rOutFrame, offset: 0)
                    asm.str(.xzr, base: Self.rOutPC, offset: 0)
                    asm.b(epilogueFalse)
                } else {
                    let noCaller = asm.makeLabel()
                    asm.cbz(.x0, noCaller)
                    asm.ldrb(.x1, base: Self.rFrame, offset: fr.callerStep)
                    asm.ldr(.x2, base: .x0, offset: fr.instruction)
                    asm.add(.x2, .x2, .x1, shift: .lsl, amount: 2)
                    asm.str(.x0, base: Self.rOutFrame, offset: 0)
                    asm.str(.x2, base: Self.rOutPC, offset: 0)
                    asm.b(epilogueTrue)

                    asm.bind(noCaller)
                    asm.str(.xzr, base: Self.rOutFrame, offset: 0)
                    asm.str(.xzr, base: Self.rOutPC, offset: 0)
                    asm.b(epilogueFalse)
                }
            }

            // MARK: - Deferred Cold StepCheck Stubs

            private mutating func emitStepCheckSlowStub(_ stub: StepCheckStub) {
                asm.bind(stub.label)
                emitFlushSteps()
                emitSaveCallerGPRs()
                asm.mov(.x0, Self.rState)
                asm.mov(.x1, Self.rFrame)
                asm.ldr(.x2, base: Self.rFrame, offset: jitOffsets.frame.code)
                asm.ldr(.x2, base: .x2, offset: jitOffsets.bytecode.words)
                let byteOff = stub.bytecodeWord * MemoryLayout<Int32>.stride
                if byteOff <= 4095 {
                    asm.add(.x2, .x2, imm12: UInt32(byteOff))
                } else {
                    asm.movImmediate(.x3, Int64(byteOff))
                    asm.add(.x2, .x2, .x3)
                }
                asm.movImmediate(.x3, Int64(stub.cost))
                asm.mov(.x4, Self.rOutFrame)
                asm.mov(.x5, Self.rOutPC)
                asm.ldr(.x9, base: Self.rRuntime, offset: chargeLoopOffset)
                asm.blr(.x9)

                let failed = asm.makeLabel()
                asm.cbz(.x0, failed, width: .w32)
                emitRestoreCallerGPRs()
                emitReloadSteps()
                asm.b(stub.returnLabel)

                asm.bind(failed)
                asm.ldr(.x9, base: Self.rOutFrame, offset: 0)
                asm.cbz(.x9, epilogueFalse)
                asm.b(epilogueTrue)
            }

            // MARK: - Condition Code & Bytecode Helpers

            private func arm64IntCond(_ op: IRCompareOp) -> ARM64Cond {
                switch op {
                case .lt: return .lt
                case .le: return .le
                case .gt: return .gt
                case .ge: return .ge
                case .eq: return .eq
                case .ne: return .ne
                }
            }

            private func arm64FloatCond(_ op: IRCompareOp) -> ARM64Cond {
                switch op {
                case .lt: return .mi
                case .le: return .ls
                case .gt: return .gt
                case .ge: return .ge
                case .eq: return .eq
                case .ne: return .ne
                }
            }

            private func bytecodeUsesAndDefs(of insn: JSInstruction) -> (uses: [Int], defs: [Int]) {
                var uses: [Int] = []
                var defs: [Int] = []
                let ops = insn.operands
                func reg(_ w: Int32) -> Int { JSBytecode.value(ofOperand: w)! }
                for (i, operand) in ops.enumerated() {
                    switch operand.kind {
                    case .source:
                        uses.append(reg(operand.word))
                    case .destination:
                        defs.append(reg(operand.word))
                    case .update:
                        let r = reg(operand.word)
                        uses.append(r)
                        defs.append(r)
                    case .pair:
                        let r = reg(operand.word)
                        if insn.opcode == .getIterator || insn.opcode == .getAsyncIterator {
                            defs.append(r)
                            defs.append(r + 1)
                        } else if insn.opcode == .iteratorClose || insn.opcode == .endFinally {
                            uses.append(r)
                            uses.append(r + 1)
                        } else {
                            uses.append(r)
                            uses.append(r + 1)
                            defs.append(r)
                            defs.append(r + 1)
                        }
                    case .window:
                        let base = reg(operand.word)
                        let countWord = Int(ops[i + 1].word)
                        if ops[i + 1].kind == .arguments {
                            switch insn.opcode {
                            case .call, .construct:
                                uses.append(base)
                                for k in 0..<countWord { uses.append(base + 2 + k) }
                            case .callNamed:
                                uses.append(base + 1)
                                for k in 0..<countWord { uses.append(base + 2 + k) }
                            default:
                                for k in 0..<(2 + countWord) { uses.append(base + k) }
                            }
                        } else if insn.opcode == .beginClass {
                            uses.append(base)
                            defs.append(base)
                            defs.append(base + 1)
                        } else {
                            for k in 0..<countWord { uses.append(base + k) }
                        }
                    default:
                        break
                    }
                }
                return (uses, defs)
            }
        }
    }

#else

    enum Tier2Codegen {
        struct CompiledFunction {
            let entry: UnsafeRawPointer
            let deoptTable: JSJITDeoptTable
            let codeBytes: Int
            let inlinedCalls: Int
        }

        static func staticProfileInfo(_ code: JSBytecode) -> (eligible: Bool, loopCount: Int) {
            (false, 0)
        }
        static func loopCount(in code: JSBytecode) -> Int { 0 }
        static func mayBeEligible(_ code: JSBytecode) -> Bool { false }
        static func isEligible(_ fn: IRFunction) -> Bool { false }
        static func compile(_ fn: IRFunction, into pool: JSJITCodePool) -> CompiledFunction? { nil }
    }

#endif
