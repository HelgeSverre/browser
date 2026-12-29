import Foundation

/// UAX #9 Unicode Bidirectional Algorithm and CSS Writing Modes 3 `unicode-bidi`
/// embedding/isolate/override handling for inline line reordering.
enum Bidi {
    enum Mode: String {
        case normal
        case embed
        case isolate
        case bidiOverride = "bidi-override"
        case isolateOverride = "isolate-override"
        case plaintext

        init(_ box: Box) {
            switch box.unicodeBidiKind {
            case .embed:
                self = .embed
                return
            case .isolate:
                self = .isolate
                return
            case .bidiOverride:
                self = .bidiOverride
                return
            case .isolateOverride:
                self = .isolateOverride
                return
            case .plaintext:
                self = .plaintext
                return
            case .normal:
                break
            }
            // HTML §15.3.1 defaults for <bdo>, <bdi>, and dir="auto".
            let tag = box.node.tag
            if tag == "bdo" {
                let dir = box.node["dir"]?.lowercased()
                if dir == "ltr" || dir == "rtl" {
                    self = .bidiOverride
                    return
                }
            } else if tag == "bdi" {
                self = .isolate
                return
            } else if box.node["dir"]?.lowercased() == "auto" {
                self = .isolate
                return
            }
            self = .normal
        }
    }

    enum BidiClass {
        // Strong
        case l, r, al
        // Weak
        case en, es, et, an, cs, nsm, bn
        // Neutral
        case ws, on
        // Explicit formatting
        case lre, rle, lro, rlo, pdf, lri, rli, fsi, pdi
    }

    enum Override {
        case neutral, ltr, rtl
    }

    private struct Status {
        let level: UInt8
        let override: Override
        let isIsolate: Bool
    }

    private enum Token {
        case char(
            itemIndex: Int,
            byteRange: Range<Int>,
            bidiClass: BidiClass,
            scalar: UInt32,
            splitSingle: Bool
        )
        case control(BidiClass)
        case atomic(itemIndex: Int)
        case edge(itemIndex: Int, context: InlineContext)
    }

    private static let maxDepth: UInt8 = 125

    // MARK: - Public entry points

    /// Fast byte scan for non-ASCII content that could contain RTL or bidi controls.
    static func mayContainRTL(_ text: String) -> Bool {
        var hasHighByte = false
        for byte in text.utf8 where byte >= 0xC0 {
            hasHighByte = true
            break
        }
        guard hasHighByte else { return false }
        for scalar in text.unicodeScalars {
            let cls = bidiClass(of: scalar)
            switch cls {
            case .r, .al, .an, .lre, .rle, .lro, .rlo, .pdf, .lri, .rli, .fsi, .pdi:
                return true
            default:
                continue
            }
        }
        return false
    }

    /// Returns the first strong directional character's direction (`true` = RTL, `false` = LTR)
    /// across `items`, skipping isolate spans (UAX #9 P2/P3). Returns `nil` if none found.
    static func firstStrongDirection(in items: [InlineItem]) -> Bool? {
        var isolateDepth = 0
        for item in items {
            switch item {
            case .edge(let edge, let context, _):
                let mode = Mode(context.box)
                if mode == .isolate || mode == .isolateOverride || mode == .plaintext {
                    if edge == .start {
                        isolateDepth += 1
                    } else if isolateDepth > 0 {
                        isolateDepth -= 1
                    }
                }
            case .text(let run):
                if isolateDepth > 0 { continue }
                for scalar in run.text.unicodeScalars {
                    switch bidiClass(of: scalar) {
                    case .lri, .rli, .fsi:
                        isolateDepth += 1
                    case .pdi:
                        if isolateDepth > 0 { isolateDepth -= 1 }
                    case .l where isolateDepth == 0:
                        return false
                    case .r where isolateDepth == 0, .al where isolateDepth == 0:
                        return true
                    default:
                        continue
                    }
                }
            case .atomic:
                continue
            }
        }
        return nil
    }

