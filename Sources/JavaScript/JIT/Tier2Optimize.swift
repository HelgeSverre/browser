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
        var maxInlinedOps: Int = 650
        var maxSelfInlineOps: Int = 80
        var verifyEachPass: Bool = false

        init(
            maxInlineDepth: Int = 4,
            maxInlinedOps: Int = 650,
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

        // Pass 5: Final Scalar Replacement, DCE, Wrapping Int32 Lowering & Snapshot Compaction
        if scalarReplaceAllocArray2(&fn) {
            specializeTypesAndPeephole(&fn, feedback: feedback)
        }
        deadCodeElimination(&fn)
        lowerWrappingInt32Ops(&fn)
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
        lowerWrappingInt32Ops(&fn)
        try IRVerifier.verify(fn)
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
        var calleeIRCache: [ObjectIdentifier: IRFunction?] = [:]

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

                    let calleeKey = ObjectIdentifier(site.calleeCode)
                    let cachedIR: IRFunction?
                    if let existing = calleeIRCache[calleeKey] {
                        cachedIR = existing
                    } else {
                        let calleeFeedback = feedback?.calleeFeedback(for: site.calleeCode)
                        if case .success(let built) = Tier2IRBuilder.build(
                            code: site.calleeCode,
                            feedback: calleeFeedback
                        ) {
                            cachedIR = built
                        } else {
                            cachedIR = nil
                        }
                        calleeIRCache[calleeKey] = cachedIR
                    }
                    guard let calleeIR = cachedIR else {
                        continue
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
                .getSuperConstructor, .getSuper, .setSuper,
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
                    case .boxInt32, .boxFloat64, .boxBool, .constString, .allocArray, .charFromCode:
                        rewriteOp = .constBool(false)
                    default:
                        break
                    }
                case .isUndefined(let v):
                    switch defOp(of: v) {
                    case .constUndefined:
                        rewriteOp = .constBool(true)
                    case .constNull, .boxInt32, .boxFloat64, .boxBool, .constString, .allocArray,
                        .charFromCode:
                        rewriteOp = .constBool(false)
                    default:
                        break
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
        // Unbox tagged phis whose incoming edges are all `boxRawBitsI32(...)` (dense-array `for-of` index).
        if unboxRawBitsPhis(&fn) {
            changed = true
        }
        return changed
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

                // 2. Redundant heap load elimination & store-to-load forwarding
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
                        heap.shapeGuards[obj.id] = newShapeID
                    } else {
                        heap.slotLoads = heap.slotLoads.filter { $0.key.slot != slot }
                        heap.protoSlotLoads = heap.protoSlotLoads.filter { $0.key.slot != slot }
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
                        case .guardDenseArray(let a, _), .guardTypedArray(let a, _, _),
                            .guardPristineArrayIter(let a, _):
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
                        case .loadSuperBase:
                            canHoist = !loopEffects.clobberAll && preheaderSnapID != nil
                            needsPreheaderSnap = true
                        case .loadPolySlot:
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
                        case .guardDenseArray(let a, _), .guardTypedArray(let a, _, _),
                            .guardPristineArrayIter(let a, _):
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

            // Scan for `allocArray(elems, deoptID)`
            search: for bIdx in fn.blocks.indices {
                for iIdx in fn.blocks[bIdx].instructions.indices {
                    let inst = fn.blocks[bIdx].instructions[iIdx]
                    guard case .allocArray(let elems, let preAllocDeopt) = inst.op,
                        let arrVal = inst.result
                    else { continue }

                    let uses = instUses[arrVal.id] ?? []

                    // Pattern 1: `[a, b, ...] = [...]` destructuring via `iterInit` + `iterNextValue`
                    // + optional non-escaping `iterRest` + `iterClose`.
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
                            var restValIDs: [Int] = []
                            var restLenReplacements: [(resID: Int, count: Int32)] = []
                            var restElemReplacements: [(resID: Int, elem: IRValue)] = []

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
                                case .iterRest(let it, let startIdx, _) where it.id == iterVal.id:
                                    guard let restVal = uInst.result else {
                                        validChain = false
                                        break
                                    }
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
                                            chainIndices.insert(ru.iIdx)
                                            maxIdx = max(maxIdx, ru.iIdx)
                                        case .loadArrayLength(let a) where a.id == restVal.id:
                                            if let lr = rInst.result {
                                                restLenReplacements.append(
                                                    (lr.id, Int32(restElems.count))
                                                )
                                            }
                                            chainIndices.insert(ru.iIdx)
                                            maxIdx = max(maxIdx, ru.iIdx)
                                        case .loadArrayStorage(let a) where a.id == restVal.id:
                                            guard let storVal = rInst.result else {
                                                validChain = false
                                                break
                                            }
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
                                    chainIndices.insert(u.iIdx)
                                    maxIdx = max(maxIdx, u.iIdx)
                                default:
                                    validChain = false
                                }
                                if !validChain { break }
                            }

                            // Verify no intervening clobbering instructions between `allocArray` and `maxIdx`,
                            // and absorb any intervening guards that are already proven before `allocArray`
                            // (e.g. `[a[p], a[i]] = [a[i], a[p]]` where RHS reads already guarded `a`, `p`, `i`).
                            if validChain {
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
                                            preLenByArr[a.id] = lr.id
                                            curLenByVal[lr.id] = a.id
                                        }
                                    case .guardBounds(let idx, let len, _):
                                        let normLen =
                                            curLenByVal[len.id].flatMap { preLenByArr[$0] } ?? len.id
                                        preBounds.insert(BoundsKey(idxID: normIdx(idx.id), lenID: normLen))
                                    default:
                                        if pInst.op.memoryEffect == .clobberAll {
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
                                        }
                                    case .guardObject(let o, _):
                                        if preObjects.contains(o.id) {
                                            chainIndices.insert(k)
                                        }
                                    case .guardBounds(let idx, let len, _):
                                        let normLen =
                                            curLenByVal[len.id].flatMap { preLenByArr[$0] } ?? len.id
                                        if preBounds.contains(
                                            BoundsKey(idxID: normIdx(idx.id), lenID: normLen)
                                        ) {
                                            chainIndices.insert(k)
                                        }
                                    default:
                                        break
                                    }
                                }
                            }

                            // Verify neither `arrVal`, `iterVal`, nor any `restVal` escapes into a surviving snapshot
                            let ignoredEncoded = Set(chainIndices.map { bIdx * 1_000_000 + $0 })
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
                                            // Shift chain indices by +1 due to insertion at `iIdx`
                                            chainIndices = Set(chainIndices.map { $0 + 1 })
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
                                        chainIndices = Set(chainIndices.map { $0 + 1 })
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

                    // Pattern 2: Non-escaping direct dense element reads (`t[k]`, `t.length`)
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
                                        c >= 0 && Int(c) < elems.count,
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
                            var repMap: [Int: IRValue] = [:]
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
                                chainIndices = Set(chainIndices.map { $0 + 1 })
                                for lid in lenResIDs { repMap[lid] = lenVal }
                            }
                            for rep in elemReplacements {
                                repMap[rep.resID] = elems[Int(rep.idx)]
                            }
                            fn.replaceAllUses(mapping: repMap)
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

    /// Rewrites `addI32`/`subI32`/`mulI32`/`ushrI32` (and `f64ToI32Trunc(addF64/subF64/mulF64(...))`)
    /// into non-deopting wrapping 32-bit operations when the result does not escape to any deopt
    /// snapshot and all its consumers truncate to 32-bit integers (e.g. `| 0`, `&`, `^`, shifts,
    /// `Int32Array`/`Uint32Array` stores).
    static func lowerWrappingInt32Ops(_ fn: inout IRFunction) {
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
                }
            }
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
