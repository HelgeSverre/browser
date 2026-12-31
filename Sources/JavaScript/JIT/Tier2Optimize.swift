/// Tier-2 SSA optimization pipeline:
/// 1. Speculative Inlining (monomorphic plain JS calls, methods, `Function.prototype.call`, getters)
/// 2. Type Specialization & Box/Unbox Peephole (phi unboxing, generic op specialization, constant folding)
/// 3. Dominator-Based GVN & Redundant Guard/Load Elimination
/// 4. LICM (Loop-Invariant Code Motion with preheader deopt snapshot synthesis)
/// 5. Scalar Replacement of Non-Escaping 2-Element Destructuring Arrays & DCE

enum Tier2Optimizer {
    /// Tunable optimization budgets.
    struct Options: Sendable {
        var maxInlineDepth: Int = 4
        var maxInlinedOps: Int = 1100
        var maxSelfInlineOps: Int = 80
        var verifyEachPass: Bool = false

        init(
            maxInlineDepth: Int = 4,
            maxInlinedOps: Int = 1100,
            maxSelfInlineOps: Int = 80,
            verifyEachPass: Bool = false
        ) {
            self.maxInlineDepth = maxInlineDepth
            self.maxInlinedOps = maxInlinedOps
            self.maxSelfInlineOps = maxSelfInlineOps
            self.verifyEachPass = verifyEachPass
        }
    }

    /// Runs the full Tier-2 optimization pipeline in place.
    static func optimize(
        _ fn: inout IRFunction,
        feedback: (any Tier2IRFeedback)? = nil,
        options: Options = Options(),
        preInlineBailout: ((IRFunction) -> Bool)? = nil,
        earlyBailout: ((IRFunction) -> Bool)? = nil,
        postSpecializeBailout: ((IRFunction) -> Bool)? = nil
    ) {
        if let preInlineBailout, preInlineBailout(fn) {
            return
        }

        // Pass 1: Speculative Inlining
        inlineSpeculative(&fn, feedback: feedback, options: options)

        // Scalar-replace non-escaping pure single-scope closure factories whose captured slots
        // are only accessed inside a pure region (e.g. `counter(step)` -> `() => (n += step)`).
        _ = scalarReplaceClosureFactories(&fn)

        // Fold any constant-argument dead branches exposed by speculative inlining before
        // running `earlyBailout`, so surviving inlined calls/fallbacks bail out before heavy
        // type specialization, scalar replacement, GVN, and LICM.
        if fn.inlinedCallCount > 0, earlyBailout != nil {
            if boxUnboxAndConstantPeephole(&fn) {
                _ = boxUnboxAndConstantPeephole(&fn)
                Tier2IRBuilder.eliminateTrivialPhis(&fn)
            }
        }

        // Bail out early before running heavy optimization passes when uninlinable calls or
        // unavoidable fallbacks already disqualify the function from Tier-2 codegen.
        if let earlyBailout, earlyBailout(fn) {
            return
        }

        // Pass 2: Type Specialization & Box/Unbox Peephole
        if let keysPtr = feedback?.objectKeysDirectPointer(), keysPtr != 0 {
            _ = foldObjectKeysLength(&fn, objectKeysDirectPtr: keysPtr)
        }
        specializeTypesAndPeephole(&fn, feedback: feedback)

        // Early Scalar Replacement so `[a, b] = [b, a]` and non-escaping object/rest literals
        // expose unboxed phis and remove iterator/allocation clobbers before GVN/LICM.
        var srProgress = true
        while srProgress {
            srProgress = false
            if scalarReplaceClosureFactories(&fn) {
                specializeTypesAndPeephole(&fn, feedback: feedback)
                srProgress = true
            }
            if scalarReplaceSpreadRestObjects(&fn) {
                specializeTypesAndPeephole(&fn, feedback: feedback)
                srProgress = true
            }
            if scalarReplaceAllocObject(&fn, feedback: feedback) {
                specializeTypesAndPeephole(&fn, feedback: feedback)
                srProgress = true
            }
            if scalarReplaceAllocArray2(&fn) {
                specializeTypesAndPeephole(&fn, feedback: feedback)
                srProgress = true
            }
        }

        // Bail out before GVN, LICM, loop-carried slot promotion, and late passes when
        // surviving inlined calls/fallbacks or dirty loops already disqualify Tier-2 codegen.
        if let postSpecializeBailout, postSpecializeBailout(fn) {
            return
        }

        // Pass 3: Dominator-Based GVN & Redundant Guard/Load Elimination
        gvnAndRedundantElim(&fn)

        // Post-GVN peephole: store-to-load forwarding exposes `unbox(box(x))`, `guard(box(x))`,
        // and constant-folded nullish/branch checks.
        if boxUnboxAndConstantPeephole(&fn) {
            _ = boxUnboxAndConstantPeephole(&fn)
            Tier2IRBuilder.eliminateTrivialPhis(&fn)
        }

        // Pass 4: Loop-Invariant Code Motion (LICM) + Loop-Carried Object Slot Promotion + Post-LICM GVN/Peephole
        if hoistLoopInvariants(&fn) {
            gvnAndRedundantElim(&fn)
            if boxUnboxAndConstantPeephole(&fn) {
                _ = boxUnboxAndConstantPeephole(&fn)
                Tier2IRBuilder.eliminateTrivialPhis(&fn)
            }
            if hoistLoopInvariants(&fn) {
                gvnAndRedundantElim(&fn)
                if boxUnboxAndConstantPeephole(&fn) {
                    _ = boxUnboxAndConstantPeephole(&fn)
                    Tier2IRBuilder.eliminateTrivialPhis(&fn)
                }
            }
        }

        _ = eliminateRedundantLoopBoundsChecks(&fn)

        var promotedAnyLoopVar = lowerLoopCarriedGlobalVars(&fn)
        if promoteLoopCarriedObjectSlots(&fn) || promotedAnyLoopVar {
            gvnAndRedundantElim(&fn)
            specializeTypesAndPeephole(&fn, feedback: feedback)
            gvnAndRedundantElim(&fn)
            if hoistLoopInvariants(&fn) {
                gvnAndRedundantElim(&fn)
                if boxUnboxAndConstantPeephole(&fn) {
                    _ = boxUnboxAndConstantPeephole(&fn)
                    Tier2IRBuilder.eliminateTrivialPhis(&fn)
                }
            }
        }

        // Pass 5: Final Scalar Replacement, DCE, Wrapping Int32 Lowering, Borrowed Objects & Snapshot Compaction
        var lateSR = true
        while lateSR {
            lateSR = false
            if scalarReplaceSpreadRestObjects(&fn) {
                specializeTypesAndPeephole(&fn, feedback: feedback)
                lateSR = true
            }
            if scalarReplaceAllocObject(&fn, feedback: feedback) {
                specializeTypesAndPeephole(&fn, feedback: feedback)
                lateSR = true
            }
            if scalarReplaceAllocArray2(&fn) {
                specializeTypesAndPeephole(&fn, feedback: feedback)
                lateSR = true
            }
        }
        _ = fuseAllocSpreadObjects(&fn, feedback: feedback)
        unboxDominatedSnapshotValues(&fn)
        deadCodeElimination(&fn)
        sinkBoxesToColdExits(&fn)
        if lowerWrappingInt32Ops(&fn) {
            deadCodeElimination(&fn)
        }
        if promoteBorrowedObjects(&fn) {
            deadCodeElimination(&fn)
        }
    }

    /// Runs the full Tier-2 optimization pipeline in place, verifying IR invariants after every pass.
    static func optimizeAndVerify(
        _ fn: inout IRFunction,
        feedback: (any Tier2IRFeedback)? = nil,
        options: Options = Options()
    ) throws {
        inlineSpeculative(&fn, feedback: feedback, options: options)
        try IRVerifier.verify(fn)

        specializeTypesAndPeephole(&fn, feedback: feedback)
        try IRVerifier.verify(fn)

        if let keysPtr = feedback?.objectKeysDirectPointer(), keysPtr != 0,
            foldObjectKeysLength(&fn, objectKeysDirectPtr: keysPtr)
        {
            try IRVerifier.verify(fn)
        }

        var srProgress = true
        while srProgress {
            srProgress = false
            if scalarReplaceClosureFactories(&fn) {
                specializeTypesAndPeephole(&fn, feedback: feedback)
                srProgress = true
            }
            if scalarReplaceSpreadRestObjects(&fn) {
                specializeTypesAndPeephole(&fn, feedback: feedback)
                try IRVerifier.verify(fn)
                srProgress = true
            }
            if scalarReplaceAllocObject(&fn, feedback: feedback) {
                specializeTypesAndPeephole(&fn, feedback: feedback)
                try IRVerifier.verify(fn)
                srProgress = true
            }
            if scalarReplaceAllocArray2(&fn) {
                specializeTypesAndPeephole(&fn, feedback: feedback)
                try IRVerifier.verify(fn)
                srProgress = true
            }
        }

        gvnAndRedundantElim(&fn)
        try IRVerifier.verify(fn)

        if boxUnboxAndConstantPeephole(&fn) {
            _ = boxUnboxAndConstantPeephole(&fn)
            Tier2IRBuilder.eliminateTrivialPhis(&fn)
            try IRVerifier.verify(fn)
        }

        if hoistLoopInvariants(&fn) {
            try IRVerifier.verify(fn)
            gvnAndRedundantElim(&fn)
            try IRVerifier.verify(fn)
            if boxUnboxAndConstantPeephole(&fn) {
                _ = boxUnboxAndConstantPeephole(&fn)
                Tier2IRBuilder.eliminateTrivialPhis(&fn)
                try IRVerifier.verify(fn)
            }
            if hoistLoopInvariants(&fn) {
                try IRVerifier.verify(fn)
                gvnAndRedundantElim(&fn)
                try IRVerifier.verify(fn)
                if boxUnboxAndConstantPeephole(&fn) {
                    _ = boxUnboxAndConstantPeephole(&fn)
                    Tier2IRBuilder.eliminateTrivialPhis(&fn)
                    try IRVerifier.verify(fn)
                }
            }
        }

        if promoteLoopCarriedObjectSlots(&fn) {
            try IRVerifier.verify(fn)
            gvnAndRedundantElim(&fn)
            try IRVerifier.verify(fn)
            specializeTypesAndPeephole(&fn, feedback: feedback)
            try IRVerifier.verify(fn)
            gvnAndRedundantElim(&fn)
            try IRVerifier.verify(fn)
            if hoistLoopInvariants(&fn) {
                try IRVerifier.verify(fn)
                gvnAndRedundantElim(&fn)
                try IRVerifier.verify(fn)
                if boxUnboxAndConstantPeephole(&fn) {
                    _ = boxUnboxAndConstantPeephole(&fn)
                    Tier2IRBuilder.eliminateTrivialPhis(&fn)
                    try IRVerifier.verify(fn)
                }
            }
        }

        var lateSR = true
        while lateSR {
            lateSR = false
            if scalarReplaceSpreadRestObjects(&fn) {
                specializeTypesAndPeephole(&fn, feedback: feedback)
                try IRVerifier.verify(fn)
                lateSR = true
            }
            if scalarReplaceAllocObject(&fn, feedback: feedback) {
                specializeTypesAndPeephole(&fn, feedback: feedback)
                try IRVerifier.verify(fn)
                lateSR = true
            }
            if scalarReplaceAllocArray2(&fn) {
                specializeTypesAndPeephole(&fn, feedback: feedback)
                try IRVerifier.verify(fn)
                lateSR = true
            }
        }
        if fuseAllocSpreadObjects(&fn, feedback: feedback) {
            try IRVerifier.verify(fn)
        }
        unboxDominatedSnapshotValues(&fn)
        try IRVerifier.verify(fn)
        deadCodeElimination(&fn)
        try IRVerifier.verify(fn)
        sinkBoxesToColdExits(&fn)
        try IRVerifier.verify(fn)
        lowerWrappingInt32Ops(&fn)
        try IRVerifier.verify(fn)
        deadCodeElimination(&fn)
        try IRVerifier.verify(fn)
        promoteBorrowedObjects(&fn)
        try IRVerifier.verify(fn)
        deadCodeElimination(&fn)
        try IRVerifier.verify(fn)
    }

    /// Read-only `JSDirectBody` pointers that never mutate pre-existing objects or arrays.
    private static let readOnlyDirectPointers: Set<UInt64> = [
        unsafeBitCast(JSArrayDirect.slice, to: UInt64.self),
        unsafeBitCast(JSArrayDirect.at, to: UInt64.self),
        unsafeBitCast(JSArrayDirect.indexOf, to: UInt64.self),
        unsafeBitCast(JSArrayDirect.lastIndexOf, to: UInt64.self),
        unsafeBitCast(JSArrayDirect.includes, to: UInt64.self),
        unsafeBitCast(JSArrayDirect.concat, to: UInt64.self),
        unsafeBitCast(JSArrayDirect.toReversed, to: UInt64.self),
        unsafeBitCast(JSArrayDirect.with, to: UInt64.self),
        unsafeBitCast(JSArrayDirect.toSpliced, to: UInt64.self),
        unsafeBitCast(JSArrayDirect.flat, to: UInt64.self),
    ]

    /// Scalar-replaces intra-block non-escaping chains of `allocObject` + `spreadObject` +
    /// `defineOwnData` + `restObject` + `guardShape`/`loadOwnSlot`/`objectPlainKeyCount`.
    @discardableResult
    static func scalarReplaceSpreadRestObjects(_ fn: inout IRFunction) -> Bool {
        var anySpreadOrRest = false
        for blk in fn.blocks where !anySpreadOrRest {
            for inst in blk.instructions {
                switch inst.op {
                case .spreadObject, .restObject:
                    anySpreadOrRest = true
                default:
                    break
                }
                if anySpreadOrRest { break }
            }
        }
        guard anySpreadOrRest else { return false }

        var constStrByID: [Int: String] = [:]
        for blk in fn.blocks {
            for inst in blk.instructions {
                if let res = inst.result, case .constString(let s) = inst.op {
                    constStrByID[res.id] = s
                }
            }
        }

        // Collect all instruction uses across the whole function.
        var instUses: [Int: [(bIdx: Int, iIdx: Int)]] = [:]
        for bIdx in fn.blocks.indices {
            for (iIdx, inst) in fn.blocks[bIdx].instructions.enumerated() {
                for opnd in inst.op.operands {
                    instUses[opnd.id, default: []].append((bIdx, iIdx))
                }
            }
        }

        func snapshotContainsAny(_ deoptID: Int, ids: Set<Int>) -> Bool {
            var dID = deoptID
            var steps = 0
            while steps <= fn.deoptSnapshots.count {
                let snap = fn.deoptSnapshots[dID]
                for v in snap.liveRegisters.values where ids.contains(v.id) { return true }
                for wb in snap.slotWritebacks {
                    if ids.contains(wb.object.id) || ids.contains(wb.value.id) { return true }
                }
                guard let parent = snap.callerSnapshotID else { break }
                dID = parent
                steps += 1
            }
            return false
        }

        var changed = false
        for bIdx in fn.blocks.indices {
            // Find candidate virtual object groups in this block.
            let insns = fn.blocks[bIdx].instructions
            var hasSpreadOrRest = false
            for inst in insns {
                switch inst.op {
                case .spreadObject, .restObject: hasSpreadOrRest = true
                default: break
                }
            }
            guard hasSpreadOrRest else { continue }

            // Build virtual property tables for eligible local `allocObject` / `restObject` values.
            var virtualProps: [Int: [(key: String, value: IRValue)]] = [:]
            var groupValIDs = Set<Int>()
            var groupDefIndices = Set<Int>()
            var groupRemoveIndices = Set<Int>()
            var groupRewrites: [(iIdx: Int, newOp: IROp)] = []
            var repMap: [Int: IRValue] = [:]
            var groupMinIdx = Int.max
            var groupMaxIdx = -1
            var earliestDeopt: Int? = nil
            var aborted = false

            // Track the most recent `guardShape` calleeCode per object so `loadOwnSlot` knows its `JSBytecode`.
            var lastGuardCodeByObj: [Int: JSBytecode] = [:]

            for (iIdx, inst) in insns.enumerated() {
                switch inst.op {
                case .allocObject(let code, let planIndex, let values, let dID):
                    guard let res = inst.result else { break }
                    if let planIndex {
                        let plan = code.plans[Int32(planIndex)].pointee
                        guard plan.methods.isEmpty, plan.shape.propertyKeys.count == values.count else {
                            break
                        }
                        var props: [(String, IRValue)] = []
                        props.reserveCapacity(values.count)
                        for (k, v) in zip(plan.shape.propertyKeys, values) {
                            props.append((k.text, v))
                        }
                        virtualProps[res.id] = props
                        groupValIDs.insert(res.id)
                        groupDefIndices.insert(iIdx)
                        groupRemoveIndices.insert(iIdx)
                        if iIdx < groupMinIdx {
                            groupMinIdx = iIdx
                            earliestDeopt = dID
                        }
                        groupMaxIdx = max(groupMaxIdx, iIdx)
                    } else {
                        virtualProps[res.id] = []
                        groupValIDs.insert(res.id)
                        groupDefIndices.insert(iIdx)
                        groupRemoveIndices.insert(iIdx)
                        if iIdx < groupMinIdx {
                            groupMinIdx = iIdx
                            earliestDeopt = dID
                        }
                        groupMaxIdx = max(groupMaxIdx, iIdx)
                    }

                case .spreadObject(let target, let source, _):
                    guard let tProps = virtualProps[target.id], tProps.isEmpty,
                        let sProps = virtualProps[source.id]
                    else {
                        if groupValIDs.contains(target.id) || groupValIDs.contains(source.id) {
                            aborted = true
                        }
                        break
                    }
                    virtualProps[target.id] = sProps
                    groupRemoveIndices.insert(iIdx)
                    groupMaxIdx = max(groupMaxIdx, iIdx)

                case .defineOwnData(let target, let code, let propIdx, let val, _):
                    guard var tProps = virtualProps[target.id] else {
                        if groupValIDs.contains(val.id) { aborted = true }
                        break
                    }
                    let prop = code.properties[Int32(propIdx)].pointee
                    guard case .fixed(let name) = prop.key, JSObject.arrayIndex(name) == nil else {
                        aborted = true
                        break
                    }
                    let keyText = name.text
                    if let existing = tProps.firstIndex(where: { $0.key == keyText }) {
                        tProps[existing].value = val
                    } else {
                        tProps.append((keyText, val))
                    }
                    virtualProps[target.id] = tProps
                    groupRemoveIndices.insert(iIdx)
                    groupMaxIdx = max(groupMaxIdx, iIdx)

                case .restObject(let source, let excluded, _):
                    guard let res = inst.result, let sProps = virtualProps[source.id] else {
                        if groupValIDs.contains(source.id) { aborted = true }
                        break
                    }
                    var exclSet = Set<String>()
                    var allConst = true
                    for ex in excluded {
                        if let s = constStrByID[ex.id] {
                            exclSet.insert(s)
                        } else {
                            allConst = false
                            break
                        }
                    }
                    guard allConst else {
                        aborted = true
                        break
                    }
                    virtualProps[res.id] = sProps.filter { !exclSet.contains($0.key) }
                    groupValIDs.insert(res.id)
                    groupDefIndices.insert(iIdx)
                    groupRemoveIndices.insert(iIdx)
                    groupMaxIdx = max(groupMaxIdx, iIdx)

                case .guardShape(let obj, _, let dID):
                    if groupValIDs.contains(obj.id) {
                        lastGuardCodeByObj[obj.id] = fn.deoptSnapshots[dID].calleeCode
                        groupRemoveIndices.insert(iIdx)
                        groupMaxIdx = max(groupMaxIdx, iIdx)
                    }

                case .loadOwnSlot(let obj, let slot):
                    guard let res = inst.result, let props = virtualProps[obj.id] else { break }
                    let ownerCode = lastGuardCodeByObj[obj.id] ?? fn.rootCode
                    guard slot >= 0 && slot < props.count,
                        let bcInsn = ownerCode.instruction(at: inst.bytecodeWord),
                        bcInsn.opcode == .getNamed
                    else {
                        aborted = true
                        break
                    }
                    let propName = ownerCode.names[bcInsn.operands[2].word].pointee.text.text
                    guard props[slot].key == propName else {
                        aborted = true
                        break
                    }
                    repMap[res.id] = props[slot].value
                    groupRemoveIndices.insert(iIdx)
                    groupMaxIdx = max(groupMaxIdx, iIdx)

                case .objectPlainKeyCount(let obj, _):
                    guard let props = virtualProps[obj.id] else { break }
                    groupRewrites.append((iIdx, .constInt32(Int32(props.count))))
                    groupMaxIdx = max(groupMaxIdx, iIdx)

                default:
                    // Check if any virtual object escapes into an unsupported instruction.
                    for opnd in inst.op.operands where groupValIDs.contains(opnd.id) {
                        aborted = true
                        break
                    }
                }
                if aborted { break }
            }

            guard !aborted, !groupValIDs.isEmpty, let preDeopt = earliestDeopt,
                !repMap.isEmpty || !groupRewrites.isEmpty
            else { continue }

            // Verify NO virtual object is used in any other block, and NO surviving deopt snapshot
            // anywhere in the function references any virtual object!
            var escapes = false
            for vID in groupValIDs {
                for u in instUses[vID] ?? [] {
                    if u.bIdx != bIdx
                        || (!groupRemoveIndices.contains(u.iIdx)
                            && !groupRewrites.contains(where: { $0.iIdx == u.iIdx }))
                    {
                        escapes = true
                        break
                    }
                }
                if escapes { break }
            }
            if escapes { continue }

            // Check snapshots on surviving instructions across the function; any surviving instruction
            // INSIDE `[groupMinIdx...groupMaxIdx]` whose snapshot references a virtual object can
            // only be retargeted to `preDeopt` if no externally visible side effect occurred since `groupMinIdx`.
            var hasSideEffectInSpan = false
            var retargetIndices: [Int] = []
            for sbIdx in fn.blocks.indices where !escapes {
                for (siIdx, si) in fn.blocks[sbIdx].instructions.enumerated() {
                    if sbIdx == bIdx && groupRemoveIndices.contains(siIdx) { continue }
                    if sbIdx == bIdx && siIdx > groupMinIdx && siIdx <= groupMaxIdx {
                        let eff = si.op.memoryEffect
                        if eff != .none && eff != .readHeap && eff != .guardCheck {
                            hasSideEffectInSpan = true
                        }
                    }
                    if let dID = si.op.deoptID, snapshotContainsAny(dID, ids: groupValIDs) {
                        if sbIdx == bIdx && siIdx > groupMinIdx && siIdx <= groupMaxIdx
                            && !hasSideEffectInSpan
                        {
                            retargetIndices.append(siIdx)
                        } else {
                            escapes = true
                            break
                        }
                    }
                }
            }
            if escapes { continue }

            // Commit! Rewrite `objectPlainKeyCount` -> `constInt32`, retarget safe snapshots,
            // remove dead virtual chain instructions, and substitute `repMap`.
            for rIdx in retargetIndices {
                fn.blocks[bIdx].instructions[rIdx].op.setDeoptID(preDeopt)
            }
            for rw in groupRewrites {
                fn.blocks[bIdx].instructions[rw.iIdx].op = rw.newOp
            }
            for rem in groupRemoveIndices.sorted(by: >) {
                fn.blocks[bIdx].instructions.remove(at: rem)
            }
            if !repMap.isEmpty {
                // Transitive resolve within repMap
                func resolve(_ v: IRValue) -> IRValue {
                    var cur = v
                    var guardSteps = 0
                    while let next = repMap[cur.id], guardSteps < 16 {
                        cur = next
                        guardSteps += 1
                    }
                    return cur
                }
                for sbIdx in fn.blocks.indices {
                    for siIdx in fn.blocks[sbIdx].instructions.indices {
                        fn.blocks[sbIdx].instructions[siIdx].op.mapOperands(resolve)
                    }
                }
                for sIdx in fn.deoptSnapshots.indices {
                    for (reg, v) in fn.deoptSnapshots[sIdx].liveRegisters where repMap[v.id] != nil {
                        fn.deoptSnapshots[sIdx].liveRegisters[reg] = resolve(v)
                    }
                    for wbIdx in fn.deoptSnapshots[sIdx].slotWritebacks.indices {
                        let wb = fn.deoptSnapshots[sIdx].slotWritebacks[wbIdx]
                        if repMap[wb.object.id] != nil {
                            fn.deoptSnapshots[sIdx].slotWritebacks[wbIdx].object = resolve(wb.object)
                        }
                        if repMap[wb.value.id] != nil {
                            fn.deoptSnapshots[sIdx].slotWritebacks[wbIdx].value = resolve(wb.value)
                        }
                    }
                }
            }
            changed = true
        }
        return changed
    }

    /// Fuses escaping `allocObject(empty) + spreadObject(target, src) + 1..4 defineOwnData(target, ...)`
    /// sequences in the same block into a single `.allocSpreadObject` using a 1-entry shape cache.
    @discardableResult
    static func fuseAllocSpreadObjects(
        _ fn: inout IRFunction,
        feedback: (any Tier2IRFeedback)?
    ) -> Bool {
        guard let feedback else { return false }
        var anySpread = false
        for blk in fn.blocks where !anySpread {
            for inst in blk.instructions {
                if case .spreadObject = inst.op {
                    anySpread = true
                    break
                }
            }
        }
        guard anySpread else { return false }

        var changed = false
        for bIdx in fn.blocks.indices {
            var iIdx = 0
            while iIdx < fn.blocks[bIdx].instructions.count {
                let inst = fn.blocks[bIdx].instructions[iIdx]
                guard let targetVal = inst.result,
                    case .allocObject(_, nil, let initVals, let allocDeopt) = inst.op,
                    initVals.isEmpty
                else {
                    iIdx += 1
                    continue
                }
                // Next instruction must be `spreadObject(target: targetVal, source: src)`!
                let spreadIdx = iIdx + 1
                guard spreadIdx < fn.blocks[bIdx].instructions.count,
                    case .spreadObject(let spreadTarget, let sourceVal, _) =
                        fn.blocks[bIdx].instructions[spreadIdx].op,
                    spreadTarget.id == targetVal.id
                else {
                    iIdx += 1
                    continue
                }
                // Collect consecutive `defineOwnData(target: targetVal, ...)` (allowing side-effect-free
                // or fresh-local-array value-computing instructions in between that do NOT reference
                // `targetVal` or mutate any pre-existing state!).
                var propCode: JSBytecode? = nil
                var propIndices: [Int32] = []
                var overrideVals: [IRValue] = []
                var defineIndices: [Int] = []
                var freshLocalArrays = Set<Int>()
                var pendingRetargets: [Int] = []
                var committedRetargets: [Int] = []
                var scan = spreadIdx + 1
                var lastDefineIdx = spreadIdx
                var valid = true
                while scan < fn.blocks[bIdx].instructions.count && propIndices.count < 4 {
                    let sInst = fn.blocks[bIdx].instructions[scan]
                    if case .defineOwnData(let dTarget, let c, let pIdx, let dVal, _) = sInst.op,
                        dTarget.id == targetVal.id
                    {
                        if let existingCode = propCode, existingCode !== c {
                            valid = false
                            break
                        }
                        propCode = c
                        propIndices.append(Int32(pIdx))
                        overrideVals.append(dVal)
                        defineIndices.append(scan)
                        lastDefineIdx = scan
                        if !pendingRetargets.isEmpty {
                            committedRetargets.append(contentsOf: pendingRetargets)
                            pendingRetargets.removeAll(keepingCapacity: true)
                        }
                        scan += 1
                        continue
                    }
                    // If an intervening instruction uses `targetVal`, stop scanning further defines.
                    if sInst.op.operands.contains(where: { $0.id == targetVal.id }) {
                        break
                    }
                    // Record fresh local arrays before the effect check (`.allocArray` has `.none`).
                    if case .allocArray = sInst.op, let res = sInst.result {
                        freshLocalArrays.insert(res.id)
                    }
                    // Only skip over ops with NO externally observable side effects so retargeting
                    // any intervening deopt snapshot to `allocDeopt` is 100% sound.
                    let eff = sInst.op.memoryEffect
                    if eff != .none && eff != .readHeap && eff != .guardCheck {
                        var safeLocalEffect = false
                        switch sInst.op {
                        case .arrayPush1(let arr, _, _), .appendSpreadDense(let arr, _, _):
                            if freshLocalArrays.contains(arr.id) {
                                safeLocalEffect = true
                            }
                        case .callNativeDirect(let directPtr, let recv, _, _):
                            if recv.id != sourceVal.id && readOnlyDirectPointers.contains(directPtr) {
                                safeLocalEffect = true
                            }
                        default:
                            break
                        }
                        if !safeLocalEffect {
                            break
                        }
                    }
                    // Track any intervening instruction whose deopt snapshot chain references `targetVal`
                    // so we can retarget its `deoptID` to `allocDeopt` once the fusion commits.
                    if let dID = sInst.op.deoptID {
                        var snapHasTarget = false
                        var curID = dID
                        var steps = 0
                        while steps <= fn.deoptSnapshots.count {
                            let snap = fn.deoptSnapshots[curID]
                            if snap.liveRegisters.values.contains(where: { $0.id == targetVal.id })
                                || snap.slotWritebacks.contains(where: {
                                    $0.object.id == targetVal.id || $0.value.id == targetVal.id
                                })
                            {
                                snapHasTarget = true
                                break
                            }
                            guard let parent = snap.callerSnapshotID else { break }
                            curID = parent
                            steps += 1
                        }
                        if snapHasTarget {
                            pendingRetargets.append(scan)
                        }
                    }
                    scan += 1
                }
                guard valid, !defineIndices.isEmpty, let code = propCode,
                    let cacheSlot = feedback.allocateSpreadObjectCache()
                else {
                    iIdx += 1
                    continue
                }
                for rIdx in committedRetargets {
                    fn.blocks[bIdx].instructions[rIdx].op.setDeoptID(allocDeopt)
                }
                let fusedInst = IRInstruction(
                    result: targetVal,
                    op: .allocSpreadObject(
                        source: sourceVal,
                        code: code,
                        propertyIndices: propIndices,
                        values: overrideVals,
                        cacheSlot: cacheSlot,
                        deoptID: allocDeopt
                    ),
                    bytecodeWord: inst.bytecodeWord
                )
                fn.blocks[bIdx].instructions[lastDefineIdx] = fusedInst
                var toRemove = Set(defineIndices.dropLast())
                toRemove.insert(spreadIdx)
                toRemove.insert(iIdx)
                for rem in toRemove.sorted(by: >) {
                    fn.blocks[bIdx].instructions.remove(at: rem)
                }
                changed = true
                iIdx = max(0, lastDefineIdx - toRemove.count + 1)
            }
        }
        return changed
    }

    /// Replaces dead-array `Object.keys(obj).length` sequences with `.objectPlainKeyCount(obj)`
    /// when the returned keys array is never escaped and only used for `guardDenseArray` + `loadArrayLength`.
    @discardableResult
    static func foldObjectKeysLength(_ fn: inout IRFunction, objectKeysDirectPtr: UInt64) -> Bool {
        guard objectKeysDirectPtr != 0 else { return false }
        var hasObjectKeys = false
        for blk in fn.blocks where !hasObjectKeys {
            for inst in blk.instructions {
                if case .callNativeDirect(let dp, _, let args, _) = inst.op,
                    dp == objectKeysDirectPtr, args.count == 1
                {
                    hasObjectKeys = true
                    break
                }
            }
        }
        guard hasObjectKeys else { return false }

        func buildInstUses() -> [Int: [(bIdx: Int, iIdx: Int)]] {
            var map: [Int: [(bIdx: Int, iIdx: Int)]] = [:]
            for sbIdx in fn.blocks.indices {
                for (siIdx, si) in fn.blocks[sbIdx].instructions.enumerated() {
                    for opnd in si.op.operands {
                        map[opnd.id, default: []].append((sbIdx, siIdx))
                    }
                }
            }
            return map
        }

        var instUses = buildInstUses()
        var changed = false
        for bIdx in fn.blocks.indices {
            var restart = true
            while restart {
                restart = false
                for iIdx in fn.blocks[bIdx].instructions.indices {
                    let inst = fn.blocks[bIdx].instructions[iIdx]
                    guard let keysVal = inst.result,
                        case .callNativeDirect(let directPtr, _, let args, let callDeoptID) = inst.op,
                        directPtr == objectKeysDirectPtr,
                        args.count == 1
                    else { continue }
                    guard let uses = instUses[keysVal.id], !uses.isEmpty else { continue }
                    var lengthLocs: [Int] = []
                    var guardLocs: [Int] = []
                    var ok = true
                    for u in uses {
                        guard u.bIdx == bIdx && u.iIdx > iIdx else {
                            ok = false
                            break
                        }
                        let uOp = fn.blocks[bIdx].instructions[u.iIdx].op
                        switch uOp {
                        case .guardDenseArray(let v, _) where v.id == keysVal.id:
                            guardLocs.append(u.iIdx)
                        case .loadArrayLength(let v) where v.id == keysVal.id:
                            lengthLocs.append(u.iIdx)
                        default:
                            ok = false
                        }
                        if !ok { break }
                    }
                    guard ok, !lengthLocs.isEmpty else { continue }
                    let guardSet = Set(guardLocs)
                    var badSnap = false
                    for (sbIdx, sb) in fn.blocks.enumerated() where !badSnap {
                        for (siIdx, si) in sb.instructions.enumerated() {
                            if sbIdx == bIdx && guardSet.contains(siIdx) { continue }
                            if var dID = si.op.deoptID {
                                var steps = 0
                                while steps <= fn.deoptSnapshots.count {
                                    let snap = fn.deoptSnapshots[dID]
                                    if snap.liveRegisters.values.contains(where: { $0.id == keysVal.id }) {
                                        badSnap = true
                                        break
                                    }
                                    guard let parent = snap.callerSnapshotID else { break }
                                    dID = parent
                                    steps += 1
                                }
                                if badSnap { break }
                            }
                        }
                    }
                    if badSnap { continue }
                    let maxUseIdx = uses.map(\.iIdx).max()!
                    var clobbered = false
                    for k in (iIdx + 1)..<maxUseIdx where !guardSet.contains(k) {
                        let eff = fn.blocks[bIdx].instructions[k].op.memoryEffect
                        if eff != .none && eff != .readHeap && eff != .guardCheck {
                            clobbered = true
                            break
                        }
                    }
                    if clobbered { continue }
                    for loc in lengthLocs {
                        fn.blocks[bIdx].instructions[loc].op = .objectPlainKeyCount(
                            object: args[0],
                            deoptID: callDeoptID
                        )
                    }
                    var toRemove = guardSet
                    toRemove.insert(iIdx)
                    for rem in toRemove.sorted(by: >) {
                        fn.blocks[bIdx].instructions.remove(at: rem)
                    }
                    instUses = buildInstUses()
                    changed = true
                    restart = true
                    break
                }
            }
        }
        return changed
    }

    // MARK: - Pass 1: Speculative Inlining

    static func inlineSpeculative(
        _ fn: inout IRFunction,
        feedback: (any Tier2IRFeedback)?,
        options: Options = Options()
    ) {
        var totalInlinedOps = 0
        var madeProgress = true
        var calleeIRCache: [ObjectIdentifier: IRFunction?] = [:]
        var rootHasLocalClass = false
        var rootHasTemplateObject = false
        do {
            var w = 0
            while w < fn.rootCode.wordCount, let insn = fn.rootCode.instruction(at: w) {
                if insn.opcode == .beginClass {
                    rootHasLocalClass = true
                } else if insn.opcode == .templateObject {
                    rootHasTemplateObject = true
                }
                w = insn.end
            }
        }

        while madeProgress && totalInlinedOps < options.maxInlinedOps {
            madeProgress = false

            // Scan blocks in RPO for an eligible call site
            outer: for blockID in fn.rpoOrder {
                guard let bIdx = fn.blockIndex(for: blockID) else { continue }
                let insns = fn.blocks[bIdx].instructions

                for iIdx in insns.indices {
                    let inst = insns[iIdx]
                    guard let callResult = inst.result else { continue }

                    // Resolve either an existing `callDirect` or a `callGeneric` backed by feedback
                    let site: InlineCallSite?
                    switch inst.op {
                    case .callDirect(
                        let callee,
                        let calleeVal,
                        let receiver,
                        let args,
                        let resultReg,
                        let resumeWord,
                        let deoptID
                    ):
                        site = InlineCallSite(
                            calleeCode: callee,
                            calleeValue: calleeVal,
                            receiver: receiver,
                            args: args,
                            resultReg: resultReg,
                            resumeWord: resumeWord,
                            deoptID: deoptID,
                            needsGuardFunction: false
                        )
                    case .callGeneric(
                        let calleeVal,
                        let receiver,
                        let args,
                        let isMethod,
                        _,
                        _,
                        let resultReg,
                        let resumeWord,
                        let deoptID
                    ):
                        let snap = fn.deoptSnapshots[deoptID]
                        let siteFeedback = feedbackFor(
                            code: snap.calleeCode,
                            rootCode: fn.rootCode,
                            rootFeedback: feedback
                        )
                        if let target = siteFeedback?.monomorphicCallee(at: inst.bytecodeWord) {
                            if isMethod && siteFeedback?.isForwardingCall(at: inst.bytecodeWord) == true {
                                let actualRecv: IRValue? = args.first
                                let actualArgs = args.count > 1 ? Array(args.dropFirst()) : []
                                site = InlineCallSite(
                                    calleeCode: target,
                                    calleeValue: receiver,
                                    receiver: actualRecv,
                                    args: actualArgs,
                                    resultReg: resultReg,
                                    resumeWord: resumeWord,
                                    deoptID: deoptID,
                                    needsGuardFunction: true
                                )
                            } else {
                                site = InlineCallSite(
                                    calleeCode: target,
                                    calleeValue: calleeVal,
                                    receiver: receiver,
                                    args: args,
                                    resultReg: resultReg,
                                    resumeWord: resumeWord,
                                    deoptID: deoptID,
                                    needsGuardFunction: true
                                )
                            }
                        } else {
                            site = nil
                        }
                    case .callSpreadDirect(
                        let callee,
                        let calleeVal,
                        let receiver,
                        let argsArray,
                        _,
                        let resultReg,
                        let resumeWord,
                        let deoptID
                    ):
                        if !callee.entry.takesArguments {
                            // Plain JS callee invoked with `f(...argsArray)`: inline directly when
                            // `argsArray` is a non-mutated `allocArray(elems)` (e.g. rest-param forward).
                            var spreadElems: [IRValue]? = nil
                            var defBlockIdx: Int? = nil
                            var defInstIdx: Int? = nil
                            for (sbIdx, sb) in fn.blocks.enumerated() {
                                for (siIdx, si) in sb.instructions.enumerated() {
                                    if si.result?.id == argsArray.id {
                                        if case .allocArray(let elems, _) = si.op {
                                            spreadElems = elems
                                            defBlockIdx = sbIdx
                                            defInstIdx = siIdx
                                        }
                                        break
                                    }
                                }
                            }
                            if let elems = spreadElems, defBlockIdx != nil, defInstIdx != nil {
                                var safeUses = true
                                for sb in fn.blocks where safeUses {
                                    for si in sb.instructions {
                                        guard si.op.operands.contains(where: { $0.id == argsArray.id })
                                        else { continue }
                                        switch si.op {
                                        case .guardDenseArray, .guardPristineArrayIter, .callSpreadDirect:
                                            break
                                        default:
                                            safeUses = false
                                        }
                                    }
                                }
                                if safeUses {
                                    site = InlineCallSite(
                                        calleeCode: callee,
                                        calleeValue: calleeVal,
                                        receiver: receiver,
                                        args: elems,
                                        resultReg: resultReg,
                                        resumeWord: resumeWord,
                                        deoptID: deoptID,
                                        needsGuardFunction: false
                                    )
                                } else {
                                    site = nil
                                }
                            } else {
                                site = nil
                            }
                        } else {
                            // If `argsArray` was just built by pure `allocArray([]) -> appendSpreadDense -> arrayPush1`
                            // in the same block, rolling back to `allocArray`'s pre-alloc `deoptID` keeps `argsArray`
                            // out of all inlined snapshots so Pattern 3 scalar replacement can eliminate it completely.
                            var rollbackID = deoptID
                            if let allocIdx = insns[0..<iIdx].lastIndex(where: {
                                $0.result?.id == argsArray.id
                            }), case .allocArray(let initElems, let allocDeopt) = insns[allocIdx].op,
                                initElems.isEmpty
                            {
                                var onlyBuildOps = true
                                for k in (allocIdx + 1)..<iIdx {
                                    let opK = insns[k].op
                                    switch opK {
                                    case .appendSpreadDense(let d, _, _) where d.id == argsArray.id:
                                        break
                                    case .arrayPush1(let a, _, _) where a.id == argsArray.id:
                                        break
                                    case .guardDenseArray, .guardPristineArrayIter, .guardFunction,
                                        .guardObject:
                                        break
                                    default:
                                        if opK.hasSideEffects { onlyBuildOps = false }
                                    }
                                    if !onlyBuildOps { break }
                                }
                                if onlyBuildOps {
                                    rollbackID = allocDeopt
                                    for k in (allocIdx + 1)..<iIdx {
                                        if fn.blocks[bIdx].instructions[k].op.deoptID != nil {
                                            fn.blocks[bIdx].instructions[k].op.setDeoptID(allocDeopt)
                                        }
                                    }
                                }
                            }
                            site = InlineCallSite(
                                calleeCode: callee,
                                calleeValue: calleeVal,
                                receiver: receiver,
                                args: [],
                                resultReg: resultReg,
                                resumeWord: resumeWord,
                                deoptID: deoptID,
                                needsGuardFunction: false,
                                rollbackDeoptID: rollbackID,
                                spreadArgsArray: argsArray
                            )
                        }
                    case .constructSpeculative(
                        let ctorVal,
                        let args,
                        let info,
                        let resultReg,
                        let resumeWord,
                        let deoptID
                    ):
                        let callSnap = fn.deoptSnapshots[deoptID]
                        guard callSnap.inlineDepth < options.maxInlineDepth else { continue }
                        if expandConstructSpeculative(
                            &fn,
                            callBlockID: blockID,
                            callInstIndex: iIdx,
                            callResult: callResult,
                            ctorVal: ctorVal,
                            args: args,
                            info: info,
                            resultReg: resultReg,
                            resumeWord: resumeWord,
                            deoptID: deoptID,
                            feedback: feedback,
                            options: options,
                            totalInlinedOps: &totalInlinedOps
                        ) {
                            fn.inlinedCallCount += 1
                            fn.ensureCFGAndLoops()
                            madeProgress = true
                            break outer
                        }
                        continue
                    default:
                        site = nil
                    }

                    guard var site else { continue }
                    guard
                        isInlinableCallee(
                            site.calleeCode,
                            allowConstructor: !site.needsGuardFunction,
                            allowPureArguments: true
                        )
                    else { continue }

                    let callSnap = fn.deoptSnapshots[site.deoptID]
                    guard callSnap.inlineDepth < options.maxInlineDepth else { continue }

                    // When the root function has catch/finally handlers, only inline a root-level
                    // call if `callWord` and `site.resumeWord` fall under the exact same set of
                    // non-.close handlers (deopt materializes `rootFrame.instruction = resumeWord`).
                    if callSnap.inlineDepth == 0 && fn.rootCode.handlers.count > 0 {
                        var handlerMismatch = false
                        let callW = inst.bytecodeWord
                        let resumeW = site.resumeWord
                        for hIdx in 0..<fn.rootCode.handlers.count {
                            let h = fn.rootCode.handlers.start[hIdx]
                            guard h.kind != .close else { continue }
                            let callIn = callW >= Int(h.start) && callW < Int(h.end)
                            let resumeIn = resumeW >= Int(h.start) && resumeW < Int(h.end)
                            if callIn != resumeIn {
                                handlerMismatch = true
                                break
                            }
                        }
                        if handlerMismatch { continue }
                    }

                    // Recursion check: allow non-recursive calls or 1-level direct self-inline at
                    // root depth; disallow mutual recursion inside already-inlined frames.
                    let activeOccurrences = activeCalleeOccurrences(
                        of: site.calleeCode,
                        startingAt: site.deoptID,
                        in: fn
                    )
                    guard activeOccurrences == 0 || (activeOccurrences == 1 && callSnap.inlineDepth == 0)
                    else { continue }

                    let isPureArgsTarget =
                        site.calleeCode.entry.takesArguments && !site.calleeCode.entry.mirrorsParameters
                    let calleeKey = ObjectIdentifier(site.calleeCode)
                    let cachedIR: IRFunction?
                    if let existing = calleeIRCache[calleeKey] {
                        cachedIR = existing
                    } else {
                        var calleeFeedback = feedback?.calleeFeedback(for: site.calleeCode)
                        if let rootFB = feedback as? JSTier2Feedback {
                            if let calleeT2 = site.calleeCode.tier2Feedback {
                                if calleeT2.ordinaryRootShapeID == .max {
                                    calleeT2.ordinaryRootShapeID = rootFB.ordinaryRootShapeID
                                }
                                if calleeT2.arrayPrototypeShapeID == .max {
                                    calleeT2.arrayPrototypeShapeID = rootFB.arrayPrototypeShapeID
                                }
                                if calleeT2.arrayPushDirectPtr == 0 {
                                    calleeT2.arrayPushDirectPtr = rootFB.arrayPushDirectPtr
                                }
                                if calleeT2.arrayPopDirectPtr == 0 {
                                    calleeT2.arrayPopDirectPtr = rootFB.arrayPopDirectPtr
                                }
                            }
                            if let base = calleeFeedback {
                                calleeFeedback = JSInlinedCalleeFeedback(
                                    base: base,
                                    calleeCode: site.calleeCode,
                                    rootFB: rootFB
                                )
                            }
                        }
                        if case .success(let built) = Tier2IRBuilder.build(
                            code: site.calleeCode,
                            feedback: calleeFeedback,
                            allowPureArguments: isPureArgsTarget,
                            forceDynamicNamed: rootHasLocalClass && fn.rootCode.tier2DeoptCount > 0
                        ) {
                            if isPureArgsTarget {
                                let argReg =
                                    site.calleeCode.parameterCount
                                    + (site.calleeCode.entry.takesRest ? 1 : 0)
                                cachedIR = isPureArgumentsCallee(built, argReg: argReg) ? built : nil
                            } else {
                                #if arch(arm64) && os(macOS)
                                    if !built.loops.isEmpty,
                                        !Tier2Codegen.isPotentiallyEligibleBeforeInline(built)
                                    {
                                        cachedIR = nil
                                    } else if calleeHasUnavoidableInlinedDisqualifier(
                                        built,
                                        calleeFeedback: calleeFeedback,
                                        rootHasTemplateObject: rootHasTemplateObject
                                    ) {
                                        cachedIR = nil
                                    } else {
                                        cachedIR = built
                                    }
                                #else
                                    cachedIR = built
                                #endif
                            }
                        } else {
                            cachedIR = nil
                        }
                        calleeIRCache[calleeKey] = cachedIR
                    }
                    guard let calleeIR = cachedIR else {
                        continue
                    }
                    if isPureArgsTarget && site.rollbackDeoptID == nil {
                        site.rollbackDeoptID = site.deoptID
                    }

                    let calleeOps = calleeIR.blocks.reduce(0) { $0 + $1.instructions.count }
                    if activeOccurrences == 1 && calleeOps > options.maxSelfInlineOps {
                        continue
                    }
                    if totalInlinedOps + calleeOps > options.maxInlinedOps {
                        continue
                    }
                    // Non-self callees that read/write lexical closure variables need a concrete
                    // `calleeValue` so `loadEnvVar`/`storeEnvVar` can resolve `calleeValue->closureRef`.
                    if site.calleeCode !== fn.rootCode, site.calleeValue == nil {
                        let hasLexicalEnvVar = calleeIR.blocks.contains { blk in
                            blk.instructions.contains {
                                switch $0.op {
                                case .loadEnvVar(_, _, let isGlobal, _, _, _),
                                    .storeEnvVar(_, _, let isGlobal, _, _, _, _):
                                    return !isGlobal
                                default:
                                    return false
                                }
                            }
                        }
                        if hasLexicalEnvVar { continue }
                    }

                    // Perform the inline transformation
                    performInline(
                        &fn,
                        callBlockID: blockID,
                        callInstIndex: iIdx,
                        callResult: callResult,
                        site: site,
                        calleeIR: calleeIR
                    )
                    totalInlinedOps += calleeOps
                    fn.inlinedCallCount += 1
                    fn.ensureCFGAndLoops()
                    madeProgress = true
                    break outer
                }
            }
        }

        // Any unexpanded `constructSpeculative` or `callSpreadDirect` reverts safely to `runtimeFallback`.
        for bIdx in fn.blocks.indices {
            for iIdx in fn.blocks[bIdx].instructions.indices {
                let inst = fn.blocks[bIdx].instructions[iIdx]
                switch inst.op {
                case .constructSpeculative(let ctor, let args, _, _, _, let deoptID):
                    var ops = [ctor]
                    ops.append(contentsOf: args)
                    fn.blocks[bIdx].instructions[iIdx].op = .runtimeFallback(
                        bytecodeWord: inst.bytecodeWord,
                        operands: ops,
                        deoptID: deoptID
                    )
                case .callSpreadDirect(_, let calleeVal, let recv, let argsArr, _, _, _, let deoptID):
                    var ops: [IRValue] = []
                    if let calleeVal { ops.append(calleeVal) }
                    ops.append(recv)
                    ops.append(argsArr)
                    fn.blocks[bIdx].instructions[iIdx].op = .runtimeFallback(
                        bytecodeWord: inst.bytecodeWord,
                        operands: ops,
                        deoptID: deoptID
                    )
                default:
                    break
                }
            }
        }
    }

    private static func isPureArgumentsCallee(_ ir: IRFunction, argReg: Int) -> Bool {
        var argsValID: Int? = nil
        var storageValIDs = Set<Int>()
        for block in ir.blocks {
            for inst in block.instructions {
                if case .param(let idx) = inst.op, idx == argReg, let r = inst.result {
                    argsValID = r.id
                }
            }
        }
        guard let argsID = argsValID else { return true }
        for block in ir.blocks {
            for inst in block.instructions {
                switch inst.op {
                case .storeOwnSlot, .addOwnSlot, .storeDenseElem, .storeTypedElem, .storeEnvVar,
                    .arrayPush1, .arrayPop, .appendSpreadDense, .appendSubstitution,
                    .iterInit, .iterNextValue, .iterRest, .iterClose, .iterCloseFast,
                    .callDirect, .callSpreadDirect, .callGeneric, .constructSpeculative,
                    .runtimeFallback, .throwVal,
                    .genericAdd, .genericSub, .genericMul, .genericDiv, .genericRem, .genericPow,
                    .genericNeg, .genericBitOp, .genericBitNot, .genericCmp, .toNumber:
                    return false
                case .loadArrayStorage(let a) where a.id == argsID:
                    if let r = inst.result { storageValIDs.insert(r.id) }
                default:
                    break
                }
                if inst.op.operands.contains(where: { $0.id == argsID }) {
                    switch inst.op {
                    case .guardDenseArray, .guardObject, .loadArrayLength, .loadArrayStorage:
                        break
                    default:
                        return false
                    }
                }
                if inst.op.operands.contains(where: { storageValIDs.contains($0.id) }) {
                    if case .loadDenseElem = inst.op {
                        // read-only element access
                    } else {
                        return false
                    }
                }
            }
        }
        return true
    }

    private static func isPureConstructorBody(_ ir: IRFunction) -> Bool {
        // Track SSA values guaranteed to refer strictly to the newly constructed `this` instance.
        var allowedThisIDs = Set<Int>()
        for block in ir.blocks {
            for inst in block.instructions {
                if case .param(let idx) = inst.op, idx == JSBytecode.thisRegister, let r = inst.result {
                    allowedThisIDs.insert(r.id)
                } else if case .selectConstructResult(let instV, let retV) = inst.op,
                    allowedThisIDs.contains(instV.id), let r = inst.result
                {
                    if case .constUndefined = ir.blocks.flatMap(\.instructions).first(where: {
                        $0.result?.id == retV.id
                    })?.op {
                        allowedThisIDs.insert(r.id)
                    } else {
                        return false
                    }
                }
            }
        }
        for block in ir.blocks {
            for inst in block.instructions {
                switch inst.op {
                case .addOwnSlot(let obj, _, _, _, _, _, _, _, _, _, _, _, _, _):
                    if !allowedThisIDs.contains(obj.id) { return false }
                case .storeOwnSlot(let obj, _, _, let newShapeID):
                    if !allowedThisIDs.contains(obj.id) || newShapeID != nil { return false }
                case .callDirect, .callGeneric, .constructSpeculative, .runtimeFallback,
                    .throwVal, .storeEnvVar, .storeDenseElem, .storeTypedElem,
                    .arrayPush1, .arrayPop, .appendSubstitution,
                    .iterInit, .iterNextValue, .iterRest, .iterClose, .iterCloseFast,
                    .genericAdd, .genericSub, .genericMul, .genericDiv, .genericRem, .genericPow,
                    .genericNeg, .genericBitOp, .genericBitNot, .genericCmp, .toNumber:
                    return false
                default:
                    break
                }
            }
        }
        return true
    }

    private static func expandConstructSpeculative(
        _ fn: inout IRFunction,
        callBlockID: Int,
        callInstIndex: Int,
        callResult: IRValue,
        ctorVal: IRValue,
        args: [IRValue],
        info: IRConstructSiteInfo,
        resultReg: Int,
        resumeWord: Int,
        deoptID: Int,
        feedback: (any Tier2IRFeedback)?,
        options: Options,
        totalInlinedOps: inout Int
    ) -> Bool {
        guard let rootShapeID = feedback?.ordinaryObjectRootShapeID() else { return false }
        let scopedFeedback: (any Tier2IRFeedback)?
        if let protoID = info.protoShapeID {
            let baseFB = feedback ?? JSReadOnlyCacheFeedback(code: info.ctorCode)
            scopedFeedback = JSProtoScopedFeedback(
                base: baseFB,
                code: info.ctorCode,
                targetProtoShapeID: protoID
            )
        } else {
            scopedFeedback = feedback
        }
        let targetBodyCode: JSBytecode
        var ctorIR: IRFunction
        if info.isDerived && info.isForwardingDerived {
            guard let superCode = info.superCtorCode else { return false }
            targetBodyCode = superCode
            let superFB = scopedFeedback?.calleeFeedback(for: superCode)
            guard case .success(let built) = Tier2IRBuilder.build(code: superCode, feedback: superFB) else {
                return false
            }
            ctorIR = built
        } else if info.isDerived {
            guard let superCode = info.superCtorCode else { return false }
            targetBodyCode = info.ctorCode
            let ctorFB = scopedFeedback?.calleeFeedback(for: info.ctorCode)
            let dctx = IRDerivedConstructBuildContext(
                superCtorCode: superCode,
                baseFields: info.baseFields,
                derivedFields: info.derivedFields
            )
            guard
                case .success(let built) = Tier2IRBuilder.build(
                    code: info.ctorCode,
                    feedback: ctorFB,
                    derivedConstruct: dctx
                )
            else { return false }
            ctorIR = built
        } else {
            targetBodyCode = info.ctorCode
            let ctorFB = scopedFeedback?.calleeFeedback(for: info.ctorCode)
            guard case .success(let built) = Tier2IRBuilder.build(code: info.ctorCode, feedback: ctorFB)
            else { return false }
            ctorIR = built
        }

        // Inline nested pure calls inside the constructor (e.g. `super(n)` or `Animal.call(this, n)`).
        let nestedOpts = Options(
            maxInlineDepth: 2,
            maxInlinedOps: min(200, max(0, options.maxInlinedOps - totalInlinedOps)),
            maxSelfInlineOps: 0
        )
        inlineSpeculative(&ctorIR, feedback: scopedFeedback, options: nestedOpts)

        // Verify constructor body has zero external side effects so deopting back to the caller's
        // pre-construct snapshot (`deoptID`) is 100% spec-exact.
        guard isPureConstructorBody(ctorIR) else { return false }
        let ctorOps = ctorIR.blocks.reduce(0) { $0 + $1.instructions.count }
        guard totalInlinedOps + ctorOps <= options.maxInlinedOps else { return false }

        let callBlockIdx = fn.blockIndex(for: callBlockID)!
        let callWord = fn.blocks[callBlockIdx].instructions[callInstIndex].bytecodeWord

        // Emit pre-constructor setup right before the `constructSpeculative` instruction.
        var setupInsns: [IRInstruction] = []
        setupInsns.append(
            IRInstruction(
                op: .guardConstructTarget(
                    ctorVal,
                    expectedCode: info.ctorCode,
                    expectedSuperCode: info.superCtorCode,
                    deoptID: deoptID
                ),
                bytecodeWord: callWord
            )
        )
        let protoVal = fn.allocateValue(type: .object)
        setupInsns.append(
            IRInstruction(
                result: protoVal,
                op: .loadCtorPrototype(ctor: ctorVal, deoptID: deoptID),
                bytecodeWord: callWord
            )
        )
        let instVal = fn.allocateValue(type: .object)
        setupInsns.append(
            IRInstruction(
                result: instVal,
                op: .allocConstructed(
                    ctor: ctorVal,
                    proto: protoVal,
                    initialShapeID: rootShapeID,
                    deoptID: deoptID
                ),
                bytecodeWord: callWord
            )
        )

        func appendConstField(
            _ field: IRConstantField,
            on targetObj: IRValue,
            isSuper: Bool,
            into out: inout [IRInstruction]
        ) {
            let fv: IRValue
            switch field.value {
            case .number(let d):
                if !(d.isZero && d.sign == .minus), let i = Int32(exactly: d) {
                    let raw = fn.allocateValue(type: .int32)
                    out.append(IRInstruction(result: raw, op: .constInt32(i), bytecodeWord: callWord))
                    let boxed = fn.allocateValue(type: .tagged)
                    out.append(IRInstruction(result: boxed, op: .boxInt32(raw), bytecodeWord: callWord))
                    fv = boxed
                } else {
                    let raw = fn.allocateValue(type: .float64)
                    out.append(IRInstruction(result: raw, op: .constFloat64(d), bytecodeWord: callWord))
                    let boxed = fn.allocateValue(type: .tagged)
                    out.append(IRInstruction(result: boxed, op: .boxFloat64(raw), bytecodeWord: callWord))
                    fv = boxed
                }
            case .boolean(let flag):
                let raw = fn.allocateValue(type: .bool)
                out.append(IRInstruction(result: raw, op: .constBool(flag), bytecodeWord: callWord))
                let boxed = fn.allocateValue(type: .tagged)
                out.append(IRInstruction(result: boxed, op: .boxBool(raw), bytecodeWord: callWord))
                fv = boxed
            case .string(let s):
                let str = fn.allocateValue(type: .string)
                out.append(IRInstruction(result: str, op: .constString(s.text), bytecodeWord: callWord))
                fv = str
            case .null:
                let n = fn.allocateValue(type: .tagged)
                out.append(IRInstruction(result: n, op: .constNull, bytecodeWord: callWord))
                fv = n
            default:
                let u = fn.allocateValue(type: .tagged)
                out.append(IRInstruction(result: u, op: .constUndefined, bytecodeWord: callWord))
                fv = u
            }
            out.append(
                IRInstruction(
                    op: .addOwnSlot(
                        object: targetObj,
                        value: fv,
                        beforeShapeID: field.beforeShapeID,
                        afterShapeID: field.afterShapeID,
                        slot: field.slot,
                        protoDepth: 0,
                        hop0: 0,
                        hop1: 0,
                        hop2: 0,
                        hop3: 0,
                        hop4: 0,
                        endsChain: false,
                        source: .classField(
                            ctorVal: ctorVal,
                            isSuper: isSuper,
                            fieldIndex: field.fieldIndex
                        ),
                        deoptID: deoptID
                    ),
                    bytecodeWord: callWord
                )
            )
        }

        if !info.isDerived || info.isForwardingDerived {
            for field in info.baseFields {
                appendConstField(field, on: instVal, isSuper: info.isForwardingDerived, into: &setupInsns)
            }
        }

        fn.blocks[callBlockIdx].instructions.insert(contentsOf: setupInsns, at: callInstIndex)
        let shiftedCallIdx = callInstIndex + setupInsns.count

        let bodyRetVal =
            (info.isDerived && !info.isForwardingDerived)
            ? callResult
            : fn.allocateValue(type: .tagged)

        if !info.isDerived || info.isForwardingDerived {
            var postInsns: [IRInstruction] = []
            if info.isForwardingDerived && !info.derivedFields.isEmpty {
                let baseRes = fn.allocateValue(type: .tagged)
                postInsns.append(
                    IRInstruction(
                        result: baseRes,
                        op: .selectConstructResult(instance: instVal, returned: bodyRetVal),
                        bytecodeWord: callWord
                    )
                )
                for field in info.derivedFields {
                    appendConstField(field, on: baseRes, isSuper: false, into: &postInsns)
                }
                // Bind final `callResult` to `baseRes` via a trivial select or direct replacement.
                postInsns.append(
                    IRInstruction(
                        result: callResult,
                        op: .selectConstructResult(instance: baseRes, returned: bodyRetVal),
                        bytecodeWord: callWord
                    )
                )
            } else {
                postInsns.append(
                    IRInstruction(
                        result: callResult,
                        op: .selectConstructResult(instance: instVal, returned: bodyRetVal),
                        bytecodeWord: callWord
                    )
                )
            }
            fn.blocks[callBlockIdx].instructions.insert(contentsOf: postInsns, at: shiftedCallIdx + 1)
        }

        let site = InlineCallSite(
            calleeCode: targetBodyCode,
            calleeValue: ctorVal,
            receiver: instVal,
            args: args,
            resultReg: resultReg,
            resumeWord: resumeWord,
            deoptID: deoptID,
            needsGuardFunction: false,
            rollbackDeoptID: deoptID
        )
        performInline(
            &fn,
            callBlockID: callBlockID,
            callInstIndex: shiftedCallIdx,
            callResult: bodyRetVal,
            site: site,
            calleeIR: ctorIR
        )
        totalInlinedOps += ctorOps
        return true
    }

    /// Inlined callee feedback wrapper that inherits root realm metadata (ordinary root shape ID,
    /// `Array.prototype` shape/push/pop direct pointers, and root-owned dynamic named cache slots)
    /// when a callee is inlined before compiling on its own.
    private struct JSInlinedCalleeFeedback: Tier2IRFeedback {
        let base: any Tier2IRFeedback
        private unowned(unsafe) let calleeCode: JSBytecode
        private unowned(unsafe) let rootFB: JSTier2Feedback

        init(base: any Tier2IRFeedback, calleeCode: JSBytecode, rootFB: JSTier2Feedback) {
            self.base = base
            self.calleeCode = calleeCode
            self.rootFB = rootFB
        }

        func monomorphicCallee(at word: Int) -> JSBytecode? { base.monomorphicCallee(at: word) }
        func observedTypes(at word: Int) -> IRTypeMask { base.observedTypes(at: word) }
        func monomorphicReadCache(at index: Int) -> (shapeID: UInt32, slot: Int, isOwn: Bool)? {
            base.monomorphicReadCache(at: index)
        }
        func monomorphicReadEntry(at index: Int) -> IRReadCacheEntry? { base.monomorphicReadEntry(at: index) }
        func polymorphicReadEntries(at index: Int) -> [IRReadCacheEntry] {
            base.polymorphicReadEntries(at: index)
        }
        func polymorphicCallees(at word: Int) -> [(shapeID: UInt32, protoShapeID: UInt32, callee: JSBytecode)]
        {
            base.polymorphicCallees(at: word)
        }
        func monomorphicSetterEntry(at index: Int) -> IRReadCacheEntry? {
            base.monomorphicSetterEntry(at: index)
        }
        func monomorphicWriteCache(at index: Int) -> (
            beforeShapeID: UInt32, afterShapeID: UInt32, slot: Int
        )? { base.monomorphicWriteCache(at: index) }
        func monomorphicWriteAdd(at index: Int) -> IRWriteAddEntry? { base.monomorphicWriteAdd(at: index) }
        func calleeFeedback(for nestedCode: JSBytecode) -> (any Tier2IRFeedback)? {
            guard let inner = base.calleeFeedback(for: nestedCode) else { return nil }
            return JSInlinedCalleeFeedback(base: inner, calleeCode: nestedCode, rootFB: rootFB)
        }
        func observedTypedArrayKind(at word: Int) -> JSTypedElementKind? {
            base.observedTypedArrayKind(at: word)
        }
        func isForwardingCall(at word: Int) -> Bool { base.isForwardingCall(at: word) }
        func isForwardingApply(at word: Int) -> Bool { base.isForwardingApply(at: word) }
        func monomorphicBoundCallee(at word: Int) -> (targetCode: JSBytecode, boundArgCount: Int)? {
            base.monomorphicBoundCallee(at: word)
        }
        func monomorphicConstructSite(at word: Int) -> IRConstructSiteInfo? {
            base.monomorphicConstructSite(at: word)
        }
        func ordinaryObjectRootShapeID() -> UInt32? {
            base.ordinaryObjectRootShapeID() ?? rootFB.ordinaryObjectRootShapeID()
        }
        func monomorphicMathIntrinsic(at word: Int) -> (intrinsic: IRMathIntrinsic, directPtr: UInt64)? {
            base.monomorphicMathIntrinsic(at: word)
        }
        func monomorphicArrayIntrinsic(
            at word: Int,
            cacheIndex: Int,
            propName: String
        ) -> (isPush: Bool, directPtr: UInt64)? {
            if let existing = base.monomorphicArrayIntrinsic(
                at: word,
                cacheIndex: cacheIndex,
                propName: propName
            ) {
                return existing
            }
            guard rootFB.arrayPrototypeShapeID != .max,
                let rc = JSTier2Feedback.readEntry(from: calleeCode, at: cacheIndex),
                rc.kind == .data, rc.depth == 1, rc.hop0 == rootFB.arrayPrototypeShapeID
            else { return nil }
            if propName == "push" && rootFB.arrayPushDirectPtr != 0 {
                return (isPush: true, directPtr: rootFB.arrayPushDirectPtr)
            }
            if propName == "pop" && rootFB.arrayPopDirectPtr != 0 {
                return (isPush: false, directPtr: rootFB.arrayPopDirectPtr)
            }
            return nil
        }
        func hasPrivateNamedReceiver(at word: Int) -> Bool { base.hasPrivateNamedReceiver(at: word) }
        func monomorphicNativeDirect(at word: Int) -> UInt64? {
            base.monomorphicNativeDirect(at: word)
        }
        func stringPrototypeDirect(named name: String) -> (
            protoShapeID: UInt32, slot: Int, directPtr: UInt64
        )? {
            base.stringPrototypeDirect(named: name) ?? rootFB.stringPrototypeDirect(named: name)
        }
        func objectKeysDirectPointer() -> UInt64 {
            let p = base.objectKeysDirectPointer()
            return p != 0 ? p : rootFB.objectKeysDirectPointer()
        }
        func allocateDynamicNamedSlot() -> UnsafeMutablePointer<JSTier2DynamicNamedSlot>? {
            rootFB.allocateDynamicNamedSlot()
        }
        func allocateSpreadObjectCache() -> UnsafeMutablePointer<JSTier2SpreadObjectCache>? {
            rootFB.allocateSpreadObjectCache()
        }
    }

    private struct InlineCallSite {
        let calleeCode: JSBytecode
        let calleeValue: IRValue?
        let receiver: IRValue?
        let args: [IRValue]
        let resultReg: Int
        let resumeWord: Int
        let deoptID: Int
        let needsGuardFunction: Bool
        var rollbackDeoptID: Int? = nil
        var spreadArgsArray: IRValue? = nil
    }

    static func isInlinableCallee(
        _ code: JSBytecode,
        allowConstructor: Bool = false,
        allowPureArguments: Bool = false
    ) -> Bool {
        guard code.wordCount <= 320,
            (code.entry.isCallable || (allowConstructor && code.entry.isConstructor))
                && (!code.entry.takesArguments || (allowPureArguments && !code.entry.mirrorsParameters))
                && !code.entry.mirrorsParameters
                && !code.entry.isAsync && !code.entry.isGenerator
                && !code.entry.isAsyncGenerator && !code.entry.isDerived
                && code.environment == nil
        else { return false }
        for hIdx in 0..<code.handlers.count {
            if code.handlers.start[hIdx].kind != .close {
                return false
            }
        }
        var w = 0
        while w < code.wordCount {
            guard let insn = code.instruction(at: w) else { return false }
            if Tier2IRBuilder.isUnsupportedOpcode(insn.opcode) { return false }
            switch insn.opcode {
            case .pushWith, .beginClass, .finishClass, .classKey,
                .getSuperConstructor, .getSuper, .setSuper,
                .bindThis, .bindOuterThis,
                .throw, .construct:
                return false
            default:
                break
            }
            w = insn.end
        }
        return true
    }

    /// Returns `true` when `calleeIR` is guaranteed to inject an uninlinable `callGeneric` or
    /// uneliminable `runtimeFallback` into its caller (which `Tier2Codegen.isEligible` always
    /// rejects at `inlineDepth > 0`). Checks only the callee's unconditional entry block (which
    /// cannot be eliminated by constant-argument branch folding) plus any callee `callGeneric`
    /// site already observed as megamorphic/non-inlinable at runtime.
    private static func calleeHasUnavoidableInlinedDisqualifier(
        _ calleeIR: IRFunction,
        calleeFeedback: (any Tier2IRFeedback)?,
        rootHasTemplateObject: Bool
    ) -> Bool {
        guard let entry = calleeIR.blocks.first else { return false }
        let calleeCode = calleeIR.rootCode
        for inst in entry.instructions {
            switch inst.op {
            case .callGeneric:
                if calleeFeedback?.monomorphicCallee(at: inst.bytecodeWord) == nil {
                    return true
                }
            case .runtimeFallback(let w, _, _):
                if !rootHasTemplateObject {
                    return true
                }
                if let op = calleeCode.instruction(at: w)?.opcode,
                    op != .getLength && op != .getElement && op != .getNamed
                {
                    return true
                }
            case .appendSubstitution:
                return true
            default:
                break
            }
        }
        if let calleeT2 = calleeCode.tier2Feedback {
            for blk in calleeIR.blocks {
                for inst in blk.instructions {
                    if case .callGeneric = inst.op,
                        calleeT2.hasAnyCalleeObservation(at: inst.bytecodeWord),
                        calleeT2.monomorphicCallee(at: inst.bytecodeWord) == nil
                    {
                        return true
                    }
                }
            }
        }
        return false
    }

    private static func feedbackFor(
        code: JSBytecode,
        rootCode: JSBytecode,
        rootFeedback: (any Tier2IRFeedback)?
    ) -> (any Tier2IRFeedback)? {
        guard let rootFeedback else { return nil }
        if code === rootCode { return rootFeedback }
        return rootFeedback.calleeFeedback(for: code)
    }

    private static func activeCalleeOccurrences(
        of target: JSBytecode,
        startingAt snapID: Int,
        in fn: IRFunction
    ) -> Int {
        var count = 0
        var cur: Int? = snapID
        var guardSteps = 0
        while let id = cur, guardSteps <= fn.deoptSnapshots.count {
            let snap = fn.deoptSnapshots[id]
            if snap.calleeCode === target { count += 1 }
            cur = snap.callerSnapshotID
            guardSteps += 1
        }
        return count
    }

    private static func performInline(
        _ fn: inout IRFunction,
        callBlockID: Int,
        callInstIndex: Int,
        callResult: IRValue,
        site: InlineCallSite,
        calleeIR: IRFunction
    ) {
        let callBlockIdx = fn.blockIndex(for: callBlockID)!
        let callWord = fn.blocks[callBlockIdx].instructions[callInstIndex].bytecodeWord
        let preInsns = Array(fn.blocks[callBlockIdx].instructions[0..<callInstIndex])
        let postInsns = Array(fn.blocks[callBlockIdx].instructions[(callInstIndex + 1)...])

        // Create continuation block holding instructions after the call
        let contBlockID = fn.allocateBlock(bytecodeWord: site.resumeWord)
        let contBlockIdx = fn.blockIndex(for: contBlockID)!
        fn.blocks[contBlockIdx].instructions = postInsns

        // Rewrite phi incoming edges in successors of `callBlock` to come from `contBlock`
        let oldSuccs = fn.blocks[callBlockIdx].successors
        for succID in oldSuccs {
            guard let sIdx = fn.blockIndex(for: succID) else { continue }
            for i in fn.blocks[sIdx].instructions.indices {
                guard case .phi(var incoming) = fn.blocks[sIdx].instructions[i].op else { break }
                for eIdx in incoming.indices where incoming[eIdx].fromBlock == callBlockID {
                    incoming[eIdx].fromBlock = contBlockID
                }
                fn.blocks[sIdx].instructions[i].op = .phi(incoming)
            }
        }

        // Truncate `callBlock` to instructions before the call
        fn.blocks[callBlockIdx].instructions = preInsns

        // If promoted from `callGeneric`, insert explicit `guardFunction`
        if site.needsGuardFunction, let fnVal = site.calleeValue {
            fn.blocks[callBlockIdx].instructions.append(
                IRInstruction(
                    op: .guardFunction(fnVal, expectedCode: site.calleeCode, deoptID: site.deoptID),
                    bytecodeWord: callWord
                )
            )
        }

        // Materialize shared `constUndefined` if needed for missing args/receiver/fn
        var lazyUndef: IRValue?
        func getUndef() -> IRValue {
            if let u = lazyUndef { return u }
            let u = fn.allocateValue(type: .tagged)
            fn.blocks[callBlockIdx].instructions.append(
                IRInstruction(result: u, op: .constUndefined, bytecodeWord: callWord)
            )
            lazyUndef = u
            return u
        }

        let boundReceiver = site.receiver ?? getUndef()

        // Create caller continuation snapshot for the nested inline frame chain
        let callSnap = fn.deoptSnapshots[site.deoptID]
        var callerLive = callSnap.liveRegisters
        if let liveAfter = callSnap.postCallLiveRegs {
            callerLive = callerLive.filter { liveAfter.contains($0.key) }
        }
        if site.resultReg >= 0 {
            callerLive.removeValue(forKey: site.resultReg)
        }
        let callerSnapID = fn.addSnapshot(
            calleeCode: callSnap.calleeCode,
            resumeWord: site.resumeWord,
            resultReg: callSnap.resultReg,
            callerSnapshotID: callSnap.callerSnapshotID,
            liveRegisters: callerLive,
            inlineDepth: callSnap.inlineDepth
        )

        // Phase A: Allocate cloned blocks and SSA values (mapping `.param` directly to call arguments)
        var blockMap: [Int: Int] = [:]
        for cb in calleeIR.blocks {
            blockMap[cb.id] = fn.allocateBlock(bytecodeWord: cb.bytecodeWord)
        }

        var valueMap: [Int: IRValue] = [:]
        for cb in calleeIR.blocks {
            for inst in cb.instructions {
                guard let res = inst.result else { continue }
                if case .param(let pIdx) = inst.op {
                    if pIdx == JSBytecode.thisRegister {
                        valueMap[res.id] = boundReceiver
                    } else if pIdx == JSBytecode.functionRegister {
                        valueMap[res.id] = site.calleeValue ?? getUndef()
                    } else if site.calleeCode.entry.takesRest && pIdx == site.calleeCode.parameterCount {
                        let restElems =
                            site.args.count > site.calleeCode.parameterCount
                            ? Array(site.args[site.calleeCode.parameterCount...]) : []
                        let restArr = fn.allocateValue(type: .object)
                        fn.blocks[callBlockIdx].instructions.append(
                            IRInstruction(
                                result: restArr,
                                op: .allocArray(
                                    elems: restElems,
                                    deoptID: site.rollbackDeoptID ?? site.deoptID
                                ),
                                bytecodeWord: callWord
                            )
                        )
                        valueMap[res.id] = restArr
                    } else if site.calleeCode.entry.takesArguments
                        && !site.calleeCode.entry.mirrorsParameters
                        && pIdx
                            == site.calleeCode.parameterCount
                            + (site.calleeCode.entry.takesRest ? 1 : 0)
                    {
                        if let spreadArr = site.spreadArgsArray {
                            valueMap[res.id] = spreadArr
                        } else {
                            let argsArr = fn.allocateValue(type: .object)
                            fn.blocks[callBlockIdx].instructions.append(
                                IRInstruction(
                                    result: argsArr,
                                    op: .allocArray(
                                        elems: site.args,
                                        deoptID: site.rollbackDeoptID ?? site.deoptID
                                    ),
                                    bytecodeWord: callWord
                                )
                            )
                            valueMap[res.id] = argsArr
                        }
                    } else if pIdx >= 0 && pIdx < site.calleeCode.parameterCount && pIdx < site.args.count {
                        valueMap[res.id] = site.args[pIdx]
                    } else {
                        // Inlining always starts a fresh call. Extra arguments never initialize locals.
                        valueMap[res.id] = getUndef()
                    }
                } else {
                    valueMap[res.id] = fn.allocateValue(type: res.type)
                }
            }
        }

        // Phase B: Clone callee deopt snapshots and link into nested caller snapshot chain
        var snapMap: [Int: Int] = [:]
        if let rollbackID = site.rollbackDeoptID {
            for snap in calleeIR.deoptSnapshots {
                snapMap[snap.id] = rollbackID
            }
        } else {
            // Pre-allocate snapshot IDs in order so parent links can be remapped cleanly
            let snapBase = fn.deoptSnapshots.count
            for (idx, snap) in calleeIR.deoptSnapshots.enumerated() {
                snapMap[snap.id] = snapBase + idx
            }
            for snap in calleeIR.deoptSnapshots {
                var remappedLive: [Int: IRValue] = [:]
                for (reg, val) in snap.liveRegisters {
                    remappedLive[reg] = valueMap[val.id] ?? val
                }
                if snap.callerSnapshotID == nil {
                    if let fnVal = site.calleeValue, remappedLive[JSBytecode.functionRegister] == nil {
                        remappedLive[JSBytecode.functionRegister] = fnVal
                    }
                    if remappedLive[JSBytecode.thisRegister] == nil {
                        remappedLive[JSBytecode.thisRegister] = boundReceiver
                    }
                }
                let parentID: Int? =
                    if let oldParent = snap.callerSnapshotID {
                        snapMap[oldParent]!
                    } else {
                        callerSnapID
                    }
                let resReg = snap.callerSnapshotID == nil ? site.resultReg : snap.resultReg
                let depth = callSnap.inlineDepth + 1 + snap.inlineDepth
                _ = fn.addSnapshot(
                    calleeCode: snap.calleeCode,
                    resumeWord: snap.resumeWord,
                    resultReg: resReg,
                    callerSnapshotID: parentID,
                    liveRegisters: remappedLive,
                    inlineDepth: depth
                )
            }
        }

        // Phase C: Clone callee instructions into cloned blocks and collect return edges
        var returnEdges: [IRPhiIncoming] = []
        for cb in calleeIR.blocks {
            let newBID = blockMap[cb.id]!
            let newBIdx = fn.blockIndex(for: newBID)!
            if let oldEntrySnap = cb.entrySnapshotID {
                fn.blocks[newBIdx].entrySnapshotID = snapMap[oldEntrySnap]
            }
            for inst in cb.instructions {
                if case .param = inst.op { continue }

                if case .returnVal(let retVal) = inst.op {
                    let mappedRet = valueMap[retVal.id] ?? retVal
                    returnEdges.append(IRPhiIncoming(fromBlock: newBID, value: mappedRet))
                    fn.blocks[newBIdx].instructions.append(
                        IRInstruction(op: .jump(target: contBlockID), bytecodeWord: inst.bytecodeWord)
                    )
                    continue
                }

                var op = inst.op
                op.mapOperands { v in valueMap[v.id] ?? v }
                if case .phi(var incoming) = op {
                    for i in incoming.indices {
                        incoming[i].fromBlock = blockMap[incoming[i].fromBlock]!
                    }
                    op = .phi(incoming)
                }
                switch op {
                case .loadEnvVar(let c, let off, let isGlobal, let gs, let owner, let d)
                where !isGlobal && owner == nil && site.calleeCode !== fn.rootCode:
                    op = .loadEnvVar(
                        code: c,
                        varOffset: off,
                        isGlobal: false,
                        globalSlot: gs,
                        scopeOwner: site.calleeValue,
                        deoptID: d
                    )
                case .storeEnvVar(let c, let off, let isGlobal, let gs, let val, let owner, let d)
                where !isGlobal && owner == nil && site.calleeCode !== fn.rootCode:
                    op = .storeEnvVar(
                        code: c,
                        varOffset: off,
                        isGlobal: false,
                        globalSlot: gs,
                        value: val,
                        scopeOwner: site.calleeValue,
                        deoptID: d
                    )
                case .getPrivate(let c, let off, let obj, let owner, let d)
                where owner == nil && site.calleeCode !== fn.rootCode:
                    op = .getPrivate(
                        code: c,
                        varOffset: off,
                        object: obj,
                        scopeOwner: site.calleeValue,
                        deoptID: d
                    )
                case .setPrivate(let c, let off, let obj, let val, let owner, let d)
                where owner == nil && site.calleeCode !== fn.rootCode:
                    op = .setPrivate(
                        code: c,
                        varOffset: off,
                        object: obj,
                        value: val,
                        scopeOwner: site.calleeValue,
                        deoptID: d
                    )
                case .hasPrivate(let c, let off, let obj, let owner, let d)
                where owner == nil && site.calleeCode !== fn.rootCode:
                    op = .hasPrivate(
                        code: c,
                        varOffset: off,
                        object: obj,
                        scopeOwner: site.calleeValue,
                        deoptID: d
                    )
                case .jump(let t):
                    op = .jump(target: blockMap[t]!)
                case .branch(let c, let t, let f):
                    op = .branch(condition: c, trueTarget: blockMap[t]!, falseTarget: blockMap[f]!)
                case .switchI32(let v, let low, let targets, let def):
                    op = .switchI32(
                        value: v,
                        low: low,
                        targets: targets.map { blockMap[$0]! },
                        defaultTarget: blockMap[def]!
                    )
                default:
                    break
                }
                if let oldDeopt = op.deoptID {
                    op.setDeoptID(snapMap[oldDeopt]!)
                }
                let newRes = inst.result.map { valueMap[$0.id]! }
                fn.blocks[newBIdx].instructions.append(
                    IRInstruction(result: newRes, op: op, bytecodeWord: inst.bytecodeWord)
                )
            }
        }

        // Jump from `callBlock` into the cloned callee entry block
        let calleeEntryID = blockMap[calleeIR.blocks[0].id]!
        fn.blocks[callBlockIdx].instructions.append(
            IRInstruction(op: .jump(target: calleeEntryID), bytecodeWord: callWord)
        )

        // Wire callee return value(s) into `contBlock`
        if returnEdges.count == 1 {
            fn.replaceAllUses(of: callResult.id, with: returnEdges[0].value)
        } else if returnEdges.count > 1 {
            let contIdx = fn.blockIndex(for: contBlockID)!
            fn.blocks[contIdx].instructions.insert(
                IRInstruction(result: callResult, op: .phi(returnEdges), bytecodeWord: site.resumeWord),
                at: 0
            )
        }
    }

    // MARK: - Pass 2: Type Specialization & Box/Unbox Peephole

    static func specializeTypesAndPeephole(
        _ fn: inout IRFunction,
        feedback: (any Tier2IRFeedback)? = nil
    ) {
        for _ in 0..<6 {
            var changed = false
            if specializeGenericOps(&fn, feedback: feedback) { changed = true }
            if boxUnboxAndConstantPeephole(&fn) { changed = true }
            if unboxTypedPhis(&fn) {
                changed = true
                _ = boxUnboxAndConstantPeephole(&fn)
            }
            Tier2IRBuilder.eliminateTrivialPhis(&fn)
            if !changed { break }
        }
    }

    fileprivate enum KnownScalar {
        case int32(IRValue)
        case float64(IRValue)
        case bool(IRValue)
    }

    private static func buildDefOpMap(_ fn: IRFunction) -> [Int: IROp] {
        var map: [Int: IROp] = [:]
        map.reserveCapacity(fn.values.count)
        for block in fn.blocks {
            for inst in block.instructions {
                if let res = inst.result { map[res.id] = inst.op }
            }
        }
        return map
    }

    private static func knownScalar(of v: IRValue, defs: [Int: IROp]) -> KnownScalar? {
        guard let op = defs[v.id] else { return nil }
        switch op {
        case .boxInt32(let raw): return .int32(raw)
        case .boxFloat64(let raw): return .float64(raw)
        case .boxBool(let raw): return .bool(raw)
        default: return nil
        }
    }

    private static func specializeGenericOps(
        _ fn: inout IRFunction,
        feedback: (any Tier2IRFeedback)?
    ) -> Bool {
        let defs = buildDefOpMap(fn)
        var denseArrayValIDs = Set<Int>()
        if fn.rootCode.tier2DeoptCount == 0 {
            for block in fn.blocks {
                for inst in block.instructions {
                    if case .guardDenseArray(let arr, _) = inst.op {
                        denseArrayValIDs.insert(arr.id)
                    }
                }
            }
        }
        var changed = false

        for bIdx in fn.blocks.indices {
            var newInsns: [IRInstruction] = []
            newInsns.reserveCapacity(fn.blocks[bIdx].instructions.count)

            for inst in fn.blocks[bIdx].instructions {
                let w = inst.bytecodeWord
                guard let res = inst.result else {
                    newInsns.append(inst)
                    continue
                }

                func maskFor(_ deoptID: Int) -> IRTypeMask {
                    guard let feedback else { return [] }
                    let snap = fn.deoptSnapshots[deoptID]
                    let fb = feedbackFor(code: snap.calleeCode, rootCode: fn.rootCode, rootFeedback: feedback)
                    return fb?.observedTypes(at: w) ?? []
                }

                func unboxToI32(_ v: IRValue, deoptID: Int) -> IRValue {
                    if case .int32(let raw) = knownScalar(of: v, defs: defs) { return raw }
                    newInsns.append(IRInstruction(op: .guardInt32(v, deoptID: deoptID), bytecodeWord: w))
                    let u = fn.allocateValue(type: .int32)
                    newInsns.append(
                        IRInstruction(result: u, op: .unboxInt32(v, deoptID: deoptID), bytecodeWord: w)
                    )
                    return u
                }

                func unboxToF64(_ v: IRValue, deoptID: Int) -> IRValue {
                    switch knownScalar(of: v, defs: defs) {
                    case .float64(let raw):
                        return raw
                    case .int32(let raw):
                        let f = fn.allocateValue(type: .float64)
                        newInsns.append(IRInstruction(result: f, op: .i32ToF64(raw), bytecodeWord: w))
                        return f
                    default:
                        newInsns.append(IRInstruction(op: .guardNumber(v, deoptID: deoptID), bytecodeWord: w))
                        let u = fn.allocateValue(type: .float64)
                        newInsns.append(
                            IRInstruction(result: u, op: .unboxFloat64(v, deoptID: deoptID), bytecodeWord: w)
                        )
                        return u
                    }
                }

                switch inst.op {
                case .genericAdd(let a, let b, let deoptID),
                    .genericSub(let a, let b, let deoptID),
                    .genericMul(let a, let b, let deoptID):
                    let ka = knownScalar(of: a, defs: defs)
                    let kb = knownScalar(of: b, defs: defs)
                    let mask = maskFor(deoptID)
                    let bothI32 =
                        (ka.isInt32 && kb.isInt32) || mask.isOnlyInt32
                    let bothNum =
                        (ka.isNumeric && kb.isNumeric) || mask.isOnlyNumber
                    if bothI32 {
                        let la = unboxToI32(a, deoptID: deoptID)
                        let lb = unboxToI32(b, deoptID: deoptID)
                        let raw = fn.allocateValue(type: .int32)
                        let op: IROp =
                            switch inst.op {
                            case .genericAdd: .addI32(la, lb, deoptID: deoptID)
                            case .genericSub: .subI32(la, lb, deoptID: deoptID)
                            default: .mulI32(la, lb, deoptID: deoptID)
                            }
                        newInsns.append(IRInstruction(result: raw, op: op, bytecodeWord: w))
                        newInsns.append(IRInstruction(result: res, op: .boxInt32(raw), bytecodeWord: w))
                        changed = true
                    } else if bothNum {
                        let la = unboxToF64(a, deoptID: deoptID)
                        let lb = unboxToF64(b, deoptID: deoptID)
                        let raw = fn.allocateValue(type: .float64)
                        let op: IROp =
                            switch inst.op {
                            case .genericAdd: .addF64(la, lb)
                            case .genericSub: .subF64(la, lb)
                            default: .mulF64(la, lb)
                            }
                        newInsns.append(IRInstruction(result: raw, op: op, bytecodeWord: w))
                        newInsns.append(IRInstruction(result: res, op: .boxFloat64(raw), bytecodeWord: w))
                        changed = true
                    } else {
                        newInsns.append(inst)
                    }

                case .genericRem(let a, let b, let deoptID):
                    let ka = knownScalar(of: a, defs: defs)
                    let kb = knownScalar(of: b, defs: defs)
                    let mask = maskFor(deoptID)
                    if fn.rootCode.tier2DeoptCount == 0,
                        (ka.isInt32 && kb.isInt32) || mask.isOnlyInt32
                    {
                        let la = unboxToI32(a, deoptID: deoptID)
                        let lb = unboxToI32(b, deoptID: deoptID)
                        let raw = fn.allocateValue(type: .int32)
                        newInsns.append(
                            IRInstruction(result: raw, op: .remI32(la, lb, deoptID: deoptID), bytecodeWord: w)
                        )
                        newInsns.append(IRInstruction(result: res, op: .boxInt32(raw), bytecodeWord: w))
                        changed = true
                    } else if (ka.isNumeric && kb.isNumeric) || mask.isOnlyNumber
                        || (fn.rootCode.tier2DeoptCount == 0 && mask.isEmpty)
                    {
                        let la = unboxToF64(a, deoptID: deoptID)
                        let lb = unboxToF64(b, deoptID: deoptID)
                        let raw = fn.allocateValue(type: .float64)
                        newInsns.append(IRInstruction(result: raw, op: .remF64(la, lb), bytecodeWord: w))
                        newInsns.append(IRInstruction(result: res, op: .boxFloat64(raw), bytecodeWord: w))
                        changed = true
                    } else {
                        newInsns.append(inst)
                    }

                case .genericDiv(let a, let b, let deoptID),
                    .genericPow(let a, let b, let deoptID):
                    let ka = knownScalar(of: a, defs: defs)
                    let kb = knownScalar(of: b, defs: defs)
                    let mask = maskFor(deoptID)
                    if (ka.isNumeric && kb.isNumeric) || mask.isOnlyNumber {
                        let la = unboxToF64(a, deoptID: deoptID)
                        let lb = unboxToF64(b, deoptID: deoptID)
                        let raw = fn.allocateValue(type: .float64)
                        let op: IROp =
                            switch inst.op {
                            case .genericDiv: .divF64(la, lb)
                            default: .powF64(la, lb)
                            }
                        newInsns.append(IRInstruction(result: raw, op: op, bytecodeWord: w))
                        newInsns.append(IRInstruction(result: res, op: .boxFloat64(raw), bytecodeWord: w))
                        changed = true
                    } else {
                        newInsns.append(inst)
                    }

                case .runtimeFallback(let bcWord, let operands, let deoptID)
                where fn.rootCode.tier2DeoptCount == 0 && operands.count == 1
                    && fn.deoptSnapshots[deoptID].inlineDepth == 0
                    && denseArrayValIDs.contains(operands[0].id)
                    && fn.rootCode.instruction(at: bcWord)?.opcode == .getLength:
                    let arr = operands[0]
                    newInsns.append(
                        IRInstruction(
                            result: nil,
                            op: .guardDenseArray(arr, deoptID: deoptID),
                            bytecodeWord: w
                        )
                    )
                    let len = fn.allocateValue(type: .int32)
                    newInsns.append(
                        IRInstruction(result: len, op: .loadArrayLength(array: arr), bytecodeWord: w)
                    )
                    newInsns.append(
                        IRInstruction(result: res, op: .boxInt32(len), bytecodeWord: w)
                    )
                    changed = true

                case .genericNeg(let a, let deoptID):
                    let ka = knownScalar(of: a, defs: defs)
                    let mask = maskFor(deoptID)
                    if fn.rootCode.tier2DeoptCount == 0, ka.isInt32 || mask.isOnlyInt32 {
                        let la = unboxToI32(a, deoptID: deoptID)
                        let raw = fn.allocateValue(type: .int32)
                        newInsns.append(
                            IRInstruction(result: raw, op: .negI32(la, deoptID: deoptID), bytecodeWord: w)
                        )
                        newInsns.append(IRInstruction(result: res, op: .boxInt32(raw), bytecodeWord: w))
                        changed = true
                    } else if ka.isNumeric || mask.isOnlyNumber {
                        let la = unboxToF64(a, deoptID: deoptID)
                        let raw = fn.allocateValue(type: .float64)
                        newInsns.append(IRInstruction(result: raw, op: .negF64(la), bytecodeWord: w))
                        newInsns.append(IRInstruction(result: res, op: .boxFloat64(raw), bytecodeWord: w))
                        changed = true
                    } else {
                        newInsns.append(inst)
                    }

                case .genericBitOp(let bitOp, let a, let b, let deoptID):
                    let ka = knownScalar(of: a, defs: defs)
                    let kb = knownScalar(of: b, defs: defs)
                    let mask = maskFor(deoptID)
                    if (ka.isInt32 && kb.isInt32) || mask.isOnlyInt32 {
                        let la = unboxToI32(a, deoptID: deoptID)
                        let lb = unboxToI32(b, deoptID: deoptID)
                        let raw = fn.allocateValue(type: .int32)
                        let op: IROp =
                            switch bitOp {
                            case .and: .bitAndI32(la, lb)
                            case .or: .bitOrI32(la, lb)
                            case .xor: .bitXorI32(la, lb)
                            case .shl: .shlI32(la, lb)
                            case .shr: .shrI32(la, lb)
                            case .ushr: .ushrI32(la, lb, deoptID: deoptID)
                            }
                        newInsns.append(IRInstruction(result: raw, op: op, bytecodeWord: w))
                        newInsns.append(IRInstruction(result: res, op: .boxInt32(raw), bytecodeWord: w))
                        changed = true
                    } else {
                        newInsns.append(inst)
                    }

                case .genericCmp(let cmpOp, let a, let b, let deoptID):
                    let ka = knownScalar(of: a, defs: defs)
                    let kb = knownScalar(of: b, defs: defs)
                    let mask = maskFor(deoptID)
                    if case .charFromCode(let ch) = defs[a.id],
                        case .constString(let s) = defs[b.id],
                        s.utf16.count == 1, let unit = s.utf16.first
                    {
                        let cVal = fn.allocateValue(type: .int32)
                        newInsns.append(
                            IRInstruction(result: cVal, op: .constInt32(Int32(unit)), bytecodeWord: w)
                        )
                        newInsns.append(
                            IRInstruction(result: res, op: .cmpI32(cmpOp, ch, cVal), bytecodeWord: w)
                        )
                        changed = true
                    } else if case .constString(let s) = defs[a.id],
                        case .charFromCode(let ch) = defs[b.id],
                        s.utf16.count == 1, let unit = s.utf16.first
                    {
                        let cVal = fn.allocateValue(type: .int32)
                        newInsns.append(
                            IRInstruction(result: cVal, op: .constInt32(Int32(unit)), bytecodeWord: w)
                        )
                        newInsns.append(
                            IRInstruction(result: res, op: .cmpI32(cmpOp, cVal, ch), bytecodeWord: w)
                        )
                        changed = true
                    } else if (ka.isInt32 && kb.isInt32) || mask.isOnlyInt32 {
                        let la = unboxToI32(a, deoptID: deoptID)
                        let lb = unboxToI32(b, deoptID: deoptID)
                        newInsns.append(
                            IRInstruction(result: res, op: .cmpI32(cmpOp, la, lb), bytecodeWord: w)
                        )
                        changed = true
                    } else if (ka.isNumeric && kb.isNumeric) || mask.isOnlyNumber {
                        let la = unboxToF64(a, deoptID: deoptID)
                        let lb = unboxToF64(b, deoptID: deoptID)
                        newInsns.append(
                            IRInstruction(result: res, op: .cmpF64(cmpOp, la, lb), bytecodeWord: w)
                        )
                        changed = true
                    } else {
                        newInsns.append(inst)
                    }

                case .strictEq(let a, let b), .strictNe(let a, let b):
                    let ka = knownScalar(of: a, defs: defs)
                    let kb = knownScalar(of: b, defs: defs)
                    let cmpOp: IRCompareOp = if case .strictEq = inst.op { .eq } else { .ne }
                    if case .charFromCode(let ch) = defs[a.id],
                        case .constString(let s) = defs[b.id]
                    {
                        if s.utf16.count == 1, let unit = s.utf16.first {
                            let cVal = fn.allocateValue(type: .int32)
                            newInsns.append(
                                IRInstruction(result: cVal, op: .constInt32(Int32(unit)), bytecodeWord: w)
                            )
                            newInsns.append(
                                IRInstruction(result: res, op: .cmpI32(cmpOp, ch, cVal), bytecodeWord: w)
                            )
                        } else {
                            newInsns.append(
                                IRInstruction(result: res, op: .constBool(cmpOp == .ne), bytecodeWord: w)
                            )
                        }
                        changed = true
                    } else if case .constString(let s) = defs[a.id],
                        case .charFromCode(let ch) = defs[b.id]
                    {
                        if s.utf16.count == 1, let unit = s.utf16.first {
                            let cVal = fn.allocateValue(type: .int32)
                            newInsns.append(
                                IRInstruction(result: cVal, op: .constInt32(Int32(unit)), bytecodeWord: w)
                            )
                            newInsns.append(
                                IRInstruction(result: res, op: .cmpI32(cmpOp, ch, cVal), bytecodeWord: w)
                            )
                        } else {
                            newInsns.append(
                                IRInstruction(result: res, op: .constBool(cmpOp == .ne), bytecodeWord: w)
                            )
                        }
                        changed = true
                    } else if case .int32(let la) = ka, case .int32(let lb) = kb {
                        newInsns.append(
                            IRInstruction(result: res, op: .cmpI32(cmpOp, la, lb), bytecodeWord: w)
                        )
                        changed = true
                    } else if ka.isNumeric && kb.isNumeric {
                        let la: IRValue
                        switch ka {
                        case .float64(let f): la = f
                        case .int32(let i):
                            let conv = fn.allocateValue(type: .float64)
                            newInsns.append(IRInstruction(result: conv, op: .i32ToF64(i), bytecodeWord: w))
                            la = conv
                        default: fatalError("unreachable")
                        }
                        let lb: IRValue
                        switch kb {
                        case .float64(let f): lb = f
                        case .int32(let i):
                            let conv = fn.allocateValue(type: .float64)
                            newInsns.append(IRInstruction(result: conv, op: .i32ToF64(i), bytecodeWord: w))
                            lb = conv
                        default: fatalError("unreachable")
                        }
                        newInsns.append(
                            IRInstruction(result: res, op: .cmpF64(cmpOp, la, lb), bytecodeWord: w)
                        )
                        changed = true
                    } else {
                        newInsns.append(inst)
                    }

                default:
                    newInsns.append(inst)
                }
            }
            fn.blocks[bIdx].instructions = newInsns
        }
        return changed
    }

    /// Folds `unbox(box(x)) -> x`, `box(unbox(x)) -> x`, redundant scalar guards, and pure constants.
    private static func boxUnboxAndConstantPeephole(_ fn: inout IRFunction) -> Bool {
        var defs = buildDefOpMap(fn)
        var forwarded: [Int: IRValue] = [:]
        var changed = false
        var foldedBranch = false

        func resolve(_ v: IRValue) -> IRValue {
            var cur = v
            while let next = forwarded[cur.id] { cur = next }
            return cur
        }

        func defOp(of v: IRValue) -> IROp? {
            defs[resolve(v).id]
        }

        for bIdx in fn.blocks.indices {
            var i = 0
            while i < fn.blocks[bIdx].instructions.count {
                let inst = fn.blocks[bIdx].instructions[i]

                // 1. Delete or narrow trivially satisfied type guards
                switch inst.op {
                case .guardInt32(let v, let deoptID):
                    let rv = resolve(v)
                    if rv.type == .int32 || knownScalar(of: rv, defs: defs).isInt32 {
                        fn.blocks[bIdx].instructions.remove(at: i)
                        changed = true
                        continue
                    }
                    if case .selectTupleElem(_, let elems) = defOp(of: rv),
                        elems.allSatisfy({ knownScalar(of: resolve($0), defs: defs).isInt32 })
                    {
                        fn.blocks[bIdx].instructions.remove(at: i)
                        changed = true
                        continue
                    }
                    if case .boxFloat64(let rawF) = defOp(of: rv) {
                        fn.blocks[bIdx].instructions[i].op = .guardInt32(resolve(rawF), deoptID: deoptID)
                        changed = true
                    } else {
                        // Drop `guardInt32(v, d)` when a matching `unboxInt32(v, d)` follows in
                        // the same block with no intervening side effects or different deoptID
                        // (unlocks `load + unbox` fusion for binary expressions `a.x + a.y`).
                        var k = i + 1
                        var redundant = false
                        while k < fn.blocks[bIdx].instructions.count {
                            let nextInst = fn.blocks[bIdx].instructions[k]
                            if nextInst.op.isTerminator { break }
                            if case .unboxInt32(let uv, let ud) = nextInst.op,
                                resolve(uv).id == rv.id && ud == deoptID
                            {
                                redundant = true
                                break
                            }
                            if let nd = nextInst.op.deoptID, nd != deoptID { break }
                            switch nextInst.op.memoryEffect {
                            case .none, .readHeap, .guardCheck: k += 1
                            default: k = fn.blocks[bIdx].instructions.count
                            }
                        }
                        if redundant {
                            fn.blocks[bIdx].instructions.remove(at: i)
                            changed = true
                            continue
                        }
                    }
                case .guardNumber(let v, let deoptID):
                    let rv = resolve(v)
                    if rv.type == .int32 || rv.type == .float64 || knownScalar(of: rv, defs: defs).isNumeric {
                        fn.blocks[bIdx].instructions.remove(at: i)
                        changed = true
                        continue
                    } else {
                        var k = i + 1
                        var redundant = false
                        while k < fn.blocks[bIdx].instructions.count {
                            let nextInst = fn.blocks[bIdx].instructions[k]
                            if nextInst.op.isTerminator { break }
                            if case .unboxFloat64(let uv, let ud) = nextInst.op,
                                resolve(uv).id == rv.id && ud == deoptID
                            {
                                redundant = true
                                break
                            }
                            if let nd = nextInst.op.deoptID, nd != deoptID { break }
                            switch nextInst.op.memoryEffect {
                            case .none, .readHeap, .guardCheck: k += 1
                            default: k = fn.blocks[bIdx].instructions.count
                            }
                        }
                        if redundant {
                            fn.blocks[bIdx].instructions.remove(at: i)
                            changed = true
                            continue
                        }
                    }
                case .guardBool(let v, _):
                    let rv = resolve(v)
                    if rv.type == .bool || knownScalar(of: rv, defs: defs).isBool {
                        fn.blocks[bIdx].instructions.remove(at: i)
                        changed = true
                        continue
                    }
                case .guardObject(let v, _):
                    let rv = resolve(v)
                    if rv.type == .object {
                        fn.blocks[bIdx].instructions.remove(at: i)
                        changed = true
                        continue
                    }
                    if case .selectTupleElem(_, let elems) = defOp(of: rv), !elems.isEmpty,
                        elems.allSatisfy({
                            let re = resolve($0)
                            if re.type == .object { return true }
                            if case .allocArray = defOp(of: re) { return true }
                            return false
                        })
                    {
                        fn.blocks[bIdx].instructions.remove(at: i)
                        changed = true
                        continue
                    }
                case .guardDenseArray(let v, _):
                    let rv = resolve(v)
                    if case .selectTupleElem(_, let elems) = defOp(of: rv), !elems.isEmpty,
                        elems.allSatisfy({
                            if case .allocArray = defOp(of: $0) { return true }
                            return false
                        })
                    {
                        fn.blocks[bIdx].instructions.remove(at: i)
                        changed = true
                        continue
                    }
                case .guardPristineArrayIter(let v, let deoptID):
                    let rv = resolve(v)
                    if case .selectTupleElem(_, let elems) = defOp(of: rv), !elems.isEmpty,
                        elems.allSatisfy({
                            if case .allocArray = defOp(of: $0) { return true }
                            return false
                        })
                    {
                        fn.blocks[bIdx].instructions[i].op = .guardArrayIteratorIntact(deoptID: deoptID)
                        changed = true
                    }
                case .iterCloseFast(let v, _, _):
                    let rv = resolve(v)
                    if case .selectTupleElem(_, let elems) = defOp(of: rv), !elems.isEmpty,
                        elems.allSatisfy({
                            if case .allocArray = defOp(of: $0) { return true }
                            return false
                        })
                    {
                        fn.blocks[bIdx].instructions.remove(at: i)
                        changed = true
                        continue
                    }
                case .guardString(let v, _):
                    if resolve(v).type == .string {
                        fn.blocks[bIdx].instructions.remove(at: i)
                        changed = true
                        continue
                    }
                case .guardBounds(let idx, let len, _):
                    if case .constInt32(let ci) = defOp(of: idx),
                        case .constInt32(let cl) = defOp(of: len),
                        ci >= 0 && ci < cl
                    {
                        fn.blocks[bIdx].instructions.remove(at: i)
                        changed = true
                        continue
                    }
                case .branch(let cond, let tTarget, let fTarget):
                    if case .constBool(let flag) = defOp(of: cond) {
                        fn.blocks[bIdx].instructions[i].op = .jump(target: flag ? tTarget : fTarget)
                        fn.cfgDirty = true
                        changed = true
                        foldedBranch = true
                    }
                default:
                    break
                }

                guard let res = inst.result else {
                    i += 1
                    continue
                }

                // 2. Fold box/unbox pairs and conversions
                var replacement: IRValue?
                var rewriteOp: IROp?

                switch inst.op {
                case .loadArrayLength(let arr):
                    if case .selectTupleElem(_, let elems) = defOp(of: arr), !elems.isEmpty {
                        var commonLen: Int? = nil
                        var allMatch = true
                        for e in elems {
                            if case .allocArray(let inner, _) = defOp(of: e) {
                                if let cl = commonLen {
                                    if cl != inner.count {
                                        allMatch = false
                                        break
                                    }
                                } else {
                                    commonLen = inner.count
                                }
                            } else {
                                allMatch = false
                                break
                            }
                        }
                        if allMatch, let len = commonLen {
                            rewriteOp = .constInt32(Int32(len))
                        }
                    }
                case .loadDenseElem(let storage, let index, _):
                    if case .loadArrayStorage(let arr) = defOp(of: storage),
                        case .selectTupleElem(let outerIdx, let outerElems) = defOp(of: arr),
                        !outerElems.isEmpty,
                        case .constInt32(let c) = defOp(of: index), c >= 0
                    {
                        let k = Int(c)
                        var projected: [IRValue] = []
                        projected.reserveCapacity(outerElems.count)
                        for e in outerElems {
                            if case .allocArray(let inner, _) = defOp(of: e), k < inner.count {
                                projected.append(resolve(inner[k]))
                            } else {
                                break
                            }
                        }
                        if projected.count == outerElems.count {
                            // Verify none of the inner arrays are mutated anywhere in the function.
                            let innerIDs = Set(outerElems.map { resolve($0).id })
                            var mutated = false
                            for blk in fn.blocks where !mutated {
                                for uInst in blk.instructions {
                                    switch uInst.op {
                                    case .storeDenseElem(let st, _, _):
                                        if case .loadArrayStorage(let a) = defOp(of: st),
                                            innerIDs.contains(resolve(a).id)
                                        {
                                            mutated = true
                                        }
                                    case .arrayPush1(let a, _, _), .arrayPop(let a, _),
                                        .appendSpreadDense(let a, _, _):
                                        if innerIDs.contains(resolve(a).id) { mutated = true }
                                    case .callDirect(_, _, let r, let args, _, _, _):
                                        if innerIDs.contains(resolve(r).id)
                                            || args.contains(where: { innerIDs.contains(resolve($0).id) })
                                        {
                                            mutated = true
                                        }
                                    case .callGeneric(let c, let r, let args, _, _, _, _, _, _):
                                        if innerIDs.contains(resolve(c).id)
                                            || innerIDs.contains(resolve(r).id)
                                            || args.contains(where: { innerIDs.contains(resolve($0).id) })
                                        {
                                            mutated = true
                                        }
                                    case .storeOwnSlot(_, _, let v, _):
                                        if innerIDs.contains(resolve(v).id) { mutated = true }
                                    default:
                                        break
                                    }
                                    if mutated { break }
                                }
                            }
                            if !mutated {
                                rewriteOp = .selectTupleElem(
                                    index: resolve(outerIdx),
                                    elems: projected
                                )
                            }
                        }
                    }
                case .unboxInt32(let v, let deoptID):
                    if case .boxInt32(let raw) = defOp(of: v) {
                        replacement = resolve(raw)
                    } else if case .boxFloat64(let rawF) = defOp(of: v) {
                        rewriteOp = .f64ToI32(resolve(rawF), deoptID: deoptID)
                    } else if case .selectTupleElem(let idx, let elems) = defOp(of: v) {
                        var rawI32s: [IRValue] = []
                        rawI32s.reserveCapacity(elems.count)
                        for e in elems {
                            if case .int32(let r) = knownScalar(of: resolve(e), defs: defs) {
                                rawI32s.append(resolve(r))
                            } else {
                                break
                            }
                        }
                        if rawI32s.count == elems.count {
                            rewriteOp = .selectTupleI32(index: resolve(idx), elems: rawI32s)
                        }
                    }
                case .unboxFloat64(let v, _):
                    if case .boxFloat64(let raw) = defOp(of: v) {
                        replacement = resolve(raw)
                    } else if case .boxInt32(let raw) = defOp(of: v) {
                        rewriteOp = .i32ToF64(resolve(raw))
                    }
                case .unboxBool(let v, _):
                    if case .boxBool(let raw) = defOp(of: v) { replacement = resolve(raw) }
                case .toBool(let v):
                    if case .boxBool(let raw) = defOp(of: v) {
                        replacement = resolve(raw)
                    } else if case .boxInt32(let raw) = defOp(of: v) {
                        let zero = fn.allocateValue(type: .int32)
                        fn.blocks[bIdx].instructions.insert(
                            IRInstruction(result: zero, op: .constInt32(0), bytecodeWord: inst.bytecodeWord),
                            at: i
                        )
                        defs[zero.id] = .constInt32(0)
                        i += 1
                        rewriteOp = .cmpI32(.ne, resolve(raw), zero)
                    }
                case .isNullish(let v):
                    let rv = resolve(v)
                    if rv.type == .object || rv.type == .borrowedObj || rv.type == .string
                        || !rv.type.isTaggedCompatible
                    {
                        rewriteOp = .constBool(false)
                    } else {
                        switch defOp(of: rv) {
                        case .constUndefined, .constNull:
                            rewriteOp = .constBool(true)
                        case .boxInt32, .boxFloat64, .boxBool, .constString, .allocArray, .charFromCode:
                            rewriteOp = .constBool(false)
                        default:
                            break
                        }
                    }
                case .selectConstructResult(let instVal, let retVal):
                    let rRet = resolve(retVal)
                    if rRet.type == .string || !rRet.type.isTaggedCompatible {
                        replacement = resolve(instVal)
                    } else {
                        switch defOp(of: rRet) {
                        case .constUndefined, .constNull, .constBool, .constInt32, .constFloat64,
                            .constString, .boxInt32, .boxFloat64, .boxBool, .charFromCode:
                            replacement = resolve(instVal)
                        default:
                            break
                        }
                    }

                case .isUndefined(let v):
                    let rv = resolve(v)
                    if rv.type == .object || rv.type == .borrowedObj || rv.type == .string
                        || !rv.type.isTaggedCompatible
                    {
                        rewriteOp = .constBool(false)
                    } else {
                        switch defOp(of: rv) {
                        case .constUndefined:
                            rewriteOp = .constBool(true)
                        case .constNull, .boxInt32, .boxFloat64, .boxBool, .constString, .allocArray,
                            .charFromCode:
                            rewriteOp = .constBool(false)
                        default:
                            break
                        }
                    }
                case .unboxRawBitsI32(let v, _):
                    if case .boxRawBitsI32(let raw) = defOp(of: v) {
                        replacement = resolve(raw)
                    }

                case .boxRawBitsI32(let v):
                    if case .unboxRawBitsI32(let orig, _) = defOp(of: v) {
                        replacement = resolve(orig)
                    }

                case .boxInt32(let v):
                    if case .unboxInt32(let orig, _) = defOp(of: v) { replacement = resolve(orig) }
                case .boxFloat64(let v):
                    if case .unboxFloat64(let orig, _) = defOp(of: v) { replacement = resolve(orig) }
                case .boxBool(let v):
                    if case .unboxBool(let orig, _) = defOp(of: v) { replacement = resolve(orig) }
                case .f64ToI32(let v, _), .f64ToI32Trunc(let v):
                    if case .i32ToF64(let orig) = defOp(of: v) { replacement = resolve(orig) }
                case .toNumber(let v, _):
                    let rv = resolve(v)
                    if knownScalar(of: rv, defs: defs).isNumeric { replacement = rv }
                case .i32ToF64(let v):
                    if case .constInt32(let c) = defOp(of: v) { rewriteOp = .constFloat64(Double(c)) }
                case .logicalNot(let v):
                    if case .constBool(let flag) = defOp(of: v) { rewriteOp = .constBool(!flag) }
                case .addI32(let a, let b, _):
                    if case .constInt32(let ca) = defOp(of: a), case .constInt32(let cb) = defOp(of: b) {
                        let (sum, ovf) = ca.addingReportingOverflow(cb)
                        if !ovf { rewriteOp = .constInt32(sum) }
                    }
                case .subI32(let a, let b, _):
                    if case .constInt32(let ca) = defOp(of: a), case .constInt32(let cb) = defOp(of: b) {
                        let (diff, ovf) = ca.subtractingReportingOverflow(cb)
                        if !ovf { rewriteOp = .constInt32(diff) }
                    }
                case .mulI32(let a, let b, _):
                    if case .constInt32(let ca) = defOp(of: a), case .constInt32(let cb) = defOp(of: b) {
                        let (prod, ovf) = ca.multipliedReportingOverflow(by: cb)
                        if !ovf && !(prod == 0 && (ca < 0 || cb < 0)) {
                            rewriteOp = .constInt32(prod)
                        }
                    }
                case .remI32(let a, let b, _, _):
                    if case .constInt32(let ca) = defOp(of: a), case .constInt32(let cb) = defOp(of: b),
                        cb != 0, !(ca == .min && cb == -1)
                    {
                        let r = ca % cb
                        if !(r == 0 && ca < 0) {
                            rewriteOp = .constInt32(r)
                        }
                    }
                case .bitAndI32(let a, let b):
                    if case .constInt32(let ca) = defOp(of: a), case .constInt32(let cb) = defOp(of: b) {
                        rewriteOp = .constInt32(ca & cb)
                    }
                case .bitOrI32(let a, let b):
                    if case .constInt32(let ca) = defOp(of: a), case .constInt32(let cb) = defOp(of: b) {
                        rewriteOp = .constInt32(ca | cb)
                    }
                case .bitXorI32(let a, let b):
                    if case .constInt32(let ca) = defOp(of: a), case .constInt32(let cb) = defOp(of: b) {
                        rewriteOp = .constInt32(ca ^ cb)
                    }
                case .cmpI32(let op, let a, let b):
                    if case .constInt32(let ca) = defOp(of: a), case .constInt32(let cb) = defOp(of: b) {
                        rewriteOp = .constBool(evalCmp(op, ca, cb))
                    }
                case .addF64(let a, let b):
                    if case .constFloat64(let ca) = defOp(of: a), case .constFloat64(let cb) = defOp(of: b) {
                        rewriteOp = .constFloat64(ca + cb)
                    }
                case .subF64(let a, let b):
                    if case .constFloat64(let ca) = defOp(of: a), case .constFloat64(let cb) = defOp(of: b) {
                        rewriteOp = .constFloat64(ca - cb)
                    }
                case .mulF64(let a, let b):
                    if case .constFloat64(let ca) = defOp(of: a), case .constFloat64(let cb) = defOp(of: b) {
                        rewriteOp = .constFloat64(ca * cb)
                    }
                case .cmpF64(let op, let a, let b):
                    if case .constFloat64(let ca) = defOp(of: a), case .constFloat64(let cb) = defOp(of: b) {
                        rewriteOp = .constBool(evalCmp(op, ca, cb))
                    }
                case .stringLength(let s):
                    if case .constString(let text) = defOp(of: s) {
                        rewriteOp = .constInt32(Int32(text.utf16.count))
                    } else if case .appendSubInt32(let base, let valI32, let code, let constIdx) = defOp(
                        of: s
                    ) {
                        let suffixLen: Int32 =
                            if case .string(let suf) = code.constants[constIdx] {
                                Int32(suf.length)
                            } else {
                                0
                            }
                        let baseLen = fn.allocateValue(type: .int32)
                        let digitLen = fn.allocateValue(type: .int32)
                        fn.blocks[bIdx].instructions.insert(
                            IRInstruction(
                                result: baseLen,
                                op: .stringLength(string: resolve(base)),
                                bytecodeWord: inst.bytecodeWord
                            ),
                            at: i
                        )
                        defs[baseLen.id] = .stringLength(string: resolve(base))
                        i += 1
                        fn.blocks[bIdx].instructions.insert(
                            IRInstruction(
                                result: digitLen,
                                op: .int32DecimalLength(resolve(valI32)),
                                bytecodeWord: inst.bytecodeWord
                            ),
                            at: i
                        )
                        defs[digitLen.id] = .int32DecimalLength(resolve(valI32))
                        i += 1
                        if suffixLen == 0 {
                            rewriteOp = .addI32Wrap(baseLen, digitLen)
                        } else {
                            let sumBD = fn.allocateValue(type: .int32)
                            let sufConst = fn.allocateValue(type: .int32)
                            fn.blocks[bIdx].instructions.insert(
                                IRInstruction(
                                    result: sumBD,
                                    op: .addI32Wrap(baseLen, digitLen),
                                    bytecodeWord: inst.bytecodeWord
                                ),
                                at: i
                            )
                            defs[sumBD.id] = .addI32Wrap(baseLen, digitLen)
                            i += 1
                            fn.blocks[bIdx].instructions.insert(
                                IRInstruction(
                                    result: sufConst,
                                    op: .constInt32(suffixLen),
                                    bytecodeWord: inst.bytecodeWord
                                ),
                                at: i
                            )
                            defs[sufConst.id] = .constInt32(suffixLen)
                            i += 1
                            rewriteOp = .addI32Wrap(sumBD, sufConst)
                        }
                    }
                case .appendSubstitution(let base, let val, let code, let constIdx, _):
                    if case .boxInt32(let rawI32) = defOp(of: val) {
                        rewriteOp = .appendSubInt32(
                            base: resolve(base),
                            value: resolve(rawI32),
                            code: code,
                            constantIndex: constIdx
                        )
                    }
                case .loadOwnSlot(let obj, _):
                    if case .loadTemplateObject(let tCode, let siteIdx) = defOp(of: obj) {
                        // A template object's only own non-index named data property is `"raw"`.
                        rewriteOp = .loadTemplateRaw(code: tCode, siteIndex: siteIdx)
                    }
                case .runtimeFallback(let bcWord, let ops, let deoptID):
                    let snapCode = fn.deoptSnapshots[deoptID].calleeCode
                    if let bcInsn = snapCode.instruction(at: bcWord) {
                        switch bcInsn.opcode {
                        case .getLength where ops.count == 1:
                            if case .loadTemplateObject(let tCode, let siteIdx) = defOp(of: ops[0]) {
                                let count = Int32(tCode.templates[Int32(siteIdx)].pointee.cooked.count)
                                let raw = fn.allocateValue(type: .int32)
                                fn.blocks[bIdx].instructions.insert(
                                    IRInstruction(
                                        result: raw,
                                        op: .constInt32(count),
                                        bytecodeWord: inst.bytecodeWord
                                    ),
                                    at: i
                                )
                                defs[raw.id] = .constInt32(count)
                                i += 1
                                rewriteOp = .boxInt32(raw)
                            } else if case .loadTemplateRaw(let tCode, let siteIdx) = defOp(of: ops[0]) {
                                let count = Int32(tCode.templates[Int32(siteIdx)].pointee.raw.count)
                                let raw = fn.allocateValue(type: .int32)
                                fn.blocks[bIdx].instructions.insert(
                                    IRInstruction(
                                        result: raw,
                                        op: .constInt32(count),
                                        bytecodeWord: inst.bytecodeWord
                                    ),
                                    at: i
                                )
                                defs[raw.id] = .constInt32(count)
                                i += 1
                                rewriteOp = .boxInt32(raw)
                            }
                        case .getElement where ops.count == 2:
                            let constIdx: Int? = {
                                if case .boxInt32(let raw) = defOp(of: ops[1]),
                                    case .constInt32(let c) = defOp(of: raw)
                                {
                                    return Int(c)
                                }
                                return nil
                            }()
                            if let k = constIdx, k >= 0 {
                                if case .loadTemplateObject(let tCode, let siteIdx) = defOp(of: ops[0]) {
                                    let cooked = tCode.templates[Int32(siteIdx)].pointee.cooked
                                    if k < cooked.count {
                                        if let s = cooked[k] {
                                            rewriteOp = .constString(s.text)
                                            fn.values[res.id].type = .string
                                            fn.blocks[bIdx].instructions[i].result = IRValue(
                                                id: res.id,
                                                type: .string
                                            )
                                        } else {
                                            rewriteOp = .constUndefined
                                        }
                                    }
                                } else if case .loadTemplateRaw(let tCode, let siteIdx) = defOp(of: ops[0]) {
                                    let rawArr = tCode.templates[Int32(siteIdx)].pointee.raw
                                    if k < rawArr.count {
                                        rewriteOp = .constString(rawArr[k])
                                        fn.values[res.id].type = .string
                                        fn.blocks[bIdx].instructions[i].result = IRValue(
                                            id: res.id,
                                            type: .string
                                        )
                                    }
                                }
                            }
                        case .getNamed where ops.count == 1:
                            if case .loadTemplateObject(let tCode, let siteIdx) = defOp(of: ops[0]) {
                                let nameIdx = bcInsn.operands[2].word
                                if snapCode.names[nameIdx].pointee.text.text == "raw" {
                                    rewriteOp = .loadTemplateRaw(code: tCode, siteIndex: siteIdx)
                                }
                            }
                        default:
                            break
                        }
                    }
                default:
                    break
                }

                if let replacement {
                    let canonical = resolve(replacement)
                    fn.blocks[bIdx].instructions.remove(at: i)
                    forwarded[res.id] = canonical
                    defs.removeValue(forKey: res.id)
                    changed = true
                } else if let rewriteOp {
                    fn.blocks[bIdx].instructions[i].op = rewriteOp
                    defs[res.id] = rewriteOp
                    changed = true
                    i += 1
                } else {
                    i += 1
                }
            }
        }

        if !forwarded.isEmpty {
            fn.replaceAllUses(mapping: forwarded)
        }

        // Unbox `boxInt32`/`boxFloat64`/`boxBool` references inside deopt snapshots to their raw
        // scalar SSA values so cold deopt metadata never keeps hot-loop boxing alive.
        for sIdx in fn.deoptSnapshots.indices {
            for (reg, val) in fn.deoptSnapshots[sIdx].liveRegisters {
                if let op = defOp(of: val) {
                    switch op {
                    case .boxInt32(let raw), .boxFloat64(let raw), .boxBool(let raw):
                        fn.deoptSnapshots[sIdx].liveRegisters[reg] = resolve(raw)
                        changed = true
                    default:
                        break
                    }
                }
            }
            for wbIdx in fn.deoptSnapshots[sIdx].slotWritebacks.indices {
                let val = fn.deoptSnapshots[sIdx].slotWritebacks[wbIdx].value
                if let op = defOp(of: val) {
                    switch op {
                    case .boxInt32(let raw), .boxFloat64(let raw), .boxBool(let raw):
                        fn.deoptSnapshots[sIdx].slotWritebacks[wbIdx].value = resolve(raw)
                        changed = true
                    default:
                        break
                    }
                }
            }
        }
        if foldedBranch {
            fn.ensureCFGAndLoops()
        }
        // Unbox tagged phis whose incoming edges are all `boxRawBitsI32(...)` (dense-array `for-of` index).
        if unboxRawBitsPhis(&fn) {
            changed = true
        }
        return changed
    }

    /// Replaces tagged values in deopt snapshots with a dominating `unboxInt32`/`unboxFloat64`
    /// result when every user of that snapshot is strictly dominated by the unbox. Run once before
    /// final DCE so `loadOwnSlot`/`loadDenseElem` results drop to single-use and fuse cleanly with
    /// their `unbox*` in codegen without adding repeated fixed-point overhead.
    private static func unboxDominatedSnapshotValues(_ fn: inout IRFunction) {
        var unboxByTagged: [Int: (blockID: Int, instIdx: Int, unboxed: IRValue)] = [:]
        for b in fn.blocks {
            for (idx, inst) in b.instructions.enumerated() {
                guard let res = inst.result else { continue }
                switch inst.op {
                case .unboxInt32(let src, _), .unboxFloat64(let src, _):
                    if unboxByTagged[src.id] == nil {
                        unboxByTagged[src.id] = (b.id, idx, res)
                    }
                default:
                    break
                }
            }
        }
        guard !unboxByTagged.isEmpty else { return }

        var snapUseSites: [Int: [(blockID: Int, instIdx: Int)]] = [:]
        for b in fn.blocks {
            if let eid = b.entrySnapshotID {
                snapUseSites[eid, default: []].append((b.id, -1))
            }
            for (idx, inst) in b.instructions.enumerated() {
                if let dID = inst.op.deoptID {
                    snapUseSites[dID, default: []].append((b.id, idx))
                }
            }
        }
        for sIdx in fn.deoptSnapshots.indices {
            guard let sites = snapUseSites[sIdx], !sites.isEmpty else { continue }
            for (reg, val) in fn.deoptSnapshots[sIdx].liveRegisters {
                if let ub = unboxByTagged[val.id],
                    sites.allSatisfy({ site in
                        (site.blockID == ub.blockID && site.instIdx > ub.instIdx)
                            || (site.blockID != ub.blockID && fn.dominates(ub.blockID, site.blockID))
                    })
                {
                    fn.deoptSnapshots[sIdx].liveRegisters[reg] = ub.unboxed
                }
            }
        }
    }

    /// Unboxes tagged phis whose incoming values are all `boxRawBitsI32(...)` (or sibling raw-bits phis),
    /// keeping `boxRawBitsI32(newPhi)` in snapshots so deopt materializes the exact raw bit pattern.
    private static func unboxRawBitsPhis(_ fn: inout IRFunction) -> Bool {
        var defs: [Int: IROp] = [:]
        var phiOrder: [Int] = []
        var phiInfo: [Int: (bIdx: Int, iIdx: Int, incoming: [IRPhiIncoming])] = [:]
        for bIdx in fn.blocks.indices {
            for (iIdx, inst) in fn.blocks[bIdx].instructions.enumerated() {
                guard let res = inst.result else { continue }
                defs[res.id] = inst.op
                if case .phi(let incoming) = inst.op, res.type == .tagged, !incoming.isEmpty {
                    phiOrder.append(res.id)
                    phiInfo[res.id] = (bIdx, iIdx, incoming)
                }
            }
        }
        guard !phiOrder.isEmpty else { return false }

        var rawBitsPhiIDs = Set<Int>(phiOrder)
        var refining = true
        while refining {
            refining = false
            for pid in phiOrder where rawBitsPhiIDs.contains(pid) {
                let incoming = phiInfo[pid]!.incoming
                let ok = incoming.allSatisfy { edge in
                    if rawBitsPhiIDs.contains(edge.value.id) { return true }
                    if case .boxRawBitsI32 = defs[edge.value.id] { return true }
                    return false
                }
                if !ok {
                    rawBitsPhiIDs.remove(pid)
                    refining = true
                }
            }
        }
        guard !rawBitsPhiIDs.isEmpty else { return false }

        var newPhiVal: [Int: IRValue] = [:]
        var newBoxVal: [Int: IRValue] = [:]
        for oldID in phiOrder where rawBitsPhiIDs.contains(oldID) {
            newPhiVal[oldID] = fn.allocateValue(type: .int32)
            newBoxVal[oldID] = fn.allocateValue(type: .tagged)
        }

        var postPhiBoxesByBlock: [Int: [IRInstruction]] = [:]
        for oldID in phiOrder where rawBitsPhiIDs.contains(oldID) {
            let info = phiInfo[oldID]!
            let newPhi = newPhiVal[oldID]!
            let newBox = newBoxVal[oldID]!
            let bWord = fn.blocks[info.bIdx].bytecodeWord
            var newIncoming: [IRPhiIncoming] = []
            newIncoming.reserveCapacity(info.incoming.count)
            for edge in info.incoming {
                if let sibling = newPhiVal[edge.value.id] {
                    newIncoming.append(IRPhiIncoming(fromBlock: edge.fromBlock, value: sibling))
                } else if case .boxRawBitsI32(let raw) = defs[edge.value.id] {
                    newIncoming.append(IRPhiIncoming(fromBlock: edge.fromBlock, value: raw))
                }
            }
            fn.blocks[info.bIdx].instructions[info.iIdx] = IRInstruction(
                result: newPhi,
                op: .phi(newIncoming),
                bytecodeWord: bWord
            )
            postPhiBoxesByBlock[info.bIdx, default: []].append(
                IRInstruction(result: newBox, op: .boxRawBitsI32(newPhi), bytecodeWord: bWord)
            )
        }

        for (bIdx, boxes) in postPhiBoxesByBlock {
            var insertAt = 0
            while insertAt < fn.blocks[bIdx].instructions.count
                && fn.blocks[bIdx].instructions[insertAt].op.isPhi
            {
                insertAt += 1
            }
            fn.blocks[bIdx].instructions.insert(contentsOf: boxes, at: insertAt)
        }

        for bIdx in fn.blocks.indices {
            for iIdx in fn.blocks[bIdx].instructions.indices {
                fn.blocks[bIdx].instructions[iIdx].op.mapOperands { val in
                    newBoxVal[val.id] ?? val
                }
            }
        }
        for sIdx in fn.deoptSnapshots.indices {
            for (reg, val) in fn.deoptSnapshots[sIdx].liveRegisters {
                if let nb = newBoxVal[val.id] {
                    fn.deoptSnapshots[sIdx].liveRegisters[reg] = nb
                }
            }
            for wbIdx in fn.deoptSnapshots[sIdx].slotWritebacks.indices {
                let val = fn.deoptSnapshots[sIdx].slotWritebacks[wbIdx].value
                if let nb = newBoxVal[val.id] {
                    fn.deoptSnapshots[sIdx].slotWritebacks[wbIdx].value = nb
                }
            }
        }
        return true
    }

    private enum PhiScalarLattice: Equatable {
        case unknown
        case int32
        case float64
        case bool
        case tagged

        func joined(with other: PhiScalarLattice) -> PhiScalarLattice {
            if self == .unknown { return other }
            if other == .unknown { return self }
            if self == other { return self }
            if (self == .int32 && other == .float64) || (self == .float64 && other == .int32) {
                return .float64
            }
            return .tagged
        }
    }

    /// Propagates `.int32`, `.float64`, and `.bool` through `.tagged` phis (including loop cycles),
    /// replacing them with unboxed phis + a single post-phi `box*` (which subsequent peepholes cancel).
    private static func unboxTypedPhis(_ fn: inout IRFunction) -> Bool {
        let defs = buildDefOpMap(fn)

        // Record dominating `unbox*` results for tagged values so e.g. `return n < 2 ? n : ...`
        // recognizes that `param(0)` is already unboxed on every dominated phi edge.
        var unboxedByTaggedID: [Int: (blockID: Int, scalar: KnownScalar)] = [:]
        for block in fn.blocks {
            for inst in block.instructions {
                guard let res = inst.result else { continue }
                switch inst.op {
                case .unboxInt32(let src, _):
                    if unboxedByTaggedID[src.id] == nil {
                        unboxedByTaggedID[src.id] = (block.id, .int32(res))
                    }
                case .unboxFloat64(let src, _):
                    if unboxedByTaggedID[src.id] == nil {
                        unboxedByTaggedID[src.id] = (block.id, .float64(res))
                    }
                case .unboxBool(let src, _):
                    if unboxedByTaggedID[src.id] == nil {
                        unboxedByTaggedID[src.id] = (block.id, .bool(res))
                    }
                default:
                    break
                }
            }
        }

        func scalarOnEdge(_ edge: IRPhiIncoming) -> KnownScalar? {
            if let ks = knownScalar(of: edge.value, defs: defs) { return ks }
            if let domUnbox = unboxedByTaggedID[edge.value.id],
                fn.dominates(domUnbox.blockID, edge.fromBlock)
            {
                return domUnbox.scalar
            }
            return nil
        }

        // Collect all `.tagged` phis
        var phiInfo: [Int: (bIdx: Int, iIdx: Int, incoming: [IRPhiIncoming])] = [:]
        var phiOrder: [Int] = []
        for bIdx in fn.blocks.indices {
            for (iIdx, inst) in fn.blocks[bIdx].instructions.enumerated() {
                guard case .phi(let incoming) = inst.op, let res = inst.result else { break }
                if res.type == .tagged {
                    phiInfo[res.id] = (bIdx, iIdx, incoming)
                    phiOrder.append(res.id)
                }
            }
        }
        guard !phiOrder.isEmpty else { return false }

        // Fixed-point lattice inference across all `.tagged` phis
        var lattice: [Int: PhiScalarLattice] = Dictionary(
            uniqueKeysWithValues: phiOrder.map { ($0, .unknown) }
        )
        var fixedPoint = false
        while !fixedPoint {
            fixedPoint = true
            for phiID in phiOrder {
                let incoming = phiInfo[phiID]!.incoming
                var joined: PhiScalarLattice = .unknown
                for edge in incoming {
                    let edgeType: PhiScalarLattice
                    if let otherLat = lattice[edge.value.id] {
                        edgeType = otherLat
                    } else if let ks = scalarOnEdge(edge) {
                        switch ks {
                        case .int32: edgeType = .int32
                        case .float64: edgeType = .float64
                        case .bool: edgeType = .bool
                        }
                    } else {
                        edgeType = .tagged
                    }
                    joined = joined.joined(with: edgeType)
                }
                if lattice[phiID] != joined {
                    lattice[phiID] = joined
                    fixedPoint = false
                }
            }
        }

        // Select phis whose inferred type is a concrete unboxed scalar
        var unboxTargets: [Int: IRType] = [:]
        for phiID in phiOrder {
            switch lattice[phiID]! {
            case .int32: unboxTargets[phiID] = .int32
            case .float64: unboxTargets[phiID] = .float64
            case .bool: unboxTargets[phiID] = .bool
            case .unknown, .tagged: break
            }
        }
        guard !unboxTargets.isEmpty else { return false }

        // Allocate fresh unboxed phi values & boxed mirrors
        var newPhiVal: [Int: IRValue] = [:]
        var newBoxVal: [Int: IRValue] = [:]
        for (oldID, scalarType) in unboxTargets {
            newPhiVal[oldID] = fn.allocateValue(type: scalarType)
            newBoxVal[oldID] = fn.allocateValue(type: .tagged)
        }

        // Rewrite each unboxed phi and collect post-phi box instructions per block
        var postPhiBoxesByBlock: [Int: [IRInstruction]] = [:]
        for oldID in phiOrder {
            guard let targetType = unboxTargets[oldID], let info = phiInfo[oldID] else { continue }
            let newPhi = newPhiVal[oldID]!
            let newBox = newBoxVal[oldID]!
            let bWord = fn.blocks[info.bIdx].bytecodeWord

            var newIncoming: [IRPhiIncoming] = []
            newIncoming.reserveCapacity(info.incoming.count)
            for edge in info.incoming {
                let rawVal: IRValue
                if let otherUnboxed = newPhiVal[edge.value.id] {
                    if otherUnboxed.type == targetType {
                        rawVal = otherUnboxed
                    } else {
                        // `.int32` phi feeding `.float64` phi: insert `i32ToF64` before predecessor terminator
                        let predIdx = fn.blockIndex(for: edge.fromBlock)!
                        let conv = fn.allocateValue(type: .float64)
                        let insertPos = max(0, fn.blocks[predIdx].instructions.count - 1)
                        fn.blocks[predIdx].instructions.insert(
                            IRInstruction(result: conv, op: .i32ToF64(otherUnboxed), bytecodeWord: bWord),
                            at: insertPos
                        )
                        rawVal = conv
                    }
                } else {
                    switch scalarOnEdge(edge)! {
                    case .int32(let raw):
                        if targetType == .int32 {
                            rawVal = raw
                        } else {
                            let predIdx = fn.blockIndex(for: edge.fromBlock)!
                            let conv = fn.allocateValue(type: .float64)
                            let insertPos = max(0, fn.blocks[predIdx].instructions.count - 1)
                            fn.blocks[predIdx].instructions.insert(
                                IRInstruction(result: conv, op: .i32ToF64(raw), bytecodeWord: bWord),
                                at: insertPos
                            )
                            rawVal = conv
                        }
                    case .float64(let raw):
                        rawVal = raw
                    case .bool(let raw):
                        rawVal = raw
                    }
                }
                newIncoming.append(IRPhiIncoming(fromBlock: edge.fromBlock, value: rawVal))
            }

            fn.blocks[info.bIdx].instructions[info.iIdx] = IRInstruction(
                result: newPhi,
                op: .phi(newIncoming),
                bytecodeWord: bWord
            )

            let boxOp: IROp =
                switch targetType {
                case .int32: .boxInt32(newPhi)
                case .float64: .boxFloat64(newPhi)
                case .bool: .boxBool(newPhi)
                default: fatalError("unexpected unboxed phi type")
                }
            postPhiBoxesByBlock[info.bIdx, default: []].append(
                IRInstruction(result: newBox, op: boxOp, bytecodeWord: bWord)
            )
        }

        // Insert post-phi box instructions right after the last phi in each modified block
        for (bIdx, boxes) in postPhiBoxesByBlock {
            var insertAt = 0
            while insertAt < fn.blocks[bIdx].instructions.count
                && fn.blocks[bIdx].instructions[insertAt].op.isPhi
            {
                insertAt += 1
            }
            fn.blocks[bIdx].instructions.insert(contentsOf: boxes, at: insertAt)
        }

        // Rewrite instruction uses to `newBox` (so subsequent peephole folds `unbox(box(newPhi)) -> newPhi`),
        // and rewrite deopt snapshot uses directly to `newPhi` (so `newBox` becomes dead inside loops!).
        for bIdx in fn.blocks.indices {
            for iIdx in fn.blocks[bIdx].instructions.indices {
                fn.blocks[bIdx].instructions[iIdx].op.mapOperands { val in
                    newBoxVal[val.id] ?? val
                }
            }
        }
        for sIdx in fn.deoptSnapshots.indices {
            for (reg, val) in fn.deoptSnapshots[sIdx].liveRegisters {
                if let unboxed = newPhiVal[val.id] {
                    fn.deoptSnapshots[sIdx].liveRegisters[reg] = unboxed
                }
            }
            for wbIdx in fn.deoptSnapshots[sIdx].slotWritebacks.indices {
                let val = fn.deoptSnapshots[sIdx].slotWritebacks[wbIdx].value
                if let unboxed = newPhiVal[val.id] {
                    fn.deoptSnapshots[sIdx].slotWritebacks[wbIdx].value = unboxed
                }
            }
        }

        return true
    }

    // MARK: - Pass 3: Dominator-Based GVN & Redundant Guard/Load Elimination

    private struct BlockMemorySummary {
        var clobberAll: Bool = false
        var changesShape: Bool = false
        var writtenSlots: Set<Int> = []
        var writtenEnvOffsets: Set<Int> = []
        var writesGlobalEnv: Bool = false
        var writesElement: Bool = false
        var resizesArray: Bool = false

        mutating func merge(_ other: BlockMemorySummary) {
            clobberAll = clobberAll || other.clobberAll
            changesShape = changesShape || other.changesShape
            writtenSlots.formUnion(other.writtenSlots)
            writtenEnvOffsets.formUnion(other.writtenEnvOffsets)
            writesGlobalEnv = writesGlobalEnv || other.writesGlobalEnv
            writesElement = writesElement || other.writesElement
            resizesArray = resizesArray || other.resizesArray
        }
    }

    private enum ImmutableGuardKey: Hashable {
        case int32(Int)
        case number(Int)
        case bool(Int)
        case object(Int)
        case string(Int)
        case function(Int, ObjectIdentifier)
        case nativeDirect(Int, UInt64)
    }

    private struct SlotKey: Hashable {
        let objID: Int
        let slot: Int
    }

    private struct BoundsKey: Hashable {
        let idxID: Int
        let lenID: Int
    }

    private enum PureGVNKey: Hashable {
        case constInt32(Int32)
        case constFloat64(UInt64)
        case constBool(Bool)
        case constString(String)
        case constNull
        case constUndefined
        case binaryI32(UInt8, Int, Int)
        case unaryI32(UInt8, Int)
        case cmpI32(IRCompareOp, Int, Int)
        case binaryF64(UInt8, Int, Int)
        case unaryF64(UInt8, Int)
        case cmpF64(IRCompareOp, Int, Int)
        case convert(UInt8, Int)
        case stringLength(Int)
        case loadStringNarrowBytes(Int)
        case loadCharCodeFast(Int, Int, Int)
        case charFromCode(Int)
        case loadCharCode(Int, Int)
        case strictEq(Int, Int)
        case strictNe(Int, Int)
        case isNullish(Int)
        case isUndefined(Int)
        case toBool(Int)
        case logicalNot(Int)
    }

    private struct ProtoSlotKey: Hashable {
        let objID: Int
        let depth: UInt8
        let slot: Int
    }

    private struct HeapGVNState {
        var shapeGuards: [Int: UInt32] = [:]
        var protoChainGuards: [Int: Set<IRReadCacheEntry>] = [:]
        var denseArrayGuards: Set<Int> = []
        var pristineArrayIterGuards: Set<Int> = []
        var typedArrayGuards: [Int: JSTypedElementKind] = [:]
        var boundsGuards: Set<BoundsKey> = []
        var arrayIterIntact: Bool = false
        var slotLoads: [SlotKey: IRValue] = [:]
        var protoSlotLoads: [ProtoSlotKey: IRValue] = [:]
        var arrayLengthLoads: [Int: IRValue] = [:]
        var arrayStorageLoads: [Int: IRValue] = [:]
        var envVarLoads: [EnvVarKey: IRValue] = [:]
        var superBaseLoads: [Int: IRValue] = [:]

        mutating func apply(_ summary: BlockMemorySummary) {
            if summary.clobberAll {
                shapeGuards.removeAll()
                protoChainGuards.removeAll()
                denseArrayGuards.removeAll()
                pristineArrayIterGuards.removeAll()
                typedArrayGuards.removeAll()
                boundsGuards.removeAll()
                arrayIterIntact = false
                slotLoads.removeAll()
                protoSlotLoads.removeAll()
                arrayLengthLoads.removeAll()
                arrayStorageLoads.removeAll()
                envVarLoads.removeAll()
                superBaseLoads.removeAll()
                return
            }
            if summary.changesShape {
                shapeGuards.removeAll()
                protoChainGuards.removeAll()
                slotLoads.removeAll()
                protoSlotLoads.removeAll()
                envVarLoads = envVarLoads.filter { !$0.key.isGlobal }
            } else if !summary.writtenSlots.isEmpty {
                slotLoads = slotLoads.filter { !summary.writtenSlots.contains($0.key.slot) }
                protoSlotLoads = protoSlotLoads.filter { !summary.writtenSlots.contains($0.key.slot) }
                envVarLoads = envVarLoads.filter {
                    !$0.key.isGlobal || !summary.writtenSlots.contains(Int($0.key.globalSlot))
                }
            }
            if summary.resizesArray {
                denseArrayGuards.removeAll()
                pristineArrayIterGuards.removeAll()
                boundsGuards.removeAll()
                arrayLengthLoads.removeAll()
                arrayStorageLoads.removeAll()
            }
            if !summary.writtenEnvOffsets.isEmpty || summary.writesGlobalEnv {
                envVarLoads = envVarLoads.filter {
                    if $0.key.isGlobal {
                        return !summary.writesGlobalEnv
                            && !summary.writtenSlots.contains(Int($0.key.globalSlot))
                    }
                    return !summary.writtenEnvOffsets.contains($0.key.varOffset)
                }
            }
        }
    }

    private struct EnvVarKey: Hashable {
        let codeID: ObjectIdentifier
        let varOffset: Int
        let isGlobal: Bool
        let globalSlot: Int32
        let ownerID: Int
    }

    static func gvnAndRedundantElim(_ fn: inout IRFunction) {
        guard !fn.blocks.isEmpty else { return }
        fn.ensureCFGAndLoops()

        // Summarize memory effects per block
        var summaries: [Int: BlockMemorySummary] = [:]
        for block in fn.blocks {
            var s = BlockMemorySummary()
            for inst in block.instructions {
                switch inst.op.memoryEffect {
                case .none, .readHeap, .guardCheck: break
                case .writeSlot(let slot, let changesShape):
                    s.writtenSlots.insert(slot)
                    if changesShape { s.changesShape = true }
                case .writeElement:
                    s.writesElement = true
                case .resizeArray:
                    s.writesElement = true
                    s.resizesArray = true
                case .writeEnvVar(let varOffset, let isGlobal, let globalSlot):
                    if isGlobal {
                        s.writesGlobalEnv = true
                        if globalSlot >= 0 { s.writtenSlots.insert(Int(globalSlot)) }
                    } else {
                        s.writtenEnvOffsets.insert(varOffset)
                    }
                case .clobberAll:
                    s.clobberAll = true
                }
            }
            summaries[block.id] = s
        }

        let idxByID = Dictionary(uniqueKeysWithValues: fn.blocks.enumerated().map { ($1.id, $0) })

        /// Union of memory effects on all paths from `dom` (exclusive) to `target` (including
        /// `target` itself if `target` is a loop header with a backedge).
        func interveningEffects(from dom: Int, to target: Int) -> BlockMemorySummary {
            var combined = BlockMemorySummary()
            var visited = Set<Int>([dom])
            var worklist: [Int] = []
            for p in fn.blocks[idxByID[target]!].predecessors {
                if visited.insert(p).inserted { worklist.append(p) }
            }
            while let cur = worklist.popLast() {
                if let s = summaries[cur] { combined.merge(s) }
                if combined.clobberAll { return combined }
                guard let cIdx = idxByID[cur] else { continue }
                for p in fn.blocks[cIdx].predecessors where visited.insert(p).inserted {
                    worklist.append(p)
                }
            }
            return combined
        }

        // Scoped dominator-tree preorder walk using an explicit heap stack so deeply nested
        // dominator trees (and ASan-instrumented builds on 512 KB worker threads) use O(1) native stack.
        var replacements: [Int: IRValue] = [:]
        @inline(__always)
        func resolve(_ v: IRValue) -> IRValue {
            var cur = v
            while let next = replacements[cur.id] { cur = next }
            return cur
        }

        var stack:
            [(
                blockID: Int,
                pure: [PureGVNKey: IRValue],
                imm: Set<ImmutableGuardKey>,
                heap: HeapGVNState
            )] = [(fn.blocks[0].id, [:], [], HeapGVNState())]

        while let entry = stack.popLast() {
            let blockID = entry.blockID
            guard let bIdx = idxByID[blockID] else { continue }
            var pure = entry.pure
            var imm = entry.imm
            var heap = entry.heap

            let oldInsns = fn.blocks[bIdx].instructions
            var kept: [IRInstruction] = []
            kept.reserveCapacity(oldInsns.count)

            for var inst in oldInsns {
                if !replacements.isEmpty && !inst.op.isPhi {
                    inst.op.mapOperands(resolve)
                }

                // 1. Redundant guard elimination
                switch inst.op {
                case .guardInt32(let v, _):
                    let key = ImmutableGuardKey.int32(v.id)
                    if imm.contains(key) { continue }
                    imm.insert(key)
                    imm.insert(.number(v.id))
                    kept.append(inst)
                    continue

                case .guardNumber(let v, _):
                    let key = ImmutableGuardKey.number(v.id)
                    if imm.contains(key) { continue }
                    imm.insert(key)
                    kept.append(inst)
                    continue

                case .guardBool(let v, _):
                    let key = ImmutableGuardKey.bool(v.id)
                    if imm.contains(key) { continue }
                    imm.insert(key)
                    kept.append(inst)
                    continue

                case .guardObject(let v, _):
                    let key = ImmutableGuardKey.object(v.id)
                    if imm.contains(key) { continue }
                    imm.insert(key)
                    kept.append(inst)
                    continue

                case .guardString(let v, _):
                    let key = ImmutableGuardKey.string(v.id)
                    if imm.contains(key) { continue }
                    imm.insert(key)
                    kept.append(inst)
                    continue

                case .guardFunction(let v, let code, _):
                    let key = ImmutableGuardKey.function(v.id, ObjectIdentifier(code))
                    if imm.contains(key) { continue }
                    imm.insert(key)
                    imm.insert(.object(v.id))
                    kept.append(inst)
                    continue

                case .guardNativeDirect(let v, let directPtr, _):
                    let key = ImmutableGuardKey.nativeDirect(v.id, directPtr)
                    if imm.contains(key) { continue }
                    imm.insert(key)
                    imm.insert(.object(v.id))
                    kept.append(inst)
                    continue

                case .guardShape(let obj, let shapeID, _):
                    if heap.shapeGuards[obj.id] == shapeID { continue }
                    heap.shapeGuards[obj.id] = shapeID
                    imm.insert(.object(obj.id))
                    kept.append(inst)
                    continue

                case .guardProtoChain(let obj, let entry, _):
                    if heap.protoChainGuards[obj.id]?.contains(entry) == true { continue }
                    heap.protoChainGuards[obj.id, default: []].insert(entry)
                    heap.shapeGuards[obj.id] = entry.receiverShapeID
                    imm.insert(.object(obj.id))
                    kept.append(inst)
                    continue

                case .guardDenseArray(let arr, _):
                    if heap.denseArrayGuards.contains(arr.id) { continue }
                    heap.denseArrayGuards.insert(arr.id)
                    imm.insert(.object(arr.id))
                    kept.append(inst)
                    continue

                case .guardTypedArray(let arr, let kind, _):
                    if heap.typedArrayGuards[arr.id] == kind { continue }
                    heap.typedArrayGuards[arr.id] = kind
                    imm.insert(.object(arr.id))
                    kept.append(inst)
                    continue

                case .guardBounds(let idx, let len, _):
                    let key = BoundsKey(idxID: idx.id, lenID: len.id)
                    if heap.boundsGuards.contains(key) { continue }
                    heap.boundsGuards.insert(key)
                    kept.append(inst)
                    continue

                case .guardArrayIteratorIntact:
                    if heap.arrayIterIntact { continue }
                    heap.arrayIterIntact = true
                    kept.append(inst)
                    continue

                case .guardPristineArrayIter(let arr, _):
                    if heap.pristineArrayIterGuards.contains(arr.id) { continue }
                    heap.pristineArrayIterGuards.insert(arr.id)
                    heap.denseArrayGuards.insert(arr.id)
                    heap.arrayIterIntact = true
                    imm.insert(.object(arr.id))
                    kept.append(inst)
                    continue

                case .iterCloseFast(let arr, let nextOrPos, _):
                    if heap.pristineArrayIterGuards.contains(arr.id) {
                        // If `nextOrPos` is a known `boxRawBitsI32` (always has `numberTag`),
                        // closing an already-guarded pristine dense array iterator is a no-op.
                        var isRawBits = false
                        for prev in kept.reversed() where prev.result?.id == nextOrPos.id {
                            if case .boxRawBitsI32 = prev.op { isRawBits = true }
                            break
                        }
                        if isRawBits { continue }
                    }
                    kept.append(inst)
                    continue

                case .isNullish(let v), .isUndefined(let v):
                    if v.type == .object || v.type == .borrowedObj || v.type == .string
                        || !v.type.isTaggedCompatible
                        || imm.contains(.object(v.id)) || imm.contains(.string(v.id))
                        || imm.contains(.number(v.id)) || imm.contains(.bool(v.id))
                    {
                        inst.op = .constBool(false)
                        kept.append(inst)
                        continue
                    }

                // 2. Redundant heap load elimination & store-to-load forwarding
                case .allocObject(let code, let planIndex, let values, _):
                    if let res = inst.result {
                        imm.insert(.object(res.id))
                        if let planIndex {
                            let plan = code.plans[Int32(planIndex)].pointee
                            if plan.methods.isEmpty {
                                let shapeID = plan.shape.cachedShapeID
                                if shapeID != 0 {
                                    heap.shapeGuards[res.id] = shapeID
                                }
                                for (slotIdx, val) in values.enumerated() {
                                    heap.slotLoads[SlotKey(objID: res.id, slot: slotIdx)] = val
                                }
                            }
                        }
                    }
                    kept.append(inst)
                    continue

                case .allocConstructed(_, _, let initShape, _):
                    if let res = inst.result {
                        imm.insert(.object(res.id))
                        if initShape != 0 {
                            heap.shapeGuards[res.id] = initShape
                        }
                    }
                    kept.append(inst)
                    continue

                case .loadOwnSlot(let obj, let slot):
                    if let res = inst.result {
                        let key = SlotKey(objID: obj.id, slot: slot)
                        if let existing = heap.slotLoads[key] {
                            replacements[res.id] = existing
                            continue
                        }
                        heap.slotLoads[key] = res
                    }
                    kept.append(inst)
                    continue

                case .loadProtoSlot(let obj, let depth, let slot):
                    if let res = inst.result {
                        let key = ProtoSlotKey(objID: obj.id, depth: depth, slot: slot)
                        if let existing = heap.protoSlotLoads[key] {
                            replacements[res.id] = existing
                            continue
                        }
                        heap.protoSlotLoads[key] = res
                    }
                    kept.append(inst)
                    continue

                case .storeOwnSlot(let obj, let slot, let val, let newShapeID):
                    if let newShapeID {
                        heap.shapeGuards.removeAll()
                        heap.protoChainGuards.removeAll()
                        heap.slotLoads.removeAll()
                        heap.protoSlotLoads.removeAll()
                        heap.envVarLoads = heap.envVarLoads.filter { !$0.key.isGlobal }
                        heap.shapeGuards[obj.id] = newShapeID
                    } else {
                        heap.slotLoads = heap.slotLoads.filter { $0.key.slot != slot }
                        heap.protoSlotLoads = heap.protoSlotLoads.filter { $0.key.slot != slot }
                        heap.envVarLoads = heap.envVarLoads.filter {
                            !$0.key.isGlobal || Int($0.key.globalSlot) != slot
                        }
                    }
                    heap.slotLoads[SlotKey(objID: obj.id, slot: slot)] = val
                    kept.append(inst)
                    continue

                case .loadArrayLength(let arr):
                    if let res = inst.result {
                        if let existing = heap.arrayLengthLoads[arr.id] {
                            replacements[res.id] = existing
                            continue
                        }
                        heap.arrayLengthLoads[arr.id] = res
                    }
                    kept.append(inst)
                    continue

                case .loadArrayStorage(let arr):
                    if let res = inst.result {
                        if let existing = heap.arrayStorageLoads[arr.id] {
                            replacements[res.id] = existing
                            continue
                        }
                        heap.arrayStorageLoads[arr.id] = res
                    }
                    kept.append(inst)
                    continue

                case .loadSuperBase(let fnVal, _):
                    if let res = inst.result {
                        if let existing = heap.superBaseLoads[fnVal.id] {
                            replacements[res.id] = existing
                            continue
                        }
                        heap.superBaseLoads[fnVal.id] = res
                    }
                    kept.append(inst)
                    continue

                case .loadEnvVar(let vCode, let varOffset, let isGlobal, let globalSlot, let owner, _):
                    if let res = inst.result {
                        let key = EnvVarKey(
                            codeID: ObjectIdentifier(vCode),
                            varOffset: varOffset,
                            isGlobal: isGlobal,
                            globalSlot: globalSlot,
                            ownerID: owner?.id ?? -1
                        )
                        if let existing = heap.envVarLoads[key] {
                            replacements[res.id] = existing
                            continue
                        }
                        heap.envVarLoads[key] = res
                    }
                    kept.append(inst)
                    continue

                case .storeEnvVar(
                    let vCode,
                    let varOffset,
                    let isGlobal,
                    let globalSlot,
                    let val,
                    let owner,
                    _
                ):
                    if isGlobal {
                        if globalSlot >= 0 {
                            heap.slotLoads = heap.slotLoads.filter { $0.key.slot != Int(globalSlot) }
                            heap.protoSlotLoads = heap.protoSlotLoads.filter {
                                $0.key.slot != Int(globalSlot)
                            }
                        }
                        heap.envVarLoads = heap.envVarLoads.filter { !$0.key.isGlobal }
                    } else {
                        let cid = ObjectIdentifier(vCode)
                        heap.envVarLoads = heap.envVarLoads.filter {
                            $0.key.isGlobal || ($0.key.codeID == cid && $0.key.varOffset != varOffset)
                        }
                    }
                    let key = EnvVarKey(
                        codeID: ObjectIdentifier(vCode),
                        varOffset: varOffset,
                        isGlobal: isGlobal,
                        globalSlot: globalSlot,
                        ownerID: owner?.id ?? -1
                    )
                    heap.envVarLoads[key] = val
                    kept.append(inst)
                    continue

                default:
                    break
                }

                // 3. Pure GVN
                if let res = inst.result, let key = pureGVNKey(for: inst.op) {
                    if let existing = pure[key] {
                        replacements[res.id] = existing
                        continue
                    }
                    pure[key] = res
                }

                // 4. Apply clobber effects
                if inst.op.memoryEffect == .clobberAll {
                    heap.apply(BlockMemorySummary(clobberAll: true))
                } else if inst.op.memoryEffect == .resizeArray {
                    heap.apply(BlockMemorySummary(resizesArray: true))
                }
                kept.append(inst)
            }
            fn.blocks[bIdx].instructions = kept

            // If this block ends with `branch(checkShape(obj, shapeID), trueTarget, falseTarget)`,
            // propagate `heap.shapeGuards[obj.id] = shapeID` into `trueTarget` when `trueTarget`
            // has `blockID` as its unique predecessor.
            var branchProvenShape: (target: Int, objID: Int, shapeID: UInt32)? = nil
            let blockInsns = fn.blocks[bIdx].instructions
            if blockInsns.count >= 2,
                case .branch(let cond, let tTarget, _) = blockInsns[blockInsns.count - 1].op
            {
                for backInst in blockInsns.dropLast().reversed() {
                    if backInst.result?.id == cond.id {
                        if case .checkShape(let obj, let shapeID, _) = backInst.op {
                            branchProvenShape = (target: tTarget, objID: obj.id, shapeID: shapeID)
                        }
                        break
                    }
                }
            }

            // Push dominator-tree children in reverse order so the stack visits them in preorder.
            let children = fn.blocks[bIdx].dominatorChildren
            for childID in children.reversed() {
                let cIdx = idxByID[childID]!
                var childHeap = heap
                if fn.blocks[cIdx].predecessors.count > 1 {
                    let intervening = interveningEffects(from: blockID, to: childID)
                    childHeap.apply(intervening)
                } else if let proven = branchProvenShape, proven.target == childID {
                    childHeap.shapeGuards[proven.objID] = proven.shapeID
                }
                stack.append((childID, pure, imm, childHeap))
            }
        }

        if !replacements.isEmpty {
            fn.replaceAllUses(mapping: replacements)
        }
    }

    private static func pureGVNKey(for op: IROp) -> PureGVNKey? {
        func comm(_ a: Int, _ b: Int) -> (Int, Int) { a <= b ? (a, b) : (b, a) }
        switch op {
        case .constInt32(let c): return .constInt32(c)
        case .constFloat64(let d): return .constFloat64(d.bitPattern)
        case .constBool(let b): return .constBool(b)
        case .constString(let s): return .constString(s)
        case .constNull: return .constNull
        case .constUndefined: return .constUndefined
        case .bitAndI32(let a, let b):
            let (x, y) = comm(a.id, b.id)
            return .binaryI32(1, x, y)
        case .bitOrI32(let a, let b):
            let (x, y) = comm(a.id, b.id)
            return .binaryI32(2, x, y)
        case .bitXorI32(let a, let b):
            let (x, y) = comm(a.id, b.id)
            return .binaryI32(3, x, y)
        case .addI32Wrap(let a, let b):
            let (x, y) = comm(a.id, b.id)
            return .binaryI32(6, x, y)
        case .subI32Wrap(let a, let b): return .binaryI32(7, a.id, b.id)
        case .mulI32Wrap(let a, let b):
            let (x, y) = comm(a.id, b.id)
            return .binaryI32(8, x, y)
        case .ushrI32Raw(let a, let b): return .binaryI32(9, a.id, b.id)
        case .shlI32(let a, let b): return .binaryI32(4, a.id, b.id)
        case .shrI32(let a, let b): return .binaryI32(5, a.id, b.id)
        case .bitNotI32(let a): return .unaryI32(1, a.id)
        case .cmpI32(let cmp, let a, let b): return .cmpI32(cmp, a.id, b.id)
        case .addF64(let a, let b):
            let (x, y) = comm(a.id, b.id)
            return .binaryF64(1, x, y)
        case .subF64(let a, let b): return .binaryF64(2, a.id, b.id)
        case .mulF64(let a, let b):
            let (x, y) = comm(a.id, b.id)
            return .binaryF64(3, x, y)
        case .divF64(let a, let b): return .binaryF64(4, a.id, b.id)
        case .negF64(let a): return .unaryF64(1, a.id)
        case .cmpF64(let cmp, let a, let b): return .cmpF64(cmp, a.id, b.id)
        case .boxInt32(let a): return .convert(1, a.id)
        case .boxFloat64(let a): return .convert(2, a.id)
        case .boxBool(let a): return .convert(3, a.id)
        case .unboxInt32(let a, _): return .convert(4, a.id)
        case .unboxFloat64(let a, _): return .convert(5, a.id)
        case .unboxBool(let a, _): return .convert(6, a.id)
        case .i32ToF64(let a): return .convert(7, a.id)
        case .f64ToI32Trunc(let a): return .convert(8, a.id)
        case .stringLength(let s): return .stringLength(s.id)
        case .loadStringNarrowBytes(let s): return .loadStringNarrowBytes(s.id)
        case .loadCharCodeFast(let s, let nb, let i): return .loadCharCodeFast(s.id, nb.id, i.id)
        case .charFromCode(let u): return .charFromCode(u.id)
        case .loadCharCode(let s, let i): return .loadCharCode(s.id, i.id)
        case .strictEq(let a, let b):
            let (x, y) = comm(a.id, b.id)
            return .strictEq(x, y)
        case .strictNe(let a, let b):
            let (x, y) = comm(a.id, b.id)
            return .strictNe(x, y)
        case .isNullish(let a): return .isNullish(a.id)
        case .isUndefined(let a): return .isUndefined(a.id)
        case .toBool(let a): return .toBool(a.id)
        case .logicalNot(let a): return .logicalNot(a.id)
        default: return nil
        }
    }

    // MARK: - Pass 4: LICM (Loop-Invariant Code Motion)

    @discardableResult
    static func hoistLoopInvariants(_ fn: inout IRFunction) -> Bool {
        fn.ensureCFGAndLoops()
        guard !fn.loops.isEmpty else { return false }
        var hoistedAnythingGlobal = false

        // Process loops innermost-first so invariants hoist across nested loops
        let orderedHeaders = fn.loops.sorted { $0.depth > $1.depth }.map(\.headerBlockID)

        for headerID in orderedHeaders {
            guard let loop = fn.loops.first(where: { $0.headerBlockID == headerID }) else { continue }

            // 1. Ensure a dedicated preheader block for this loop
            let hadPreheader = loop.preheaderBlockID != nil
            guard let preheaderID = ensurePreheader(for: loop, in: &fn) else { continue }
            let updatedLoop: IRLoopInfo
            if hadPreheader {
                updatedLoop = loop
            } else {
                fn.ensureCFGAndLoops()
                guard let refreshed = fn.loops.first(where: { $0.headerBlockID == headerID }) else {
                    continue
                }
                updatedLoop = refreshed
            }

            // 2. Synthesize a preheader deopt snapshot resuming at the loop header
            let preheaderSnapID = synthesizePreheaderSnapshot(
                for: updatedLoop,
                preheaderID: preheaderID,
                in: &fn
            )

            // 3. Summarize memory effects inside the loop body
            var loopEffects = BlockMemorySummary()
            var defBlockByValue: [Int: Int] = [:]
            for b in fn.blocks {
                for inst in b.instructions {
                    if let res = inst.result { defBlockByValue[res.id] = b.id }
                    if updatedLoop.bodyBlockIDs.contains(b.id) {
                        switch inst.op.memoryEffect {
                        case .none, .readHeap, .guardCheck: break
                        case .writeSlot(let slot, let changesShape):
                            loopEffects.writtenSlots.insert(slot)
                            if changesShape { loopEffects.changesShape = true }
                        case .writeElement:
                            loopEffects.writesElement = true
                        case .resizeArray:
                            loopEffects.writesElement = true
                            loopEffects.resizesArray = true
                        case .writeEnvVar(let varOffset, let isGlobal, let globalSlot):
                            if isGlobal {
                                loopEffects.writesGlobalEnv = true
                                if globalSlot >= 0 { loopEffects.writtenSlots.insert(Int(globalSlot)) }
                            } else {
                                loopEffects.writtenEnvOffsets.insert(varOffset)
                            }
                        case .clobberAll:
                            loopEffects.clobberAll = true
                        }
                    }
                }
            }

            // 4. Track which values already have guards dominating `preheaderID`
            var guardedShapeOutside = Set<Int>()
            var guardedProtoOutside = Set<Int>()
            var guardedArrayOutside = Set<Int>()
            var guardedStringOutside = Set<Int>()
            var sawShapeClobber = false
            var curDom: Int? = preheaderID
            var domWalkSteps = 0
            while let d = curDom, domWalkSteps <= fn.blocks.count {
                if let dIdx = fn.blockIndex(for: d) {
                    for inst in fn.blocks[dIdx].instructions.reversed() {
                        switch inst.op {
                        case .guardShape(let o, _, _): guardedShapeOutside.insert(o.id)
                        case .guardProtoChain(let o, _, _):
                            guardedShapeOutside.insert(o.id)
                            guardedProtoOutside.insert(o.id)
                        case .guardDenseArray(let a, _), .guardTypedArray(let a, _, _),
                            .guardPristineArrayIter(let a, _):
                            guardedArrayOutside.insert(a.id)
                        case .guardString(let s, _): guardedStringOutside.insert(s.id)
                        case .allocObject(let c, let planIdx, _, _):
                            if !sawShapeClobber, let res = inst.result, let planIdx,
                                c.plans[Int32(planIdx)].pointee.methods.isEmpty
                            {
                                guardedShapeOutside.insert(res.id)
                            }
                        case .allocConstructed(_, _, let initShape, _):
                            if !sawShapeClobber, let res = inst.result, initShape != 0 {
                                guardedShapeOutside.insert(res.id)
                            }
                        case .loadGlobalObject:
                            if !sawShapeClobber, let res = inst.result {
                                guardedShapeOutside.insert(res.id)
                            }
                        default:
                            switch inst.op.memoryEffect {
                            case .clobberAll:
                                sawShapeClobber = true
                            case .writeSlot(_, let changesShape):
                                if changesShape { sawShapeClobber = true }
                            default:
                                break
                            }
                        }
                    }
                    if fn.blocks[dIdx].predecessors.count > 1 {
                        sawShapeClobber = true
                    }
                    let nextDom = fn.blocks[dIdx].immediateDominator
                    curDom = (nextDom == d) ? nil : nextDom
                } else {
                    break
                }
                domWalkSteps += 1
            }

            // 5. Identify loop blocks unconditionally executed on every iteration (dominate all latches)
            let alwaysExecutedBlocks = fn.rpoOrder.filter { bID in
                updatedLoop.bodyBlockIDs.contains(bID)
                    && updatedLoop.latchBlockIDs.allSatisfy { latch in fn.dominates(bID, latch) }
            }
            let allLoopBlocks = fn.rpoOrder.filter { updatedLoop.bodyBlockIDs.contains($0) }

            // Identify strictly non-escaping, read-only `allocArray`s in `fn` (including nested
            // constant tuple tables like `[[1, 0], [-1, 0], [0, 1], [0, -1]]`) that can be safely
            // hoisted out of any loop block when all their elements are loop-invariant.
            let loopHasAllocArray = allLoopBlocks.contains { bID in
                guard let bIdx = fn.blockIndex(for: bID) else { return false }
                return fn.blocks[bIdx].instructions.contains {
                    if case .allocArray = $0.op { return true }
                    return false
                }
            }
            var readOnlyAllocArrays = Set<Int>()
            var defInstInLoop: [Int: (bID: Int, op: IROp)] = [:]
            if loopHasAllocArray {
                var allUsesByVal: [Int: [(inst: IRInstruction, resID: Int?)]] = [:]
                var allocCandidates: [Int] = []
                for blk in fn.blocks {
                    for inst in blk.instructions {
                        if let res = inst.result {
                            if updatedLoop.bodyBlockIDs.contains(blk.id) {
                                defInstInLoop[res.id] = (blk.id, inst.op)
                            }
                            switch inst.op {
                            case .allocArray, .selectTupleElem:
                                allocCandidates.append(res.id)
                                readOnlyAllocArrays.insert(res.id)
                            default:
                                break
                            }
                        }
                        for opnd in inst.op.operands {
                            allUsesByVal[opnd.id, default: []].append((inst, inst.result?.id))
                        }
                    }
                }
                var pruning = true
                while pruning {
                    pruning = false
                    for arrID in allocCandidates where readOnlyAllocArrays.contains(arrID) {
                        let uses = allUsesByVal[arrID] ?? []
                        let ok = uses.allSatisfy { entry in
                            switch entry.inst.op {
                            case .guardDenseArray, .guardPristineArrayIter, .guardObject,
                                .loadArrayLength, .iterCloseFast, .isNullish, .isUndefined:
                                return true
                            case .loadArrayStorage:
                                guard let storID = entry.resID else { return false }
                                return (allUsesByVal[storID] ?? []).allSatisfy { sEntry in
                                    switch sEntry.inst.op {
                                    case .loadDenseElem, .loadDenseElemBorrowed: return true
                                    default: return false
                                    }
                                }
                            case .allocArray, .selectTupleElem:
                                guard let outerID = entry.resID else { return false }
                                return readOnlyAllocArrays.contains(outerID)
                            default:
                                return false
                            }
                        }
                        if !ok {
                            readOnlyAllocArrays.remove(arrID)
                            pruning = true
                        }
                    }
                }
            }

            // 6. Fixed-point hoisting into `preheaderID`
            var hoistedAny = true
            while hoistedAny {
                hoistedAny = false

                // 6a. Hoist strictly non-escaping read-only `allocArray`s (and ONLY the pure
                //     constants/boxes feeding them) from ANY loop block (even behind `if/continue`).
                if !readOnlyAllocArrays.isEmpty, let pSnap = preheaderSnapID,
                    fn.deoptSnapshots[pSnap].inlineDepth == 0
                {
                    func isPureHoistableConstOrBox(_ valID: Int, depth: Int = 0) -> Bool {
                        if depth > 4 { return false }
                        guard let db = defBlockByValue[valID] else { return false }
                        if !updatedLoop.bodyBlockIDs.contains(db) { return true }
                        guard let info = defInstInLoop[valID] else { return false }
                        switch info.op {
                        case .constInt32, .constFloat64, .constBool, .constString,
                            .constNull, .constUndefined, .constTagged:
                            return true
                        case .boxInt32(let inner), .boxFloat64(let inner), .boxBool(let inner):
                            return isPureHoistableConstOrBox(inner.id, depth: depth + 1)
                        default:
                            return false
                        }
                    }
                    func hoistValToPreheader(_ valID: Int) {
                        guard let db = defBlockByValue[valID], updatedLoop.bodyBlockIDs.contains(db),
                            let srcBIdx = fn.blockIndex(for: db),
                            let srcIIdx = fn.blocks[srcBIdx].instructions.firstIndex(where: {
                                $0.result?.id == valID
                            })
                        else { return }
                        let opnds = fn.blocks[srcBIdx].instructions[srcIIdx].op.operands
                        for opnd in opnds { hoistValToPreheader(opnd.id) }
                        guard
                            let curIIdx = fn.blocks[srcBIdx].instructions.firstIndex(where: {
                                $0.result?.id == valID
                            })
                        else { return }
                        let moved = fn.blocks[srcBIdx].instructions.remove(at: curIIdx)
                        let preIdx = fn.blockIndex(for: preheaderID)!
                        let insertPos = max(0, fn.blocks[preIdx].instructions.count - 1)
                        fn.blocks[preIdx].instructions.insert(moved, at: insertPos)
                        defBlockByValue[valID] = preheaderID
                    }

                    for bID in allLoopBlocks {
                        guard let bIdx = fn.blockIndex(for: bID) else { continue }
                        var i = 0
                        while i < fn.blocks[bIdx].instructions.count {
                            let inst = fn.blocks[bIdx].instructions[i]
                            guard case .allocArray(let elems, _) = inst.op,
                                let res = inst.result,
                                readOnlyAllocArrays.contains(res.id),
                                fn.rootCode.instruction(at: inst.bytecodeWord)?.opcode == .newArray,
                                elems.allSatisfy({ isPureHoistableConstOrBox($0.id) })
                            else {
                                i += 1
                                continue
                            }
                            for e in elems { hoistValToPreheader(e.id) }
                            guard
                                let curIIdx = fn.blocks[bIdx].instructions.firstIndex(where: {
                                    $0.result?.id == res.id
                                })
                            else { break }
                            var moved = fn.blocks[bIdx].instructions.remove(at: curIIdx)
                            moved.op.setDeoptID(pSnap)
                            let preIdx = fn.blockIndex(for: preheaderID)!
                            let insertPos = max(0, fn.blocks[preIdx].instructions.count - 1)
                            fn.blocks[preIdx].instructions.insert(moved, at: insertPos)
                            defBlockByValue[res.id] = preheaderID
                            hoistedAny = true
                            hoistedAnythingGlobal = true
                            i = curIIdx
                        }
                    }
                }

                for bID in alwaysExecutedBlocks {
                    guard let bIdx = fn.blockIndex(for: bID) else { continue }
                    var i = 0
                    while i < fn.blocks[bIdx].instructions.count {
                        let inst = fn.blocks[bIdx].instructions[i]
                        if inst.op.isPhi || inst.op.isTerminator {
                            i += 1
                            continue
                        }

                        // Every operand must be defined outside the loop
                        let allInvariant = inst.op.operands.allSatisfy { v in
                            guard let db = defBlockByValue[v.id] else { return false }
                            return !updatedLoop.bodyBlockIDs.contains(db)
                        }
                        guard allInvariant else {
                            i += 1
                            continue
                        }

                        let canHoist: Bool
                        let needsPreheaderSnap: Bool

                        switch inst.op {
                        case .guardFunction, .guardForwarding, .guardBoundFunction,
                            .guardNativeDirect, .guardInt32,
                            .guardNumber, .guardBool, .guardObject, .guardString:
                            canHoist = preheaderSnapID != nil
                            needsPreheaderSnap = true
                        case .guardConstructTarget, .guardObjectProtoShape:
                            canHoist =
                                !loopEffects.clobberAll && !loopEffects.changesShape
                                && preheaderSnapID != nil
                            needsPreheaderSnap = true
                        case .loadCtorPrototype, .protoInstanceOf:
                            canHoist =
                                !loopEffects.clobberAll && !loopEffects.changesShape
                                && loopEffects.writtenSlots.isEmpty && preheaderSnapID != nil
                            needsPreheaderSnap = true
                        case .loadBoundTarget, .loadBoundThis, .loadBoundArg,
                            .loadTemplateObject, .loadTemplateRaw:
                            canHoist = true
                            needsPreheaderSnap = false
                        case .loadSuperBase:
                            canHoist = !loopEffects.clobberAll && preheaderSnapID != nil
                            needsPreheaderSnap = true
                        case .loadPolySlot, .loadNamedDynamic:
                            canHoist =
                                !loopEffects.clobberAll && !loopEffects.changesShape
                                && loopEffects.writtenSlots.isEmpty && preheaderSnapID != nil
                            needsPreheaderSnap = true
                        case .checkShape:
                            canHoist = !loopEffects.clobberAll && !loopEffects.changesShape
                            needsPreheaderSnap = false
                        case .loadEnvVar(_, let varOffset, let isGlobal, let globalSlot, _, _):
                            if isGlobal {
                                canHoist =
                                    !loopEffects.clobberAll && !loopEffects.changesShape
                                    && !loopEffects.writesGlobalEnv
                                    && !loopEffects.writtenSlots.contains(Int(globalSlot))
                                    && preheaderSnapID != nil
                            } else {
                                canHoist =
                                    !loopEffects.clobberAll
                                    && !loopEffects.writtenEnvOffsets.contains(varOffset)
                                    && preheaderSnapID != nil
                            }
                            needsPreheaderSnap = true
                        case .guardShape, .guardProtoChain:
                            canHoist =
                                !loopEffects.clobberAll && !loopEffects.changesShape
                                && preheaderSnapID != nil
                            needsPreheaderSnap = true
                        case .guardDenseArray, .guardPristineArrayIter:
                            canHoist =
                                !loopEffects.clobberAll && !loopEffects.resizesArray
                                && preheaderSnapID != nil
                            needsPreheaderSnap = true
                        case .guardTypedArray, .guardArrayIteratorIntact:
                            canHoist = !loopEffects.clobberAll && preheaderSnapID != nil
                            needsPreheaderSnap = true
                        case .loadArrayStorage(let arr), .loadArrayLength(let arr):
                            canHoist =
                                !loopEffects.clobberAll && !loopEffects.resizesArray
                                && guardedArrayOutside.contains(arr.id)
                            needsPreheaderSnap = false
                        case .mathMinMaxArray(_, let arr, _):
                            canHoist =
                                !loopEffects.clobberAll && !loopEffects.writesElement
                                && !loopEffects.resizesArray
                                && guardedArrayOutside.contains(arr.id) && preheaderSnapID != nil
                            needsPreheaderSnap = true
                        case .loadOwnSlot(let obj, let slot):
                            canHoist =
                                !loopEffects.clobberAll && !loopEffects.changesShape
                                && !loopEffects.writtenSlots.contains(slot)
                                && guardedShapeOutside.contains(obj.id)
                            needsPreheaderSnap = false
                        case .loadProtoSlot(let obj, _, let slot):
                            canHoist =
                                !loopEffects.clobberAll && !loopEffects.changesShape
                                && !loopEffects.writtenSlots.contains(slot)
                                && guardedProtoOutside.contains(obj.id)
                            needsPreheaderSnap = false
                        case .stringLength(let s), .loadStringNarrowBytes(let s):
                            canHoist = guardedStringOutside.contains(s.id) || s.type == .string
                            needsPreheaderSnap = false
                        case .constInt32, .constFloat64, .constBool, .constString,
                            .constNull, .constUndefined, .constTagged,
                            .addI32Wrap, .subI32Wrap, .mulI32Wrap, .ushrI32Raw,
                            .bitAndI32, .bitOrI32, .bitXorI32, .bitNotI32, .shlI32, .shrI32,
                            .cmpI32, .addF64, .subF64, .mulF64, .divF64, .remF64, .powF64, .negF64,
                            .mathUnaryF64, .mathBinaryF64, .mathClz32, .mathImul,
                            .cmpF64, .strictEq, .strictNe, .isNullish, .isUndefined, .toBool,
                            .logicalNot, .boxInt32, .boxFloat64, .boxBool, .i32ToF64, .f64ToI32Trunc:
                            canHoist = true
                            needsPreheaderSnap = false
                        case .unboxInt32, .unboxFloat64, .unboxBool, .f64ToI32:
                            canHoist = preheaderSnapID != nil
                            needsPreheaderSnap = true
                        default:
                            canHoist = false
                            needsPreheaderSnap = false
                        }

                        guard canHoist else {
                            i += 1
                            continue
                        }

                        var moved = fn.blocks[bIdx].instructions.remove(at: i)
                        if needsPreheaderSnap, let snapID = preheaderSnapID {
                            moved.op.setDeoptID(snapID)
                        }
                        let preIdx = fn.blockIndex(for: preheaderID)!
                        let insertPos = max(0, fn.blocks[preIdx].instructions.count - 1)
                        fn.blocks[preIdx].instructions.insert(moved, at: insertPos)

                        if let res = moved.result {
                            defBlockByValue[res.id] = preheaderID
                        }
                        switch moved.op {
                        case .guardShape(let o, _, _): guardedShapeOutside.insert(o.id)
                        case .guardProtoChain(let o, _, _):
                            guardedShapeOutside.insert(o.id)
                            guardedProtoOutside.insert(o.id)
                        case .guardDenseArray(let a, _), .guardTypedArray(let a, _, _),
                            .guardPristineArrayIter(let a, _):
                            guardedArrayOutside.insert(a.id)
                        case .guardString(let s, _): guardedStringOutside.insert(s.id)
                        default: break
                        }
                        hoistedAny = true
                        hoistedAnythingGlobal = true
                    }
                }
            }
        }

        return hoistedAnythingGlobal
    }

    private static func ensurePreheader(for loop: IRLoopInfo, in fn: inout IRFunction) -> Int? {
        if let existing = loop.preheaderBlockID { return existing }
        guard let hIdx = fn.blockIndex(for: loop.headerBlockID) else { return nil }
        let outsidePreds = fn.blocks[hIdx].predecessors.filter { !loop.bodyBlockIDs.contains($0) }
        guard !outsidePreds.isEmpty else { return nil }

        let preID = fn.allocateBlock(bytecodeWord: loop.headerBytecodeWord)
        let preIdx = fn.blockIndex(for: preID)!

        // Redirect outside predecessors from `header` -> `preheader`
        for pID in outsidePreds {
            guard let pIdx = fn.blockIndex(for: pID),
                !fn.blocks[pIdx].instructions.isEmpty
            else { continue }
            let lastIdx = fn.blocks[pIdx].instructions.count - 1
            fn.blocks[pIdx].instructions[lastIdx].op.replaceTarget(
                from: loop.headerBlockID,
                to: preID
            )
        }

        // Rewrite phis in `header` so outside incoming edges flow through `preheader`
        let hIdxAfter = fn.blockIndex(for: loop.headerBlockID)!
        for i in fn.blocks[hIdxAfter].instructions.indices {
            guard case .phi(let incoming) = fn.blocks[hIdxAfter].instructions[i].op,
                let res = fn.blocks[hIdxAfter].instructions[i].result
            else { break }

            let outsideEdges = incoming.filter { !loop.bodyBlockIDs.contains($0.fromBlock) }
            let insideEdges = incoming.filter { loop.bodyBlockIDs.contains($0.fromBlock) }
            if outsideEdges.count == 1 {
                var updated = insideEdges
                updated.append(IRPhiIncoming(fromBlock: preID, value: outsideEdges[0].value))
                fn.blocks[hIdxAfter].instructions[i].op = .phi(updated)
            } else if outsideEdges.count > 1 {
                let prePhi = fn.allocateValue(type: res.type)
                fn.blocks[preIdx].instructions.append(
                    IRInstruction(
                        result: prePhi,
                        op: .phi(outsideEdges),
                        bytecodeWord: loop.headerBytecodeWord
                    )
                )
                var updated = insideEdges
                updated.append(IRPhiIncoming(fromBlock: preID, value: prePhi))
                fn.blocks[hIdxAfter].instructions[i].op = .phi(updated)
            }
        }

        fn.blocks[preIdx].instructions.append(
            IRInstruction(op: .jump(target: loop.headerBlockID), bytecodeWord: loop.headerBytecodeWord)
        )
        return preID
    }

    /// Creates a preheader-valid `IRDeoptSnapshot` resuming at `loop.headerBytecodeWord` by mapping
    /// any loop-header phi values to their incoming values from `preheaderID`.
    private static func synthesizePreheaderSnapshot(
        for loop: IRLoopInfo,
        preheaderID: Int,
        in fn: inout IRFunction
    ) -> Int? {
        guard let hIdx = fn.blockIndex(for: loop.headerBlockID),
            let entrySnapID = fn.blocks[hIdx].entrySnapshotID,
            entrySnapID < fn.deoptSnapshots.count
        else { return nil }

        let headerSnap = fn.deoptSnapshots[entrySnapID]

        // Map header phis -> incoming value from `preheaderID`
        var phiPreheaderValue: [Int: IRValue] = [:]
        for inst in fn.blocks[hIdx].instructions {
            guard case .phi(let incoming) = inst.op, let res = inst.result else { break }
            if let edge = incoming.first(where: { $0.fromBlock == preheaderID }) {
                phiPreheaderValue[res.id] = edge.value
            }
        }

        // Build def-block map to verify dominance over `preheaderID`
        var defBlock: [Int: Int] = [:]
        for b in fn.blocks {
            for inst in b.instructions {
                if let res = inst.result { defBlock[res.id] = b.id }
            }
        }

        func dominatesPreheader(_ v: IRValue) -> Bool {
            guard v.type != .rawPtr, let db = defBlock[v.id] else { return false }
            return fn.dominates(db, preheaderID)
        }

        var preLive: [Int: IRValue] = [:]
        for (reg, val) in headerSnap.liveRegisters {
            let mapped = phiPreheaderValue[val.id] ?? val
            guard dominatesPreheader(mapped) else { return nil }
            preLive[reg] = mapped
        }

        // Also ensure caller snapshot chain (if inside an inlined callee) dominates `preheaderID`
        var curCaller = headerSnap.callerSnapshotID
        var steps = 0
        while let cid = curCaller, steps <= fn.deoptSnapshots.count {
            let cSnap = fn.deoptSnapshots[cid]
            for (_, v) in cSnap.liveRegisters {
                guard dominatesPreheader(v) else { return nil }
            }
            curCaller = cSnap.callerSnapshotID
            steps += 1
        }

        return fn.addSnapshot(
            calleeCode: headerSnap.calleeCode,
            resumeWord: headerSnap.resumeWord,
            resultReg: headerSnap.resultReg,
            callerSnapshotID: headerSnap.callerSnapshotID,
            liveRegisters: preLive,
            inlineDepth: headerSnap.inlineDepth
        )
    }

    // MARK: - Pass 4b: Loop-Carried Object Slot Promotion

    /// Promotes `loadOwnSlot`/`storeOwnSlot` pairs on loop-invariant shape-guarded objects into
    /// loop-carried SSA phis (which subsequent `unboxTypedPhis` lowers into unboxed GPR/FPR phis)
    /// when no aliasing store, prototype lookup, shape transition, or call can occur in the loop.
    ///
    /// Correctness guarantees:
    /// - Loop exit edges and in-loop `returnVal` exits flush the promoted slot values back to
    ///   `object.slots[slot]` via `storeOwnSlot`.
    /// - Every deoptimization snapshot reachable inside the loop records `slotWritebacks` for the
    ///   current reaching value of each promoted slot so the cold deopt stub flushes them before
    ///   entering `deoptExit`, keeping hot loop bodies completely free of memory stores.
    @discardableResult
    /// Eliminates redundant `guardBounds(idx, len)` inside counted `Int32` loops where an
    /// induction variable `i` starts at `k >= 0`, increments by `step > 0` via trapping `.addI32`,
    /// and is guarded by `i < bound` at the loop header:
    /// - When `len == bound`: removes `guardBounds(i, len)`, and when `k >= 1` also removes
    ///   `guardBounds(i - 1, len)` (e.g. `for (let i = 1; i < a.length; i++) a[i] = a[i - 1]`).
    /// - When `bound` is a constant `C > k` and `len` is loop-invariant: hoists a single
    ///   `guardBounds(C - 1, len)` into the preheader and removes `guardBounds(i, len)` in-loop.
    static func eliminateRedundantLoopBoundsChecks(_ fn: inout IRFunction) -> Bool {
        fn.ensureCFGAndLoops()
        guard !fn.loops.isEmpty else { return false }

        var defOp: [Int: IROp] = [:]
        var defBlock: [Int: Int] = [:]
        for b in fn.blocks {
            for inst in b.instructions {
                if let res = inst.result {
                    defOp[res.id] = inst.op
                    defBlock[res.id] = b.id
                }
            }
        }

        func constI32(_ v: IRValue) -> Int32? {
            if case .constInt32(let c) = defOp[v.id] { return c }
            return nil
        }

        var eliminatedAny = false
        for loop in fn.loops {
            guard let preheaderID = loop.preheaderBlockID,
                let hdrIdx = fn.blockIndex(for: loop.headerBlockID),
                let term = fn.blocks[hdrIdx].instructions.last,
                case .branch(let cond, let trueTarget, _) = term.op,
                loop.bodyBlockIDs.contains(trueTarget),
                let bodyIdx = fn.blockIndex(for: trueTarget),
                fn.blocks[bodyIdx].predecessors == [loop.headerBlockID],
                case .cmpI32(.lt, let lhs, let bound) = defOp[cond.id]
            else { continue }

            // Check that `lhs` is a header induction phi: `phi(preheader: initVal >= 0, latch: addI32(lhs, step > 0))`.
            guard
                let phiInst = fn.blocks[hdrIdx].instructions.first(where: {
                    $0.result?.id == lhs.id && $0.op.isPhi
                }),
                case .phi(let incoming) = phiInst.op,
                incoming.count == 2
            else { continue }

            guard let initEntry = incoming.first(where: { $0.fromBlock == preheaderID }),
                let latchEntry = incoming.first(where: { $0.fromBlock != preheaderID }),
                let initConst = constI32(initEntry.value),
                initConst >= 0
            else { continue }

            // Trapping `.addI32(lhs, const > 0)` guarantees `lhs` never wraps negative.
            var isPositiveTrappingStep = false
            if case .addI32(let a, let b, _) = defOp[latchEntry.value.id] {
                if a.id == lhs.id, let step = constI32(b), step > 0 {
                    isPositiveTrappingStep = true
                } else if b.id == lhs.id, let step = constI32(a), step > 0 {
                    isPositiveTrappingStep = true
                }
            }
            guard isPositiveTrappingStep else { continue }

            let boundConst = constI32(bound)
            let hasNoEarlyExit = loop.bodyBlockIDs.allSatisfy { bID in
                if bID == loop.headerBlockID { return true }
                guard let idx = fn.blockIndex(for: bID) else { return false }
                return fn.blocks[idx].successors.allSatisfy { loop.bodyBlockIDs.contains($0) }
            }
            var hoistedLenIDs = Set<Int>()
            var preheaderSnapID: Int? = nil

            for bID in loop.bodyBlockIDs where fn.dominates(trueTarget, bID) {
                guard let bIdx = fn.blockIndex(for: bID) else { continue }
                var i = 0
                while i < fn.blocks[bIdx].instructions.count {
                    let inst = fn.blocks[bIdx].instructions[i]
                    guard case .guardBounds(let idx, let len, _) = inst.op else {
                        i += 1
                        continue
                    }

                    // Case 1: `idx == lhs` and `len == bound` (`0 <= i < len` proven by header branch).
                    if idx.id == lhs.id && len.id == bound.id {
                        fn.blocks[bIdx].instructions.remove(at: i)
                        eliminatedAny = true
                        continue
                    }

                    // Case 2: `initConst >= 1`, `idx == lhs - 1`, `len == bound` (`0 <= i - 1 < len`).
                    if initConst >= 1 && len.id == bound.id {
                        var isMinusOne = false
                        switch defOp[idx.id] {
                        case .subI32(let a, let b, _), .subI32Wrap(let a, let b):
                            if a.id == lhs.id, constI32(b) == 1 { isMinusOne = true }
                        case .addI32(let a, let b, _), .addI32Wrap(let a, let b):
                            if (a.id == lhs.id && constI32(b) == -1)
                                || (b.id == lhs.id && constI32(a) == -1)
                            {
                                isMinusOne = true
                            }
                        default:
                            break
                        }
                        if isMinusOne {
                            fn.blocks[bIdx].instructions.remove(at: i)
                            eliminatedAny = true
                            continue
                        }
                    }

                    // Case 3: `idx == lhs`, `bound` is constant `C > initConst`, `len` is loop-invariant,
                    // and this block unconditionally executes on every loop iteration -> hoist one
                    // `guardBounds(C - 1, len)` to the preheader.
                    if hasNoEarlyExit, idx.id == lhs.id,
                        let c = boundConst, c > initConst,
                        let lenDefB = defBlock[len.id], !loop.bodyBlockIDs.contains(lenDefB),
                        loop.latchBlockIDs.allSatisfy({ fn.dominates(bID, $0) })
                    {
                        if !hoistedLenIDs.contains(len.id) {
                            if preheaderSnapID == nil {
                                preheaderSnapID = synthesizePreheaderSnapshot(
                                    for: loop,
                                    preheaderID: preheaderID,
                                    in: &fn
                                )
                            }
                            if let pSnap = preheaderSnapID,
                                let preIdx = fn.blockIndex(for: preheaderID)
                            {
                                let preWord = fn.deoptSnapshots[pSnap].resumeWord
                                let cMinus1 = fn.allocateValue(type: .int32)
                                let insertPos = max(0, fn.blocks[preIdx].instructions.count - 1)
                                fn.blocks[preIdx].instructions.insert(
                                    IRInstruction(
                                        result: cMinus1,
                                        op: .constInt32(c - 1),
                                        bytecodeWord: preWord
                                    ),
                                    at: insertPos
                                )
                                fn.blocks[preIdx].instructions.insert(
                                    IRInstruction(
                                        result: nil,
                                        op: .guardBounds(
                                            index: cMinus1,
                                            length: len,
                                            deoptID: pSnap
                                        ),
                                        bytecodeWord: preWord
                                    ),
                                    at: insertPos + 1
                                )
                                hoistedLenIDs.insert(len.id)
                            }
                        }
                        if hoistedLenIDs.contains(len.id) {
                            fn.blocks[bIdx].instructions.remove(at: i)
                            eliminatedAny = true
                            continue
                        }
                    }

                    i += 1
                }
            }
        }
        return eliminatedAny
    }

    /// Lowers loop-carried global variable accesses (`loadEnvVar`/`storeEnvVar` with `isGlobal == true`,
    /// `globalSlot >= 0`, `owner == nil`) into `loadOwnSlot`/`storeOwnSlot` on a preheader-validated
    /// `.loadGlobalObject`, enabling `promoteLoopCarriedObjectSlots` to promote the global variable
    /// into an unboxed register phi across the loop with exact exit and deopt writebacks.
    static func lowerLoopCarriedGlobalVars(_ fn: inout IRFunction) -> Bool {
        let hasAnyGlobalStore = fn.blocks.contains { blk in
            blk.instructions.contains {
                if case .storeEnvVar(_, _, true, let gs, _, nil, _) = $0.op, gs >= 0 {
                    return true
                }
                return false
            }
        }
        guard hasAnyGlobalStore else { return false }
        fn.ensureCFGAndLoops()
        guard !fn.loops.isEmpty else { return false }

        struct GlobalVarKey: Hashable {
            let codeID: ObjectIdentifier
            let varOffset: Int
            let globalSlot: Int
        }

        var loweredAny = false
        let orderedHeaders = fn.loops.sorted { $0.depth > $1.depth }.map(\.headerBlockID)

        for headerID in orderedHeaders {
            fn.ensureCFGAndLoops()
            guard let loop = fn.loops.first(where: { $0.headerBlockID == headerID }) else { continue }
            let bodyIDs = loop.bodyBlockIDs

            var hasClobberOrShape = false
            var hasUncachedGlobalWrite = false
            var touchedOwnSlots = Set<Int>()
            var globalAccessKeysBySlot: [Int: Set<GlobalVarKey>] = [:]
            var writtenGlobals: [GlobalVarKey: JSBytecode] = [:]
            var writtenOrder: [GlobalVarKey] = []

            for b in fn.blocks where bodyIDs.contains(b.id) {
                for inst in b.instructions {
                    switch inst.op.memoryEffect {
                    case .clobberAll:
                        hasClobberOrShape = true
                    case .writeSlot(_, let changesShape):
                        if changesShape { hasClobberOrShape = true }
                    default:
                        break
                    }
                    switch inst.op {
                    case .loadOwnSlot(_, let s), .loadOwnSlotBorrowed(_, let s, _),
                        .storeOwnSlot(_, let s, _, _):
                        touchedOwnSlots.insert(s)
                    case .loadProtoSlot, .loadProtoSlotBorrowed, .loadPolySlot, .loadNamedDynamic,
                        .addOwnSlot:
                        hasClobberOrShape = true
                    case .loadEnvVar(let vCode, let vOff, true, let gs, nil, _):
                        if gs >= 0 {
                            let key = GlobalVarKey(
                                codeID: ObjectIdentifier(vCode),
                                varOffset: vOff,
                                globalSlot: Int(gs)
                            )
                            globalAccessKeysBySlot[Int(gs), default: []].insert(key)
                        }
                    case .storeEnvVar(let vCode, let vOff, true, let gs, _, nil, _):
                        if gs >= 0 {
                            let key = GlobalVarKey(
                                codeID: ObjectIdentifier(vCode),
                                varOffset: vOff,
                                globalSlot: Int(gs)
                            )
                            globalAccessKeysBySlot[Int(gs), default: []].insert(key)
                            if writtenGlobals[key] == nil {
                                writtenGlobals[key] = vCode
                                writtenOrder.append(key)
                            }
                        } else {
                            hasUncachedGlobalWrite = true
                        }
                    default:
                        break
                    }
                }
            }
            guard !hasClobberOrShape, !hasUncachedGlobalWrite, !writtenOrder.isEmpty else { continue }

            var candidates: [(key: GlobalVarKey, code: JSBytecode)] = []
            for key in writtenOrder {
                guard !touchedOwnSlots.contains(key.globalSlot),
                    globalAccessKeysBySlot[key.globalSlot] == [key],
                    let vCode = writtenGlobals[key]
                else { continue }
                candidates.append((key: key, code: vCode))
            }
            guard !candidates.isEmpty else { continue }

            let hadPreheader = loop.preheaderBlockID != nil
            guard let preheaderID = ensurePreheader(for: loop, in: &fn) else { continue }
            let updatedLoop: IRLoopInfo
            if hadPreheader {
                updatedLoop = loop
            } else {
                fn.ensureCFGAndLoops()
                guard let refreshed = fn.loops.first(where: { $0.headerBlockID == headerID }) else {
                    continue
                }
                updatedLoop = refreshed
            }
            guard
                let preheaderSnapID = synthesizePreheaderSnapshot(
                    for: updatedLoop,
                    preheaderID: preheaderID,
                    in: &fn
                )
            else { continue }

            let preIdx = fn.blockIndex(for: preheaderID)!
            let preWord = fn.deoptSnapshots[preheaderSnapID].resumeWord
            var globalObjByKey: [GlobalVarKey: IRValue] = [:]
            for cand in candidates {
                let gObj = fn.allocateValue(type: .borrowedObj)
                let insertPos = max(0, fn.blocks[preIdx].instructions.count - 1)
                fn.blocks[preIdx].instructions.insert(
                    IRInstruction(
                        result: gObj,
                        op: .loadGlobalObject(
                            varCode: cand.code,
                            varOffset: cand.key.varOffset,
                            globalSlot: cand.key.globalSlot,
                            deoptID: preheaderSnapID
                        ),
                        bytecodeWord: preWord
                    ),
                    at: insertPos
                )
                globalObjByKey[cand.key] = gObj
            }

            let updatedBodyIDs = updatedLoop.bodyBlockIDs
            for bID in updatedBodyIDs {
                guard let bIdx = fn.blockIndex(for: bID) else { continue }
                for iIdx in fn.blocks[bIdx].instructions.indices {
                    let inst = fn.blocks[bIdx].instructions[iIdx]
                    switch inst.op {
                    case .loadEnvVar(let vCode, let vOff, true, let gs, nil, _) where gs >= 0:
                        let key = GlobalVarKey(
                            codeID: ObjectIdentifier(vCode),
                            varOffset: vOff,
                            globalSlot: Int(gs)
                        )
                        if let gObj = globalObjByKey[key] {
                            fn.blocks[bIdx].instructions[iIdx].op = .loadOwnSlot(
                                object: gObj,
                                slot: Int(gs)
                            )
                            loweredAny = true
                        }
                    case .storeEnvVar(let vCode, let vOff, true, let gs, let val, nil, _) where gs >= 0:
                        let key = GlobalVarKey(
                            codeID: ObjectIdentifier(vCode),
                            varOffset: vOff,
                            globalSlot: Int(gs)
                        )
                        if let gObj = globalObjByKey[key] {
                            fn.blocks[bIdx].instructions[iIdx].op = .storeOwnSlot(
                                object: gObj,
                                slot: Int(gs),
                                value: val,
                                newShapeID: nil
                            )
                            loweredAny = true
                        }
                    default:
                        break
                    }
                }
            }
        }
        return loweredAny
    }

    static func promoteLoopCarriedObjectSlots(_ fn: inout IRFunction) -> Bool {
        // Fast early exit when no in-place `storeOwnSlot` exists anywhere in the function.
        let hasAnyStoreOwnSlot = fn.blocks.contains { blk in
            blk.instructions.contains {
                if case .storeOwnSlot(_, _, _, nil) = $0.op { return true }
                return false
            }
        }
        guard hasAnyStoreOwnSlot else { return false }
        fn.ensureCFGAndLoops()
        guard !fn.loops.isEmpty else { return false }

        struct PromotedKey: Hashable {
            let objID: Int
            let slot: Int
        }

        // Identify non-escaping local `allocObject` allocations (cannot alias any other SSA value
        // and can never appear on another object's prototype chain).
        var defOpGlobal: [Int: IROp] = [:]
        var allInstUses: [Int: [IROp]] = [:]
        for block in fn.blocks {
            for inst in block.instructions {
                if let res = inst.result { defOpGlobal[res.id] = inst.op }
                for opnd in inst.op.operands {
                    allInstUses[opnd.id, default: []].append(inst.op)
                }
            }
        }
        var nonEscapingAllocObjIDs = Set<Int>()
        for (valID, op) in defOpGlobal {
            guard case .allocObject = op else { continue }
            let uses = allInstUses[valID] ?? []
            let nonEscaping = uses.allSatisfy { uOp in
                switch uOp {
                case .guardObject, .guardShape, .guardProtoChain, .checkShape, .isNullish, .isUndefined,
                    .loadOwnSlot, .loadOwnSlotBorrowed:
                    return true
                case .storeOwnSlot(let o, _, let v, let newShapeID):
                    return o.id == valID && v.id != valID && newShapeID == nil
                default:
                    return false
                }
            }
            if nonEscaping { nonEscapingAllocObjIDs.insert(valID) }
        }

        var promotedAnythingGlobal = false
        let orderedHeaders = fn.loops.sorted { $0.depth > $1.depth }.map(\.headerBlockID)

        for headerID in orderedHeaders {
            fn.ensureCFGAndLoops()
            guard let loop = fn.loops.first(where: { $0.headerBlockID == headerID }) else { continue }
            let bodyIDs = loop.bodyBlockIDs

            // Require a reducible natural loop (every non-header block's predecessors lie inside the loop).
            var reducible = true
            for bID in bodyIDs where bID != headerID {
                guard let bIdx = fn.blockIndex(for: bID),
                    fn.blocks[bIdx].predecessors.allSatisfy({ bodyIDs.contains($0) })
                else {
                    reducible = false
                    break
                }
            }
            guard reducible else { continue }

            // Summarize loop memory effects and object-slot accesses.
            var hasClobberOrShapeOrGlobal = false
            var hasNonOwnPropertyRead = false
            var defBlockByVal: [Int: Int] = [:]
            var defOpByVal: [Int: IROp] = [:]
            var slotAccessorObjects: [Int: Set<Int>] = [:]
            var slotHasShapeTransition = Set<Int>()
            var writtenOwnSlots: [PromotedKey: IRValue] = [:]
            var writtenSlotOrder: [PromotedKey] = []

            for b in fn.blocks {
                for inst in b.instructions {
                    if let res = inst.result {
                        defBlockByVal[res.id] = b.id
                        defOpByVal[res.id] = inst.op
                    }
                    guard bodyIDs.contains(b.id) else { continue }
                    switch inst.op.memoryEffect {
                    case .clobberAll:
                        hasClobberOrShapeOrGlobal = true
                    case .writeSlot(_, let changesShape):
                        if changesShape { hasClobberOrShapeOrGlobal = true }
                    case .writeEnvVar(_, let isGlobal, _):
                        if isGlobal { hasClobberOrShapeOrGlobal = true }
                    default:
                        break
                    }
                    switch inst.op {
                    case .loadProtoSlot, .loadProtoSlotBorrowed, .loadPolySlot, .loadNamedDynamic,
                        .addOwnSlot:
                        hasNonOwnPropertyRead = true
                    case .loadOwnSlot(let obj, let slot), .loadOwnSlotBorrowed(let obj, let slot, _):
                        slotAccessorObjects[slot, default: []].insert(obj.id)
                    case .storeOwnSlot(let obj, let slot, _, let newShapeID):
                        slotAccessorObjects[slot, default: []].insert(obj.id)
                        if newShapeID != nil {
                            slotHasShapeTransition.insert(slot)
                        } else {
                            let key = PromotedKey(objID: obj.id, slot: slot)
                            if writtenOwnSlots[key] == nil {
                                writtenOwnSlots[key] = obj
                                writtenSlotOrder.append(key)
                            }
                        }
                    default:
                        break
                    }
                }
            }
            guard !hasClobberOrShapeOrGlobal, !writtenSlotOrder.isEmpty else { continue }

            // Ensure dedicated preheader before checking dominating shape guards.
            let hadPreheader = loop.preheaderBlockID != nil
            guard let preheaderID = ensurePreheader(for: loop, in: &fn) else { continue }
            let updatedLoop: IRLoopInfo
            if hadPreheader {
                updatedLoop = loop
            } else {
                fn.ensureCFGAndLoops()
                guard let refreshed = fn.loops.first(where: { $0.headerBlockID == headerID }) else {
                    continue
                }
                updatedLoop = refreshed
            }
            let updatedBodyIDs = updatedLoop.bodyBlockIDs

            // Walk dominators of `preheaderID` to find shape-guarded objects.
            var guardedShapeOutside = Set<Int>()
            var sawShapeClobber = false
            var curDom: Int? = preheaderID
            var domWalkSteps = 0
            while let d = curDom, domWalkSteps <= fn.blocks.count {
                if let dIdx = fn.blockIndex(for: d) {
                    for inst in fn.blocks[dIdx].instructions.reversed() {
                        switch inst.op {
                        case .guardShape(let o, _, _), .guardProtoChain(let o, _, _):
                            guardedShapeOutside.insert(o.id)
                        case .allocObject(let c, let planIdx, _, _):
                            if !sawShapeClobber, let res = inst.result, let planIdx,
                                c.plans[Int32(planIdx)].pointee.methods.isEmpty
                            {
                                guardedShapeOutside.insert(res.id)
                            }
                        case .allocConstructed(_, _, let initShape, _):
                            if !sawShapeClobber, let res = inst.result, initShape != 0 {
                                guardedShapeOutside.insert(res.id)
                            }
                        case .loadGlobalObject:
                            if !sawShapeClobber, let res = inst.result {
                                guardedShapeOutside.insert(res.id)
                            }
                        default:
                            switch inst.op.memoryEffect {
                            case .clobberAll:
                                sawShapeClobber = true
                            case .writeSlot(_, let changesShape):
                                if changesShape { sawShapeClobber = true }
                            default:
                                break
                            }
                        }
                    }
                    if fn.blocks[dIdx].predecessors.count > 1 {
                        sawShapeClobber = true
                    }
                    let nextDom = fn.blocks[dIdx].immediateDominator
                    curDom = (nextDom == d) ? nil : nextDom
                } else {
                    break
                }
                domWalkSteps += 1
            }

            // Select safe loop-invariant `(obj, slot)` candidates.
            var candidates: [(key: PromotedKey, obj: IRValue)] = []
            for key in writtenSlotOrder {
                let isGlobalObj: Bool
                if case .loadGlobalObject = defOpByVal[key.objID] {
                    isGlobalObj = true
                } else {
                    isGlobalObj = false
                }
                guard let obj = writtenOwnSlots[key],
                    obj.type != .borrowedObj || isGlobalObj,
                    !slotHasShapeTransition.contains(key.slot),
                    guardedShapeOutside.contains(key.objID),
                    let db = defBlockByVal[key.objID],
                    !updatedBodyIDs.contains(db)
                else { continue }

                let isNonEscaping = nonEscapingAllocObjIDs.contains(key.objID)
                let noAlias =
                    isNonEscaping
                    || (!hasNonOwnPropertyRead && slotAccessorObjects[key.slot] == [key.objID])
                if noAlias {
                    candidates.append((key: key, obj: obj))
                }
            }
            guard !candidates.isEmpty else { continue }

            // Check if any candidate slot is read and unconditionally unboxed inside an always-executed
            // block so parameter objects (not just local `allocObject`s) can also unbox their header phi.
            let preheaderSnapID = synthesizePreheaderSnapshot(
                for: updatedLoop,
                preheaderID: preheaderID,
                in: &fn
            )
            let alwaysExecutedBlocks = Set(
                fn.rpoOrder.filter { bID in
                    updatedBodyIDs.contains(bID)
                        && updatedLoop.latchBlockIDs.allSatisfy { latch in fn.dominates(bID, latch) }
                }
            )
            // Detect whether all stores to `(obj, slot)` in the loop are `boxInt32` or `boxFloat64`.
            var storeScalarKind: [PromotedKey: IRType] = [:]
            var loadResultKeys: [Int: PromotedKey] = [:]
            for bID in updatedBodyIDs {
                guard let bIdx = fn.blockIndex(for: bID) else { continue }
                for inst in fn.blocks[bIdx].instructions {
                    switch inst.op {
                    case .loadOwnSlot(let obj, let slot):
                        if let res = inst.result {
                            loadResultKeys[res.id] = PromotedKey(objID: obj.id, slot: slot)
                        }
                    case .storeOwnSlot(let obj, let slot, let val, nil):
                        let key = PromotedKey(objID: obj.id, slot: slot)
                        let sType: IRType? =
                            switch defOpByVal[val.id] {
                            case .boxInt32: .int32
                            case .boxFloat64: .float64
                            default: nil
                            }
                        if let st = sType {
                            if let existing = storeScalarKind[key] {
                                if existing != st {
                                    storeScalarKind[key] =
                                        (existing == .int32 && st == .float64)
                                            || (existing == .float64 && st == .int32)
                                        ? .float64 : .tagged
                                }
                            } else {
                                storeScalarKind[key] = st
                            }
                        } else {
                            storeScalarKind[key] = .tagged
                        }
                    default:
                        break
                    }
                }
            }
            var alwaysUnboxedKind: [PromotedKey: IRType] = [:]
            for bID in alwaysExecutedBlocks {
                guard let bIdx = fn.blockIndex(for: bID) else { continue }
                for inst in fn.blocks[bIdx].instructions {
                    switch inst.op {
                    case .unboxInt32(let src, _):
                        if let key = loadResultKeys[src.id], alwaysUnboxedKind[key] == nil {
                            alwaysUnboxedKind[key] = .int32
                        }
                    case .unboxFloat64(let src, _):
                        if let key = loadResultKeys[src.id], alwaysUnboxedKind[key] == nil {
                            alwaysUnboxedKind[key] = .float64
                        }
                    default:
                        break
                    }
                }
            }

            // 1. Emit preheader `loadOwnSlot` (and optional speculative preheader unbox+box for
            //    non-local objects whose slot is always stored & unboxed as a number).
            guard let preIdx = fn.blockIndex(for: preheaderID) else { continue }
            var preInsertPos = max(0, fn.blocks[preIdx].instructions.count - 1)
            let preWord = updatedLoop.headerBytecodeWord
            var initValByKey: [PromotedKey: IRValue] = [:]
            for cand in candidates {
                let loaded = fn.allocateValue(type: .tagged)
                fn.blocks[preIdx].instructions.insert(
                    IRInstruction(
                        result: loaded,
                        op: .loadOwnSlot(object: cand.obj, slot: cand.key.slot),
                        bytecodeWord: preWord
                    ),
                    at: preInsertPos
                )
                preInsertPos += 1
                var preVal = loaded
                if !nonEscapingAllocObjIDs.contains(cand.key.objID),
                    let preSnap = preheaderSnapID,
                    let uKind = alwaysUnboxedKind[cand.key],
                    let sKind = storeScalarKind[cand.key],
                    sKind == uKind || (sKind == .float64 && uKind == .int32)
                {
                    let unboxed = fn.allocateValue(type: sKind)
                    let unboxOp: IROp =
                        (sKind == .int32)
                        ? .unboxInt32(loaded, deoptID: preSnap)
                        : .unboxFloat64(loaded, deoptID: preSnap)
                    fn.blocks[preIdx].instructions.insert(
                        IRInstruction(result: unboxed, op: unboxOp, bytecodeWord: preWord),
                        at: preInsertPos
                    )
                    preInsertPos += 1
                    let reboxed = fn.allocateValue(type: .tagged)
                    let boxOp: IROp = (sKind == .int32) ? .boxInt32(unboxed) : .boxFloat64(unboxed)
                    fn.blocks[preIdx].instructions.insert(
                        IRInstruction(result: reboxed, op: boxOp, bytecodeWord: preWord),
                        at: preInsertPos
                    )
                    preInsertPos += 1
                    preVal = reboxed
                }
                initValByKey[cand.key] = preVal
            }

            // 2. Allocate header phis and tentative join phis for multi-predecessor blocks in the loop.
            let bodyRPO = fn.rpoOrder.filter { updatedBodyIDs.contains($0) }
            var headerPhiByKey: [PromotedKey: IRValue] = [:]
            var joinPhiByBlockAndKey: [Int: [PromotedKey: IRValue]] = [:]
            for cand in candidates {
                headerPhiByKey[cand.key] = fn.allocateValue(type: .tagged)
            }
            for bID in bodyRPO where bID != headerID {
                guard let bIdx = fn.blockIndex(for: bID) else { continue }
                if fn.blocks[bIdx].predecessors.count >= 2 {
                    var map: [PromotedKey: IRValue] = [:]
                    for cand in candidates {
                        map[cand.key] = fn.allocateValue(type: .tagged)
                    }
                    joinPhiByBlockAndKey[bID] = map
                }
            }

            // 3. Walk loop blocks in RPO: forward loads, remove stores, record deopt writebacks,
            //    and track block-end reaching values.
            struct SnapCloneKey: Hashable {
                let origID: Int
                let writebacks: [IRSlotWriteback]
            }
            var clonedSnapshots: [SnapCloneKey: Int] = [:]
            var loadReplacements: [Int: IRValue] = [:]
            var blockOutVal: [Int: [PromotedKey: IRValue]] = [:]
            let candKeySet = Set(candidates.map(\.key))

            for bID in bodyRPO {
                guard let bIdx = fn.blockIndex(for: bID) else { continue }
                var curVal: [PromotedKey: IRValue] = [:]
                if bID == headerID {
                    curVal = headerPhiByKey
                } else if let jMap = joinPhiByBlockAndKey[bID] {
                    curVal = jMap
                } else if let singlePred = fn.blocks[bIdx].predecessors.first,
                    let predOut = blockOutVal[singlePred]
                {
                    curVal = predOut
                } else {
                    curVal = headerPhiByKey
                }

                let oldInsns = fn.blocks[bIdx].instructions
                var newInsns: [IRInstruction] = []
                newInsns.reserveCapacity(oldInsns.count)

                for var inst in oldInsns {
                    // Replace promoted `loadOwnSlot` with the current reaching value.
                    if case .loadOwnSlot(let obj, let slot) = inst.op,
                        let res = inst.result,
                        let cur = curVal[PromotedKey(objID: obj.id, slot: slot)]
                    {
                        loadReplacements[res.id] = cur
                        continue
                    }

                    // Remove promoted `storeOwnSlot` and update reaching value.
                    if case .storeOwnSlot(let obj, let slot, let val, nil) = inst.op {
                        let key = PromotedKey(objID: obj.id, slot: slot)
                        if candKeySet.contains(key) {
                            let resolvedVal = loadReplacements[val.id] ?? val
                            curVal[key] = resolvedVal
                            continue
                        }
                    }

                    // Flush promoted slots before an in-loop `returnVal` / `throwError`.
                    if case .returnVal = inst.op {
                        for cand in candidates {
                            newInsns.append(
                                IRInstruction(
                                    op: .storeOwnSlot(
                                        object: cand.obj,
                                        slot: cand.key.slot,
                                        value: curVal[cand.key]!,
                                        newShapeID: nil
                                    ),
                                    bytecodeWord: inst.bytecodeWord
                                )
                            )
                        }
                    } else if case .throwVal = inst.op {
                        for cand in candidates {
                            newInsns.append(
                                IRInstruction(
                                    op: .storeOwnSlot(
                                        object: cand.obj,
                                        slot: cand.key.slot,
                                        value: curVal[cand.key]!,
                                        newShapeID: nil
                                    ),
                                    bytecodeWord: inst.bytecodeWord
                                )
                            )
                        }
                    }

                    // Attach `slotWritebacks` to any deopt snapshot used inside the loop.
                    if let dID = inst.op.deoptID, dID < fn.deoptSnapshots.count {
                        let origSnap = fn.deoptSnapshots[dID]
                        var mergedWBs = origSnap.slotWritebacks
                        for cand in candidates {
                            let alreadyHas = mergedWBs.contains {
                                $0.object.id == cand.key.objID && $0.slot == cand.key.slot
                            }
                            if !alreadyHas {
                                mergedWBs.append(
                                    IRSlotWriteback(
                                        object: cand.obj,
                                        slot: cand.key.slot,
                                        value: curVal[cand.key]!
                                    )
                                )
                            }
                        }
                        if mergedWBs != origSnap.slotWritebacks {
                            let cloneKey = SnapCloneKey(origID: dID, writebacks: mergedWBs)
                            let targetSnapID: Int
                            if let existing = clonedSnapshots[cloneKey] {
                                targetSnapID = existing
                            } else {
                                targetSnapID = fn.addSnapshot(
                                    calleeCode: origSnap.calleeCode,
                                    resumeWord: origSnap.resumeWord,
                                    resultReg: origSnap.resultReg,
                                    callerSnapshotID: origSnap.callerSnapshotID,
                                    liveRegisters: origSnap.liveRegisters,
                                    postCallLiveRegs: origSnap.postCallLiveRegs,
                                    inlineDepth: origSnap.inlineDepth,
                                    slotWritebacks: mergedWBs
                                )
                                clonedSnapshots[cloneKey] = targetSnapID
                            }
                            inst.op.setDeoptID(targetSnapID)
                        }
                    }

                    newInsns.append(inst)
                }

                fn.blocks[bIdx].instructions = newInsns
                blockOutVal[bID] = curVal
            }

            // 4. Insert wired header phis and join phis.
            if let hIdx = fn.blockIndex(for: headerID) {
                var headerPhis: [IRInstruction] = []
                let hPreds = fn.blocks[hIdx].predecessors
                for cand in candidates {
                    var incoming: [IRPhiIncoming] = []
                    for pID in hPreds {
                        if pID == preheaderID {
                            incoming.append(
                                IRPhiIncoming(fromBlock: preheaderID, value: initValByKey[cand.key]!)
                            )
                        } else if let predOut = blockOutVal[pID]?[cand.key] {
                            incoming.append(IRPhiIncoming(fromBlock: pID, value: predOut))
                        }
                    }
                    headerPhis.append(
                        IRInstruction(
                            result: headerPhiByKey[cand.key]!,
                            op: .phi(incoming),
                            bytecodeWord: preWord
                        )
                    )
                }
                fn.blocks[hIdx].instructions.insert(contentsOf: headerPhis, at: 0)
            }
            for (bID, jMap) in joinPhiByBlockAndKey {
                guard let bIdx = fn.blockIndex(for: bID) else { continue }
                let preds = fn.blocks[bIdx].predecessors
                let bWord = fn.blocks[bIdx].bytecodeWord
                var joinPhis: [IRInstruction] = []
                for cand in candidates {
                    var incoming: [IRPhiIncoming] = []
                    for pID in preds {
                        if let predOut = blockOutVal[pID]?[cand.key] {
                            incoming.append(IRPhiIncoming(fromBlock: pID, value: predOut))
                        }
                    }
                    joinPhis.append(
                        IRInstruction(
                            result: jMap[cand.key]!,
                            op: .phi(incoming),
                            bytecodeWord: bWord
                        )
                    )
                }
                fn.blocks[bIdx].instructions.insert(contentsOf: joinPhis, at: 0)
            }

            // 5. Split every loop exit edge `(fromBID -> toBID)` and emit writeback `storeOwnSlot`s.
            struct ExitEdge: Hashable {
                let from: Int
                let to: Int
            }
            var seenExits = Set<ExitEdge>()
            var exitEdges: [ExitEdge] = []
            for bID in bodyRPO {
                guard let bIdx = fn.blockIndex(for: bID) else { continue }
                for succID in fn.blocks[bIdx].successors where !updatedBodyIDs.contains(succID) {
                    let edge = ExitEdge(from: bID, to: succID)
                    if seenExits.insert(edge).inserted {
                        exitEdges.append(edge)
                    }
                }
            }
            for edge in exitEdges {
                guard let fromIdx = fn.blockIndex(for: edge.from),
                    let toIdx = fn.blockIndex(for: edge.to),
                    !fn.blocks[fromIdx].instructions.isEmpty
                else { continue }
                let toWord = fn.blocks[toIdx].bytecodeWord
                let padID = fn.allocateBlock(bytecodeWord: toWord)
                let padIdx = fn.blockIndex(for: padID)!
                let outVals = blockOutVal[edge.from]!
                for cand in candidates {
                    fn.blocks[padIdx].instructions.append(
                        IRInstruction(
                            op: .storeOwnSlot(
                                object: cand.obj,
                                slot: cand.key.slot,
                                value: outVals[cand.key]!,
                                newShapeID: nil
                            ),
                            bytecodeWord: toWord
                        )
                    )
                }
                fn.blocks[padIdx].instructions.append(
                    IRInstruction(op: .jump(target: edge.to), bytecodeWord: toWord)
                )

                // Redirect `from` -> `pad` and rewrite `to`'s phis `from` -> `pad`.
                let fromIdxAfter = fn.blockIndex(for: edge.from)!
                let lastIdx = fn.blocks[fromIdxAfter].instructions.count - 1
                fn.blocks[fromIdxAfter].instructions[lastIdx].op.replaceTarget(
                    from: edge.to,
                    to: padID
                )
                let toIdxAfter = fn.blockIndex(for: edge.to)!
                for i in fn.blocks[toIdxAfter].instructions.indices {
                    guard case .phi(var incoming) = fn.blocks[toIdxAfter].instructions[i].op else {
                        break
                    }
                    var modified = false
                    for k in incoming.indices where incoming[k].fromBlock == edge.from {
                        incoming[k] = IRPhiIncoming(fromBlock: padID, value: incoming[k].value)
                        modified = true
                    }
                    if modified {
                        fn.blocks[toIdxAfter].instructions[i].op = .phi(incoming)
                    }
                }
            }

            if !loadReplacements.isEmpty {
                fn.replaceAllUses(mapping: loadReplacements)
            }
            Tier2IRBuilder.eliminateTrivialPhis(&fn)
            promotedAnythingGlobal = true
        }

        if promotedAnythingGlobal {
            fn.ensureCFGAndLoops()
        }
        return promotedAnythingGlobal
    }

    // MARK: - Pass 1b: Pure Single-Scope Closure Factory Scalar Replacement

    private enum FactoryExpr {
        case param(Int)
        case int32(Int32)
        case float64(Double)
        case bool(Bool)
        case nullVal
        case undefinedVal
        case closure(JSBytecode)
    }

    private struct PureClosureFactory {
        let factoryLayout: UnsafeMutableRawPointer
        let closureCode: JSBytecode
        let slotInits: [Int: FactoryExpr]
    }

    private static func analyzePureClosureFactory(_ code: JSBytecode) -> PureClosureFactory? {
        guard let envPtr = code.environment,
            code.wordCount > 0 && code.wordCount <= 60,
            code.handlers.count == 0,
            code.entry.isCallable,
            !code.entry.isAsync && !code.entry.isGenerator && !code.entry.isAsyncGenerator,
            !code.entry.takesEveryArgument && !code.entry.isDerived && !code.entry.mirrorsParameters,
            !envPtr.pointee.holdsReceiver && !envPtr.pointee.holdsFunction
        else { return nil }

        let factoryLayout = Unmanaged.passUnretained(envPtr.pointee.block.layout).toOpaque()
        let envOff = JSJITOffsets.shared.environmentCache

        var regExpr: [Int: FactoryExpr] = [:]
        for p in 0..<code.parameterCount {
            regExpr[p] = .param(p)
        }
        var slotInits: [Int: FactoryExpr] = [:]
        var closureCode: JSBytecode? = nil

        var w = 0
        while w < code.wordCount {
            guard let insn = code.instruction(at: w) else { return nil }
            let ops = insn.operands
            switch insn.opcode {
            case .loadUndefined:
                regExpr[Int(ops[0].word)] = .undefinedVal
            case .loadNull:
                regExpr[Int(ops[0].word)] = .nullVal
            case .loadTrue:
                regExpr[Int(ops[0].word)] = .bool(true)
            case .loadFalse:
                regExpr[Int(ops[0].word)] = .bool(false)
            case .loadConstant:
                guard let cIdx = JSBytecode.value(ofOperand: ops[1].word) else { return nil }
                switch code.constants[cIdx] {
                case .number(let n):
                    if let i = Int32(exactly: n), n.bitPattern != (-0.0 as Double).bitPattern {
                        regExpr[Int(ops[0].word)] = .int32(i)
                    } else {
                        regExpr[Int(ops[0].word)] = .float64(n)
                    }
                case .boolean(let b):
                    regExpr[Int(ops[0].word)] = .bool(b)
                case .null:
                    regExpr[Int(ops[0].word)] = .nullVal
                case .undefined:
                    regExpr[Int(ops[0].word)] = .undefinedVal
                default:
                    return nil
                }
            case .move:
                guard let src = regExpr[Int(ops[1].word)] else { return nil }
                regExpr[Int(ops[0].word)] = src
            case .initializeVariable, .setVariable:
                let varOffset = Int(ops[0].word)
                guard let src = regExpr[Int(ops[1].word)] else { return nil }
                if case .closure = src { return nil }
                let cachePtr = UnsafeRawPointer(code.variables.start) + varOffset
                let fixedStart = cachePtr.load(
                    fromByteOffset: envOff.fixedStart,
                    as: UnsafeMutableRawPointer?.self
                )
                let targetLayout = cachePtr.load(
                    fromByteOffset: envOff.targetLayout,
                    as: UnsafeMutableRawPointer?.self
                )
                let distance = cachePtr.load(fromByteOffset: envOff.distance, as: Int32.self)
                let slot = Int(cachePtr.load(fromByteOffset: envOff.slot, as: Int32.self))
                guard fixedStart == factoryLayout, targetLayout == factoryLayout, distance == 0,
                    slot >= 0 && slot < 8
                else { return nil }
                slotInits[slot] = src
            case .newFunction:
                guard closureCode == nil else { return nil }
                let fnNode = code.functions[ops[1].word].pointee
                guard let rawChild = fnNode.compiledRaw else { return nil }
                let childCode = Unmanaged<JSBytecode>.fromOpaque(rawChild).takeUnretainedValue()
                guard childCode.environment == nil else { return nil }
                closureCode = childCode
                regExpr[Int(ops[0].word)] = .closure(childCode)
            case .return:
                guard let ret = regExpr[Int(ops[0].word)], case .closure(let retCode) = ret,
                    let expected = closureCode, retCode === expected
                else { return nil }
                return PureClosureFactory(
                    factoryLayout: factoryLayout,
                    closureCode: retCode,
                    slotInits: slotInits
                )
            default:
                return nil
            }
            w = insn.end
        }
        return nil
    }

    /// Scalar-replaces calls to non-escaping pure single-scope closure factories (`callDirect` to a
    /// factory `F` whose returned closure `G` was already inlined at its call sites) when every
    /// captured slot access and snapshot user lies in a pure region dominated by the factory call.
    @discardableResult
    static func scalarReplaceClosureFactories(_ fn: inout IRFunction) -> Bool {
        let hasCallDirect = fn.blocks.contains { blk in
            blk.instructions.contains {
                if case .callDirect = $0.op { return true }
                return false
            }
        }
        guard hasCallDirect else { return false }

        var replacedAny = false
        let envOff = JSJITOffsets.shared.environmentCache

        var searchAgain = true
        while searchAgain {
            searchAgain = false
            fn.ensureCFGAndLoops()

            // Collect real instruction users and snapshot users per value ID.
            var realUses: [Int: [(bIdx: Int, iIdx: Int)]] = [:]
            var snapUsers: [Int: [(bIdx: Int, iIdx: Int)]] = [:]
            for bIdx in fn.blocks.indices {
                for (iIdx, inst) in fn.blocks[bIdx].instructions.enumerated() {
                    for opnd in inst.op.operands {
                        realUses[opnd.id, default: []].append((bIdx, iIdx))
                    }
                    if let dID = inst.op.deoptID {
                        snapUsers[dID, default: []].append((bIdx, iIdx))
                    }
                }
            }

            candidateSearch: for allocBIdx in fn.blocks.indices {
                for allocIIdx in fn.blocks[allocBIdx].instructions.indices {
                    let allocInst = fn.blocks[allocBIdx].instructions[allocIIdx]
                    guard let closureVal = allocInst.result,
                        case .callDirect(
                            let factoryCode,
                            _,
                            _,
                            let callArgs,
                            _,
                            _,
                            let preCallDeopt
                        ) = allocInst.op,
                        let factory = analyzePureClosureFactory(factoryCode)
                    else { continue }

                    let valID = closureVal.id
                    let allocBID = fn.blocks[allocBIdx].id
                    let allocDepth = fn.blocks[allocBIdx].loopDepth

                    // `preCallDeopt` itself must not reference `valID`.
                    do {
                        var cur: Int? = preCallDeopt
                        var steps = 0
                        var refsInPre = false
                        while let id = cur, steps <= fn.deoptSnapshots.count {
                            if fn.deoptSnapshots[id].liveRegisters.values.contains(where: { $0.id == valID })
                            {
                                refsInPre = true
                                break
                            }
                            cur = fn.deoptSnapshots[id].callerSnapshotID
                            steps += 1
                        }
                        if refsInPre { continue }
                    }

                    // Every real instruction use of `closureVal` must be a `guardFunction`,
                    // `loadEnvVar`, or `storeEnvVar` targeting `factory.factoryLayout` at distance 0.
                    let uses = realUses[valID] ?? []
                    if uses.isEmpty { continue }
                    var accessSlots: [Int: Int] = [:]  // encoded(bIdx, iIdx) -> slot
                    var mutableSlots = Set<Int>()
                    var guardLocs = Set<Int>()
                    var validUses = true
                    for loc in uses {
                        let inst = fn.blocks[loc.bIdx].instructions[loc.iIdx]
                        let enc = loc.bIdx * 1_000_000 + loc.iIdx
                        switch inst.op {
                        case .guardFunction(let v, let expCode, _)
                        where v.id == valID && expCode === factory.closureCode:
                            guardLocs.insert(enc)
                        case .loadEnvVar(let c, let off, false, _, let owner, _)
                        where owner?.id == valID:
                            let cachePtr = UnsafeRawPointer(c.variables.start) + off
                            let fixedStart = cachePtr.load(
                                fromByteOffset: envOff.fixedStart,
                                as: UnsafeMutableRawPointer?.self
                            )
                            let targetLayout = cachePtr.load(
                                fromByteOffset: envOff.targetLayout,
                                as: UnsafeMutableRawPointer?.self
                            )
                            let dist = cachePtr.load(fromByteOffset: envOff.distance, as: Int32.self)
                            let slot = Int(cachePtr.load(fromByteOffset: envOff.slot, as: Int32.self))
                            guard fixedStart == factory.factoryLayout,
                                targetLayout == factory.factoryLayout,
                                dist == 0, factory.slotInits[slot] != nil
                            else {
                                validUses = false
                                break
                            }
                            accessSlots[enc] = slot
                        case .storeEnvVar(let c, let off, false, _, let v, let owner, _)
                        where owner?.id == valID && v.id != valID:
                            let cachePtr = UnsafeRawPointer(c.variables.start) + off
                            let fixedStart = cachePtr.load(
                                fromByteOffset: envOff.fixedStart,
                                as: UnsafeMutableRawPointer?.self
                            )
                            let targetLayout = cachePtr.load(
                                fromByteOffset: envOff.targetLayout,
                                as: UnsafeMutableRawPointer?.self
                            )
                            let dist = cachePtr.load(fromByteOffset: envOff.distance, as: Int32.self)
                            let slot = Int(cachePtr.load(fromByteOffset: envOff.slot, as: Int32.self))
                            guard fixedStart == factory.factoryLayout,
                                targetLayout == factory.factoryLayout,
                                dist == 0, factory.slotInits[slot] != nil
                            else {
                                validUses = false
                                break
                            }
                            accessSlots[enc] = slot
                            mutableSlots.insert(slot)
                        default:
                            validUses = false
                        }
                        if !validUses { break }
                    }
                    if !validUses { continue }

                    // Collect all snapshot users referencing `valID` (excluding self-uses which will be erased).
                    var ignoredEncoded = guardLocs
                    for enc in accessSlots.keys { ignoredEncoded.insert(enc) }
                    var externalSnapLocs: [(bIdx: Int, iIdx: Int)] = []
                    var seenSnapLocs = Set<Int>()
                    for (dID, locs) in snapUsers {
                        var refsVal = false
                        var cur: Int? = dID
                        var steps = 0
                        while let id = cur, steps <= fn.deoptSnapshots.count {
                            if fn.deoptSnapshots[id].liveRegisters.values.contains(where: { $0.id == valID })
                            {
                                refsVal = true
                                break
                            }
                            cur = fn.deoptSnapshots[id].callerSnapshotID
                            steps += 1
                        }
                        guard refsVal else { continue }
                        for loc in locs {
                            let enc = loc.bIdx * 1_000_000 + loc.iIdx
                            if ignoredEncoded.contains(enc) { continue }
                            if seenSnapLocs.insert(enc).inserted {
                                externalSnapLocs.append(loc)
                            }
                        }
                    }

                    // Build the minimal pure region covering all real uses and snapshot uses of `valID`,
                    // walking backward to `allocBID`. Every block in the region must be dominated by
                    // `allocBID`, have `loopDepth >= allocDepth`, and no region block may loop back to `allocBID`.
                    var regionBlocks = Set<Int>([allocBID])
                    var worklist: [Int] = []
                    var maxIdxInBlock: [Int: Int] = [:]
                    let allLocs = uses + externalSnapLocs
                    var regionValid = true
                    for loc in allLocs {
                        let b = fn.blocks[loc.bIdx]
                        if b.loopDepth < allocDepth || !fn.dominates(allocBID, b.id) {
                            regionValid = false
                            break
                        }
                        if loc.bIdx == allocBIdx && loc.iIdx <= allocIIdx {
                            regionValid = false
                            break
                        }
                        maxIdxInBlock[loc.bIdx] = max(maxIdxInBlock[loc.bIdx] ?? -1, loc.iIdx)
                        if regionBlocks.insert(b.id).inserted {
                            worklist.append(b.id)
                        }
                    }
                    if !regionValid { continue }

                    while let curID = worklist.popLast() {
                        guard let cIdx = fn.blockIndex(for: curID) else {
                            regionValid = false
                            break
                        }
                        if fn.blocks[cIdx].loopDepth < allocDepth || !fn.dominates(allocBID, curID) {
                            regionValid = false
                            break
                        }
                        for pred in fn.blocks[cIdx].predecessors {
                            if pred == allocBID { continue }
                            if regionBlocks.insert(pred).inserted {
                                worklist.append(pred)
                            }
                        }
                    }
                    if !regionValid { continue }

                    // Ensure the region does not loop back into `allocBID` (so `closureVal` never lives
                    // across its own outer loop backedge).
                    for pred in fn.blocks[allocBIdx].predecessors {
                        if regionBlocks.contains(pred) {
                            regionValid = false
                            break
                        }
                    }
                    if !regionValid { continue }

                    // Verify every instruction along every path inside `regionBlocks` has no external side effects.
                    let defs = buildDefOpMap(fn)
                    func isPureInClosureRegion(_ op: IROp, encoded: Int) -> Bool {
                        if guardLocs.contains(encoded) || accessSlots[encoded] != nil { return true }
                        switch op {
                        case .stepCheck:
                            return true
                        case .genericAdd(let a, let b, _), .genericSub(let a, let b, _),
                            .genericMul(let a, let b, _), .genericDiv(let a, let b, _),
                            .genericRem(let a, let b, _), .genericPow(let a, let b, _),
                            .genericBitOp(_, let a, let b, _), .genericCmp(_, let a, let b, _):
                            let sa = knownScalar(of: a, defs: defs)
                            let sb = knownScalar(of: b, defs: defs)
                            // Note: operands may come from `loadEnvVar` of this virtual closure (not yet
                            // specialized), which can still only be numeric/primitive if the op itself is
                            // pure — only allow `generic*` when both operands are known numeric or when
                            // we haven't specialized yet? Wait: `genericAdd` on arbitrary objects could call
                            // `valueOf()`! So ONLY allow `generic*` if it is already specialized OR both
                            // operands are known numeric or come from numeric virtual slots!
                            return sa.isNumeric && sb.isNumeric
                        default:
                            break
                        }
                        switch op.memoryEffect {
                        case .none, .guardCheck, .readHeap:
                            return true
                        default:
                            return false
                        }
                    }

                    // Check region purity; remember we can run `specializeTypesAndPeephole` before this
                    // pass so numeric `genericAdd`s are already specialized to `addI32`/`addF64`!
                    for rBID in regionBlocks {
                        guard let rIdx = fn.blockIndex(for: rBID) else {
                            regionValid = false
                            break
                        }
                        let startK = (rBID == allocBID) ? (allocIIdx + 1) : 0
                        let hasRegionSucc = fn.blocks[rIdx].successors.contains {
                            $0 != allocBID && regionBlocks.contains($0)
                        }
                        let endK =
                            hasRegionSucc
                            ? fn.blocks[rIdx].instructions.count
                            : ((maxIdxInBlock[rIdx] ?? -1) + 1)
                        guard startK <= endK else { continue }
                        for k in startK..<endK {
                            let enc = rIdx * 1_000_000 + k
                            if !isPureInClosureRegion(fn.blocks[rIdx].instructions[k].op, encoded: enc) {
                                regionValid = false
                                break
                            }
                        }
                        if !regionValid { break }
                    }
                    if !regionValid { continue }

                    // All checks passed! Materialize initial slot values at `allocLoc`.
                    var initInsns: [IRInstruction] = []
                    var initValBySlot: [Int: IRValue] = [:]
                    let allocWord = allocInst.bytecodeWord
                    for (slot, expr) in factory.slotInits.sorted(by: { $0.key < $1.key }) {
                        switch expr {
                        case .param(let p):
                            if p < callArgs.count {
                                initValBySlot[slot] = callArgs[p]
                            } else {
                                let u = fn.allocateValue(type: .tagged)
                                initInsns.append(
                                    IRInstruction(result: u, op: .constUndefined, bytecodeWord: allocWord)
                                )
                                initValBySlot[slot] = u
                            }
                        case .int32(let i):
                            let raw = fn.allocateValue(type: .int32)
                            let boxed = fn.allocateValue(type: .tagged)
                            initInsns.append(
                                IRInstruction(result: raw, op: .constInt32(i), bytecodeWord: allocWord)
                            )
                            initInsns.append(
                                IRInstruction(result: boxed, op: .boxInt32(raw), bytecodeWord: allocWord)
                            )
                            initValBySlot[slot] = boxed
                        case .float64(let d):
                            let raw = fn.allocateValue(type: .float64)
                            let boxed = fn.allocateValue(type: .tagged)
                            initInsns.append(
                                IRInstruction(result: raw, op: .constFloat64(d), bytecodeWord: allocWord)
                            )
                            initInsns.append(
                                IRInstruction(result: boxed, op: .boxFloat64(raw), bytecodeWord: allocWord)
                            )
                            initValBySlot[slot] = boxed
                        case .bool(let b):
                            let raw = fn.allocateValue(type: .bool)
                            let boxed = fn.allocateValue(type: .tagged)
                            initInsns.append(
                                IRInstruction(result: raw, op: .constBool(b), bytecodeWord: allocWord)
                            )
                            initInsns.append(
                                IRInstruction(result: boxed, op: .boxBool(raw), bytecodeWord: allocWord)
                            )
                            initValBySlot[slot] = boxed
                        case .nullVal:
                            let v = fn.allocateValue(type: .tagged)
                            initInsns.append(
                                IRInstruction(result: v, op: .constNull, bytecodeWord: allocWord)
                            )
                            initValBySlot[slot] = v
                        case .undefinedVal:
                            let v = fn.allocateValue(type: .tagged)
                            initInsns.append(
                                IRInstruction(result: v, op: .constUndefined, bytecodeWord: allocWord)
                            )
                            initValBySlot[slot] = v
                        case .closure:
                            continue candidateSearch
                        }
                    }

                    // Retarget external snapshot users to `preCallDeopt`.
                    for loc in externalSnapLocs {
                        fn.blocks[loc.bIdx].instructions[loc.iIdx].op.setDeoptID(preCallDeopt)
                    }

                    // Compute RPO order of `regionBlocks` starting from `allocBID`.
                    var rpoRegion: [Int] = []
                    do {
                        var visited = Set<Int>()
                        func dfs(_ bID: Int) {
                            visited.insert(bID)
                            guard let idx = fn.blockIndex(for: bID) else { return }
                            for s in fn.blocks[idx].successors where regionBlocks.contains(s) {
                                if !visited.contains(s) { dfs(s) }
                            }
                            rpoRegion.append(bID)
                        }
                        dfs(allocBID)
                        rpoRegion.reverse()
                    }

                    // Identify loop headers inside `regionBlocks` (blocks with a region predecessor
                    // dominated by themselves) and pre-create placeholder phis for mutable slots.
                    let sortedMutableSlots = mutableSlots.sorted()
                    var headerPhis: [Int: [Int: IRValue]] = [:]  // bID -> (slot -> phiVal)
                    for bID in rpoRegion where bID != allocBID {
                        guard let idx = fn.blockIndex(for: bID) else { continue }
                        let hasBackedge = fn.blocks[idx].predecessors.contains {
                            regionBlocks.contains($0) && fn.dominates(bID, $0)
                        }
                        if hasBackedge && !sortedMutableSlots.isEmpty {
                            var map: [Int: IRValue] = [:]
                            for slot in sortedMutableSlots {
                                let phiVal = fn.allocateValue(type: .tagged)
                                map[slot] = phiVal
                            }
                            headerPhis[bID] = map
                        }
                    }

                    // Walk `rpoRegion` to replace `loadEnvVar`/`storeEnvVar`/`guardFunction` on `closureVal`
                    // with direct SSA values and track block exit values per mutable slot.
                    var exitSlotVals: [Int: [Int: IRValue]] = [:]
                    var replacements: [Int: IRValue] = [:]
                    var mergePhisToInsert: [Int: [(IRValue, [(fromBlock: Int, value: IRValue)])]] = [:]

                    for bID in rpoRegion {
                        guard let bIdx = fn.blockIndex(for: bID) else { continue }
                        var curVals: [Int: IRValue]
                        if bID == allocBID {
                            curVals = initValBySlot
                        } else if let hPhis = headerPhis[bID] {
                            curVals = initValBySlot
                            for (slot, phiVal) in hPhis { curVals[slot] = phiVal }
                        } else {
                            let regPreds = fn.blocks[bIdx].predecessors.filter { regionBlocks.contains($0) }
                            curVals = initValBySlot
                            if regPreds.count == 1, let pVals = exitSlotVals[regPreds[0]] {
                                curVals = pVals
                            } else if regPreds.count > 1 {
                                for slot in sortedMutableSlots {
                                    var incoming: [(fromBlock: Int, value: IRValue)] = []
                                    for p in regPreds {
                                        let v = exitSlotVals[p]?[slot] ?? initValBySlot[slot]!
                                        incoming.append((fromBlock: p, value: v))
                                    }
                                    if let first = incoming.first,
                                        incoming.allSatisfy({ $0.value.id == first.value.id })
                                    {
                                        curVals[slot] = first.value
                                    } else {
                                        let phiVal = fn.allocateValue(type: .tagged)
                                        curVals[slot] = phiVal
                                        mergePhisToInsert[bID, default: []].append((phiVal, incoming))
                                    }
                                }
                            }
                        }

                        var newInsns: [IRInstruction] = []
                        newInsns.reserveCapacity(fn.blocks[bIdx].instructions.count + initInsns.count)
                        for (iIdx, inst) in fn.blocks[bIdx].instructions.enumerated() {
                            if bIdx == allocBIdx && iIdx == allocIIdx {
                                newInsns.append(contentsOf: initInsns)
                                continue
                            }
                            let enc = bIdx * 1_000_000 + iIdx
                            if guardLocs.contains(enc) {
                                continue
                            }
                            if let slot = accessSlots[enc] {
                                switch inst.op {
                                case .loadEnvVar:
                                    if let res = inst.result {
                                        var v = curVals[slot]!
                                        while let next = replacements[v.id] { v = next }
                                        replacements[res.id] = v
                                    }
                                    continue
                                case .storeEnvVar(_, _, _, _, let v, _, _):
                                    var mapped = v
                                    while let next = replacements[mapped.id] { mapped = next }
                                    curVals[slot] = mapped
                                    continue
                                default:
                                    break
                                }
                            }
                            newInsns.append(inst)
                        }
                        fn.blocks[bIdx].instructions = newInsns
                        exitSlotVals[bID] = curVals
                    }

                    // Insert loop-header phis (now that backedge exit values are known) and merge phis.
                    for (bID, hPhis) in headerPhis {
                        guard let bIdx = fn.blockIndex(for: bID) else { continue }
                        let preds = fn.blocks[bIdx].predecessors
                        var inserted: [IRInstruction] = []
                        for slot in sortedMutableSlots {
                            let phiVal = hPhis[slot]!
                            let incoming: [IRPhiIncoming] = preds.map { p in
                                var v = exitSlotVals[p]?[slot] ?? initValBySlot[slot]!
                                while let next = replacements[v.id] { v = next }
                                return IRPhiIncoming(fromBlock: p, value: v)
                            }
                            inserted.append(
                                IRInstruction(result: phiVal, op: .phi(incoming), bytecodeWord: allocWord)
                            )
                        }
                        fn.blocks[bIdx].instructions.insert(contentsOf: inserted, at: 0)
                    }
                    for (bID, mPhis) in mergePhisToInsert {
                        guard let bIdx = fn.blockIndex(for: bID) else { continue }
                        let inserted = mPhis.map { (phiVal, incoming) in
                            let resolved = incoming.map { (p, v) -> IRPhiIncoming in
                                var cur = v
                                while let next = replacements[cur.id] { cur = next }
                                return IRPhiIncoming(fromBlock: p, value: cur)
                            }
                            return IRInstruction(result: phiVal, op: .phi(resolved), bytecodeWord: allocWord)
                        }
                        fn.blocks[bIdx].instructions.insert(contentsOf: inserted, at: 0)
                    }

                    // Apply all value replacements across instructions and snapshots.
                    if !replacements.isEmpty {
                        for (oldID, newVal) in replacements {
                            var resolved = newVal
                            while let next = replacements[resolved.id] { resolved = next }
                            fn.replaceAllUses(of: oldID, with: resolved)
                        }
                    }

                    Tier2IRBuilder.eliminateTrivialPhis(&fn)
                    replacedAny = true
                    searchAgain = true
                    break candidateSearch
                }
            }
        }
        return replacedAny
    }

    // MARK: - Pass 5: Scalar Replacement of 2-Element Destructuring Arrays & DCE

    /// Checks whether all external snapshot users of `valID` (outside `ignoredLocs`) can safely
    /// have their `deoptID` retargeted to `preAllocDeopt` (meaning zero external side effects occur
    /// on any path from `allocLoc` to those users, all lie at the same loop depth dominated by
    /// `allocLoc`, and none are `stepCheck`). Returns `nil` if any user cannot be retargeted.
    private static func findRetargetableSnapshotUsers(
        in fn: IRFunction,
        valID: Int,
        allocBIdx: Int,
        allocIIdx: Int,
        preAllocDeopt: Int,
        ignoredEncoded: Set<Int>,
        snapUsers: [Int: [(bIdx: Int, iIdx: Int)]],
        repMap: [Int: IRValue] = [:],
        defs: [Int: IROp] = [:]
    ) -> [(bIdx: Int, iIdx: Int)]? {
        // First ensure `preAllocDeopt` itself does NOT reference `valID`.
        do {
            var cur: Int? = preAllocDeopt
            var steps = 0
            while let id = cur, steps <= fn.deoptSnapshots.count {
                if fn.deoptSnapshots[id].liveRegisters.values.contains(where: { $0.id == valID }) {
                    return nil
                }
                cur = fn.deoptSnapshots[id].callerSnapshotID
                steps += 1
            }
        }

        var externalLocs: [(bIdx: Int, iIdx: Int)] = []
        var seenEncoded = Set<Int>()
        for (dID, locs) in snapUsers {
            var refsVal = false
            var cur: Int? = dID
            var steps = 0
            while let id = cur, steps <= fn.deoptSnapshots.count {
                if fn.deoptSnapshots[id].liveRegisters.values.contains(where: { $0.id == valID }) {
                    refsVal = true
                    break
                }
                cur = fn.deoptSnapshots[id].callerSnapshotID
                steps += 1
            }
            guard refsVal else { continue }
            for loc in locs {
                let enc = loc.bIdx * 1_000_000 + loc.iIdx
                if ignoredEncoded.contains(enc) { continue }
                if seenEncoded.insert(enc).inserted {
                    externalLocs.append(loc)
                }
            }
        }
        if externalLocs.isEmpty { return [] }

        let allocBID = fn.blocks[allocBIdx].id
        let allocDepth = fn.blocks[allocBIdx].loopDepth

        func isKnownNum(_ v: IRValue) -> Bool {
            let mapped = repMap[v.id] ?? v
            return knownScalar(of: mapped, defs: defs).isNumeric
        }

        func isPureOrSelfMutation(_ op: IROp) -> Bool {
            if case .stepCheck = op { return false }
            switch op {
            case .addOwnSlot(let o, _, _, _, _, _, _, _, _, _, _, _, _, _) where o.id == valID:
                return true
            case .storeOwnSlot(let o, _, _, _) where o.id == valID:
                return true
            case .genericAdd(let a, let b, _), .genericSub(let a, let b, _),
                .genericMul(let a, let b, _), .genericDiv(let a, let b, _),
                .genericRem(let a, let b, _), .genericPow(let a, let b, _),
                .genericBitOp(_, let a, let b, _), .genericCmp(_, let a, let b, _):
                return isKnownNum(a) && isKnownNum(b)
            case .genericNeg(let a, _), .genericBitNot(let a, _), .toNumber(let a, _):
                return isKnownNum(a)
            default:
                break
            }
            switch op.memoryEffect {
            case .none, .guardCheck, .readHeap:
                return true
            default:
                return false
            }
        }

        // Every external user must be dominated by `allocBID`, at the same loop depth, and pure/read/guard.
        for loc in externalLocs {
            let blk = fn.blocks[loc.bIdx]
            guard blk.loopDepth == allocDepth, fn.dominates(allocBID, blk.id) else { return nil }
            if loc.bIdx == allocBIdx && loc.iIdx <= allocIIdx { return nil }
            guard isPureOrSelfMutation(blk.instructions[loc.iIdx].op) else { return nil }
        }

        // Collect all blocks reachable backward from `externalLocs` stopping at `allocBID`.
        var regionBlocks = Set<Int>([allocBID])
        var worklist: [Int] = []
        var maxIdxInBlock: [Int: Int] = [:]
        for loc in externalLocs {
            let uBID = fn.blocks[loc.bIdx].id
            maxIdxInBlock[loc.bIdx] = max(maxIdxInBlock[loc.bIdx] ?? -1, loc.iIdx)
            if regionBlocks.insert(uBID).inserted {
                worklist.append(uBID)
            }
        }
        while let curID = worklist.popLast() {
            guard let cIdx = fn.blockIndex(for: curID) else { return nil }
            guard fn.blocks[cIdx].loopDepth == allocDepth, fn.dominates(allocBID, curID) else {
                return nil
            }
            for pred in fn.blocks[cIdx].predecessors {
                if pred == allocBID { continue }
                if regionBlocks.insert(pred).inserted {
                    worklist.append(pred)
                }
            }
        }

        // Verify every instruction along every path in `regionBlocks` from `allocLoc` to `externalLocs`
        // has no external side effects.
        for rBID in regionBlocks {
            guard let rIdx = fn.blockIndex(for: rBID) else { return nil }
            let startK = (rBID == allocBID) ? (allocIIdx + 1) : 0
            let hasRegionSucc = fn.blocks[rIdx].successors.contains {
                $0 != allocBID && regionBlocks.contains($0)
            }
            let endK =
                hasRegionSucc
                ? fn.blocks[rIdx].instructions.count
                : ((maxIdxInBlock[rIdx] ?? -1) + 1)
            guard startK <= endK else { continue }
            for k in startK..<endK {
                guard isPureOrSelfMutation(fn.blocks[rIdx].instructions[k].op) else { return nil }
            }
        }
        return externalLocs
    }

    /// Scalar-replaces non-escaping `allocObject` literals (`{}` or `newObjectFromPlan`) and
    /// `allocConstructed` instances whose uses are shape/proto guards, slot reads/writes,
    /// and `instanceof` checks, without escaping into un-retargetable deopt snapshots.
    @discardableResult
    static func scalarReplaceAllocObject(
        _ fn: inout IRFunction,
        feedback: (any Tier2IRFeedback)?
    ) -> Bool {
        let hasCandidateAlloc = fn.blocks.contains { blk in
            blk.instructions.contains {
                switch $0.op {
                case .allocObject, .allocConstructed, .allocArray:
                    return true
                default:
                    return false
                }
            }
        }
        guard hasCandidateAlloc else { return false }

        var replacedAny = false
        let rootEmptyShapeID = feedback?.ordinaryObjectRootShapeID()

        // Consecutive pure allocations (`allocObject` / `allocArray` / `allocConstructed`) in the
        // same block with no intervening side effects can safely share the earliest allocation's
        // `deoptID` so adjacent literals do not pin each other in pre-allocation snapshots.
        for bIdx in fn.blocks.indices {
            var earliestPureAllocDeopt: Int? = nil
            for iIdx in fn.blocks[bIdx].instructions.indices {
                let op = fn.blocks[bIdx].instructions[iIdx].op
                switch op {
                case .allocObject(_, _, _, let dID), .allocArray(_, let dID),
                    .allocConstructed(_, _, _, let dID):
                    if let firstID = earliestPureAllocDeopt {
                        fn.blocks[bIdx].instructions[iIdx].op.setDeoptID(firstID)
                    } else {
                        earliestPureAllocDeopt = dID
                    }
                default:
                    if op.hasSideEffects {
                        earliestPureAllocDeopt = nil
                    }
                }
            }
        }

        let rpoRank = Dictionary(uniqueKeysWithValues: fn.rpoOrder.enumerated().map { ($1, $0) })

        while true {
            var didReplace = false
            var instUses: [Int: [(bIdx: Int, iIdx: Int)]] = [:]
            var snapUsers: [Int: [(bIdx: Int, iIdx: Int)]] = [:]
            for bIdx in fn.blocks.indices {
                for (iIdx, inst) in fn.blocks[bIdx].instructions.enumerated() {
                    let loc = (bIdx: bIdx, iIdx: iIdx)
                    for opnd in inst.op.operands {
                        instUses[opnd.id, default: []].append(loc)
                    }
                    if let dID = inst.op.deoptID {
                        snapUsers[dID, default: []].append(loc)
                    }
                }
            }

            search: for bIdx in fn.blocks.indices {
                for iIdx in fn.blocks[bIdx].instructions.indices {
                    let inst = fn.blocks[bIdx].instructions[iIdx]
                    guard let objVal = inst.result else { continue }

                    let initialShapeID: UInt32?
                    var virtualSlots: [Int: IRValue] = [:]
                    let protoVal: IRValue?
                    let preAllocDeopt: Int
                    switch inst.op {
                    case .allocObject(let code, let planIndex, let values, let dID):
                        if let planIndex {
                            let plan = code.plans[Int32(planIndex)].pointee
                            guard plan.methods.isEmpty else { continue }
                            initialShapeID = plan.shape.cachedShapeID
                            for (idx, v) in values.enumerated() { virtualSlots[idx] = v }
                        } else {
                            initialShapeID = rootEmptyShapeID
                        }
                        protoVal = nil
                        preAllocDeopt = dID
                    case .allocConstructed(_, let proto, let initShape, let dID):
                        initialShapeID = initShape
                        protoVal = proto
                        preAllocDeopt = dID
                    default:
                        continue
                    }

                    // Order all instruction uses by (RPO block rank, instruction index) so linear
                    // mutations (`addOwnSlot` / `storeOwnSlot`) execute in deterministic dominance order.
                    let rawUses = instUses[objVal.id] ?? []
                    let uses = rawUses.sorted { a, b in
                        let ra = rpoRank[fn.blocks[a.bIdx].id] ?? Int.max
                        let rb = rpoRank[fn.blocks[b.bIdx].id] ?? Int.max
                        if ra != rb { return ra < rb }
                        return a.iIdx < b.iIdx
                    }

                    let allocBID = fn.blocks[bIdx].id
                    let allocDepth = fn.blocks[bIdx].loopDepth
                    var virtualShapeID = initialShapeID
                    var lastMutBlockID: Int? = nil
                    var valid = true
                    var removeLocs: [(bIdx: Int, iIdx: Int)] = [(bIdx, iIdx)]
                    var rewriteLocs: [(bIdx: Int, iIdx: Int, newOp: IROp)] = []
                    var repMap: [Int: IRValue] = [:]
                    var absentResultIDs: [Int] = []
                    var protoShapesNeeded: Set<UInt32> = []
                    var protoChainGuardsNeeded: [IRReadCacheEntry] = []
                    var boolFalseResultIDs: [Int] = []
                    var boolTrueResultIDs: [Int] = []

                    func shiftEntryToProto(_ entry: IRReadCacheEntry) -> IRReadCacheEntry {
                        IRReadCacheEntry(
                            receiverShapeID: entry.hop0,
                            slot: entry.slot,
                            depth: entry.depth - 1,
                            hop0: entry.hop1,
                            hop1: entry.hop2,
                            hop2: entry.hop3,
                            hop3: entry.hop4,
                            hop4: 0,
                            kind: entry.kind
                        )
                    }

                    for u in uses {
                        let uBID = fn.blocks[u.bIdx].id
                        let uInst = fn.blocks[u.bIdx].instructions[u.iIdx]

                        // If a mutation previously occurred in block M, every subsequent use MUST
                        // be dominated by M (prevents conditional/loop-carried mutation aliasing).
                        if let mBID = lastMutBlockID, !fn.dominates(mBID, uBID) {
                            valid = false
                            break
                        }

                        switch uInst.op {
                        case .guardObject(let o, _) where o.id == objVal.id:
                            removeLocs.append(u)
                        case .isNullish(let o) where o.id == objVal.id,
                            .isUndefined(let o) where o.id == objVal.id:
                            if let r = uInst.result { boolFalseResultIDs.append(r.id) }
                            removeLocs.append(u)
                        case .addOwnSlot(
                            let o,
                            let val,
                            let beforeShape,
                            let afterShape,
                            let slot,
                            let protoDepth,
                            let h0,
                            let h1,
                            let h2,
                            let h3,
                            let h4,
                            let endsChain,
                            _,
                            _
                        ) where o.id == objVal.id && val.id != objVal.id:
                            guard fn.blocks[u.bIdx].loopDepth == allocDepth,
                                fn.dominates(allocBID, uBID),
                                let curShape = virtualShapeID, curShape == beforeShape
                            else {
                                valid = false
                                break
                            }
                            if protoDepth == 0 {
                                if endsChain {
                                    valid = false
                                    break
                                }
                            } else if protoVal != nil {
                                let entry = IRReadCacheEntry(
                                    receiverShapeID: h0,
                                    slot: 0,
                                    depth: protoDepth - 1,
                                    hop0: h1,
                                    hop1: h2,
                                    hop2: h3,
                                    hop3: h4,
                                    hop4: 0,
                                    kind: endsChain ? .absent : .data
                                )
                                if !protoChainGuardsNeeded.contains(entry) {
                                    protoChainGuardsNeeded.append(entry)
                                }
                            } else if protoDepth == 1 && endsChain {
                                protoShapesNeeded.insert(h0)
                            } else {
                                valid = false
                                break
                            }
                            virtualShapeID = afterShape
                            virtualSlots[slot] = val
                            lastMutBlockID = uBID
                            removeLocs.append(u)
                        case .storeOwnSlot(let o, let slot, let val, let newShapeID)
                        where o.id == objVal.id && val.id != objVal.id && newShapeID == nil:
                            guard fn.blocks[u.bIdx].loopDepth == allocDepth,
                                fn.dominates(allocBID, uBID)
                            else {
                                valid = false
                                break
                            }
                            virtualSlots[slot] = val
                            lastMutBlockID = uBID
                            removeLocs.append(u)
                        case .guardShape(let o, let sID, _) where o.id == objVal.id:
                            guard let ks = virtualShapeID, ks == sID else {
                                valid = false
                                break
                            }
                            removeLocs.append(u)
                        case .checkShape(let o, let sID, let pSID) where o.id == objVal.id && pSID == nil:
                            guard let ks = virtualShapeID, let r = uInst.result else {
                                valid = false
                                break
                            }
                            if ks == sID {
                                boolTrueResultIDs.append(r.id)
                            } else {
                                boolFalseResultIDs.append(r.id)
                            }
                            removeLocs.append(u)
                        case .guardProtoChain(let o, let entry, _) where o.id == objVal.id:
                            guard let ks = virtualShapeID, ks == entry.receiverShapeID else {
                                valid = false
                                break
                            }
                            if entry.depth == 0 {
                                guard entry.kind != .absent else {
                                    valid = false
                                    break
                                }
                            } else if protoVal != nil {
                                let shifted = shiftEntryToProto(entry)
                                if !protoChainGuardsNeeded.contains(shifted) {
                                    protoChainGuardsNeeded.append(shifted)
                                }
                            } else if entry.kind == .absent && entry.depth == 1 {
                                protoShapesNeeded.insert(entry.hop0)
                            } else {
                                valid = false
                                break
                            }
                            removeLocs.append(u)
                        case .loadOwnSlot(let o, let slot) where o.id == objVal.id:
                            guard virtualShapeID != nil, let val = virtualSlots[slot],
                                let r = uInst.result
                            else {
                                valid = false
                                break
                            }
                            repMap[r.id] = val
                            removeLocs.append(u)
                        case .loadProtoSlot(let o, let depth, let slot) where o.id == objVal.id:
                            guard let proto = protoVal, depth >= 1 else {
                                valid = false
                                break
                            }
                            let shiftedOp: IROp =
                                depth == 1
                                ? .loadOwnSlot(object: proto, slot: slot)
                                : .loadProtoSlot(object: proto, depth: depth - 1, slot: slot)
                            rewriteLocs.append((u.bIdx, u.iIdx, shiftedOp))
                        case .loadPolySlot(let o, let entries, _) where o.id == objVal.id:
                            guard let ks = virtualShapeID, let r = uInst.result,
                                let match = entries.first(where: { $0.receiverShapeID == ks })
                            else {
                                valid = false
                                break
                            }
                            switch match.kind {
                            case .data:
                                if match.depth == 0 {
                                    guard let val = virtualSlots[match.slot] else {
                                        valid = false
                                        break
                                    }
                                    repMap[r.id] = val
                                    removeLocs.append(u)
                                } else if let proto = protoVal {
                                    let shifted = shiftEntryToProto(match)
                                    if !protoChainGuardsNeeded.contains(shifted) {
                                        protoChainGuardsNeeded.append(shifted)
                                    }
                                    let loadOp: IROp =
                                        match.depth == 1
                                        ? .loadOwnSlot(object: proto, slot: match.slot)
                                        : .loadProtoSlot(
                                            object: proto,
                                            depth: match.depth - 1,
                                            slot: match.slot
                                        )
                                    rewriteLocs.append((u.bIdx, u.iIdx, loadOp))
                                } else {
                                    valid = false
                                }
                            case .absent:
                                if protoVal != nil && match.depth >= 1 {
                                    let shifted = shiftEntryToProto(match)
                                    if !protoChainGuardsNeeded.contains(shifted) {
                                        protoChainGuardsNeeded.append(shifted)
                                    }
                                    absentResultIDs.append(r.id)
                                    removeLocs.append(u)
                                } else if match.depth == 1 {
                                    protoShapesNeeded.insert(match.hop0)
                                    absentResultIDs.append(r.id)
                                    removeLocs.append(u)
                                } else {
                                    valid = false
                                }
                            case .getter:
                                valid = false
                            }
                        case .instanceOf(let l, let r, let dID)
                        where l.id == objVal.id && r.id != objVal.id:
                            guard let proto = protoVal else {
                                valid = false
                                break
                            }
                            rewriteLocs.append(
                                (u.bIdx, u.iIdx, .protoInstanceOf(proto: proto, rhs: r, deoptID: dID))
                            )
                        default:
                            valid = false
                        }
                        if !valid { break }
                    }

                    guard valid else { continue }
                    let ignoredEncoded = Set(removeLocs.map { $0.bIdx * 1_000_000 + $0.iIdx })
                    let defsForPure = buildDefOpMap(fn)
                    guard
                        let retargetLocs = findRetargetableSnapshotUsers(
                            in: fn,
                            valID: objVal.id,
                            allocBIdx: bIdx,
                            allocIIdx: iIdx,
                            preAllocDeopt: preAllocDeopt,
                            ignoredEncoded: ignoredEncoded,
                            snapUsers: snapUsers,
                            repMap: repMap,
                            defs: defsForPure
                        )
                    else { continue }

                    // Perform scalar replacement!
                    for rw in rewriteLocs {
                        fn.blocks[rw.bIdx].instructions[rw.iIdx].op = rw.newOp
                    }
                    for rt in retargetLocs {
                        fn.blocks[rt.bIdx].instructions[rt.iIdx].op.setDeoptID(preAllocDeopt)
                    }

                    var insertOps: [IRInstruction] = []
                    for hopShape in protoShapesNeeded.sorted() {
                        insertOps.append(
                            IRInstruction(
                                op: .guardObjectProtoShape(shapeID: hopShape, deoptID: preAllocDeopt),
                                bytecodeWord: inst.bytecodeWord
                            )
                        )
                    }
                    if let proto = protoVal {
                        for entry in protoChainGuardsNeeded {
                            insertOps.append(
                                IRInstruction(
                                    op: .guardProtoChain(proto, entry: entry, deoptID: preAllocDeopt),
                                    bytecodeWord: inst.bytecodeWord
                                )
                            )
                        }
                    }
                    if !absentResultIDs.isEmpty {
                        let u = fn.allocateValue(type: .tagged)
                        insertOps.append(
                            IRInstruction(result: u, op: .constUndefined, bytecodeWord: inst.bytecodeWord)
                        )
                        for rID in absentResultIDs { repMap[rID] = u }
                    }
                    if !boolFalseResultIDs.isEmpty {
                        let f = fn.allocateValue(type: .bool)
                        insertOps.append(
                            IRInstruction(result: f, op: .constBool(false), bytecodeWord: inst.bytecodeWord)
                        )
                        for rID in boolFalseResultIDs { repMap[rID] = f }
                    }
                    if !boolTrueResultIDs.isEmpty {
                        let t = fn.allocateValue(type: .bool)
                        insertOps.append(
                            IRInstruction(result: t, op: .constBool(true), bytecodeWord: inst.bytecodeWord)
                        )
                        for rID in boolTrueResultIDs { repMap[rID] = t }
                    }

                    if !repMap.isEmpty {
                        fn.replaceAllUses(mapping: repMap)
                    }

                    var byBlock: [Int: [Int]] = [:]
                    for loc in removeLocs {
                        byBlock[loc.bIdx, default: []].append(loc.iIdx)
                    }
                    for (blkIdx, indices) in byBlock {
                        for idx in indices.sorted(by: >) {
                            if blkIdx == bIdx && idx == iIdx {
                                fn.blocks[blkIdx].instructions.replaceSubrange(idx...idx, with: insertOps)
                            } else {
                                fn.blocks[blkIdx].instructions.remove(at: idx)
                            }
                        }
                    }

                    didReplace = true
                    replacedAny = true
                    break search
                }
            }

            if !didReplace { break }
        }
        return replacedAny
    }

    /// or constant-index `[0]/[1]` element reads.
    @discardableResult
    static func scalarReplaceAllocArray2(_ fn: inout IRFunction) -> Bool {
        let hasAllocArray = fn.blocks.contains { blk in
            blk.instructions.contains {
                if case .allocArray = $0.op { return true }
                return false
            }
        }
        guard hasAllocArray else { return false }

        var replacedAny = false

        // Repeat until no more candidates
        while true {
            var didReplace = false

            // Build use map across instructions and live deopt snapshots
            struct InstLoc: Equatable {
                let bIdx: Int
                let iIdx: Int
            }
            var instUses: [Int: [InstLoc]] = [:]
            var snapUsers: [Int: [InstLoc]] = [:]
            var defOp: [Int: IROp] = [:]
            for bIdx in fn.blocks.indices {
                for (iIdx, inst) in fn.blocks[bIdx].instructions.enumerated() {
                    let loc = InstLoc(bIdx: bIdx, iIdx: iIdx)
                    if let res = inst.result { defOp[res.id] = inst.op }
                    for opnd in inst.op.operands {
                        instUses[opnd.id, default: []].append(loc)
                    }
                    if let dID = inst.op.deoptID {
                        snapUsers[dID, default: []].append(loc)
                    }
                }
            }

            func isValueUsedInExternalSnapshot(_ valID: Int, ignoring ignoredLocs: Set<Int>) -> Bool {
                for (dID, locs) in snapUsers {
                    // Check if any user of this snapshot is outside the ignored chain
                    let hasExternalUser = locs.contains {
                        !ignoredLocs.contains($0.bIdx * 1_000_000 + $0.iIdx)
                    }
                    guard hasExternalUser else { continue }
                    var cur: Int? = dID
                    var steps = 0
                    while let id = cur, steps <= fn.deoptSnapshots.count {
                        let snap = fn.deoptSnapshots[id]
                        if snap.liveRegisters.values.contains(where: { $0.id == valID }) {
                            return true
                        }
                        cur = snap.callerSnapshotID
                        steps += 1
                    }
                }
                return false
            }

            // Scan for `allocArray(elems, deoptID)`
            search: for bIdx in fn.blocks.indices {
                for iIdx in fn.blocks[bIdx].instructions.indices {
                    let inst = fn.blocks[bIdx].instructions[iIdx]
                    guard case .allocArray(let elems, let preAllocDeopt) = inst.op,
                        let arrVal = inst.result
                    else { continue }

                    let uses = instUses[arrVal.id] ?? []

                    // Pattern 1: `[a, b, ...] = [...]` destructuring via `iterInit` + `iterNextValue`
                    // + optional non-escaping `iterRest` + `iterClose` (same-block OR dominated blocks).
                    if uses.count == 1 {
                        let initLoc = uses[0]
                        let initInst = fn.blocks[initLoc.bIdx].instructions[initLoc.iIdx]
                        if case .iterInit(let src, _) = initInst.op, src.id == arrVal.id,
                            let iterVal = initInst.result
                        {
                            let iterUses = instUses[iterVal.id] ?? []
                            var validChain = !iterUses.isEmpty
                            var sameBlockChain = (initLoc.bIdx == bIdx)
                            var maxIdx = initLoc.iIdx
                            var chainLocs: [(bIdx: Int, iIdx: Int)] = [
                                (bIdx, iIdx), (initLoc.bIdx, initLoc.iIdx),
                            ]
                            var chainIndices: Set<Int> = sameBlockChain ? [iIdx, initLoc.iIdx] : [iIdx]
                            var nextValueReplacements: [(resID: Int, hint: Int)] = []
                            var restValIDs: [Int] = []
                            var restLenReplacements: [(resID: Int, count: Int32)] = []
                            var restElemReplacements: [(resID: Int, elem: IRValue)] = []

                            for u in iterUses {
                                if u.bIdx != bIdx { sameBlockChain = false }
                                let uInst = fn.blocks[u.bIdx].instructions[u.iIdx]
                                switch uInst.op {
                                case .iterNextValue(let it, let hint, _) where it.id == iterVal.id:
                                    if let r = uInst.result {
                                        nextValueReplacements.append((r.id, hint))
                                    }
                                    chainLocs.append((u.bIdx, u.iIdx))
                                    if u.bIdx == bIdx {
                                        chainIndices.insert(u.iIdx)
                                        maxIdx = max(maxIdx, u.iIdx)
                                    }
                                case .iterRest(let it, let startIdx, _) where it.id == iterVal.id:
                                    guard u.bIdx == bIdx, let restVal = uInst.result else {
                                        validChain = false
                                        break
                                    }
                                    chainLocs.append((u.bIdx, u.iIdx))
                                    chainIndices.insert(u.iIdx)
                                    maxIdx = max(maxIdx, u.iIdx)
                                    restValIDs.append(restVal.id)
                                    let restElems: [IRValue] =
                                        startIdx < elems.count ? Array(elems[startIdx...]) : []
                                    let restUses = instUses[restVal.id] ?? []
                                    for ru in restUses {
                                        guard ru.bIdx == bIdx else {
                                            validChain = false
                                            break
                                        }
                                        let rInst = fn.blocks[bIdx].instructions[ru.iIdx]
                                        switch rInst.op {
                                        case .guardDenseArray(let a, _) where a.id == restVal.id:
                                            chainLocs.append((ru.bIdx, ru.iIdx))
                                            chainIndices.insert(ru.iIdx)
                                            maxIdx = max(maxIdx, ru.iIdx)
                                        case .loadArrayLength(let a) where a.id == restVal.id:
                                            if let lr = rInst.result {
                                                restLenReplacements.append(
                                                    (lr.id, Int32(restElems.count))
                                                )
                                            }
                                            chainLocs.append((ru.bIdx, ru.iIdx))
                                            chainIndices.insert(ru.iIdx)
                                            maxIdx = max(maxIdx, ru.iIdx)
                                        case .loadArrayStorage(let a) where a.id == restVal.id:
                                            guard let storVal = rInst.result else {
                                                validChain = false
                                                break
                                            }
                                            chainLocs.append((ru.bIdx, ru.iIdx))
                                            chainIndices.insert(ru.iIdx)
                                            maxIdx = max(maxIdx, ru.iIdx)
                                            for su in (instUses[storVal.id] ?? []) {
                                                guard su.bIdx == bIdx else {
                                                    validChain = false
                                                    break
                                                }
                                                let sInst = fn.blocks[bIdx].instructions[su.iIdx]
                                                if case .loadDenseElem(let st, let idxVal, _) = sInst.op,
                                                    st.id == storVal.id,
                                                    case .constInt32(let c) = defOp[idxVal.id],
                                                    c >= 0 && Int(c) < restElems.count,
                                                    let er = sInst.result
                                                {
                                                    restElemReplacements.append(
                                                        (er.id, restElems[Int(c)])
                                                    )
                                                    chainLocs.append((su.bIdx, su.iIdx))
                                                    chainIndices.insert(su.iIdx)
                                                    maxIdx = max(maxIdx, su.iIdx)
                                                } else {
                                                    validChain = false
                                                    break
                                                }
                                            }
                                        default:
                                            validChain = false
                                        }
                                        if !validChain { break }
                                    }
                                case .iterClose(let it, _) where it.id == iterVal.id:
                                    chainLocs.append((u.bIdx, u.iIdx))
                                    if u.bIdx == bIdx {
                                        chainIndices.insert(u.iIdx)
                                        maxIdx = max(maxIdx, u.iIdx)
                                    }
                                default:
                                    validChain = false
                                }
                                if !validChain { break }
                            }

                            // Verify no intervening clobbering instructions between `allocArray` and its
                            // iterator chain (absorbing proven redundant guards in the same-block case).
                            if validChain && !sameBlockChain {
                                let allocBID = fn.blocks[bIdx].id
                                let chainSet = Set(chainLocs.map { $0.bIdx * 1_000_000 + $0.iIdx })
                                var regionBlocks = Set<Int>([allocBID])
                                var worklist: [Int] = []
                                for loc in chainLocs {
                                    let uBID = fn.blocks[loc.bIdx].id
                                    if regionBlocks.insert(uBID).inserted {
                                        worklist.append(uBID)
                                    }
                                }
                                while let curID = worklist.popLast() {
                                    guard let cIdx = fn.blockIndex(for: curID) else { continue }
                                    for pred in fn.blocks[cIdx].predecessors {
                                        if pred == allocBID { continue }
                                        if regionBlocks.insert(pred).inserted {
                                            worklist.append(pred)
                                        }
                                    }
                                }
                                for rBID in regionBlocks {
                                    guard let rIdx = fn.blockIndex(for: rBID) else { continue }
                                    let startK = (rBID == allocBID) ? (iIdx + 1) : 0
                                    let endK: Int
                                    if let maxInBlk = chainLocs.filter({ $0.bIdx == rIdx }).map(\.iIdx).max(),
                                        fn.blocks[rIdx].successors.allSatisfy({ !regionBlocks.contains($0) })
                                    {
                                        endK = maxInBlk
                                    } else {
                                        endK = fn.blocks[rIdx].instructions.count
                                    }
                                    for k in startK..<endK {
                                        if chainSet.contains(rIdx * 1_000_000 + k) { continue }
                                        if fn.blocks[rIdx].instructions[k].op.memoryEffect == .clobberAll {
                                            validChain = false
                                            break
                                        }
                                    }
                                    if !validChain { break }
                                }
                            } else if validChain && sameBlockChain {
                                var preDenseArrays = Set<Int>()
                                var preObjects = Set<Int>()
                                var preBounds = Set<BoundsKey>()
                                var preLenByArr: [Int: Int] = [:]
                                var curLenByVal: [Int: Int] = [:]  // lenValID -> arrID

                                // Walk dominating blocks from entry down to `bIdx` (then `0..<iIdx` in `bIdx`).
                                var domChain: [Int] = []
                                var curDom = fn.blocks[bIdx].immediateDominator
                                var domSteps = 0
                                while let d = curDom, d != fn.blocks[bIdx].id, domSteps <= fn.blocks.count {
                                    domChain.append(d)
                                    if let dIdx = fn.blockIndex(for: d) {
                                        let next = fn.blocks[dIdx].immediateDominator
                                        curDom = (next == d) ? nil : next
                                    } else {
                                        break
                                    }
                                    domSteps += 1
                                }
                                domChain.reverse()

                                func normIdx(_ id: Int) -> Int {
                                    if case .constInt32(let c) = defOp[id], c >= 0 {
                                        return -1 - Int(c)
                                    }
                                    return id
                                }

                                func scanPreInst(_ pInst: IRInstruction) {
                                    switch pInst.op {
                                    case .guardDenseArray(let a, _), .guardPristineArrayIter(let a, _):
                                        preDenseArrays.insert(a.id)
                                        preObjects.insert(a.id)
                                    case .guardObject(let o, _):
                                        preObjects.insert(o.id)
                                    case .loadArrayLength(let a):
                                        if let lr = pInst.result {
                                            if preLenByArr[a.id] == nil {
                                                preLenByArr[a.id] = lr.id
                                            }
                                            curLenByVal[lr.id] = a.id
                                        }
                                    case .guardBounds(let idx, let len, _):
                                        let normLen =
                                            curLenByVal[len.id].flatMap { preLenByArr[$0] } ?? len.id
                                        preBounds.insert(BoundsKey(idxID: normIdx(idx.id), lenID: normLen))
                                    default:
                                        if pInst.op.memoryEffect == .clobberAll
                                            || pInst.op.memoryEffect == .resizeArray
                                        {
                                            preDenseArrays.removeAll()
                                            preBounds.removeAll()
                                            preLenByArr.removeAll()
                                        }
                                    }
                                }

                                for dID in domChain {
                                    if let dIdx = fn.blockIndex(for: dID) {
                                        for pInst in fn.blocks[dIdx].instructions {
                                            scanPreInst(pInst)
                                        }
                                    }
                                }
                                for j in 0..<iIdx {
                                    scanPreInst(fn.blocks[bIdx].instructions[j])
                                }
                                for k in (iIdx + 1)..<maxIdx where !chainIndices.contains(k) {
                                    let midInst = fn.blocks[bIdx].instructions[k]
                                    if midInst.op.memoryEffect == .clobberAll {
                                        validChain = false
                                        break
                                    }
                                    switch midInst.op {
                                    case .loadArrayLength(let a):
                                        if let lr = midInst.result {
                                            curLenByVal[lr.id] = a.id
                                        }
                                    case .guardDenseArray(let a, _):
                                        if preDenseArrays.contains(a.id) {
                                            chainIndices.insert(k)
                                            chainLocs.append((bIdx, k))
                                        }
                                    case .guardObject(let o, _):
                                        if preObjects.contains(o.id) {
                                            chainIndices.insert(k)
                                            chainLocs.append((bIdx, k))
                                        }
                                    case .guardBounds(let idx, let len, _):
                                        let normLen =
                                            curLenByVal[len.id].flatMap { preLenByArr[$0] } ?? len.id
                                        if preBounds.contains(
                                            BoundsKey(idxID: normIdx(idx.id), lenID: normLen)
                                        ) {
                                            chainIndices.insert(k)
                                            chainLocs.append((bIdx, k))
                                        }
                                    default:
                                        break
                                    }
                                }
                            }

                            // Verify neither `arrVal`, `iterVal`, nor any `restVal` escapes into a surviving snapshot
                            let ignoredEncoded = Set(chainLocs.map { $0.bIdx * 1_000_000 + $0.iIdx })
                            if validChain
                                && !isValueUsedInExternalSnapshot(arrVal.id, ignoring: ignoredEncoded)
                                && !isValueUsedInExternalSnapshot(iterVal.id, ignoring: ignoredEncoded)
                                && restValIDs.allSatisfy({
                                    !isValueUsedInExternalSnapshot($0, ignoring: ignoredEncoded)
                                })
                            {
                                // Perform scalar replacement!
                                var lazyUndef: IRValue?
                                var repMap: [Int: IRValue] = [:]
                                var insertedBeforeAlloc = 0
                                for rep in nextValueReplacements {
                                    let targetVal: IRValue
                                    if rep.hint >= 0 && rep.hint < elems.count {
                                        targetVal = elems[rep.hint]
                                    } else {
                                        if let u = lazyUndef {
                                            targetVal = u
                                        } else {
                                            let u = fn.allocateValue(type: .tagged)
                                            fn.blocks[bIdx].instructions.insert(
                                                IRInstruction(
                                                    result: u,
                                                    op: .constUndefined,
                                                    bytecodeWord: inst.bytecodeWord
                                                ),
                                                at: iIdx
                                            )
                                            insertedBeforeAlloc += 1
                                            lazyUndef = u
                                            targetVal = u
                                        }
                                    }
                                    repMap[rep.resID] = targetVal
                                }

                                var lenConsts: [Int32: IRValue] = [:]
                                for rep in restLenReplacements {
                                    let cVal: IRValue
                                    if let existing = lenConsts[rep.count] {
                                        cVal = existing
                                    } else {
                                        let v = fn.allocateValue(type: .int32)
                                        fn.blocks[bIdx].instructions.insert(
                                            IRInstruction(
                                                result: v,
                                                op: .constInt32(rep.count),
                                                bytecodeWord: inst.bytecodeWord
                                            ),
                                            at: iIdx
                                        )
                                        insertedBeforeAlloc += 1
                                        lenConsts[rep.count] = v
                                        cVal = v
                                    }
                                    repMap[rep.resID] = cVal
                                }
                                for rep in restElemReplacements {
                                    repMap[rep.resID] = rep.elem
                                }
                                fn.replaceAllUses(mapping: repMap)

                                // Replace `allocArray` with `guardArrayIteratorIntact(preAllocDeopt)`
                                // and remove `iterInit`, `iterNextValue`, `iterRest`, `iterClose`, and rest uses.
                                let allocPos = iIdx + insertedBeforeAlloc
                                var byBlock: [Int: [Int]] = [:]
                                for loc in chainLocs {
                                    let adjustedIdx =
                                        (loc.bIdx == bIdx) ? (loc.iIdx + insertedBeforeAlloc) : loc.iIdx
                                    byBlock[loc.bIdx, default: []].append(adjustedIdx)
                                }
                                for (blkIdx, indices) in byBlock {
                                    for removeIdx in Set(indices).sorted(by: >) {
                                        if blkIdx == bIdx && removeIdx == allocPos {
                                            fn.blocks[blkIdx].instructions[removeIdx] = IRInstruction(
                                                op: .guardArrayIteratorIntact(deoptID: preAllocDeopt),
                                                bytecodeWord: inst.bytecodeWord
                                            )
                                        } else {
                                            fn.blocks[blkIdx].instructions.remove(at: removeIdx)
                                        }
                                    }
                                }

                                didReplace = true
                                replacedAny = true
                                break search
                            }
                        }
                    }

                    // Pattern 2: Non-escaping direct dense element reads (`t[k]`, `t.length`)
                    // and lowered dense-array destructuring (`guardPristineArrayIter` + `iterCloseFast`).
                    if !uses.isEmpty {
                        var validDirect = true
                        var needsIterIntactGuard = false
                        var chainLocs: [(bIdx: Int, iIdx: Int)] = [(bIdx, iIdx)]
                        var lenResIDs: [Int] = []
                        var lenLocs: [(bIdx: Int, iIdx: Int)] = []
                        var elemReplacements: [(resID: Int, idx: Int32)] = []
                        var constElemLocs: [(bIdx: Int, iIdx: Int)] = []
                        var dynamicElemRewrites: [(bIdx: Int, iIdx: Int, idxVal: IRValue)] = []

                        for u in uses {
                            let uInst = fn.blocks[u.bIdx].instructions[u.iIdx]
                            switch uInst.op {
                            case .guardDenseArray(let a, _) where a.id == arrVal.id:
                                chainLocs.append((u.bIdx, u.iIdx))
                            case .guardPristineArrayIter(let a, _) where a.id == arrVal.id:
                                needsIterIntactGuard = true
                                chainLocs.append((u.bIdx, u.iIdx))
                            case .iterCloseFast(let a, _, _) where a.id == arrVal.id:
                                chainLocs.append((u.bIdx, u.iIdx))
                            case .loadArrayLength(let a) where a.id == arrVal.id:
                                if let r = uInst.result {
                                    lenResIDs.append(r.id)
                                    lenLocs.append((u.bIdx, u.iIdx))
                                    // Absorb proven in-bounds `guardBounds(constC, lenRes)` so its
                                    // deopt snapshot doesn't artificially keep `arrVal` alive.
                                    for lu in (instUses[r.id] ?? []) {
                                        let lInst = fn.blocks[lu.bIdx].instructions[lu.iIdx]
                                        if case .guardBounds(let idxV, let lenV, _) = lInst.op,
                                            lenV.id == r.id,
                                            case .constInt32(let c) = defOp[idxV.id],
                                            c >= 0 && Int(c) < elems.count
                                        {
                                            chainLocs.append((lu.bIdx, lu.iIdx))
                                        }
                                    }
                                }
                                chainLocs.append((u.bIdx, u.iIdx))
                            case .loadArrayStorage(let a) where a.id == arrVal.id:
                                guard let storVal = uInst.result else {
                                    validDirect = false
                                    break
                                }
                                chainLocs.append((u.bIdx, u.iIdx))
                                for su in (instUses[storVal.id] ?? []) {
                                    let sInst = fn.blocks[su.bIdx].instructions[su.iIdx]
                                    if case .loadDenseElem(let st, let idxVal, _) = sInst.op,
                                        st.id == storVal.id,
                                        let r = sInst.result
                                    {
                                        if case .constInt32(let c) = defOp[idxVal.id],
                                            c >= 0 && Int(c) < elems.count
                                        {
                                            elemReplacements.append((r.id, c))
                                            constElemLocs.append((su.bIdx, su.iIdx))
                                            chainLocs.append((su.bIdx, su.iIdx))
                                        } else if elems.count >= 1 && elems.count <= 4 {
                                            dynamicElemRewrites.append((su.bIdx, su.iIdx, idxVal))
                                        } else {
                                            validDirect = false
                                            break
                                        }
                                    } else {
                                        validDirect = false
                                        break
                                    }
                                }
                            default:
                                validDirect = false
                            }
                            if !validDirect { break }
                        }

                        // Pattern 3: Virtual spread+push concat elimination for non-escaping
                        // `arr = []; appendSpread(arr, src); push(arr, extra)` followed by read-only
                        // `length` / `loadDenseElem` (e.g. `fn(...list, x)`).
                        if !validDirect && elems.isEmpty {
                            var spreadLoc: (bIdx: Int, iIdx: Int, src: IRValue)? = nil
                            var pushLoc: (bIdx: Int, iIdx: Int, extra: IRValue)? = nil
                            var p3Valid = true
                            var p3RemoveLocs: [(bIdx: Int, iIdx: Int)] = [(bIdx, iIdx)]
                            var p3LenIDs: [Int] = []
                            var p3ElemLocs: [(bIdx: Int, iIdx: Int, idxVal: IRValue, dID: Int)] = []

                            for u in uses {
                                let uInst = fn.blocks[u.bIdx].instructions[u.iIdx]
                                switch uInst.op {
                                case .appendSpreadDense(let d, let s, _)
                                where d.id == arrVal.id && s.id != arrVal.id && u.bIdx == bIdx:
                                    if spreadLoc != nil {
                                        p3Valid = false
                                    } else {
                                        spreadLoc = (u.bIdx, u.iIdx, s)
                                        p3RemoveLocs.append((u.bIdx, u.iIdx))
                                    }
                                case .arrayPush1(let a, let v, _)
                                where a.id == arrVal.id && v.id != arrVal.id && u.bIdx == bIdx:
                                    let resUnused =
                                        uInst.result.map { (instUses[$0.id] ?? []).isEmpty } ?? true
                                    if pushLoc != nil || !resUnused {
                                        p3Valid = false
                                    } else {
                                        pushLoc = (u.bIdx, u.iIdx, v)
                                        p3RemoveLocs.append((u.bIdx, u.iIdx))
                                    }
                                case .guardDenseArray(let a, _) where a.id == arrVal.id:
                                    p3RemoveLocs.append((u.bIdx, u.iIdx))
                                case .loadArrayLength(let a) where a.id == arrVal.id:
                                    if let r = uInst.result { p3LenIDs.append(r.id) }
                                    p3RemoveLocs.append((u.bIdx, u.iIdx))
                                case .loadArrayStorage(let a) where a.id == arrVal.id:
                                    guard let storVal = uInst.result else {
                                        p3Valid = false
                                        break
                                    }
                                    p3RemoveLocs.append((u.bIdx, u.iIdx))
                                    for su in (instUses[storVal.id] ?? []) {
                                        let sInst = fn.blocks[su.bIdx].instructions[su.iIdx]
                                        if case .loadDenseElem(let st, let idxVal, let dID) = sInst.op,
                                            st.id == storVal.id
                                        {
                                            p3ElemLocs.append((su.bIdx, su.iIdx, idxVal, dID))
                                        } else {
                                            p3Valid = false
                                            break
                                        }
                                    }
                                default:
                                    p3Valid = false
                                }
                                if !p3Valid { break }
                            }
                            if p3Valid, let sp = spreadLoc, let pu = pushLoc,
                                sp.iIdx > iIdx && pu.iIdx > sp.iIdx
                            {
                                // Ensure all reads occur strictly after `push` (either later in `bIdx` or in blocks dominated by `bIdx`).
                                let allocBID = fn.blocks[bIdx].id
                                let allAfterPush =
                                    p3RemoveLocs.allSatisfy { loc in
                                        loc == (bIdx, iIdx) || loc == (sp.bIdx, sp.iIdx)
                                            || loc == (pu.bIdx, pu.iIdx)
                                            || (loc.bIdx == bIdx
                                                ? loc.iIdx > pu.iIdx
                                                : fn.dominates(allocBID, fn.blocks[loc.bIdx].id))
                                            || {
                                                // `guardDenseArray` emitted right before `arrayPush1`
                                                if case .guardDenseArray =
                                                    fn.blocks[loc.bIdx].instructions[loc.iIdx].op
                                                {
                                                    return true
                                                }
                                                return false
                                            }()
                                    }
                                    && p3ElemLocs.allSatisfy { loc in
                                        loc.bIdx == bIdx
                                            ? loc.iIdx > pu.iIdx
                                            : fn.dominates(allocBID, fn.blocks[loc.bIdx].id)
                                    }
                                let p3Ignored = Set(p3RemoveLocs.map { $0.bIdx * 1_000_000 + $0.iIdx })
                                if allAfterPush
                                    && !isValueUsedInExternalSnapshot(arrVal.id, ignoring: p3Ignored)
                                {
                                    let srcArr = sp.src
                                    let extraVal = pu.extra
                                    let srcLenVal = fn.allocateValue(type: .int32)
                                    let oneVal = fn.allocateValue(type: .int32)
                                    let totalLenVal = fn.allocateValue(type: .int32)
                                    let srcStorVal = fn.allocateValue(type: .rawPtr)
                                    let w = fn.blocks[pu.bIdx].instructions[pu.iIdx].bytecodeWord
                                    let insertSetup: [IRInstruction] = [
                                        IRInstruction(
                                            op: .guardPristineArrayIter(srcArr, deoptID: preAllocDeopt),
                                            bytecodeWord: w
                                        ),
                                        IRInstruction(
                                            op: .guardDenseArray(srcArr, deoptID: preAllocDeopt),
                                            bytecodeWord: w
                                        ),
                                        IRInstruction(
                                            result: srcLenVal,
                                            op: .loadArrayLength(array: srcArr),
                                            bytecodeWord: w
                                        ),
                                        IRInstruction(result: oneVal, op: .constInt32(1), bytecodeWord: w),
                                        IRInstruction(
                                            result: totalLenVal,
                                            op: .addI32(srcLenVal, oneVal, deoptID: preAllocDeopt),
                                            bytecodeWord: w
                                        ),
                                        IRInstruction(
                                            result: srcStorVal,
                                            op: .loadArrayStorage(array: srcArr),
                                            bytecodeWord: w
                                        ),
                                    ]

                                    for el in p3ElemLocs {
                                        fn.blocks[el.bIdx].instructions[el.iIdx].op =
                                            .loadSpreadConcatElem(
                                                storage: srcStorVal,
                                                srcLen: srcLenVal,
                                                extra: extraVal,
                                                index: el.idxVal,
                                                deoptID: el.dID
                                            )
                                    }
                                    if !p3LenIDs.isEmpty {
                                        var repMap: [Int: IRValue] = [:]
                                        for lid in p3LenIDs { repMap[lid] = totalLenVal }
                                        fn.replaceAllUses(mapping: repMap)
                                    }
                                    var byBlock: [Int: [Int]] = [:]
                                    for loc in p3RemoveLocs {
                                        byBlock[loc.bIdx, default: []].append(loc.iIdx)
                                    }
                                    for (blkIdx, indices) in byBlock {
                                        for removeIdx in Set(indices).sorted(by: >) {
                                            if blkIdx == pu.bIdx && removeIdx == pu.iIdx {
                                                fn.blocks[blkIdx].instructions.replaceSubrange(
                                                    removeIdx...removeIdx,
                                                    with: insertSetup
                                                )
                                            } else {
                                                fn.blocks[blkIdx].instructions.remove(at: removeIdx)
                                            }
                                        }
                                    }
                                    didReplace = true
                                    replacedAny = true
                                    break search
                                }
                            }
                        }

                        // Even if some `loadDenseElem` still has a dynamic/phi index because `cmp(idx, len)`
                        // hasn't constant-folded yet, fold ALL `loadArrayLength(arrVal)` -> `constInt32(elems.count)`
                        // whenever `arrVal` is never resized (all uses are read-only array ops).
                        if !validDirect {
                            var allLenIDs: [Int] = []
                            var allLenLocs: [(bIdx: Int, iIdx: Int)] = []
                            let neverResized = uses.allSatisfy { u in
                                let uInst = fn.blocks[u.bIdx].instructions[u.iIdx]
                                switch uInst.op {
                                case .loadArrayLength(let a) where a.id == arrVal.id:
                                    if let r = uInst.result { allLenIDs.append(r.id) }
                                    allLenLocs.append((u.bIdx, u.iIdx))
                                    return true
                                case .guardDenseArray, .guardPristineArrayIter, .guardObject,
                                    .iterCloseFast, .loadArrayStorage,
                                    .isNullish, .isUndefined:
                                    return true
                                default:
                                    return false
                                }
                            }
                            if neverResized && !allLenIDs.isEmpty {
                                let lenVal = fn.allocateValue(type: .int32)
                                fn.blocks[bIdx].instructions.insert(
                                    IRInstruction(
                                        result: lenVal,
                                        op: .constInt32(Int32(elems.count)),
                                        bytecodeWord: inst.bytecodeWord
                                    ),
                                    at: iIdx
                                )
                                var repMap: [Int: IRValue] = [:]
                                for lid in allLenIDs { repMap[lid] = lenVal }
                                fn.replaceAllUses(mapping: repMap)
                                var lenByBlock: [Int: [Int]] = [:]
                                for loc in allLenLocs {
                                    let adj = loc.iIdx + (loc.bIdx == bIdx && loc.iIdx >= iIdx ? 1 : 0)
                                    lenByBlock[loc.bIdx, default: []].append(adj)
                                }
                                for (blkIdx, indices) in lenByBlock {
                                    for removeIdx in Set(indices).sorted(by: >) {
                                        fn.blocks[blkIdx].instructions.remove(at: removeIdx)
                                    }
                                }
                                didReplace = true
                                replacedAny = true
                                break search
                            }
                        }

                        let ignoredEncoded = Set(chainLocs.map { $0.bIdx * 1_000_000 + $0.iIdx })
                        let snapUserTuples: [Int: [(bIdx: Int, iIdx: Int)]] = snapUsers.mapValues {
                            $0.map { ($0.bIdx, $0.iIdx) }
                        }
                        if validDirect,
                            let retargetLocs = findRetargetableSnapshotUsers(
                                in: fn,
                                valID: arrVal.id,
                                allocBIdx: bIdx,
                                allocIIdx: iIdx,
                                preAllocDeopt: preAllocDeopt,
                                ignoredEncoded: ignoredEncoded,
                                snapUsers: snapUserTuples
                            )
                        {
                            for rt in retargetLocs {
                                fn.blocks[rt.bIdx].instructions[rt.iIdx].op.setDeoptID(preAllocDeopt)
                            }
                            for dyn in dynamicElemRewrites {
                                fn.blocks[dyn.bIdx].instructions[dyn.iIdx].op = .selectTupleElem(
                                    index: dyn.idxVal,
                                    elems: elems
                                )
                            }
                            var repMap: [Int: IRValue] = [:]
                            var insertedBeforeAlloc = 0
                            if !lenResIDs.isEmpty {
                                let lenVal = fn.allocateValue(type: .int32)
                                fn.blocks[bIdx].instructions.insert(
                                    IRInstruction(
                                        result: lenVal,
                                        op: .constInt32(Int32(elems.count)),
                                        bytecodeWord: inst.bytecodeWord
                                    ),
                                    at: iIdx
                                )
                                insertedBeforeAlloc += 1
                                for lid in lenResIDs { repMap[lid] = lenVal }
                            }
                            for rep in elemReplacements {
                                repMap[rep.resID] = elems[Int(rep.idx)]
                            }
                            fn.replaceAllUses(mapping: repMap)
                            let allocPos = iIdx + insertedBeforeAlloc
                            var byBlock: [Int: [Int]] = [:]
                            for loc in chainLocs {
                                let adjustedIdx =
                                    (loc.bIdx == bIdx) ? (loc.iIdx + insertedBeforeAlloc) : loc.iIdx
                                byBlock[loc.bIdx, default: []].append(adjustedIdx)
                            }
                            for (blkIdx, indices) in byBlock {
                                for removeIdx in Set(indices).sorted(by: >) {
                                    if needsIterIntactGuard && blkIdx == bIdx && removeIdx == allocPos {
                                        fn.blocks[blkIdx].instructions[removeIdx] = IRInstruction(
                                            op: .guardArrayIteratorIntact(deoptID: preAllocDeopt),
                                            bytecodeWord: inst.bytecodeWord
                                        )
                                    } else {
                                        fn.blocks[blkIdx].instructions.remove(at: removeIdx)
                                    }
                                }
                            }
                            didReplace = true
                            replacedAny = true
                            break search
                        } else if validDirect,
                            !dynamicElemRewrites.isEmpty || !elemReplacements.isEmpty
                                || !lenResIDs.isEmpty
                        {
                            // Even when `arrVal` must remain materialized for post-side-effect
                            // deopt snapshots, it is strictly non-escaping and read-only, so
                            // fold its length and element loads directly into `selectTupleElem` /
                            // constants while keeping `allocArray` and its guards intact.
                            for dyn in dynamicElemRewrites {
                                fn.blocks[dyn.bIdx].instructions[dyn.iIdx].op = .selectTupleElem(
                                    index: dyn.idxVal,
                                    elems: elems
                                )
                            }
                            var repMap: [Int: IRValue] = [:]
                            var insertedBeforeAlloc = 0
                            if !lenResIDs.isEmpty {
                                let lenVal = fn.allocateValue(type: .int32)
                                fn.blocks[bIdx].instructions.insert(
                                    IRInstruction(
                                        result: lenVal,
                                        op: .constInt32(Int32(elems.count)),
                                        bytecodeWord: inst.bytecodeWord
                                    ),
                                    at: iIdx
                                )
                                insertedBeforeAlloc += 1
                                for lid in lenResIDs { repMap[lid] = lenVal }
                            }
                            for rep in elemReplacements {
                                repMap[rep.resID] = elems[Int(rep.idx)]
                            }
                            if !repMap.isEmpty {
                                fn.replaceAllUses(mapping: repMap)
                            }
                            var byBlock: [Int: [Int]] = [:]
                            for loc in lenLocs + constElemLocs {
                                let adjustedIdx =
                                    (loc.bIdx == bIdx && loc.iIdx >= iIdx)
                                    ? (loc.iIdx + insertedBeforeAlloc) : loc.iIdx
                                byBlock[loc.bIdx, default: []].append(adjustedIdx)
                            }
                            for (blkIdx, indices) in byBlock {
                                for removeIdx in Set(indices).sorted(by: >) {
                                    fn.blocks[blkIdx].instructions.remove(at: removeIdx)
                                }
                            }
                            didReplace = true
                            replacedAny = true
                            break search
                        }
                    }
                }
            }

            // Pattern 4: Destructuring `iterInit(selectTupleElem(idx, [allocArray_0, ...]))`
            // (e.g. `for (const [dx, dy] of [[1, 0], [-1, 0], [0, 1], [0, -1]])` when the outer
            // tuple array stays alive for post-side-effect deopt snapshots).
            if !didReplace {
                func isReadOnlyAllocArray(_ valID: Int, depth: Int) -> Bool {
                    guard depth <= 2, case .allocArray = defOp[valID] else { return false }
                    for u in (instUses[valID] ?? []) {
                        let uInst = fn.blocks[u.bIdx].instructions[u.iIdx]
                        switch uInst.op {
                        case .guardDenseArray, .guardPristineArrayIter, .guardObject,
                            .loadArrayLength, .iterCloseFast, .isNullish, .isUndefined,
                            .selectTupleElem:
                            break
                        case .loadArrayStorage:
                            guard let stor = uInst.result else { return false }
                            for su in (instUses[stor.id] ?? []) {
                                if case .loadDenseElem = fn.blocks[su.bIdx].instructions[su.iIdx].op {
                                    continue
                                }
                                return false
                            }
                        case .allocArray:
                            guard let parentRes = uInst.result,
                                isReadOnlyAllocArray(parentRes.id, depth: depth + 1)
                            else { return false }
                        default:
                            return false
                        }
                    }
                    return true
                }

                tupleIterSearch: for bIdx in fn.blocks.indices {
                    for iIdx in fn.blocks[bIdx].instructions.indices {
                        let inst = fn.blocks[bIdx].instructions[iIdx]
                        guard case .iterInit(let src, let initDeopt) = inst.op,
                            let iterVal = inst.result,
                            case .selectTupleElem(let idxVal, let tupleElems) = defOp[src.id],
                            !tupleElems.isEmpty
                        else { continue }

                        var innerElemLists: [[IRValue]] = []
                        innerElemLists.reserveCapacity(tupleElems.count)
                        var allReadOnly = true
                        for elem in tupleElems {
                            guard case .allocArray(let inner, _) = defOp[elem.id],
                                isReadOnlyAllocArray(elem.id, depth: 0)
                            else {
                                allReadOnly = false
                                break
                            }
                            innerElemLists.append(inner)
                        }
                        guard allReadOnly else { continue }
                        let minInnerCount = innerElemLists.map(\.count).min() ?? 0
                        guard minInnerCount > 0 else { continue }

                        let iterUses = instUses[iterVal.id] ?? []
                        guard !iterUses.isEmpty else { continue }
                        var validChain = true
                        var chainLocs: [(bIdx: Int, iIdx: Int)] = [(bIdx, iIdx)]
                        var nextValLocs: [(iIdx: Int, hint: Int)] = []
                        var closeIndices: [Int] = []
                        var maxIdx = iIdx
                        for u in iterUses {
                            guard u.bIdx == bIdx else {
                                validChain = false
                                break
                            }
                            let uInst = fn.blocks[u.bIdx].instructions[u.iIdx]
                            switch uInst.op {
                            case .iterNextValue(let it, let hint, _)
                            where it.id == iterVal.id && hint >= 0 && hint < minInnerCount:
                                nextValLocs.append((u.iIdx, hint))
                                chainLocs.append((u.bIdx, u.iIdx))
                                maxIdx = max(maxIdx, u.iIdx)
                            case .iterClose(let it, _) where it.id == iterVal.id:
                                closeIndices.append(u.iIdx)
                                chainLocs.append((u.bIdx, u.iIdx))
                                maxIdx = max(maxIdx, u.iIdx)
                            default:
                                validChain = false
                            }
                            if !validChain { break }
                        }
                        guard validChain, !nextValLocs.isEmpty else { continue }
                        let chainIdxSet = Set(chainLocs.map(\.iIdx))
                        for k in (iIdx + 1)..<maxIdx where !chainIdxSet.contains(k) {
                            if fn.blocks[bIdx].instructions[k].op.hasSideEffects {
                                validChain = false
                                break
                            }
                        }
                        let ignoredEncoded = Set(chainLocs.map { $0.bIdx * 1_000_000 + $0.iIdx })
                        guard validChain,
                            !isValueUsedInExternalSnapshot(iterVal.id, ignoring: ignoredEncoded)
                        else { continue }

                        for nv in nextValLocs {
                            let picked = innerElemLists.map { $0[nv.hint] }
                            fn.blocks[bIdx].instructions[nv.iIdx].op = .selectTupleElem(
                                index: idxVal,
                                elems: picked
                            )
                        }
                        fn.blocks[bIdx].instructions[iIdx] = IRInstruction(
                            op: .guardArrayIteratorIntact(deoptID: initDeopt),
                            bytecodeWord: inst.bytecodeWord
                        )
                        for rmIdx in Set(closeIndices).sorted(by: >) {
                            fn.blocks[bIdx].instructions.remove(at: rmIdx)
                        }
                        didReplace = true
                        replacedAny = true
                        break tupleIterSearch
                    }
                }
            }

            if !didReplace { break }
        }
        return replacedAny
    }

    /// Rewrites `addI32`/`subI32`/`mulI32`/`ushrI32` (and `f64ToI32Trunc(addF64/subF64/mulF64(...))`)
    /// into non-deopting wrapping 32-bit operations when the result does not escape to any deopt
    /// snapshot and all its consumers truncate to 32-bit integers (e.g. `| 0`, `&`, `^`, shifts,
    /// `Int32Array`/`Uint32Array` stores).
    @discardableResult
    static func lowerWrappingInt32Ops(_ fn: inout IRFunction) -> Bool {
        // 1. Collect all value IDs referenced by LIVE deopt snapshots (only snapshots still
        //    attached to live instructions or root loop headers; dead snapshots from already
        //    specialized/eliminated ops must not block wrapping i32 lowering).
        var liveSnapIDs = Set<Int>()
        func markLiveSnap(_ startID: Int) {
            var cur: Int? = startID
            var steps = 0
            while let id = cur, steps <= fn.deoptSnapshots.count {
                if !liveSnapIDs.insert(id).inserted { break }
                cur = fn.deoptSnapshots[id].callerSnapshotID
                steps += 1
            }
        }
        let rootLoopHeaders = Set(fn.loops.map(\.headerBlockID))
        for block in fn.blocks {
            if rootLoopHeaders.contains(block.id), let eid = block.entrySnapshotID,
                eid < fn.deoptSnapshots.count, fn.deoptSnapshots[eid].inlineDepth == 0
            {
                markLiveSnap(eid)
            }
            for inst in block.instructions {
                if let dID = inst.op.deoptID { markLiveSnap(dID) }
            }
        }
        var snapshotVals = Set<Int>()
        for id in liveSnapIDs {
            for (_, v) in fn.deoptSnapshots[id].liveRegisters {
                snapshotVals.insert(v.id)
            }
            for wb in fn.deoptSnapshots[id].slotWritebacks {
                snapshotVals.insert(wb.object.id)
                snapshotVals.insert(wb.value.id)
            }
        }

        // 2. Build def map and instruction use map.
        var defLoc: [Int: (bIdx: Int, iIdx: Int)] = [:]
        var instUses: [Int: [IROp]] = [:]
        var constI32: [Int: Int32] = [:]
        var constF64: [Int: Double] = [:]
        for bIdx in fn.blocks.indices {
            for (iIdx, inst) in fn.blocks[bIdx].instructions.enumerated() {
                if let res = inst.result {
                    defLoc[res.id] = (bIdx, iIdx)
                    if case .constInt32(let c) = inst.op { constI32[res.id] = c }
                    if case .constFloat64(let d) = inst.op { constF64[res.id] = d }
                }
                for opnd in inst.op.operands {
                    instUses[opnd.id, default: []].append(inst.op)
                }
            }
        }

        func isInt32TruncatingUse(_ op: IROp, of valID: Int) -> Bool {
            switch op {
            case .bitAndI32, .bitOrI32, .bitXorI32, .bitNotI32,
                .shlI32, .shrI32, .ushrI32, .ushrI32Raw,
                .mathImul, .mathClz32,
                .addI32Wrap, .subI32Wrap, .mulI32Wrap:
                return true
            case .storeTypedElem(_, _, let v, let kind):
                if v.id != valID { return false }
                switch kind {
                case .int8, .uint8, .int16, .uint16, .int32, .uint32: return true
                default: return false
                }
            default:
                return false
            }
        }

        // 3. Rewrite `f64ToI32Trunc(opF64)` trees into wrapping i32 when exact in IEEE-754 double.
        //    Handles e.g. `(total * 31 + i) | 0` and `(h + s0 + ch + k + w) | 0` when profiling saw float64!
        func extractExactInt32Expr(
            _ val: IRValue,
            bIdx: Int,
            insertAt: inout Int,
            word: Int,
            depth: Int
        ) -> IRValue? {
            guard depth <= 8 else { return nil }
            guard let loc = defLoc[val.id] else { return nil }
            let op = fn.blocks[loc.bIdx].instructions[loc.iIdx].op
            switch op {
            case .i32ToF64(let raw):
                return raw
            case .constFloat64(let d):
                if let i = Int32(exactly: d) {
                    let v = fn.allocateValue(type: .int32)
                    fn.blocks[bIdx].instructions.insert(
                        IRInstruction(result: v, op: .constInt32(i), bytecodeWord: word),
                        at: insertAt
                    )
                    insertAt += 1
                    return v
                }
                return nil
            case .addF64(let a, let b):
                guard !snapshotVals.contains(val.id) else { return nil }
                guard
                    let ia = extractExactInt32Expr(
                        a,
                        bIdx: bIdx,
                        insertAt: &insertAt,
                        word: word,
                        depth: depth + 1
                    ),
                    let ib = extractExactInt32Expr(
                        b,
                        bIdx: bIdx,
                        insertAt: &insertAt,
                        word: word,
                        depth: depth + 1
                    )
                else { return nil }
                let v = fn.allocateValue(type: .int32)
                fn.blocks[bIdx].instructions.insert(
                    IRInstruction(result: v, op: .addI32Wrap(ia, ib), bytecodeWord: word),
                    at: insertAt
                )
                insertAt += 1
                return v
            case .subF64(let a, let b):
                guard !snapshotVals.contains(val.id) else { return nil }
                guard
                    let ia = extractExactInt32Expr(
                        a,
                        bIdx: bIdx,
                        insertAt: &insertAt,
                        word: word,
                        depth: depth + 1
                    ),
                    let ib = extractExactInt32Expr(
                        b,
                        bIdx: bIdx,
                        insertAt: &insertAt,
                        word: word,
                        depth: depth + 1
                    )
                else { return nil }
                let v = fn.allocateValue(type: .int32)
                fn.blocks[bIdx].instructions.insert(
                    IRInstruction(result: v, op: .subI32Wrap(ia, ib), bytecodeWord: word),
                    at: insertAt
                )
                insertAt += 1
                return v
            case .mulF64(let a, let b):
                // Exact iff one side is a small integer constant `|c| <= 2^20` (product < 2^52 < 2^53).
                guard !snapshotVals.contains(val.id) else { return nil }
                let smallConstA =
                    constF64[a.id].flatMap { Int32(exactly: $0) }.map { abs(Int64($0)) <= (1 << 20) } ?? false
                let smallConstB =
                    constF64[b.id].flatMap { Int32(exactly: $0) }.map { abs(Int64($0)) <= (1 << 20) } ?? false
                guard smallConstA || smallConstB else { return nil }
                guard
                    let ia = extractExactInt32Expr(
                        a,
                        bIdx: bIdx,
                        insertAt: &insertAt,
                        word: word,
                        depth: depth + 1
                    ),
                    let ib = extractExactInt32Expr(
                        b,
                        bIdx: bIdx,
                        insertAt: &insertAt,
                        word: word,
                        depth: depth + 1
                    )
                else { return nil }
                let v = fn.allocateValue(type: .int32)
                fn.blocks[bIdx].instructions.insert(
                    IRInstruction(result: v, op: .mulI32Wrap(ia, ib), bytecodeWord: word),
                    at: insertAt
                )
                insertAt += 1
                return v
            default:
                return nil
            }
        }

        var replacements: [Int: IRValue] = [:]
        for bIdx in fn.blocks.indices {
            var iIdx = 0
            while iIdx < fn.blocks[bIdx].instructions.count {
                let inst = fn.blocks[bIdx].instructions[iIdx]
                if case .f64ToI32Trunc(let src) = inst.op, let res = inst.result {
                    // Only rewrite when `src` is a composite `addF64`/`subF64`/`mulF64` (not a plain float)
                    if let sLoc = defLoc[src.id] {
                        switch fn.blocks[sLoc.bIdx].instructions[sLoc.iIdx].op {
                        case .addF64, .subF64, .mulF64:
                            var insertPos = iIdx
                            if let wrapped = extractExactInt32Expr(
                                src,
                                bIdx: bIdx,
                                insertAt: &insertPos,
                                word: inst.bytecodeWord,
                                depth: 0
                            ) {
                                replacements[res.id] = wrapped
                                iIdx = insertPos + 1
                                continue
                            }
                        default:
                            break
                        }
                    }
                }
                iIdx += 1
            }
        }
        if !replacements.isEmpty {
            for bIdx in fn.blocks.indices {
                for iIdx in fn.blocks[bIdx].instructions.indices {
                    fn.blocks[bIdx].instructions[iIdx].op.mapOperands { replacements[$0.id] ?? $0 }
                }
            }
            for sIdx in fn.deoptSnapshots.indices {
                for (reg, val) in fn.deoptSnapshots[sIdx].liveRegisters {
                    if let rep = replacements[val.id] {
                        fn.deoptSnapshots[sIdx].liveRegisters[reg] = rep
                    }
                }
                for wbIdx in fn.deoptSnapshots[sIdx].slotWritebacks.indices {
                    let val = fn.deoptSnapshots[sIdx].slotWritebacks[wbIdx].value
                    if let rep = replacements[val.id] {
                        fn.deoptSnapshots[sIdx].slotWritebacks[wbIdx].value = rep
                    }
                }
            }
            // Refresh use map for step 4
            instUses.removeAll(keepingCapacity: true)
            for blk in fn.blocks {
                for inst in blk.instructions {
                    for opnd in inst.op.operands {
                        instUses[opnd.id, default: []].append(inst.op)
                    }
                }
            }
        }

        var loweredAny = !replacements.isEmpty
        // 4. Iteratively promote `addI32`/`subI32`/`mulI32` (small const)/`ushrI32` with only
        //    non-snapshot ToInt32 consumers into wrapping/raw variants.
        var changed = true
        while changed {
            changed = false
            for bIdx in fn.blocks.indices {
                for iIdx in fn.blocks[bIdx].instructions.indices {
                    let inst = fn.blocks[bIdx].instructions[iIdx]
                    guard let res = inst.result, !snapshotVals.contains(res.id) else { continue }
                    let uses = instUses[res.id] ?? []
                    guard !uses.isEmpty, uses.allSatisfy({ isInt32TruncatingUse($0, of: res.id) }) else {
                        continue
                    }
                    let newOp: IROp?
                    switch inst.op {
                    case .addI32(let a, let b, _):
                        newOp = .addI32Wrap(a, b)
                    case .subI32(let a, let b, _):
                        newOp = .subI32Wrap(a, b)
                    case .mulI32(let a, let b, _):
                        let okA = constI32[a.id].map { abs(Int64($0)) <= (1 << 20) } ?? false
                        let okB = constI32[b.id].map { abs(Int64($0)) <= (1 << 20) } ?? false
                        newOp = (okA || okB) ? .mulI32Wrap(a, b) : nil
                    case .ushrI32(let a, let b, _):
                        // Only bitwise/shift consumers treat raw 32-bit pattern identically to uint32!
                        let bitOnly = uses.allSatisfy { u in
                            switch u {
                            case .bitAndI32, .bitOrI32, .bitXorI32, .bitNotI32,
                                .shlI32, .shrI32, .ushrI32, .ushrI32Raw, .mathImul, .mathClz32:
                                return true
                            default:
                                return false
                            }
                        }
                        newOp = bitOnly ? .ushrI32Raw(a, b) : nil
                    default:
                        newOp = nil
                    }
                    if let newOp {
                        fn.blocks[bIdx].instructions[iIdx].op = newOp
                        changed = true
                        loweredAny = true
                    }
                }
            }
            if changed {
                instUses.removeAll(keepingCapacity: true)
                liveSnapIDs.removeAll(keepingCapacity: true)
                for blk in fn.blocks {
                    if rootLoopHeaders.contains(blk.id), let eid = blk.entrySnapshotID,
                        eid < fn.deoptSnapshots.count, fn.deoptSnapshots[eid].inlineDepth == 0
                    {
                        markLiveSnap(eid)
                    }
                    for inst in blk.instructions {
                        for opnd in inst.op.operands {
                            instUses[opnd.id, default: []].append(inst.op)
                        }
                        if let dID = inst.op.deoptID { markLiveSnap(dID) }
                    }
                }
                snapshotVals.removeAll(keepingCapacity: true)
                for id in liveSnapIDs {
                    for (_, v) in fn.deoptSnapshots[id].liveRegisters {
                        snapshotVals.insert(v.id)
                    }
                    for wb in fn.deoptSnapshots[id].slotWritebacks {
                        snapshotVals.insert(wb.object.id)
                        snapshotVals.insert(wb.value.id)
                    }
                }
            }
        }
        // 5. Mark `remI32(a, b)` as `ignoreNegZero` when `-0.0` is mathematically unobservable
        //    (e.g., feeds only bitwise/Int32-truncating ops, or passes through `mulI32` with a
        //    positive constant into `addI32`/`subI32` with a provably non-zero, non-Int32.min rhs).
        do {
            var bitOrDef: [Int: (IRValue, IRValue)] = [:]
            for blk in fn.blocks {
                for inst in blk.instructions {
                    if let res = inst.result, case .bitOrI32(let a, let b) = inst.op {
                        bitOrDef[res.id] = (a, b)
                    }
                }
            }
            func isProvablyNonZeroNotMin(_ v: IRValue, depth: Int = 0) -> Bool {
                guard depth <= 4 else { return false }
                if let c = constI32[v.id] { return c != 0 && c != .min }
                if let (a, b) = bitOrDef[v.id] {
                    if let c = constI32[b.id], c != 0, c > 0 { return true }
                    if let c = constI32[a.id], c != 0, c > 0 { return true }
                }
                if let loc = defLoc[v.id],
                    case .phi(let edges) = fn.blocks[loc.bIdx].instructions[loc.iIdx].op
                {
                    return !edges.isEmpty
                        && edges.allSatisfy { isProvablyNonZeroNotMin($0.value, depth: depth + 1) }
                }
                return false
            }
            // Build per-value instruction use list (with owning instruction) and snapshot membership.
            var useInsts: [Int: [IRInstruction]] = [:]
            for blk in fn.blocks {
                for inst in blk.instructions {
                    for opnd in inst.op.operands {
                        useInsts[opnd.id, default: []].append(inst)
                    }
                }
            }
            var liveSnapOwners: [Int: [IRInstruction]] = [:]
            for blk in fn.blocks {
                for inst in blk.instructions {
                    if let dID = inst.op.deoptID {
                        liveSnapOwners[dID, default: []].append(inst)
                    }
                }
            }
            var valSnapshots: [Int: Set<Int>] = [:]
            for id in liveSnapIDs {
                for (_, v) in fn.deoptSnapshots[id].liveRegisters {
                    valSnapshots[v.id, default: []].insert(id)
                }
                for wb in fn.deoptSnapshots[id].slotWritebacks {
                    valSnapshots[wb.object.id, default: []].insert(id)
                    valSnapshots[wb.value.id, default: []].insert(id)
                }
            }
            func cannotDeoptWhenOperandIsZero(_ inst: IRInstruction, zeroValID: Int) -> Bool {
                switch inst.op {
                case .mulI32(let a, let b, _):
                    if a.id == zeroValID, let c = constI32[b.id], c > 0 { return true }
                    if b.id == zeroValID, let c = constI32[a.id], c > 0 { return true }
                    return false
                case .addI32(let a, let b, _), .subI32(let a, let b, _):
                    if a.id == zeroValID { return isProvablyNonZeroNotMin(b) }
                    if b.id == zeroValID { return isProvablyNonZeroNotMin(a) }
                    return false
                default:
                    return false
                }
            }
            func isNegZeroUnobservable(_ valID: Int, depth: Int = 0) -> Bool {
                guard depth <= 4 else { return false }
                let uses = useInsts[valID] ?? []
                guard !uses.isEmpty else { return false }
                // Every live snapshot containing `valID` may only belong to pure arithmetic uses
                // of `valID` that provably cannot deopt when `valID == 0`.
                if let snaps = valSnapshots[valID] {
                    for sID in snaps {
                        guard let owners = liveSnapOwners[sID], !owners.isEmpty else { return false }
                        if !owners.allSatisfy({ cannotDeoptWhenOperandIsZero($0, zeroValID: valID) }) {
                            return false
                        }
                    }
                }
                for uInst in uses {
                    switch uInst.op {
                    case .bitAndI32, .bitOrI32, .bitXorI32, .bitNotI32,
                        .shlI32, .shrI32, .ushrI32, .ushrI32Raw,
                        .mathImul, .mathClz32,
                        .addI32Wrap, .subI32Wrap, .mulI32Wrap,
                        .cmpI32, .toBool, .logicalNot, .branch, .switchI32:
                        continue
                    case .storeTypedElem(_, _, let v, let kind):
                        guard v.id == valID else { return false }
                        switch kind {
                        case .int8, .uint8, .int16, .uint16, .int32, .uint32: continue
                        default: return false
                        }
                    case .addI32(let a, let b, _), .subI32(let a, let b, _):
                        if a.id == valID && isProvablyNonZeroNotMin(b) { continue }
                        if b.id == valID && isProvablyNonZeroNotMin(a) { continue }
                        return false
                    case .mulI32(let a, let b, _):
                        guard let uRes = uInst.result else { return false }
                        let posOther =
                            (a.id == valID && (constI32[b.id].map { $0 > 0 } ?? false))
                            || (b.id == valID && (constI32[a.id].map { $0 > 0 } ?? false))
                        guard posOther, isNegZeroUnobservable(uRes.id, depth: depth + 1) else {
                            return false
                        }
                    default:
                        return false
                    }
                }
                return true
            }
            for bIdx in fn.blocks.indices {
                for iIdx in fn.blocks[bIdx].instructions.indices {
                    let inst = fn.blocks[bIdx].instructions[iIdx]
                    if case .remI32(let a, let b, let dID, false) = inst.op,
                        let res = inst.result,
                        let d = constI32[b.id], d > 0,
                        isNegZeroUnobservable(res.id)
                    {
                        fn.blocks[bIdx].instructions[iIdx].op = .remI32(
                            a,
                            b,
                            deoptID: dID,
                            ignoreNegZero: true
                        )
                        loweredAny = true
                    }
                }
            }
        }
        return loweredAny
    }

    /// Promotes non-escaping `loadDenseElem`, `loadOwnSlot`, and `loadProtoSlot` object loads into
    /// zero-ARC `.borrowedObj` GPR values (`loadDenseElemBorrowed`, `loadOwnSlotBorrowed`,
    /// `loadProtoSlotBorrowed`) when:
    /// 1. Every instruction use only inspects/receives the object (never stores/returns/calls/phis it),
    /// 2. An unconditional object guard executes on the value in the same block with no intervening
    ///    side effects (so checking `tag == objectTag` at load time cannot introduce spurious deopts),
    /// 3. The owning container is strongly rooted and no instruction anywhere along paths from the
    ///    definition to any instruction or deopt-snapshot use can overwrite the owner's slot/element
    ///    or clobber heap state.
    @discardableResult
    static func promoteBorrowedObjects(_ fn: inout IRFunction) -> Bool {
        // Precompute storage -> ownerArray map and snapshot-to-value membership.
        var storageOwnerArray: [Int: Int] = [:]
        var defBlockByVal: [Int: Int] = [:]
        var defLocByVal: [Int: (bIdx: Int, iIdx: Int)] = [:]
        var instUses: [Int: [(bIdx: Int, iIdx: Int)]] = [:]
        var snapUses: [Int: [(bIdx: Int, iIdx: Int)]] = [:]

        var snapValsCache: [Set<Int>] = Array(repeating: [], count: fn.deoptSnapshots.count)
        var slotWritebackValIDs = Set<Int>()
        for sID in 0..<fn.deoptSnapshots.count {
            var vals = Set<Int>()
            var cur: Int? = sID
            var steps = 0
            while let id = cur, steps <= fn.deoptSnapshots.count {
                let snap = fn.deoptSnapshots[id]
                for (_, v) in snap.liveRegisters { vals.insert(v.id) }
                for wb in snap.slotWritebacks {
                    vals.insert(wb.object.id)
                    vals.insert(wb.value.id)
                    slotWritebackValIDs.insert(wb.value.id)
                }
                cur = snap.callerSnapshotID
                steps += 1
            }
            snapValsCache[sID] = vals
        }

        for bIdx in fn.blocks.indices {
            let bID = fn.blocks[bIdx].id
            for (iIdx, inst) in fn.blocks[bIdx].instructions.enumerated() {
                if let res = inst.result {
                    defBlockByVal[res.id] = bID
                    defLocByVal[res.id] = (bIdx, iIdx)
                    if case .loadArrayStorage(let arr) = inst.op {
                        storageOwnerArray[res.id] = arr.id
                    }
                }
                for opnd in inst.op.operands {
                    instUses[opnd.id, default: []].append((bIdx, iIdx))
                }
                if let dID = inst.op.deoptID {
                    for vID in snapValsCache[dID] {
                        snapUses[vID, default: []].append((bIdx, iIdx))
                    }
                }
            }
        }

        func isBorrowSafeUse(_ op: IROp, valID: Int) -> Bool {
            switch op {
            case .guardObject, .guardShape, .guardProtoChain, .guardFunction, .guardNativeDirect,
                .guardDenseArray, .guardTypedArray, .guardPristineArrayIter,
                .checkShape, .isNullish, .isUndefined,
                .loadOwnSlot, .loadOwnSlotBorrowed, .loadProtoSlot, .loadProtoSlotBorrowed,
                .loadPolySlot, .loadArrayLength, .loadArrayStorage, .loadSuperBase:
                return true
            case .iterCloseFast(let iterVal, let nextOrPos, _):
                return iterVal.id == valID && nextOrPos.id != valID
            case .storeOwnSlot(let obj, _, let val, let newShapeID):
                return obj.id == valID && val.id != valID && newShapeID == nil
            case .loadEnvVar(_, _, _, _, let owner, _):
                return owner?.id == valID
            case .storeEnvVar(_, _, _, _, let val, let owner, _):
                return owner?.id == valID && val.id != valID
            case .getPrivate(_, _, let obj, let owner, _), .hasPrivate(_, _, let obj, let owner, _):
                return owner?.id == valID && obj.id != valID
            case .setPrivate(_, _, let obj, let val, let owner, _):
                return owner?.id == valID && obj.id != valID && val.id != valID
            default:
                return false
            }
        }

        func isObjectGuardOn(_ op: IROp, valID: Int) -> Bool {
            switch op {
            case .guardObject(let v, _), .guardShape(let v, _, _), .guardProtoChain(let v, _, _),
                .guardFunction(let v, _, _), .guardNativeDirect(let v, _, _),
                .guardDenseArray(let v, _), .guardTypedArray(let v, _, _),
                .guardPristineArrayIter(let v, _), .loadPolySlot(let v, _, _),
                .loadSuperBase(let v, _):
                return v.id == valID
            default:
                return false
            }
        }

        func effectHasSideEffect(_ eff: IRMemoryEffect) -> Bool {
            switch eff {
            case .none, .readHeap, .guardCheck: return false
            default: return true
            }
        }

        enum BorrowKind {
            case denseElem
            case slot(Int)
            case namedDynamic
            case privateField
        }

        func mutatesOwner(_ eff: IRMemoryEffect, kind: BorrowKind) -> Bool {
            switch kind {
            case .denseElem:
                switch eff {
                case .writeElement, .resizeArray, .clobberAll: return true
                default: return false
                }
            case .slot(let slot):
                switch eff {
                case .clobberAll: return true
                case .writeSlot(let s, let changesShape): return changesShape || s == slot
                default: return false
                }
            case .namedDynamic:
                switch eff {
                case .clobberAll: return true
                case .writeSlot(let s, let changesShape):
                    // `setPrivate` (`slot == -2, changesShape == false`) never mutates named properties.
                    return changesShape || s >= 0
                default: return false
                }
            case .privateField:
                switch eff {
                case .clobberAll: return true
                case .writeSlot(let s, let changesShape): return changesShape || s == -2
                default: return false
                }
            }
        }

        var promotedAny = false
        for bID in fn.rpoOrder {
            guard let bIdx = fn.blockIndex(for: bID) else { continue }
            let insns = fn.blocks[bIdx].instructions

            for iIdx in insns.indices {
                let inst = insns[iIdx]
                guard let res = inst.result, res.type.isTaggedCompatible else { continue }

                let borrowKind: BorrowKind
                let immediateOwnerID: Int
                let loadDeoptID: Int?
                switch inst.op {
                case .loadDenseElem(let storage, _, let dID):
                    guard let arrID = storageOwnerArray[storage.id] else { continue }
                    borrowKind = .denseElem
                    immediateOwnerID = arrID
                    loadDeoptID = dID
                case .loadOwnSlot(let obj, let slot):
                    borrowKind = .slot(slot)
                    immediateOwnerID = obj.id
                    loadDeoptID = nil
                case .loadProtoSlot(let obj, _, let slot):
                    borrowKind = .slot(slot)
                    immediateOwnerID = obj.id
                    loadDeoptID = nil
                case .loadNamedDynamic(let obj, _, _, _, let dID):
                    borrowKind = .namedDynamic
                    immediateOwnerID = obj.id
                    loadDeoptID = dID
                case .getPrivate(_, _, let obj, _, let dID):
                    borrowKind = .privateField
                    immediateOwnerID = obj.id
                    loadDeoptID = dID
                default:
                    continue
                }

                // Resolve root strongly-owned container (if immediateOwner is itself borrowed).
                var rootOwnerID = immediateOwnerID
                var ownerDepth = 0
                while let parent = fn.borrowedOwners[rootOwnerID], ownerDepth < 8 {
                    rootOwnerID = parent
                    ownerDepth += 1
                }
                guard rootOwnerID < fn.values.count, fn.values[rootOwnerID].type.isTaggedCompatible else {
                    continue
                }
                // Check that `res` has at least one instruction use, is not materialized as a
                // slotWriteback value, and every use is borrow-safe.
                let uses = instUses[res.id] ?? []
                guard !uses.isEmpty, !slotWritebackValIDs.contains(res.id) else { continue }
                guard
                    uses.allSatisfy({ loc in
                        isBorrowSafeUse(fn.blocks[loc.bIdx].instructions[loc.iIdx].op, valID: res.id)
                    })
                else { continue }

                // Require an unconditional object guard on `res` along a side-effect-free path
                // starting after `iIdx` (following unconditional single-target `.jump` fallthroughs,
                // e.g. `iteratorNext` `stepBID -> fallIR`) so tag-checking at load cannot introduce
                // spurious deopts.
                var foundUnconditionalGuard = false
                var scanBIdx = bIdx
                var scanStart = iIdx + 1
                var visitedScanBlocks = Set<Int>([bID])
                outerGuardScan: while true {
                    let sInsns = fn.blocks[scanBIdx].instructions
                    var hitSideEffect = false
                    for k in scanStart..<sInsns.count {
                        let kInst = sInsns[k]
                        if isObjectGuardOn(kInst.op, valID: res.id) {
                            foundUnconditionalGuard = true
                            break outerGuardScan
                        }
                        if effectHasSideEffect(kInst.op.memoryEffect) {
                            hitSideEffect = true
                            break
                        }
                    }
                    if hitSideEffect { break }
                    if let term = sInsns.last, case .jump(let targetID) = term.op,
                        visitedScanBlocks.insert(targetID).inserted,
                        let nextBIdx = fn.blockIndex(for: targetID)
                    {
                        scanBIdx = nextBIdx
                        scanStart = 0
                    } else {
                        break
                    }
                }
                // If no straight-line unconditional object guard was found, still allow
                // speculative borrowing for `.loadDenseElem` on first compile when `res` has
                // at least one object guard use (e.g. `const a = arr[i]; for (j...) a.x`).
                if !foundUnconditionalGuard {
                    if case .loadDenseElem = inst.op,
                        fn.rootCode.tier2DeoptCount == 0,
                        uses.contains(where: { loc in
                            isObjectGuardOn(
                                fn.blocks[loc.bIdx].instructions[loc.iIdx].op,
                                valID: res.id
                            )
                        })
                    {
                        foundUnconditionalGuard = true
                    }
                }
                guard foundUnconditionalGuard else { continue }

                // Find a safe pre-load `deoptID` (must NOT reference `res` in its snapshot chain).
                let chosenDeoptID: Int
                if let dID = loadDeoptID, !snapValsCache[dID].contains(res.id) {
                    chosenDeoptID = dID
                } else {
                    // For `loadOwnSlot` / `loadProtoSlot`, look backwards (then forwards) in the
                    // same block for a guard on the same bytecode word with no intervening side effects.
                    var found: Int? = nil
                    var k = iIdx - 1
                    while k >= 0 {
                        let kInst = insns[k]
                        if effectHasSideEffect(kInst.op.memoryEffect) { break }
                        if kInst.bytecodeWord == inst.bytecodeWord, let dID = kInst.op.deoptID,
                            !snapValsCache[dID].contains(res.id)
                        {
                            found = dID
                            break
                        }
                        k -= 1
                    }
                    if found == nil {
                        for k2 in (iIdx + 1)..<insns.count {
                            let kInst = insns[k2]
                            if kInst.bytecodeWord == inst.bytecodeWord, let dID = kInst.op.deoptID,
                                !snapValsCache[dID].contains(res.id)
                            {
                                found = dID
                                break
                            }
                            if effectHasSideEffect(kInst.op.memoryEffect) { break }
                        }
                    }
                    guard let dID = found else { continue }
                    chosenDeoptID = dID
                }

                // Verify owner immutability along ALL paths from `(bIdx, iIdx)` to every
                // instruction use and deopt-snapshot use of `res`.
                let allUseLocs = uses + (snapUses[res.id] ?? [])
                let sameBlockOnly = allUseLocs.allSatisfy { $0.bIdx == bIdx }
                var safeLifetime = true
                if sameBlockOnly {
                    let maxIdx = allUseLocs.map(\.iIdx).max() ?? iIdx
                    if maxIdx < iIdx {
                        // A use earlier in the same block implies a self-loop backedge.
                        for k in insns.indices where mutatesOwner(insns[k].op.memoryEffect, kind: borrowKind)
                        {
                            safeLifetime = false
                            break
                        }
                    } else {
                        for k in (iIdx + 1)..<maxIdx {
                            if mutatesOwner(insns[k].op.memoryEffect, kind: borrowKind) {
                                safeLifetime = false
                                break
                            }
                        }
                    }
                } else {
                    // Multi-block: backward reachability from all use blocks stopping at `bID`.
                    var regionBlocks = Set<Int>([bID])
                    var defBlockHasLoopUse = false
                    var worklist: [Int] = []
                    for loc in allUseLocs {
                        let uBID = fn.blocks[loc.bIdx].id
                        if regionBlocks.insert(uBID).inserted {
                            worklist.append(uBID)
                        } else if uBID == bID && loc.iIdx <= iIdx {
                            defBlockHasLoopUse = true
                            for pred in fn.blocks[bIdx].predecessors {
                                if regionBlocks.insert(pred).inserted {
                                    worklist.append(pred)
                                }
                            }
                        }
                    }
                    while let curID = worklist.popLast() {
                        guard let cIdx = fn.blockIndex(for: curID) else { continue }
                        for pred in fn.blocks[cIdx].predecessors {
                            if pred == bID { continue }
                            if regionBlocks.insert(pred).inserted {
                                worklist.append(pred)
                            }
                        }
                    }
                    for rBID in regionBlocks {
                        guard let rIdx = fn.blockIndex(for: rBID) else { continue }
                        let rInsns = fn.blocks[rIdx].instructions
                        let startK = (rBID == bID && !defBlockHasLoopUse) ? (iIdx + 1) : 0
                        for k in startK..<rInsns.count {
                            if mutatesOwner(rInsns[k].op.memoryEffect, kind: borrowKind) {
                                safeLifetime = false
                                break
                            }
                        }
                        if !safeLifetime { break }
                    }
                }
                guard safeLifetime else { continue }

                // Promote!
                let newOp: IROp
                switch inst.op {
                case .loadDenseElem(let s, let idx, _):
                    newOp = .loadDenseElemBorrowed(storage: s, index: idx, deoptID: chosenDeoptID)
                case .loadOwnSlot(let o, let slot):
                    newOp = .loadOwnSlotBorrowed(object: o, slot: slot, deoptID: chosenDeoptID)
                case .loadProtoSlot(let o, let dep, let slot):
                    newOp = .loadProtoSlotBorrowed(
                        object: o,
                        depth: dep,
                        slot: slot,
                        deoptID: chosenDeoptID
                    )
                case .loadNamedDynamic, .getPrivate:
                    newOp = inst.op
                default:
                    continue
                }
                fn.blocks[bIdx].instructions[iIdx].op = newOp
                fn.blocks[bIdx].instructions[iIdx].result = IRValue(id: res.id, type: .borrowedObj)
                fn.values[res.id].type = .borrowedObj
                fn.borrowedOwners[res.id] = rootOwnerID
                promotedAny = true
            }
        }

        if promotedAny {
            fn.syncValueTypes()
            // Remove now-redundant `guardObject` on `.borrowedObj` values.
            for bIdx in fn.blocks.indices {
                fn.blocks[bIdx].instructions.removeAll { inst in
                    if case .guardObject(let v, _) = inst.op, v.type == .borrowedObj {
                        return true
                    }
                    return false
                }
            }
        }
        return promotedAny
    }

    /// Sinks pure boxing ops (`box.i32`, `box.f64`, `box.bool`) out of loops when their result
    /// is never captured by any deopt snapshot and all instruction uses lie in a single dominated
    /// colder block (`target.loopDepth < def.loopDepth`). Eliminates hot-loop boxing for values
    /// only needed on loop exit (e.g. promoted slot writebacks or post-loop return values).
    static func sinkBoxesToColdExits(_ fn: inout IRFunction) {
        guard !fn.loops.isEmpty else { return }
        var hasLoopBox = false
        for blk in fn.blocks where blk.loopDepth > 0 {
            for inst in blk.instructions {
                switch inst.op {
                case .boxInt32, .boxFloat64, .boxBool:
                    hasLoopBox = true
                default:
                    break
                }
            }
            if hasLoopBox { break }
        }
        guard hasLoopBox else { return }
        fn.ensureCFGAndLoops()

        var snapUsedIDs = Set<Int>()
        for snap in fn.deoptSnapshots {
            for v in snap.liveRegisters.values { snapUsedIDs.insert(v.id) }
            for wb in snap.slotWritebacks {
                snapUsedIDs.insert(wb.object.id)
                snapUsedIDs.insert(wb.value.id)
            }
        }

        var useBlocks: [Int: Set<Int>] = [:]
        var phiUsedIDs = Set<Int>()
        for blk in fn.blocks {
            for inst in blk.instructions {
                if inst.op.isPhi {
                    for opnd in inst.op.operands {
                        phiUsedIDs.insert(opnd.id)
                        useBlocks[opnd.id, default: []].insert(blk.id)
                    }
                } else {
                    for opnd in inst.op.operands {
                        useBlocks[opnd.id, default: []].insert(blk.id)
                    }
                }
            }
        }

        var sunkIntoBlock: [Int: [IRInstruction]] = [:]
        for bIdx in fn.blocks.indices {
            let defBID = fn.blocks[bIdx].id
            let defDepth = fn.blocks[bIdx].loopDepth
            guard defDepth > 0 else { continue }
            var kept: [IRInstruction] = []
            kept.reserveCapacity(fn.blocks[bIdx].instructions.count)
            for inst in fn.blocks[bIdx].instructions {
                var sunk = false
                switch inst.op {
                case .boxInt32, .boxFloat64, .boxBool:
                    if let res = inst.result,
                        !snapUsedIDs.contains(res.id),
                        !phiUsedIDs.contains(res.id),
                        let uBlocks = useBlocks[res.id],
                        uBlocks.count == 1,
                        let targetBID = uBlocks.first,
                        targetBID != defBID,
                        let tIdx = fn.blockIndex(for: targetBID),
                        fn.blocks[tIdx].loopDepth < defDepth,
                        fn.dominates(defBID, targetBID)
                    {
                        sunkIntoBlock[targetBID, default: []].append(inst)
                        sunk = true
                    }
                default:
                    break
                }
                if !sunk { kept.append(inst) }
            }
            if kept.count != fn.blocks[bIdx].instructions.count {
                fn.blocks[bIdx].instructions = kept
            }
        }

        guard !sunkIntoBlock.isEmpty else { return }
        for (targetBID, moved) in sunkIntoBlock {
            guard let tIdx = fn.blockIndex(for: targetBID) else { continue }
            let insns = fn.blocks[tIdx].instructions
            var insertIdx = 0
            while insertIdx < insns.count && insns[insertIdx].op.isPhi {
                insertIdx += 1
            }
            fn.blocks[tIdx].instructions.insert(contentsOf: moved, at: insertIdx)
        }
    }

    /// Eliminates dead pure instructions and compacts unreferenced deopt snapshots.
    static func deadCodeElimination(_ fn: inout IRFunction) {
        var changed = true
        while changed {
            changed = false
            Tier2IRBuilder.eliminateTrivialPhis(&fn)

            // Map every SSA value ID -> defining instruction location
            var defLoc: [Int: (bIdx: Int, iIdx: Int)] = [:]
            for bIdx in fn.blocks.indices {
                for (iIdx, inst) in fn.blocks[bIdx].instructions.enumerated() {
                    if let res = inst.result { defLoc[res.id] = (bIdx, iIdx) }
                }
            }

            // Mark live instructions backwards from side-effecting roots and their snapshot chains
            var liveInst = Set<Int>()
            var worklist: [(bIdx: Int, iIdx: Int)] = []

            func markInst(_ bIdx: Int, _ iIdx: Int) {
                let code = bIdx * 1_000_000 + iIdx
                if liveInst.insert(code).inserted {
                    worklist.append((bIdx, iIdx))
                }
            }

            func markValue(_ v: IRValue) {
                if let loc = defLoc[v.id] { markInst(loc.bIdx, loc.iIdx) }
            }

            var visitedSnaps = Set<Int>()
            func markSnapshotChain(_ startID: Int) {
                var cur: Int? = startID
                var steps = 0
                while let id = cur, steps <= fn.deoptSnapshots.count {
                    if !visitedSnaps.insert(id).inserted { break }
                    let snap = fn.deoptSnapshots[id]
                    for (_, v) in snap.liveRegisters { markValue(v) }
                    for wb in snap.slotWritebacks {
                        markValue(wb.object)
                        markValue(wb.value)
                    }
                    cur = snap.callerSnapshotID
                    steps += 1
                }
            }

            for bIdx in fn.blocks.indices {
                for (iIdx, inst) in fn.blocks[bIdx].instructions.enumerated() {
                    if inst.op.hasSideEffects {
                        markInst(bIdx, iIdx)
                    }
                }
            }

            while let (bIdx, iIdx) = worklist.popLast() {
                let inst = fn.blocks[bIdx].instructions[iIdx]
                for opnd in inst.op.operands { markValue(opnd) }
                if let deoptID = inst.op.deoptID { markSnapshotChain(deoptID) }
            }

            // Sweep unmarked instructions
            for bIdx in fn.blocks.indices {
                let beforeCount = fn.blocks[bIdx].instructions.count
                var kept: [IRInstruction] = []
                kept.reserveCapacity(beforeCount)
                for (iIdx, inst) in fn.blocks[bIdx].instructions.enumerated() {
                    if liveInst.contains(bIdx * 1_000_000 + iIdx) {
                        kept.append(inst)
                    }
                }
                if kept.count != beforeCount {
                    fn.blocks[bIdx].instructions = kept
                    changed = true
                }
            }
        }

        compactDeoptSnapshots(&fn)
        fn.ensureCFGAndLoops()
    }

    /// Compacts `fn.deoptSnapshots` to keep only snapshots referenced by live instructions
    /// (and their `callerSnapshotID` chains), remapping all `deoptID` and `callerSnapshotID` indices.
    private static func compactDeoptSnapshots(_ fn: inout IRFunction) {
        var reachable = Set<Int>()
        func markChain(_ startID: Int) {
            var cur: Int? = startID
            var steps = 0
            while let id = cur, steps <= fn.deoptSnapshots.count {
                if !reachable.insert(id).inserted { break }
                cur = fn.deoptSnapshots[id].callerSnapshotID
                steps += 1
            }
        }

        for block in fn.blocks {
            for inst in block.instructions {
                if let dID = inst.op.deoptID { markChain(dID) }
            }
        }

        // Preserve root-level loop header `entrySnapshotID`s for Tier-2 OSR entry generation,
        // pruning any register bindings whose defining SSA value was eliminated by DCE.
        var definedValues = Set<Int>()
        for block in fn.blocks {
            for inst in block.instructions {
                if let res = inst.result { definedValues.insert(res.id) }
            }
        }
        let rootLoopHeaders = Set(fn.loops.map(\.headerBlockID))
        var preservedHeaderSnaps = Set<Int>()
        for bIdx in fn.blocks.indices {
            let block = fn.blocks[bIdx]
            if rootLoopHeaders.contains(block.id),
                let eid = block.entrySnapshotID,
                eid < fn.deoptSnapshots.count,
                fn.deoptSnapshots[eid].inlineDepth == 0
            {
                preservedHeaderSnaps.insert(eid)
                markChain(eid)
            }
        }

        // Clear stale `entrySnapshotID` references if not kept
        for bIdx in fn.blocks.indices {
            if let eid = fn.blocks[bIdx].entrySnapshotID, !reachable.contains(eid) {
                fn.blocks[bIdx].entrySnapshotID = nil
            }
        }

        let sortedIDs = reachable.sorted()
        var remap: [Int: Int] = [:]
        for (newID, oldID) in sortedIDs.enumerated() {
            remap[oldID] = newID
        }

        var compacted: [IRDeoptSnapshot] = []
        compacted.reserveCapacity(sortedIDs.count)
        for oldID in sortedIDs {
            let old = fn.deoptSnapshots[oldID]
            let liveRegs: [Int: IRValue]
            if preservedHeaderSnaps.contains(oldID) {
                liveRegs = old.liveRegisters.filter { definedValues.contains($0.value.id) }
            } else {
                liveRegs = old.liveRegisters
            }
            compacted.append(
                IRDeoptSnapshot(
                    id: remap[oldID]!,
                    calleeCode: old.calleeCode,
                    resumeWord: old.resumeWord,
                    resultReg: old.resultReg,
                    callerSnapshotID: old.callerSnapshotID.map { remap[$0]! },
                    liveRegisters: liveRegs,
                    postCallLiveRegs: old.postCallLiveRegs,
                    inlineDepth: old.inlineDepth,
                    slotWritebacks: old.slotWritebacks
                )
            )
        }
        fn.deoptSnapshots = compacted

        for bIdx in fn.blocks.indices {
            if let eid = fn.blocks[bIdx].entrySnapshotID {
                fn.blocks[bIdx].entrySnapshotID = remap[eid]
            }
            for iIdx in fn.blocks[bIdx].instructions.indices {
                if let dID = fn.blocks[bIdx].instructions[iIdx].op.deoptID {
                    fn.blocks[bIdx].instructions[iIdx].op.setDeoptID(remap[dID]!)
                }
            }
        }
    }

    private static func evalCmp<T: Comparable>(_ op: IRCompareOp, _ a: T, _ b: T) -> Bool {
        switch op {
        case .lt: return a < b
        case .le: return a <= b
        case .gt: return a > b
        case .ge: return a >= b
        case .eq: return a == b
        case .ne: return a != b
        }
    }
}

extension Optional where Wrapped == Tier2Optimizer.KnownScalar {
    fileprivate var isInt32: Bool {
        if case .int32 = self { return true }
        return false
    }

    fileprivate var isNumeric: Bool {
        switch self {
        case .int32, .float64: return true
        default: return false
        }
    }

    fileprivate var isBool: Bool {
        if case .bool = self { return true }
        return false
    }
}