    /// Reorders `items` visually for one line according to UAX #9 and CSS `unicode-bidi`.
    /// Pure LTR lines with no RTL content or explicit bidi styles return `items` untouched.
    static func reorder(_ items: [InlineItem], container: Box, baseRTL: Bool) -> [InlineItem] {
        guard !items.isEmpty else { return items }
        guard needsReordering(items, container: container, baseRTL: baseRTL) else { return items }

        let baseLevel: UInt8 = baseRTL ? 1 : 0
        let containerMode = Mode(container)
        var tokens: [Token] = []
        var openControls: [ObjectIdentifier: [BidiClass]] = [:]
        var activeContexts: [InlineContext] = []
        var overrideDepth = 0

        // Open explicit controls for container-level bidi-override / isolate-override.
        if containerMode == .bidiOverride || containerMode == .isolateOverride {
            tokens.append(.control(baseRTL ? .rlo : .lro))
            overrideDepth += 1
        }

        func contextChain(for item: InlineItem) -> [InlineContext] {
            var chain: [InlineContext] = []
            var current: InlineContext? =
                switch item {
                case .text(let run): run.context
                case .atomic(_, _, let context): context
                case .edge(_, let context, _): context.parent
                }
            while let ctx = current {
                chain.append(ctx)
                current = ctx.parent
            }
            return chain.reversed()
        }

        func transitionContexts(to target: [InlineContext]) {
            var shared = 0
            while shared < activeContexts.count, shared < target.count,
                activeContexts[shared] === target[shared]
            {
                shared += 1
            }
            while activeContexts.count > shared {
                let closing = activeContexts.removeLast()
                if let controls = openControls.removeValue(forKey: ObjectIdentifier(closing.box)) {
                    for control in controls.reversed() {
                        if control == .lro || control == .rlo { overrideDepth = max(0, overrideDepth - 1) }
                        tokens.append(.control(closingControl(for: control)))
                    }
                }
            }
            for ctx in target[shared...] {
                activeContexts.append(ctx)
                let controls = openingControls(for: ctx.box)
                if !controls.isEmpty {
                    openControls[ObjectIdentifier(ctx.box)] = controls
                    for control in controls {
                        tokens.append(.control(control))
                        if control == .lro || control == .rlo { overrideDepth += 1 }
                    }
                }
            }
        }

        for (index, item) in items.enumerated() {
            switch item {
            case .edge(_, let context, _):
                tokens.append(.edge(itemIndex: index, context: context))
            case .atomic:
                transitionContexts(to: contextChain(for: item))
                tokens.append(.atomic(itemIndex: index))
            case .text(let run):
                transitionContexts(to: contextChain(for: item))
                let forceSplit = overrideDepth > 0
                let text = run.text
                var byteOffset = 0
                for character in text {
                    let byteCount = character.utf8.count
                    let range = byteOffset..<(byteOffset + byteCount)
                    byteOffset += byteCount
                    let cls = dominantClass(of: character)
                    tokens.append(
                        .char(
                            itemIndex: index,
                            byteRange: range,
                            bidiClass: cls,
                            scalar: character.unicodeScalars.first!.value,
                            splitSingle: forceSplit
                        )
                    )
                }
            }
        }

        // Close any inline controls still open at line end.
        transitionContexts(to: [])
        if containerMode == .bidiOverride || containerMode == .isolateOverride {
            tokens.append(.control(.pdf))
        }

        // Build flat array of classes for UAX #9 resolution.
        var classes: [BidiClass] = []
        classes.reserveCapacity(tokens.count)
        var scalars = [UInt32](repeating: 0, count: tokens.count)
        for (index, token) in tokens.enumerated() {
            switch token {
            case .char(_, _, let cls, let scalar, _):
                classes.append(cls)
                scalars[index] = scalar
            case .control(let cls): classes.append(cls)
            case .atomic, .edge: classes.append(.on)
            }
        }

        // Resolve embedding levels with isolate scoping.
        var levels = resolveLevels(classes: classes, scalars: scalars, baseLevel: baseLevel)

        // UAX #9 L1: reset trailing whitespace at line end to paragraph base level.
        var tail = tokens.count
        while tail > 0 {
            let idx = tail - 1
            let isTrailingWS: Bool
            switch tokens[idx] {
            case .char(_, _, let cls, _, _): isTrailingWS = cls == .ws
            case .control: isTrailingWS = true
            case .edge: isTrailingWS = true
            case .atomic: isTrailingWS = false
            }
            if isTrailingWS {
                levels[idx] = baseLevel
                tail -= 1
            } else {
                break
            }
        }

        // Group contiguous char tokens belonging to the same original text item and level
        // (unless inside an override span, where each grapheme cluster stays separate).
        // Separate .edge markers before L2 so unpaired and paired inline box edges always
        // wrap their visually leftmost/rightmost content items after reordering.
        struct ContentPiece {
            let item: InlineItem
            let originalIndex: Int
            let level: UInt8
        }
        struct EdgeMarker {
            let item: InlineItem
            let edge: InlineEdge
            let context: InlineContext
        }

        var contentPieces: [ContentPiece] = []
        var startEdges: [EdgeMarker] = []
        var endEdges: [EdgeMarker] = []
        var i = 0
        while i < tokens.count {
            switch tokens[i] {
            case .control:
                i += 1
            case .atomic(let itemIndex):
                contentPieces.append(
                    ContentPiece(
                        item: items[itemIndex],
                        originalIndex: itemIndex,
                        level: levels[i]
                    )
                )
                i += 1
            case .edge(let itemIndex, let context):
                if case .edge(let edge, _, _) = items[itemIndex] {
                    let marker = EdgeMarker(item: items[itemIndex], edge: edge, context: context)
                    if edge == .start {
                        startEdges.append(marker)
                    } else {
                        endEdges.append(marker)
                    }
                }
                i += 1
            case .char(let itemIndex, let firstRange, _, _, let splitSingle):
                guard case .text(let run) = items[itemIndex] else {
                    i += 1
                    continue
                }
                let runLevel = levels[i]
                var endBound = firstRange.upperBound
                var j = i + 1
                if !splitSingle {
                    while j < tokens.count,
                        case .char(let nextIndex, let nextRange, _, _, let nextSplit) = tokens[j],
                        nextIndex == itemIndex,
                        !nextSplit,
                        levels[j] == runLevel
                    {
                        endBound = nextRange.upperBound
                        j += 1
                    }
                }
                let sliced = run.part(firstRange.lowerBound..<endBound)
                contentPieces.append(
                    ContentPiece(
                        item: .text(sliced),
                        originalIndex: itemIndex,
                        level: runLevel
                    )
                )
                i = j
            }
        }

        // UAX #9 L2: reverse contiguous content runs at level >= k from maxLevel down to minOddLevel.
        let maxLevel = contentPieces.map(\.level).max() ?? 0
        let minOdd = contentPieces.map(\.level).filter { $0 & 1 == 1 }.min()
        if let minOdd, maxLevel >= minOdd {
            var level = maxLevel
            while level >= minOdd {
                var start: Int?
                for idx in contentPieces.indices {
                    if contentPieces[idx].level >= level {
                        if start == nil { start = idx }
                    } else if let s = start {
                        contentPieces[s..<idx].reverse()
                        start = nil
                    }
                }
                if let s = start {
                    contentPieces[s..<contentPieces.count].reverse()
                }
                if level == 0 { break }
                level -= 1
            }
        }

        // If no override is active, base direction is LTR, and L2 kept all original items
        // in logical order, return `items` unsplit so Core Text keeps shaping/selection runs intact.
        if !baseRTL, overrideDepth == 0, !hasAnyOverride(items, container: container) {
            var previousOriginal = -1
            var unchanged = true
            for piece in contentPieces {
                if piece.originalIndex < previousOriginal {
                    unchanged = false
                    break
                }
                previousOriginal = piece.originalIndex
            }
            if unchanged { return items }
        }

        // Re-insert inline box .edge markers around each box's visually outermost content items.
        if startEdges.isEmpty && endEdges.isEmpty {
            return contentPieces.map(\.item)
        }
        var openBefore: [Int: [InlineItem]] = [:]
        var closeAfter: [Int: [InlineItem]] = [:]
        var leadingUnmatched: [InlineItem] = []
        var trailingUnmatched: [InlineItem] = []

        func containsContext(_ item: InlineItem, target: InlineContext) -> Bool {
            var current = item.contextBefore
            while let ctx = current {
                if ctx === target { return true }
                current = ctx.parent
            }
            return false
        }

        for marker in startEdges {
            if let firstIdx = contentPieces.firstIndex(where: {
                containsContext($0.item, target: marker.context)
            }) {
                openBefore[firstIdx, default: []].append(marker.item)
            } else {
                leadingUnmatched.append(marker.item)
            }
        }
        for marker in endEdges.reversed() {
            if let lastIdx = contentPieces.lastIndex(where: {
                containsContext($0.item, target: marker.context)
            }) {
                closeAfter[lastIdx, default: []].append(marker.item)
            } else {
                trailingUnmatched.append(marker.item)
            }
        }

        var result: [InlineItem] = []
        result.reserveCapacity(items.count + contentPieces.count)
        result.append(contentsOf: leadingUnmatched)
        for (idx, piece) in contentPieces.enumerated() {
            if let starts = openBefore[idx] { result.append(contentsOf: starts) }
            result.append(piece.item)
            if let ends = closeAfter[idx] { result.append(contentsOf: ends) }
        }
        result.append(contentsOf: trailingUnmatched)
        return result
    }

