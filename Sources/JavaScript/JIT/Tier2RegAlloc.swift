#if arch(arm64) && os(macOS)

    /// Linear-scan register allocator and parallel-copy phi resolver for the Tier-2 optimizing JIT.
    ///
    /// ## Pinned Register ABI (preserved throughout Tier-2 execution)
    /// - `x19`: `ExecutionState*`
    /// - `x20`: `JSFrame*`
    /// - `x21`: `frame->registers` (`JSValue*`)
    /// - `x22`: `code->constants` (`JSValue*`)
    /// - `x25`: `outFrame` (`UnsafeMutableRawPointer?*`)
    /// - `x26`: `outPC` (`UnsafePointer<Int32>?*`)
    /// - `x28`: `runtime` (`JSJITRuntime*`)
    /// - `x18`: Apple platform register (NEVER touched)
    ///
    /// ## Allocatable Pools
    /// - GPRs (`.int32`, `.bool`, `.rawPtr`): `x8..x15`, `x23`, `x24`, `x27` (11 GPRs).
    ///   Scratch GPRs `x0..x7`, `x16`, `x17` are reserved exclusively for codegen.
    /// - FPRs (`.float64`): `d8..d15` (8 call-safe FPRs).
    ///   Scratch FPRs `d0..d7` are reserved exclusively for codegen.
    /// - Tagged (`.tagged`, `.object`, `.string`): 16-byte owned `JSValue` stack slots starting at
    ///   `spillBase + 0` (`sp + 368`), recycled across non-overlapping live ranges.
    enum Tier2RegAlloc {
        static let allocatableGPRs: [ARM64Reg] = [
            .x23, .x24, .x8, .x9, .x10, .x11, .x12, .x13, .x14, .x15, .x27,
        ]
        static let allocatableFPRs: [ARM64FPReg] = [
            .d8, .d9, .d10, .d11, .d12, .d13, .d14, .d15,
        ]
        static let gprCycleScratch: ARM64Reg = .x16
        static let fprCycleScratch: ARM64FPReg = .d7

        /// Physical storage assigned to one SSA value.
        enum Location: Equatable, Hashable, Sendable {
            case gpr(ARM64Reg)
            case fpr(ARM64FPReg)
            /// 8-byte unboxed scalar spill slot at `spillBase + byteOffset`.
            case scalarSpill(Int)
            /// 16-byte owned tagged `JSValue` spill slot at `spillBase + byteOffset`.
            case taggedSpill(Int)

            var isGPR: Bool {
                if case .gpr = self { return true }
                return false
            }

            var isFPR: Bool {
                if case .fpr = self { return true }
                return false
            }

            var isTaggedSpill: Bool {
                if case .taggedSpill = self { return true }
                return false
            }
        }

        /// One sequentialized move emitted on a CFG edge to resolve SSA `phi` nodes.
        enum PhiMove: Equatable, Sendable {
            /// Scalar GPR/FPR/scalar-spill copy (`dst <- src`).
            case scalarMove(dst: Location, src: Location, isFloat: Bool)
            /// ARC-safe tagged 16-byte `JSValue` copy (`dstOffset <- srcOffset`, both relative to `spillBase`).
            case taggedCopy(dstOffset: Int, srcOffset: Int)
            /// Pure permutation cycle of owned tagged 16-byte slots:
            /// `slots[0] <- slots[1] <- ... <- slots[k-1] <- slots[0]` (raw 16-byte rotation, zero ARC).
            case taggedRotateCycle([Int])
        }

        /// Complete register allocation and stack frame layout for an `IRFunction`.
        struct Allocation {
            /// Linear block emission order (block IDs).
            let blockOrder: [Int]
            /// Assigned location for each SSA value ID (`0..<fn.values.count`).
            let locations: [Location?]
            /// Number of 16-byte owned tagged spill slots at `[sp, #368 ..< 368 + taggedSlotCount * 16]`.
            let taggedSlotCount: Int
            /// Number of 8-byte unboxed scalar spill slots following the tagged spill region.
            let scalarSpillCount: Int
            /// Total spill region bytes (`>= taggedSlotCount * 16 + scalarSpillCount * 8`, 16-byte aligned).
            let totalSpillBytes: Int
            /// Byte offset from `sp` to the 160-byte callee-saved register area (`368 + totalSpillBytes`).
            let calleeSaveOffset: Int
            /// Total 16-byte-aligned stack frame size (`calleeSaveOffset + 160`).
            let frameSize: Int
            /// Sequentialized phi resolution moves for each `(predBlockID, succBlockID)` edge that has phis.
            let edgeMoves: [EdgeKey: [PhiMove]]
            /// Exact live-in SSA value IDs at the top of each block (after that block's phis).
            let liveIn: [Int: Set<Int>]

            struct EdgeKey: Hashable, Sendable {
                let from: Int
                let to: Int
            }

            @inline(__always)
            func location(of value: IRValue) -> Location {
                locations[value.id]!
            }

            /// Byte offset from `sp` for a spill offset relative to `spillBase`.
            @inline(__always)
            func spOffset(forSpillOffset spillOffset: Int) -> Int {
                JSJITDeoptSaveArea.byteSize + spillOffset
            }
        }

        private struct LiveInterval {
            let valueID: Int
            let type: IRType
            var start: Int
            var end: Int
            var loopWeight: Int
        }

        /// Runs linear-scan register allocation and phi edge move resolution for `fn`.
        static func allocate(_ fn: IRFunction) -> Allocation {
            let blockOrder = computeBlockOrder(fn)
            let blockIdxByID = Dictionary(uniqueKeysWithValues: fn.blocks.enumerated().map { ($1.id, $0) })

            // 1. Assign linear program positions (2 units per non-phi instruction; phis share blockStart).
            var blockStart: [Int: Int] = [:]
            var blockEnd: [Int: Int] = [:]
            var instPos: [Int: [Int]] = [:]
            var cursor = 0
            for bID in blockOrder {
                let block = fn.blocks[blockIdxByID[bID]!]
                blockStart[bID] = cursor
                var positions = [Int](repeating: cursor, count: block.instructions.count)
                cursor += 2
                for (i, inst) in block.instructions.enumerated() {
                    if inst.op.isPhi {
                        positions[i] = blockStart[bID]!
                    } else {
                        positions[i] = cursor
                        cursor += 2
                    }
                }
                instPos[bID] = positions
                blockEnd[bID] = cursor
            }

            // 2. Exact backward liveness analysis (including deopt snapshot chains and phi edges).
            var liveIn: [Int: Set<Int>] = Dictionary(uniqueKeysWithValues: blockOrder.map { ($0, []) })
            var liveOut: [Int: Set<Int>] = Dictionary(uniqueKeysWithValues: blockOrder.map { ($0, []) })

            // Precompute snapshot value sets to avoid walking chains repeatedly.
            var snapshotLiveValues: [[Int]] = Array(repeating: [], count: fn.deoptSnapshots.count)
            for sID in 0..<fn.deoptSnapshots.count {
                var vals: [Int] = []
                var cur: Int? = sID
                var steps = 0
                while let id = cur, steps <= fn.deoptSnapshots.count {
                    let snap = fn.deoptSnapshots[id]
                    for (_, v) in snap.liveRegisters {
                        vals.append(v.id)
                    }
                    for wb in snap.slotWritebacks {
                        vals.append(wb.object.id)
                        vals.append(wb.value.id)
                    }
                    cur = snap.callerSnapshotID
                    steps += 1
                }
                snapshotLiveValues[sID] = vals
            }

            // Precompute per-block use/def sets once (excluding phis) so the backward fixed-point
            // loop runs in O(blocks * edges) instead of re-scanning all instructions and snapshots.
            var blockUse: [Int: Set<Int>] = [:]
            var blockDef: [Int: Set<Int>] = [:]
            blockUse.reserveCapacity(blockOrder.count)
            blockDef.reserveCapacity(blockOrder.count)
            for bID in blockOrder {
                let block = fn.blocks[blockIdxByID[bID]!]
                var uses = Set<Int>()
                var defs = Set<Int>()
                var phiDefs: [Int] = []
                for inst in block.instructions {
                    if inst.op.isPhi {
                        if let res = inst.result { phiDefs.append(res.id) }
                        continue
                    }
                    for opnd in inst.op.operands {
                        if !defs.contains(opnd.id) { uses.insert(opnd.id) }
                        if let ownerID = fn.borrowedOwners[opnd.id], !defs.contains(ownerID) {
                            uses.insert(ownerID)
                        }
                    }
                    if let deoptID = inst.op.deoptID {
                        for vID in snapshotLiveValues[deoptID] {
                            if !defs.contains(vID) { uses.insert(vID) }
                            if let ownerID = fn.borrowedOwners[vID], !defs.contains(ownerID) {
                                uses.insert(ownerID)
                            }
                        }
                    }
                    if let res = inst.result {
                        defs.insert(res.id)
                    }
                }
                for pID in phiDefs {
                    uses.remove(pID)
                    defs.insert(pID)
                }
                blockUse[bID] = uses
                blockDef[bID] = defs
            }

            var changed = true
            while changed {
                changed = false
                for bID in blockOrder.reversed() {
                    let block = fn.blocks[blockIdxByID[bID]!]
                    var live = Set<Int>()

                    for succID in block.successors {
                        live.formUnion(liveIn[succID]!)
                        let succBlock = fn.blocks[blockIdxByID[succID]!]
                        for inst in succBlock.instructions {
                            guard case .phi(let incoming) = inst.op, let phiRes = inst.result else { break }
                            live.remove(phiRes.id)
                            for edge in incoming where edge.fromBlock == bID {
                                live.insert(edge.value.id)
                            }
                        }
                    }

                    let oldOut = liveOut[bID]!
                    if live != oldOut {
                        liveOut[bID] = live
                        changed = true
                    }

                    var curLive = live.subtracting(blockDef[bID]!)
                    curLive.formUnion(blockUse[bID]!)

                    if curLive != liveIn[bID]! {
                        liveIn[bID] = curLive
                        changed = true
                    }
                }
            }

            // 3. Build conservative contiguous live intervals [start, end] for every defined SSA value.
            var intervalStart = [Int](repeating: Int.max, count: fn.values.count)
            var intervalEnd = [Int](repeating: -1, count: fn.values.count)
            var intervalWeight = [Int](repeating: 0, count: fn.values.count)
            var phiHints: [Int: [Int]] = [:]

            @inline(__always)
            func extend(_ vID: Int, from s: Int, to e: Int, weight: Int) {
                if s < intervalStart[vID] { intervalStart[vID] = s }
                if e > intervalEnd[vID] { intervalEnd[vID] = e }
                intervalWeight[vID] = max(intervalWeight[vID], weight)
            }

            for bID in blockOrder.reversed() {
                let block = fn.blocks[blockIdxByID[bID]!]
                let bStart = blockStart[bID]!
                let bEnd = blockEnd[bID]!
                let positions = instPos[bID]!
                let weight = 1 << min(block.loopDepth * 2, 10)

                for vID in liveOut[bID]! {
                    extend(vID, from: bStart, to: bEnd, weight: weight)
                }

                for i in stride(from: block.instructions.count - 1, through: 0, by: -1) {
                    let inst = block.instructions[i]
                    let pos = positions[i]
                    if case .phi(let incoming) = inst.op {
                        if let res = inst.result {
                            extend(res.id, from: bStart, to: bStart + 1, weight: weight)
                            for edge in incoming {
                                phiHints[res.id, default: []].append(edge.value.id)
                                phiHints[edge.value.id, default: []].append(res.id)
                            }
                        }
                        continue
                    }

                    if let res = inst.result {
                        // In SSA RPO, `res` cannot be live before its unique definition site `pos`.
                        // Truncate any `liveOut` extension from `[bStart, bEnd]` down to `[pos, ...]`.
                        intervalStart[res.id] = pos
                        if intervalEnd[res.id] < pos + 1 {
                            intervalEnd[res.id] = pos + 1
                        }
                        intervalWeight[res.id] = max(intervalWeight[res.id], weight)
                    }

                    for opnd in inst.op.operands {
                        extend(opnd.id, from: bStart, to: pos, weight: weight)
                        if let ownerID = fn.borrowedOwners[opnd.id] {
                            extend(ownerID, from: bStart, to: pos, weight: weight)
                        }
                    }
                    if let deoptID = inst.op.deoptID {
                        for vID in snapshotLiveValues[deoptID] {
                            extend(vID, from: bStart, to: pos, weight: weight)
                            if let ownerID = fn.borrowedOwners[vID] {
                                extend(ownerID, from: bStart, to: pos, weight: weight)
                            }
                        }
                    }
                }
            }

            // Ensure every defined value has its interval anchored at its unique definition site.
            for bID in blockOrder {
                let block = fn.blocks[blockIdxByID[bID]!]
                let positions = instPos[bID]!
                for (i, inst) in block.instructions.enumerated() {
                    if let res = inst.result {
                        let defPos = positions[i]
                        intervalStart[res.id] = defPos
                        if intervalEnd[res.id] <= defPos {
                            intervalEnd[res.id] = defPos + 1
                        }
                    }
                }
            }

            // Build transitive phi-coalescing webs (union-find over all `(phi, incoming)` pairs
            // sharing a register bank) so sibling branches of switches/if-else coalesce with each
            // other even before the merge phi is visited.
            var parent = Array(0..<fn.values.count)
            func findWeb(_ x: Int) -> Int {
                var cur = x
                while parent[cur] != cur {
                    parent[cur] = parent[parent[cur]]
                    cur = parent[cur]
                }
                return cur
            }
            for (vID, neighbors) in phiHints {
                let rootA = findWeb(vID)
                for nID in neighbors {
                    let rootB = findWeb(nID)
                    if rootA != rootB {
                        parent[rootB] = rootA
                    }
                }
            }
            var phiWebRoot = [Int](repeating: 0, count: fn.values.count)
            for vID in 0..<fn.values.count {
                phiWebRoot[vID] = findWeb(vID)
            }

            // Partition intervals by register bank.
            var gprIntervals: [LiveInterval] = []
            var fprIntervals: [LiveInterval] = []
            var taggedIntervals: [LiveInterval] = []

            for v in fn.values {
                guard intervalStart[v.id] <= intervalEnd[v.id], intervalStart[v.id] != Int.max else {
                    continue
                }
                let iv = LiveInterval(
                    valueID: v.id,
                    type: v.type,
                    start: intervalStart[v.id],
                    end: intervalEnd[v.id],
                    loopWeight: intervalWeight[v.id]
                )
                switch v.type {
                case .int32, .bool, .rawPtr, .borrowedObj:
                    gprIntervals.append(iv)
                case .float64:
                    fprIntervals.append(iv)
                case .tagged, .object, .string:
                    taggedIntervals.append(iv)
                }
            }

            var locations = [Location?](repeating: nil, count: fn.values.count)

            // 4. Allocate tagged 16-byte owned spill slots with interval reuse.
            let taggedSlotCount = allocateTaggedSlots(
                intervals: taggedIntervals,
                phiHints: phiHints,
                phiWebRoot: phiWebRoot,
                locations: &locations
            )
            let taggedBytes = taggedSlotCount * MemoryLayout<JSValue>.stride

            // 5. Linear-scan GPRs and FPRs, assigning scalar spills starting at `taggedBytes`.
            var nextScalarSpillSlot = 0
            allocateRegisterBank(
                intervals: gprIntervals,
                pool: allocatableGPRs.map { Location.gpr($0) },
                phiHints: phiHints,
                phiWebRoot: phiWebRoot,
                scalarBaseOffset: taggedBytes,
                nextScalarSpillSlot: &nextScalarSpillSlot,
                locations: &locations
            )
            allocateRegisterBank(
                intervals: fprIntervals,
                pool: allocatableFPRs.map { Location.fpr($0) },
                phiHints: phiHints,
                phiWebRoot: phiWebRoot,
                scalarBaseOffset: taggedBytes,
                nextScalarSpillSlot: &nextScalarSpillSlot,
                locations: &locations
            )

            // 6. Compute 16-byte-aligned stack frame layout.
            let rawSpillBytes = taggedBytes + nextScalarSpillSlot * 8
            let totalSpillBytes = (rawSpillBytes + 15) & ~15
            let calleeSaveOffset = JSJITDeoptSaveArea.byteSize + totalSpillBytes
            let frameSize = calleeSaveOffset + 160

            // 7. Compute parallel-copy phi resolution moves for every CFG edge targeting a block with phis.
            var edgeMoves: [Allocation.EdgeKey: [PhiMove]] = [:]
            for bID in blockOrder {
                let block = fn.blocks[blockIdxByID[bID]!]
                var phis: [(res: IRValue, incoming: [IRPhiIncoming])] = []
                for inst in block.instructions {
                    guard case .phi(let incoming) = inst.op, let res = inst.result else { break }
                    phis.append((res: res, incoming: incoming))
                }
                guard !phis.isEmpty else { continue }

                for predID in block.predecessors {
                    var gprPairs: [(dst: Location, src: Location)] = []
                    var fprPairs: [(dst: Location, src: Location)] = []
                    var taggedPairs: [(dst: Int, src: Int)] = []

                    for phi in phis {
                        guard let edge = phi.incoming.first(where: { $0.fromBlock == predID }) else {
                            continue
                        }
                        guard let dstLoc = locations[phi.res.id], let srcLoc = locations[edge.value.id]
                        else {
                            continue
                        }
                        if dstLoc == srcLoc { continue }
                        switch phi.res.type {
                        case .int32, .bool, .rawPtr, .borrowedObj:
                            gprPairs.append((dst: dstLoc, src: srcLoc))
                        case .float64:
                            fprPairs.append((dst: dstLoc, src: srcLoc))
                        case .tagged, .object, .string:
                            if case .taggedSpill(let dOff) = dstLoc, case .taggedSpill(let sOff) = srcLoc {
                                taggedPairs.append((dst: dOff, src: sOff))
                            }
                        }
                    }

                    var moves: [PhiMove] = []
                    moves.append(
                        contentsOf: resolveScalarParallelCopies(
                            gprPairs,
                            scratch: .gpr(gprCycleScratch),
                            isFloat: false
                        )
                    )
                    moves.append(
                        contentsOf: resolveScalarParallelCopies(
                            fprPairs,
                            scratch: .fpr(fprCycleScratch),
                            isFloat: true
                        )
                    )
                    moves.append(contentsOf: resolveTaggedParallelCopies(taggedPairs))
                    if !moves.isEmpty {
                        edgeMoves[Allocation.EdgeKey(from: predID, to: bID)] = moves
                    }
                }
            }

            return Allocation(
                blockOrder: blockOrder,
                locations: locations,
                taggedSlotCount: taggedSlotCount,
                scalarSpillCount: nextScalarSpillSlot,
                totalSpillBytes: totalSpillBytes,
                calleeSaveOffset: calleeSaveOffset,
                frameSize: frameSize,
                edgeMoves: edgeMoves,
                liveIn: liveIn
            )
        }

        // MARK: - Block Ordering

        /// Computes an RPO block order that keeps natural loop bodies contiguous right after their headers.
        private static func computeBlockOrder(_ fn: IRFunction) -> [Int] {
            guard !fn.blocks.isEmpty else { return [] }
            if fn.loops.isEmpty { return fn.rpoOrder }

            let blockIdxByID = Dictionary(uniqueKeysWithValues: fn.blocks.enumerated().map { ($1.id, $0) })
            let rpoPos = Dictionary(uniqueKeysWithValues: fn.rpoOrder.enumerated().map { ($1, $0) })
            var loopByHeader: [Int: Set<Int>] = [:]
            for loop in fn.loops {
                loopByHeader[loop.headerBlockID] = loop.bodyBlockIDs
            }

            // Build DFS postorder visiting loop-exit successors before loop-body successors
            // (so reversing postorder emits loop-body blocks right after the header before exits).
            var visited = Set<Int>()
            var postOrder: [Int] = []

            func dfs(_ bID: Int, activeLoopBody: Set<Int>?) {
                guard visited.insert(bID).inserted else { return }
                let block = fn.blocks[blockIdxByID[bID]!]
                let currentBody = loopByHeader[bID] ?? activeLoopBody
                let succs = block.successors.sorted { a, b in
                    let aInLoop = currentBody?.contains(a) ?? false
                    let bInLoop = currentBody?.contains(b) ?? false
                    if aInLoop != bInLoop {
                        // Visit non-loop exits first so they come AFTER loop body in RPO.
                        return !aInLoop
                    }
                    return (rpoPos[a] ?? 0) > (rpoPos[b] ?? 0)
                }
                for s in succs {
                    let nextBody = (currentBody?.contains(s) == true) ? currentBody : nil
                    dfs(s, activeLoopBody: nextBody)
                }
                postOrder.append(bID)
            }

            dfs(fn.blocks[0].id, activeLoopBody: nil)
            return Array(postOrder.reversed())
        }

        // MARK: - Linear-Scan Helpers

        private static func allocateTaggedSlots(
            intervals: [LiveInterval],
            phiHints: [Int: [Int]],
            phiWebRoot: [Int],
            locations: inout [Location?]
        ) -> Int {
            let sorted = intervals.sorted {
                if $0.start != $1.start { return $0.start < $1.start }
                return $0.valueID < $1.valueID
            }
            var active: [(interval: LiveInterval, slot: Int)] = []
            var freeSlots: [Int] = []
            var webPreferredSlot: [Int: Int] = [:]
            var slotCount = 0

            for iv in sorted {
                // Expire intervals ending at or before `iv.start`.
                var kept: [(interval: LiveInterval, slot: Int)] = []
                kept.reserveCapacity(active.count)
                for entry in active {
                    if entry.interval.end <= iv.start {
                        freeSlots.append(entry.slot)
                    } else {
                        kept.append(entry)
                    }
                }
                active = kept

                // Prefer direct phi-coalesced slot, then transitive phi-web slot, if free.
                var chosenSlot: Int?
                if let hints = phiHints[iv.valueID] {
                    for hintID in hints {
                        if case .taggedSpill(let off) = locations[hintID] {
                            let s = off / MemoryLayout<JSValue>.stride
                            if let freeIdx = freeSlots.firstIndex(of: s) {
                                chosenSlot = freeSlots.remove(at: freeIdx)
                                break
                            }
                        }
                    }
                }
                let web = phiWebRoot[iv.valueID]
                if chosenSlot == nil, let webSlot = webPreferredSlot[web],
                    let freeIdx = freeSlots.firstIndex(of: webSlot)
                {
                    chosenSlot = freeSlots.remove(at: freeIdx)
                }
                if chosenSlot == nil {
                    if !freeSlots.isEmpty {
                        freeSlots.sort(by: >)
                        chosenSlot = freeSlots.removeLast()
                    } else {
                        chosenSlot = slotCount
                        slotCount += 1
                    }
                }

                let slot = chosenSlot!
                locations[iv.valueID] = .taggedSpill(slot * MemoryLayout<JSValue>.stride)
                if webPreferredSlot[web] == nil {
                    webPreferredSlot[web] = slot
                }
                active.append((interval: iv, slot: slot))
            }
            return slotCount
        }

        private static func allocateRegisterBank(
            intervals: [LiveInterval],
            pool: [Location],
            phiHints: [Int: [Int]],
            phiWebRoot: [Int],
            scalarBaseOffset: Int,
            nextScalarSpillSlot: inout Int,
            locations: inout [Location?]
        ) {
            let sorted = intervals.sorted {
                if $0.start != $1.start { return $0.start < $1.start }
                return $0.valueID < $1.valueID
            }

            var active: [(interval: LiveInterval, loc: Location)] = []
            var freeRegs = pool
            var webPreferredLoc: [Int: Location] = [:]

            for iv in sorted {
                // Expire active intervals with end <= iv.start.
                var kept: [(interval: LiveInterval, loc: Location)] = []
                kept.reserveCapacity(active.count)
                for entry in active {
                    if entry.interval.end <= iv.start {
                        freeRegs.append(entry.loc)
                    } else {
                        kept.append(entry)
                    }
                }
                active = kept

                let web = phiWebRoot[iv.valueID]
                if !freeRegs.isEmpty {
                    // 1. Direct phi-coalescing hint.
                    var chosen: Location?
                    if let hints = phiHints[iv.valueID] {
                        for hintID in hints {
                            if let hintLoc = locations[hintID],
                                let freeIdx = freeRegs.firstIndex(of: hintLoc)
                            {
                                chosen = freeRegs.remove(at: freeIdx)
                                break
                            }
                        }
                    }
                    // 2. Transitive phi-web preferred register (coalesces sibling branches).
                    if chosen == nil, let webLoc = webPreferredLoc[web],
                        let freeIdx = freeRegs.firstIndex(of: webLoc)
                    {
                        chosen = freeRegs.remove(at: freeIdx)
                    }
                    let loc = chosen ?? freeRegs.removeFirst()
                    locations[iv.valueID] = loc
                    if webPreferredLoc[web] == nil {
                        webPreferredLoc[web] = loc
                    }
                    active.append((interval: iv, loc: loc))
                    active.sort { $0.interval.end < $1.interval.end }
                } else {
                    // Spill heuristic: spill the interval with lowest loopWeight (tie-break: farthest end).
                    let spillOffset = scalarBaseOffset + nextScalarSpillSlot * 8
                    nextScalarSpillSlot += 1

                    var victimIdx: Int?
                    for idx in active.indices {
                        let cand = active[idx].interval
                        if cand.loopWeight < iv.loopWeight
                            || (cand.loopWeight == iv.loopWeight && cand.end > iv.end)
                        {
                            if let prevIdx = victimIdx {
                                let prev = active[prevIdx].interval
                                if cand.loopWeight < prev.loopWeight
                                    || (cand.loopWeight == prev.loopWeight && cand.end > prev.end)
                                {
                                    victimIdx = idx
                                }
                            } else {
                                victimIdx = idx
                            }
                        }
                    }

                    if let vIdx = victimIdx {
                        let victim = active.remove(at: vIdx)
                        locations[victim.interval.valueID] = .scalarSpill(spillOffset)
                        locations[iv.valueID] = victim.loc
                        if webPreferredLoc[web] == nil {
                            webPreferredLoc[web] = victim.loc
                        }
                        active.append((interval: iv, loc: victim.loc))
                        active.sort { $0.interval.end < $1.interval.end }
                    } else {
                        locations[iv.valueID] = .scalarSpill(spillOffset)
                    }
                }
            }
        }

        // MARK: - Parallel-Copy Cycle-Breaking Resolvers

        /// Sequentializes parallel scalar moves `(dst <- src)` using `scratch` to break cycles.
        static func resolveScalarParallelCopies(
            _ pairs: [(dst: Location, src: Location)],
            scratch: Location,
            isFloat: Bool
        ) -> [PhiMove] {
            var pending = pairs.filter { $0.dst != $0.src }
            var result: [PhiMove] = []
            result.reserveCapacity(pending.count + 2)

            while !pending.isEmpty {
                // Step 1: emit any move whose destination is not read as a source by any pending move.
                var emitted = false
                for i in pending.indices {
                    let dst = pending[i].dst
                    let dstIsRead = pending.contains { $0.src == dst }
                    if !dstIsRead {
                        result.append(.scalarMove(dst: dst, src: pending[i].src, isFloat: isFloat))
                        pending.remove(at: i)
                        emitted = true
                        break
                    }
                }
                if emitted { continue }

                // Step 2: every remaining move belongs to a cycle. Break one cycle via `scratch`.
                let brokenSrc = pending[0].src
                result.append(.scalarMove(dst: scratch, src: brokenSrc, isFloat: isFloat))
                for i in pending.indices where pending[i].src == brokenSrc {
                    pending[i].src = scratch
                }
            }
            return result
        }

        /// Sequentializes parallel tagged 16-byte slot moves `(dstOffset <- srcOffset)`.
        /// Acyclic copies use ARC-safe `.taggedCopy`; pure permutation cycles use zero-ARC `.taggedRotateCycle`.
        static func resolveTaggedParallelCopies(
            _ pairs: [(dst: Int, src: Int)]
        ) -> [PhiMove] {
            var pending = pairs.filter { $0.dst != $0.src }
            var result: [PhiMove] = []
            result.reserveCapacity(pending.count)

            // Step 1: peel off all acyclic copies whose destination is not read by any pending move.
            var progress = true
            while progress && !pending.isEmpty {
                progress = false
                for i in pending.indices {
                    let dst = pending[i].dst
                    let dstIsRead = pending.contains { $0.src == dst }
                    if !dstIsRead {
                        result.append(.taggedCopy(dstOffset: dst, srcOffset: pending[i].src))
                        pending.remove(at: i)
                        progress = true
                        break
                    }
                }
            }

            // Step 2: remaining moves form disjoint pure permutation cycles (in-degree == out-degree == 1).
            var nextByDst: [Int: Int] = [:]
            for p in pending { nextByDst[p.dst] = p.src }
            var visited = Set<Int>()
            for p in pending {
                guard !visited.contains(p.dst) else { continue }
                var cycle: [Int] = []
                var cur = p.dst
                while visited.insert(cur).inserted {
                    cycle.append(cur)
                    guard let nxt = nextByDst[cur] else { break }
                    cur = nxt
                }
                if cycle.count >= 2 {
                    result.append(.taggedRotateCycle(cycle))
                }
            }
            return result
        }
    }

#endif
