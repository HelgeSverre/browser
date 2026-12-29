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
        var maxInlinedOps: Int = 220
        var maxSelfInlineOps: Int = 80
        var verifyEachPass: Bool = false

        init(
            maxInlineDepth: Int = 4,
            maxInlinedOps: Int = 220,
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
        options: Options = Options()
    ) {
        // Pass 1: Speculative Inlining
        inlineSpeculative(&fn, feedback: feedback, options: options)

        // Pass 2: Type Specialization & Box/Unbox Peephole
        specializeTypesAndPeephole(&fn, feedback: feedback)

        // Early Scalar Replacement so `[a, b] = [b, a]` inside loops exposes unboxed phis and
        // removes iterator clobbers before GVN/LICM.
        if scalarReplaceAllocArray2(&fn) {
            specializeTypesAndPeephole(&fn, feedback: feedback)
        }

        // Pass 3: Dominator-Based GVN & Redundant Guard/Load Elimination
        gvnAndRedundantElim(&fn)

        // Post-GVN peephole: store-to-load forwarding exposes `unbox(box(x))`, `guard(box(x))`,
        // and constant-folded nullish/branch checks.
        if boxUnboxAndConstantPeephole(&fn) {
            _ = boxUnboxAndConstantPeephole(&fn)
            Tier2IRBuilder.eliminateTrivialPhis(&fn)
        }

        // Pass 4: Loop-Invariant Code Motion (LICM)
        hoistLoopInvariants(&fn)

        // Pass 5: Final Scalar Replacement, Peephole, DCE & Snapshot Compaction
        if scalarReplaceAllocArray2(&fn) {
            specializeTypesAndPeephole(&fn, feedback: feedback)
        }
        deadCodeElimination(&fn)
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

        if scalarReplaceAllocArray2(&fn) {
            specializeTypesAndPeephole(&fn, feedback: feedback)
            try IRVerifier.verify(fn)
        }

        gvnAndRedundantElim(&fn)
        try IRVerifier.verify(fn)

        if boxUnboxAndConstantPeephole(&fn) {
            _ = boxUnboxAndConstantPeephole(&fn)
            Tier2IRBuilder.eliminateTrivialPhis(&fn)
            try IRVerifier.verify(fn)
        }

        hoistLoopInvariants(&fn)
        try IRVerifier.verify(fn)

        if scalarReplaceAllocArray2(&fn) {
            specializeTypesAndPeephole(&fn, feedback: feedback)
            try IRVerifier.verify(fn)
        }
        deadCodeElimination(&fn)
        try IRVerifier.verify(fn)
    }

    // MARK: - Pass 1: Speculative Inlining

    static func inlineSpeculative(
        _ fn: inout IRFunction,
        feedback: (any Tier2IRFeedback)?,
        options: Options = Options()
    ) {
        var totalInlinedOps = 0
        var madeProgress = true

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
                    default:
                        site = nil
                    }

                    guard let site else { continue }
                    guard isInlinableCallee(site.calleeCode) else { continue }

                    let callSnap = fn.deoptSnapshots[site.deoptID]
                    guard callSnap.inlineDepth < options.maxInlineDepth else { continue }

                    // Recursion check: allow non-recursive calls or 1-level direct self-inline at
                    // root depth; disallow mutual recursion inside already-inlined frames.
                    let activeOccurrences = activeCalleeOccurrences(
                        of: site.calleeCode,
                        startingAt: site.deoptID,
                        in: fn
                    )
                    guard activeOccurrences == 0 || (activeOccurrences == 1 && callSnap.inlineDepth == 0)
                    else { continue }

                    let calleeFeedback = feedback?.calleeFeedback(for: site.calleeCode)
                    guard
                        case .success(let calleeIR) = Tier2IRBuilder.build(
                            code: site.calleeCode,
                            feedback: calleeFeedback
                        )
                    else {
                        continue
                    }

                    let calleeOps = calleeIR.blocks.reduce(0) { $0 + $1.instructions.count }
                    if activeOccurrences == 1 && calleeOps > options.maxSelfInlineOps {
                        continue
                    }
                    if totalInlinedOps + calleeOps > options.maxInlinedOps {
                        continue
                    }
                    // Reject inlining a non-self callee that reads a lexical closure variable
                    // (since `rFrame->scope` during execution is the root caller's scope, not the
                    // callee's closure). Global `loadEnvVar` and self-inlining stay valid.
                    if site.calleeCode !== fn.rootCode {
                        let hasLexicalEnvVar = calleeIR.blocks.contains { blk in
                            blk.instructions.contains {
                                if case .loadEnvVar(_, _, let isGlobal, _, _) = $0.op {
                                    return !isGlobal
                                }
                                return false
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
                    fn.recomputeCFGAndLoops()
                    madeProgress = true
                    break outer
                }
            }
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
    }

    static func isInlinableCallee(_ code: JSBytecode) -> Bool {
        guard code.wordCount <= 120,
            code.isCalledPlainlyOnObjects && !code.entry.isAsync && !code.entry.isGenerator
                && !code.entry.isAsyncGenerator && code.environment == nil
        else { return false }
        var w = 0
        while w < code.wordCount {
            guard let insn = code.instruction(at: w) else { return false }
            switch insn.opcode {
            case .pushWith, .beginClass, .finishClass, .classKey,
                .getSuperBase, .getSuperConstructor, .getSuperNamed, .getSuper, .setSuper,
                .bindThis, .bindOuterThis,
                .throw, .newObject, .newObjectFromPlan, .newArray, .construct:
                return false
            default:
                break
            }
            w = insn.end
        }
        return true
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
                    } else if pIdx >= 0 && pIdx < site.args.count {
                        valueMap[res.id] = site.args[pIdx]
                    } else {
                        valueMap[res.id] = getUndef()
                    }
                } else {
                    valueMap[res.id] = fn.allocateValue(type: res.type)
                }
            }
        }

        // Phase B: Clone callee deopt snapshots and link into nested caller snapshot chain
        var snapMap: [Int: Int] = [:]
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
            if unboxTypedPhis(&fn) { changed = true }
            if boxUnboxAndConstantPeephole(&fn) { changed = true }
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
                    if (ka.isInt32 && kb.isInt32) || mask.isOnlyInt32 {
                        let la = unboxToI32(a, deoptID: deoptID)
                        let lb = unboxToI32(b, deoptID: deoptID)
                        let raw = fn.allocateValue(type: .int32)
                        newInsns.append(
                            IRInstruction(result: raw, op: .remI32(la, lb, deoptID: deoptID), bytecodeWord: w)
                        )
                        newInsns.append(IRInstruction(result: res, op: .boxInt32(raw), bytecodeWord: w))
                        changed = true
                    } else if (ka.isNumeric && kb.isNumeric) || mask.isOnlyNumber {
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

                case .genericNeg(let a, let deoptID):
                    let ka = knownScalar(of: a, defs: defs)
                    let mask = maskFor(deoptID)
                    if ka.isInt32 || mask.isOnlyInt32 {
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
                    if (ka.isInt32 && kb.isInt32) || mask.isOnlyInt32 {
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
                    if case .boxFloat64(let rawF) = defOp(of: rv) {
                        fn.blocks[bIdx].instructions[i].op = .guardInt32(resolve(rawF), deoptID: deoptID)
                        changed = true
                    }
                case .guardNumber(let v, _):
                    let rv = resolve(v)
                    if rv.type == .int32 || rv.type == .float64 || knownScalar(of: rv, defs: defs).isNumeric {
                        fn.blocks[bIdx].instructions.remove(at: i)
                        changed = true
                        continue
                    }
                case .guardBool(let v, _):
                    let rv = resolve(v)
                    if rv.type == .bool || knownScalar(of: rv, defs: defs).isBool {
                        fn.blocks[bIdx].instructions.remove(at: i)
                        changed = true
                        continue
                    }
                case .guardObject(let v, _):
                    if resolve(v).type == .object {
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
                case .branch(let cond, let tTarget, let fTarget):
                    if case .constBool(let flag) = defOp(of: cond) {
                        fn.blocks[bIdx].instructions[i].op = .jump(target: flag ? tTarget : fTarget)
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
                case .unboxInt32(let v, let deoptID):
                    if case .boxInt32(let raw) = defOp(of: v) {
                        replacement = resolve(raw)
                    } else if case .boxFloat64(let rawF) = defOp(of: v) {
                        rewriteOp = .f64ToI32(resolve(rawF), deoptID: deoptID)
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
                    switch defOp(of: v) {
                    case .constUndefined, .constNull:
                        rewriteOp = .constBool(true)
                    case .boxInt32, .boxFloat64, .boxBool, .constString, .allocArray2, .charFromCode:
                        rewriteOp = .constBool(false)
                    default:
                        break
                    }
                case .isUndefined(let v):
                    switch defOp(of: v) {
                    case .constUndefined:
                        rewriteOp = .constBool(true)
                    case .constNull, .boxInt32, .boxFloat64, .boxBool, .constString, .allocArray2,
                        .charFromCode:
                        rewriteOp = .constBool(false)
                    default:
                        break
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
                case .remI32(let a, let b, _):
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
        }
        if foldedBranch {
            fn.recomputeCFGAndLoops()
        }
        return changed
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
                    } else if let ks = knownScalar(of: edge.value, defs: defs) {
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
                    switch knownScalar(of: edge.value, defs: defs)! {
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
        }

        return true
    }

    // MARK: - Pass 3: Dominator-Based GVN & Redundant Guard/Load Elimination

    private struct BlockMemorySummary {
        var clobberAll: Bool = false
        var changesShape: Bool = false
        var writtenSlots: Set<Int> = []
        var writesElement: Bool = false

        mutating func merge(_ other: BlockMemorySummary) {
            clobberAll = clobberAll || other.clobberAll
            changesShape = changesShape || other.changesShape
            writtenSlots.formUnion(other.writtenSlots)
            writesElement = writesElement || other.writesElement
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
        var typedArrayGuards: [Int: JSTypedElementKind] = [:]
        var boundsGuards: Set<BoundsKey> = []
        var arrayIterIntact: Bool = false
        var slotLoads: [SlotKey: IRValue] = [:]
        var protoSlotLoads: [ProtoSlotKey: IRValue] = [:]
        var arrayLengthLoads: [Int: IRValue] = [:]
        var arrayStorageLoads: [Int: IRValue] = [:]
        var envVarLoads: [EnvVarKey: IRValue] = [:]

        mutating func apply(_ summary: BlockMemorySummary) {
            if summary.clobberAll {
                shapeGuards.removeAll()
                protoChainGuards.removeAll()
                denseArrayGuards.removeAll()
                typedArrayGuards.removeAll()
                boundsGuards.removeAll()
                arrayIterIntact = false
                slotLoads.removeAll()
                protoSlotLoads.removeAll()
                arrayLengthLoads.removeAll()
                arrayStorageLoads.removeAll()
                envVarLoads.removeAll()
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
        }
    }

    private struct EnvVarKey: Hashable {
        let codeID: ObjectIdentifier
        let varOffset: Int
        let isGlobal: Bool
        let globalSlot: Int32
    }

    static func gvnAndRedundantElim(_ fn: inout IRFunction) {
        guard !fn.blocks.isEmpty else { return }
        fn.recomputeCFGAndLoops()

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
        var stack:
            [(
                blockID: Int,
                pure: [PureGVNKey: IRValue],
                imm: Set<ImmutableGuardKey>,
                heap: HeapGVNState
            )] = [(fn.blocks[0].id, [:], [], HeapGVNState())]

        while let entry = stack.popLast() {
            let blockID = entry.blockID
            guard let bIdx = fn.blockIndex(for: blockID) else { continue }
            var pure = entry.pure
            var imm = entry.imm
            var heap = entry.heap

            var i = 0
            while i < fn.blocks[bIdx].instructions.count {
                let inst = fn.blocks[bIdx].instructions[i]

                // 1. Redundant guard elimination
                switch inst.op {
                case .guardInt32(let v, _):
                    let key = ImmutableGuardKey.int32(v.id)
                    if imm.contains(key) {
                        fn.blocks[bIdx].instructions.remove(at: i)
                        continue
                    }
                    imm.insert(key)
                    imm.insert(.number(v.id))
                    i += 1
                    continue

                case .guardNumber(let v, _):
                    let key = ImmutableGuardKey.number(v.id)
                    if imm.contains(key) {
                        fn.blocks[bIdx].instructions.remove(at: i)
                        continue
                    }
                    imm.insert(key)
                    i += 1
                    continue

                case .guardBool(let v, _):
                    let key = ImmutableGuardKey.bool(v.id)
                    if imm.contains(key) {
                        fn.blocks[bIdx].instructions.remove(at: i)
                        continue
                    }
                    imm.insert(key)
                    i += 1
                    continue

                case .guardObject(let v, _):
                    let key = ImmutableGuardKey.object(v.id)
                    if imm.contains(key) {
                        fn.blocks[bIdx].instructions.remove(at: i)
                        continue
                    }
                    imm.insert(key)
                    i += 1
                    continue

                case .guardString(let v, _):
                    let key = ImmutableGuardKey.string(v.id)
                    if imm.contains(key) {
                        fn.blocks[bIdx].instructions.remove(at: i)
                        continue
                    }
                    imm.insert(key)
                    i += 1
                    continue

                case .guardFunction(let v, let code, _):
                    let key = ImmutableGuardKey.function(v.id, ObjectIdentifier(code))
                    if imm.contains(key) {
                        fn.blocks[bIdx].instructions.remove(at: i)
                        continue
                    }
                    imm.insert(key)
                    imm.insert(.object(v.id))
                    i += 1
                    continue

                case .guardNativeDirect(let v, let directPtr, _):
                    let key = ImmutableGuardKey.nativeDirect(v.id, directPtr)
                    if imm.contains(key) {
                        fn.blocks[bIdx].instructions.remove(at: i)
                        continue
                    }
                    imm.insert(key)
                    imm.insert(.object(v.id))
                    i += 1
                    continue

                case .guardShape(let obj, let shapeID, _):
                    if heap.shapeGuards[obj.id] == shapeID {
                        fn.blocks[bIdx].instructions.remove(at: i)
                        continue
                    }
                    heap.shapeGuards[obj.id] = shapeID
                    imm.insert(.object(obj.id))
                    i += 1
                    continue

                case .guardProtoChain(let obj, let entry, _):
                    if heap.protoChainGuards[obj.id]?.contains(entry) == true {
                        fn.blocks[bIdx].instructions.remove(at: i)
                        continue
                    }
                    heap.protoChainGuards[obj.id, default: []].insert(entry)
                    heap.shapeGuards[obj.id] = entry.receiverShapeID
                    imm.insert(.object(obj.id))
                    i += 1
                    continue

                case .guardDenseArray(let arr, _):
                    if heap.denseArrayGuards.contains(arr.id) {
                        fn.blocks[bIdx].instructions.remove(at: i)
                        continue
                    }
                    heap.denseArrayGuards.insert(arr.id)
                    imm.insert(.object(arr.id))
                    i += 1
                    continue

                case .guardTypedArray(let arr, let kind, _):
                    if heap.typedArrayGuards[arr.id] == kind {
                        fn.blocks[bIdx].instructions.remove(at: i)
                        continue
                    }
                    heap.typedArrayGuards[arr.id] = kind
                    imm.insert(.object(arr.id))
                    i += 1
                    continue

                case .guardBounds(let idx, let len, _):
                    let key = BoundsKey(idxID: idx.id, lenID: len.id)
                    if heap.boundsGuards.contains(key) {
                        fn.blocks[bIdx].instructions.remove(at: i)
                        continue
                    }
                    heap.boundsGuards.insert(key)
                    i += 1
                    continue

                case .guardArrayIteratorIntact:
                    if heap.arrayIterIntact {
                        fn.blocks[bIdx].instructions.remove(at: i)
                        continue
                    }
                    heap.arrayIterIntact = true
                    i += 1
                    continue

                // 2. Redundant heap load elimination & store-to-load forwarding
                case .loadOwnSlot(let obj, let slot):
                    if let res = inst.result {
                        let key = SlotKey(objID: obj.id, slot: slot)
                        if let existing = heap.slotLoads[key] {
                            fn.blocks[bIdx].instructions.remove(at: i)
                            fn.replaceAllUses(of: res.id, with: existing)
                            continue
                        }
                        heap.slotLoads[key] = res
                    }
                    i += 1
                    continue

                case .loadProtoSlot(let obj, let depth, let slot):
                    if let res = inst.result {
                        let key = ProtoSlotKey(objID: obj.id, depth: depth, slot: slot)
                        if let existing = heap.protoSlotLoads[key] {
                            fn.blocks[bIdx].instructions.remove(at: i)
                            fn.replaceAllUses(of: res.id, with: existing)
                            continue
                        }
                        heap.protoSlotLoads[key] = res
                    }
                    i += 1
                    continue

                case .storeOwnSlot(let obj, let slot, let val, let newShapeID):
                    if let newShapeID {
                        heap.shapeGuards.removeAll()
                        heap.protoChainGuards.removeAll()
                        heap.slotLoads.removeAll()
                        heap.protoSlotLoads.removeAll()
                        heap.shapeGuards[obj.id] = newShapeID
                    } else {
                        heap.slotLoads = heap.slotLoads.filter { $0.key.slot != slot }
                        heap.protoSlotLoads = heap.protoSlotLoads.filter { $0.key.slot != slot }
                    }
                    heap.slotLoads[SlotKey(objID: obj.id, slot: slot)] = val
                    i += 1
                    continue

                case .loadArrayLength(let arr):
                    if let res = inst.result {
                        if let existing = heap.arrayLengthLoads[arr.id] {
                            fn.blocks[bIdx].instructions.remove(at: i)
                            fn.replaceAllUses(of: res.id, with: existing)
                            continue
                        }
                        heap.arrayLengthLoads[arr.id] = res
                    }
                    i += 1
                    continue

                case .loadArrayStorage(let arr):
                    if let res = inst.result {
                        if let existing = heap.arrayStorageLoads[arr.id] {
                            fn.blocks[bIdx].instructions.remove(at: i)
                            fn.replaceAllUses(of: res.id, with: existing)
                            continue
                        }
                        heap.arrayStorageLoads[arr.id] = res
                    }
                    i += 1
                    continue

                case .loadEnvVar(let vCode, let varOffset, let isGlobal, let globalSlot, _):
                    if let res = inst.result {
                        let key = EnvVarKey(
                            codeID: ObjectIdentifier(vCode),
                            varOffset: varOffset,
                            isGlobal: isGlobal,
                            globalSlot: globalSlot
                        )
                        if let existing = heap.envVarLoads[key] {
                            fn.blocks[bIdx].instructions.remove(at: i)
                            fn.replaceAllUses(of: res.id, with: existing)
                            continue
                        }
                        heap.envVarLoads[key] = res
                    }
                    i += 1
                    continue

                default:
                    break
                }

                // 3. Pure GVN
                if let res = inst.result, let key = pureGVNKey(for: inst.op) {
                    if let existing = pure[key] {
                        fn.blocks[bIdx].instructions.remove(at: i)
                        fn.replaceAllUses(of: res.id, with: existing)
                        continue
                    }
                    pure[key] = res
                }

                // 4. Apply clobber effects
                if inst.op.memoryEffect == .clobberAll {
                    heap.apply(BlockMemorySummary(clobberAll: true))
                }
                i += 1
            }

            // Push dominator-tree children in reverse order so the stack visits them in preorder.
            let children = fn.blocks[bIdx].dominatorChildren
            for childID in children.reversed() {
                let cIdx = fn.blockIndex(for: childID)!
                var childHeap = heap
                if fn.blocks[cIdx].predecessors.count > 1 {
                    let intervening = interveningEffects(from: blockID, to: childID)
                    childHeap.apply(intervening)
                }
                stack.append((childID, pure, imm, childHeap))
            }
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

    static func hoistLoopInvariants(_ fn: inout IRFunction) {
        fn.recomputeCFGAndLoops()
        guard !fn.loops.isEmpty else { return }

        // Process loops innermost-first so invariants hoist across nested loops
        let orderedHeaders = fn.loops.sorted { $0.depth > $1.depth }.map(\.headerBlockID)

        for headerID in orderedHeaders {
            fn.recomputeCFGAndLoops()
            guard let loop = fn.loops.first(where: { $0.headerBlockID == headerID }) else { continue }

            // 1. Ensure a dedicated preheader block for this loop
            guard let preheaderID = ensurePreheader(for: loop, in: &fn) else { continue }
            fn.recomputeCFGAndLoops()
            guard let updatedLoop = fn.loops.first(where: { $0.headerBlockID == headerID }) else { continue }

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
            var curDom: Int? = preheaderID
            var domWalkSteps = 0
            while let d = curDom, domWalkSteps <= fn.blocks.count {
                if let dIdx = fn.blockIndex(for: d) {
                    for inst in fn.blocks[dIdx].instructions {
                        switch inst.op {
                        case .guardShape(let o, _, _): guardedShapeOutside.insert(o.id)
                        case .guardProtoChain(let o, _, _):
                            guardedShapeOutside.insert(o.id)
                            guardedProtoOutside.insert(o.id)
                        case .guardDenseArray(let a, _), .guardTypedArray(let a, _, _):
                            guardedArrayOutside.insert(a.id)
                        case .guardString(let s, _): guardedStringOutside.insert(s.id)
                        default: break
                        }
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

            // 6. Fixed-point hoisting into `preheaderID`
            var hoistedAny = true
            while hoistedAny {
                hoistedAny = false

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
                        case .guardFunction, .guardNativeDirect, .guardInt32, .guardNumber, .guardBool,
                            .guardObject, .guardString:
                            canHoist = preheaderSnapID != nil
                            needsPreheaderSnap = true
                        case .loadEnvVar(_, _, let isGlobal, let globalSlot, _):
                            if isGlobal {
                                canHoist =
                                    !loopEffects.clobberAll && !loopEffects.changesShape
                                    && !loopEffects.writtenSlots.contains(Int(globalSlot))
                                    && preheaderSnapID != nil
                            } else {
                                canHoist = !loopEffects.clobberAll && preheaderSnapID != nil
                            }
                            needsPreheaderSnap = true
                        case .guardShape, .guardProtoChain:
                            canHoist =
                                !loopEffects.clobberAll && !loopEffects.changesShape
                                && preheaderSnapID != nil
                            needsPreheaderSnap = true
                        case .guardDenseArray, .guardTypedArray, .guardArrayIteratorIntact:
                            canHoist = !loopEffects.clobberAll && preheaderSnapID != nil
                            needsPreheaderSnap = true
                        case .loadArrayStorage(let arr), .loadArrayLength(let arr):
                            canHoist =
                                !loopEffects.clobberAll && guardedArrayOutside.contains(arr.id)
                            needsPreheaderSnap = false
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
                            .bitAndI32, .bitOrI32, .bitXorI32, .bitNotI32, .shlI32, .shrI32,
                            .cmpI32, .addF64, .subF64, .mulF64, .divF64, .remF64, .powF64, .negF64,
                            .mathUnaryF64, .mathBinaryF64, .mathClz32, .mathImul,
                            .cmpF64, .strictEq, .strictNe, .isNullish, .isUndefined, .toBool,
                            .logicalNot, .boxInt32, .boxFloat64, .boxBool, .i32ToF64, .f64ToI32Trunc:
                            canHoist = true
                            needsPreheaderSnap = false
                        case .unboxInt32, .unboxFloat64, .unboxBool:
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
                        case .guardDenseArray(let a, _), .guardTypedArray(let a, _, _):
                            guardedArrayOutside.insert(a.id)
                        case .guardString(let s, _): guardedStringOutside.insert(s.id)
                        default: break
                        }
                        hoistedAny = true
                    }
                }
            }
        }

        fn.recomputeCFGAndLoops()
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

    // MARK: - Pass 5: Scalar Replacement of 2-Element Destructuring Arrays & DCE

    /// Eliminates non-escaping `allocArray2(e0, e1)` used for `[a, b] = [b, a]` destructuring
    /// or constant-index `[0]/[1]` element reads.
    @discardableResult
    static func scalarReplaceAllocArray2(_ fn: inout IRFunction) -> Bool {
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

            // Scan for `allocArray2(e0, e1, deoptID)`
            search: for bIdx in fn.blocks.indices {
                for iIdx in fn.blocks[bIdx].instructions.indices {
                    let inst = fn.blocks[bIdx].instructions[iIdx]
                    guard case .allocArray2(let e0, let e1, let preAllocDeopt) = inst.op,
                        let arrVal = inst.result
                    else { continue }

                    let uses = instUses[arrVal.id] ?? []

                    // Pattern 1: `[a, b] = [b, a]` destructuring via `iterInit` + `iterNextValue` + `iterClose`
                    if uses.count == 1, uses[0].bIdx == bIdx {
                        let initLoc = uses[0]
                        let initInst = fn.blocks[bIdx].instructions[initLoc.iIdx]
                        if case .iterInit(let src, _) = initInst.op, src.id == arrVal.id,
                            let iterVal = initInst.result
                        {
                            let iterUses = instUses[iterVal.id] ?? []
                            var validChain = !iterUses.isEmpty
                            var maxIdx = initLoc.iIdx
                            var chainIndices: Set<Int> = [iIdx, initLoc.iIdx]
                            var nextValueReplacements: [(resID: Int, hint: Int)] = []

                            for u in iterUses {
                                guard u.bIdx == bIdx else {
                                    validChain = false
                                    break
                                }
                                let uInst = fn.blocks[bIdx].instructions[u.iIdx]
                                switch uInst.op {
                                case .iterNextValue(let it, let hint, _) where it.id == iterVal.id:
                                    if let r = uInst.result {
                                        nextValueReplacements.append((r.id, hint))
                                    }
                                    chainIndices.insert(u.iIdx)
                                    maxIdx = max(maxIdx, u.iIdx)
                                case .iterClose(let it, _) where it.id == iterVal.id:
                                    chainIndices.insert(u.iIdx)
                                    maxIdx = max(maxIdx, u.iIdx)
                                default:
                                    validChain = false
                                }
                                if !validChain { break }
                            }

                            // Verify no intervening clobbering instructions between `allocArray2` and `maxIdx`
                            if validChain {
                                for k in (iIdx + 1)..<maxIdx where !chainIndices.contains(k) {
                                    if fn.blocks[bIdx].instructions[k].op.memoryEffect == .clobberAll {
                                        validChain = false
                                        break
                                    }
                                }
                            }

                            // Verify neither `arrVal` nor `iterVal` escapes into any surviving external snapshot
                            let ignoredEncoded = Set(chainIndices.map { bIdx * 1_000_000 + $0 })
                            if validChain
                                && !isValueUsedInExternalSnapshot(arrVal.id, ignoring: ignoredEncoded)
                                && !isValueUsedInExternalSnapshot(iterVal.id, ignoring: ignoredEncoded)
                            {
                                // Perform scalar replacement!
                                var lazyUndef: IRValue?
                                for rep in nextValueReplacements {
                                    let targetVal: IRValue
                                    if rep.hint == 0 {
                                        targetVal = e0
                                    } else if rep.hint == 1 {
                                        targetVal = e1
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
                                            // Shift chain indices by +1 due to insertion at `iIdx`
                                            chainIndices = Set(chainIndices.map { $0 + 1 })
                                            lazyUndef = u
                                            targetVal = u
                                        }
                                    }
                                    fn.replaceAllUses(of: rep.resID, with: targetVal)
                                }

                                // Replace `allocArray2` with `guardArrayIteratorIntact(preAllocDeopt)`
                                // and remove `iterInit`, `iterNextValue`, `iterClose`.
                                let allocPos = chainIndices.min()!
                                fn.blocks[bIdx].instructions[allocPos] = IRInstruction(
                                    op: .guardArrayIteratorIntact(deoptID: preAllocDeopt),
                                    bytecodeWord: inst.bytecodeWord
                                )
                                for removeIdx in chainIndices.sorted(by: >) where removeIdx != allocPos {
                                    fn.blocks[bIdx].instructions.remove(at: removeIdx)
                                }

                                didReplace = true
                                replacedAny = true
                                break search
                            }
                        }
                    }

                    // Pattern 2: Non-escaping direct dense element reads (`t[0]`, `t[1]`, `t.length`)
                    if !uses.isEmpty && uses.allSatisfy({ $0.bIdx == bIdx }) {
                        var validDirect = true
                        var chainIndices: Set<Int> = [iIdx]
                        var lenResIDs: [Int] = []
                        var elemReplacements: [(resID: Int, idx: Int32)] = []

                        for u in uses {
                            let uInst = fn.blocks[bIdx].instructions[u.iIdx]
                            switch uInst.op {
                            case .guardDenseArray(let a, _) where a.id == arrVal.id:
                                chainIndices.insert(u.iIdx)
                            case .loadArrayLength(let a) where a.id == arrVal.id:
                                if let r = uInst.result { lenResIDs.append(r.id) }
                                chainIndices.insert(u.iIdx)
                            case .loadArrayStorage(let a) where a.id == arrVal.id:
                                guard let storVal = uInst.result else {
                                    validDirect = false
                                    break
                                }
                                chainIndices.insert(u.iIdx)
                                for su in (instUses[storVal.id] ?? []) {
                                    guard su.bIdx == bIdx else {
                                        validDirect = false
                                        break
                                    }
                                    let sInst = fn.blocks[bIdx].instructions[su.iIdx]
                                    if case .loadDenseElem(let st, let idxVal, _) = sInst.op,
                                        st.id == storVal.id,
                                        case .constInt32(let c) = defOp[idxVal.id],
                                        c == 0 || c == 1,
                                        let r = sInst.result
                                    {
                                        elemReplacements.append((r.id, c))
                                        chainIndices.insert(su.iIdx)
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

                        let ignoredEncoded = Set(chainIndices.map { bIdx * 1_000_000 + $0 })
                        if validDirect
                            && !isValueUsedInExternalSnapshot(arrVal.id, ignoring: ignoredEncoded)
                        {
                            if !lenResIDs.isEmpty {
                                let two = fn.allocateValue(type: .int32)
                                fn.blocks[bIdx].instructions.insert(
                                    IRInstruction(
                                        result: two,
                                        op: .constInt32(2),
                                        bytecodeWord: inst.bytecodeWord
                                    ),
                                    at: iIdx
                                )
                                chainIndices = Set(chainIndices.map { $0 + 1 })
                                for lid in lenResIDs { fn.replaceAllUses(of: lid, with: two) }
                            }
                            for rep in elemReplacements {
                                fn.replaceAllUses(of: rep.resID, with: rep.idx == 0 ? e0 : e1)
                            }
                            for removeIdx in chainIndices.sorted(by: >) {
                                fn.blocks[bIdx].instructions.remove(at: removeIdx)
                            }
                            didReplace = true
                            replacedAny = true
                            break search
                        }
                    }
                }
            }

            if !didReplace { break }
        }
        return replacedAny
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

            func markSnapshotChain(_ startID: Int) {
                var cur: Int? = startID
                var steps = 0
                while let id = cur, steps <= fn.deoptSnapshots.count {
                    let snap = fn.deoptSnapshots[id]
                    for (_, v) in snap.liveRegisters { markValue(v) }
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
        fn.recomputeCFGAndLoops()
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
                    inlineDepth: old.inlineDepth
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