    private static func hasAnyOverride(_ items: [InlineItem], container: Box) -> Bool {
        let cm = Mode(container)
        if cm == .bidiOverride || cm == .isolateOverride { return true }
        for item in items {
            var current = item.contextBefore
            while let context = current {
                let m = Mode(context.box)
                if m == .bidiOverride || m == .isolateOverride { return true }
                current = context.parent
            }
        }
        return false
    }

    // MARK: - Fast-path check

    private static func needsReordering(_ items: [InlineItem], container: Box, baseRTL: Bool) -> Bool {
        if baseRTL { return true }
        let containerMode = Mode(container)
        if containerMode != .normal && containerMode != .plaintext { return true }
        for item in items {
            var current: InlineContext? =
                switch item {
                case .text(let run): run.context
                case .atomic(_, _, let context): context
                case .edge(_, let context, _): context
                }
            while let context = current {
                if Mode(context.box) != .normal || context.box.directionKind.isRTL {
                    return true
                }
                current = context.parent
            }
            if case .text(let run) = item, mayContainRTL(run.text) { return true }
        }
        return false
    }

    // MARK: - CSS unicode-bidi -> explicit UAX #9 controls

    private static func openingControls(for box: Box) -> [BidiClass] {
        let mode = Mode(box)
        guard mode != .normal else { return [] }
        let rtl: Bool
        if mode == .plaintext {
            return [.fsi]
        } else if box.node["dir"]?.lowercased() == "auto" {
            return [.fsi]
        } else {
            rtl = box.directionKind.isRTL
        }
        switch mode {
        case .normal, .plaintext:
            return []
        case .embed:
            return [rtl ? .rle : .lre]
        case .isolate:
            return [rtl ? .rli : .lri]
        case .bidiOverride:
            return [rtl ? .rlo : .lro]
        case .isolateOverride:
            return [rtl ? .rli : .lri, rtl ? .rlo : .lro]
        }
    }

    private static func closingControl(for opening: BidiClass) -> BidiClass {
        switch opening {
        case .lri, .rli, .fsi: .pdi
        default: .pdf
        }
    }

    // MARK: - UAX #9 level resolution (X1–X8, W1–W7, N0–N2, I1–I2)

    static func resolveLevels(classes: [BidiClass], scalars: [UInt32], baseLevel: UInt8) -> [UInt8] {
        let count = classes.count
        var levels = Array(repeating: baseLevel, count: count)
        var resolved = classes

        // Find matching isolate spans so each isolate resolves independently (preventing
        // direction bleed into outer sequences).
        var stack: [Status] = [Status(level: baseLevel, override: .neutral, isIsolate: false)]
        var index = 0

        func nextEven(_ level: UInt8) -> UInt8 { (level + 2) & ~1 }
        func nextOdd(_ level: UInt8) -> UInt8 { (level + 1) | 1 }

        func findMatchingPDI(from start: Int) -> Int {
            var depth = 1
            var j = start + 1
            while j < count {
                switch classes[j] {
                case .lri, .rli, .fsi: depth += 1
                case .pdi:
                    depth -= 1
                    if depth == 0 { return j }
                default: break
                }
                j += 1
            }
            return count
        }

        // First pass: resolve explicit levels & recurse into isolate spans.
        var outerIndices: [Int] = []
        outerIndices.reserveCapacity(count)

        while index < count {
            let current = stack.last!
            let cls = classes[index]
            switch cls {
            case .lri, .rli, .fsi:
                let end = findMatchingPDI(from: index)
                // Determine isolate's inner base level.
                let innerBase: UInt8
                switch cls {
                case .lri:
                    innerBase = nextEven(current.level)
                case .rli:
                    innerBase = nextOdd(current.level)
                default:  // .fsi
                    let innerSlice = classes[(index + 1)..<end]
                    let isRTL = firstStrongInClasses(innerSlice) ?? (baseLevel & 1 == 1)
                    innerBase = isRTL ? nextOdd(current.level) : nextEven(current.level)
                }
                guard innerBase <= maxDepth else {
                    // UAX #9 X5a–X5c: overflow isolates do not recurse or open a new embedding level.
                    levels[index] = current.level
                    resolved[index] = .bn
                    index += 1
                    continue
                }
                // Treat the isolate as an opaque neutral in the enclosing sequence.
                levels[index] = current.level
                resolved[index] = current.override == .ltr ? .l : current.override == .rtl ? .r : .on
                outerIndices.append(index)
                if index + 1 < end {
                    let subClasses = Array(classes[(index + 1)..<end])
                    let subLevels = resolveLevels(
                        classes: subClasses,
                        scalars: Array(scalars[(index + 1)..<end]),
                        baseLevel: innerBase
                    )
                    for (offset, subLevel) in subLevels.enumerated() {
                        levels[index + 1 + offset] = subLevel
                    }
                }
                if end < count {
                    levels[end] = current.level
                    resolved[end] = .bn
                }
                index = min(end + 1, count)
                continue

            case .lre:
                let next = nextEven(current.level)
                if next <= maxDepth {
                    stack.append(Status(level: next, override: .neutral, isIsolate: false))
                }
                levels[index] = current.level
                resolved[index] = .bn

            case .rle:
                let next = nextOdd(current.level)
                if next <= maxDepth {
                    stack.append(Status(level: next, override: .neutral, isIsolate: false))
                }
                levels[index] = current.level
                resolved[index] = .bn

            case .lro:
                let next = nextEven(current.level)
                if next <= maxDepth { stack.append(Status(level: next, override: .ltr, isIsolate: false)) }
                levels[index] = current.level
                resolved[index] = .bn

            case .rlo:
                let next = nextOdd(current.level)
                if next <= maxDepth { stack.append(Status(level: next, override: .rtl, isIsolate: false)) }
                levels[index] = current.level
                resolved[index] = .bn

            case .pdf:
                if stack.count > 1, !stack.last!.isIsolate {
                    stack.removeLast()
                }
                levels[index] = stack.last!.level
                resolved[index] = .bn

            case .pdi:
                levels[index] = current.level
                resolved[index] = .bn

            default:
                levels[index] = current.level
                switch current.override {
                case .ltr: resolved[index] = .l
                case .rtl: resolved[index] = .r
                case .neutral: resolved[index] = cls
                }
                outerIndices.append(index)
            }
            index += 1
        }

        // Resolve weak (W1–W7), neutral (N0–N2), and implicit levels (I1–I2) on the outer sequence.
        let embedding: BidiClass = (baseLevel & 1 == 1) ? .r : .l
        var seqTypes = outerIndices.map { resolved[$0] }
        let seqCount = seqTypes.count
        guard seqCount > 0 else { return levels }

        // W1: NSM -> previous type (or sos).
        var prev = embedding
        for i in 0..<seqCount {
            if seqTypes[i] == .nsm {
                seqTypes[i] = prev
            } else {
                prev = seqTypes[i]
            }
        }

        // W2: EN -> AN when last strong was AL.
        var lastStrong = embedding
        for i in 0..<seqCount {
            switch seqTypes[i] {
            case .l, .r, .al: lastStrong = seqTypes[i]
            case .en where lastStrong == .al: seqTypes[i] = .an
            default: break
            }
        }

        // W3: AL -> R.
        for i in 0..<seqCount where seqTypes[i] == .al {
            seqTypes[i] = .r
        }

        // W4: single ES between EN..EN -> EN; single CS between EN..EN -> EN or AN..AN -> AN.
        if seqCount >= 3 {
            for i in 1..<(seqCount - 1) {
                let before = seqTypes[i - 1]
                let after = seqTypes[i + 1]
                if seqTypes[i] == .es, before == .en, after == .en {
                    seqTypes[i] = .en
                } else if seqTypes[i] == .cs {
                    if before == .en && after == .en {
                        seqTypes[i] = .en
                    } else if before == .an && after == .an {
                        seqTypes[i] = .an
                    }
                }
            }
        }

        // W5: sequence of ET adjacent to EN -> EN.
        var i = 0
        while i < seqCount {
            if seqTypes[i] == .et {
                var end = i
                while end < seqCount, seqTypes[end] == .et { end += 1 }
                let touchesEN =
                    (i > 0 && seqTypes[i - 1] == .en) || (end < seqCount && seqTypes[end] == .en)
                if touchesEN {
                    for j in i..<end { seqTypes[j] = .en }
                }
                i = end
            } else {
                i += 1
            }
        }

        // W6: remaining ES, ET, CS -> ON.
        for i in 0..<seqCount {
            switch seqTypes[i] {
            case .es, .et, .cs: seqTypes[i] = .on
            default: break
            }
        }

        // W7: EN -> L when last strong was L.
        lastStrong = embedding
        for i in 0..<seqCount {
            switch seqTypes[i] {
            case .l, .r: lastStrong = seqTypes[i]
            case .en where lastStrong == .l: seqTypes[i] = .l
            default: break
            }
        }

        // N0 uses the post-W7 types and the original class of following marks.
        resolveBrackets(
            &seqTypes,
            indices: outerIndices,
            scalars: scalars,
            original: classes,
            levels: levels,
            baseLevel: baseLevel
        )

        // N1 & N2: resolve neutrals (WS, ON, BN).
        func isNeutral(_ cls: BidiClass) -> Bool { cls == .ws || cls == .on || cls == .bn }
        func strongForNeutral(_ cls: BidiClass) -> BidiClass {
            (cls == .en || cls == .an) ? .r : cls
        }

        var n = 0
        while n < seqCount {
            if isNeutral(seqTypes[n]) {
                var end = n
                while end < seqCount, isNeutral(seqTypes[end]) { end += 1 }
                let leading = n > 0 ? strongForNeutral(seqTypes[n - 1]) : embedding
                let trailing = end < seqCount ? strongForNeutral(seqTypes[end]) : embedding
                let replacement = (leading == trailing) ? leading : embedding
                for j in n..<end { seqTypes[j] = replacement }
                n = end
            } else {
                n += 1
            }
        }

        // I1 & I2: implicit level adjustments.
        for (seqIndex, origIndex) in outerIndices.enumerated() {
            let cls = seqTypes[seqIndex]
            let lvl = levels[origIndex]
            if lvl & 1 == 0 {
                if cls == .r {
                    levels[origIndex] = lvl + 1
                } else if cls == .an || cls == .en {
                    levels[origIndex] = lvl + 2
                }
            } else {
                if cls == .l || cls == .en || cls == .an {
                    levels[origIndex] = lvl + 1
                }
            }
        }

        return levels
    }

    private static func firstStrongInClasses(_ slice: ArraySlice<BidiClass>) -> Bool? {
        var depth = 0
        for cls in slice {
            switch cls {
            case .lri, .rli, .fsi: depth += 1
            case .pdi: if depth > 0 { depth -= 1 }
            case .l where depth == 0: return false
            case .r where depth == 0, .al where depth == 0: return true
            default: continue
            }
        }
        return nil
    }

    // MARK: - Character classification (UAX #9 Table 4)

    private static func dominantClass(of character: Character) -> BidiClass {
        for scalar in character.unicodeScalars {
            let cls = bidiClass(of: scalar)
            if cls != .nsm && cls != .bn { return cls }
        }
        return .nsm
    }

    static func bidiClass(of scalar: Unicode.Scalar) -> BidiClass {
        let v = scalar.value
        if v < 0x80 {
            if (0x41...0x5A).contains(v) || (0x61...0x7A).contains(v) { return .l }
            if (0x30...0x39).contains(v) { return .en }
            switch v {
            case 0x09, 0x0C, 0x20: return .ws
            case 0x2B, 0x2D: return .es  // +, -
            case 0x23, 0x24, 0x25: return .et  // #, $, %
            case 0x2C, 0x2E, 0x2F, 0x3A: return .cs  // , . / :
            default: return .on
            }
        }
        if Bracket.pairs[v] != nil { return .on }
        switch v {
        // Explicit formatting controls
        case 0x200E: return .l  // LRM
        case 0x200F: return .r  // RLM
        case 0x061C: return .al  // ALM
        case 0x202A: return .lre
        case 0x202B: return .rle
        case 0x202C: return .pdf
        case 0x202D: return .lro
        case 0x202E: return .rlo
        case 0x2066: return .lri
        case 0x2067: return .rli
        case 0x2068: return .fsi
        case 0x2069: return .pdi
        // Common separators / terminators / whitespace
        case 0x00A0: return .cs
        case 0x00A2...0x00A5, 0x00B0, 0x00B1, 0x20AC: return .et
        case 0x00B2, 0x00B3, 0x00B9: return .en
        case 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x205F, 0x3000: return .ws
        // Arabic-Indic and Extended Arabic-Indic digits
        case 0x0660...0x0669, 0x06F0...0x06F9: return .an
        // Hebrew non-spacing marks and Arabic combining marks
        case 0x0591...0x05BD, 0x05BF, 0x05C1, 0x05C2, 0x05C4, 0x05C5, 0x05C7,
            0x0610...0x061A, 0x064B...0x065F, 0x0670, 0x06D6...0x06DC,
            0x06DF...0x06E4, 0x06E7, 0x06E8, 0x06EA...0x06ED:
            return .nsm
        // Hebrew & RTL scripts (R)
        case 0x0590...0x05FF, 0x07C0...0x085F, 0xFB1D...0xFB4F, 0x10800...0x10FFF, 0x1E800...0x1EFFF:
            return .r
        // Arabic & Syriac & Thaana (AL)
        case 0x0600...0x07BF, 0x0860...0x08FF, 0xFB50...0xFDFF, 0xFE70...0xFEFC:
            return .al
        // Combining diacritical marks
        case 0x0300...0x036F:
            return .nsm
        // General punctuation and symbols
        case 0x2010...0x2027, 0x2030...0x205E, 0x2190...0x2BFF:
            return .on
        default:
            return .l
        }
    }
}
