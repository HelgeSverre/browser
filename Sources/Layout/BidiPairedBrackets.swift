extension Bidi {
    // Unicode 17.0.0 BidiBrackets.txt, opening and closing scalars.
    // © 2025 Unicode, Inc. See agent/specs/unicode/LICENSE-UNICODE-3.0.txt.
    enum Bracket {
        case open(UInt32)
        case close(UInt32)

        static let pairs: [UInt32: Bracket] = {
            let values: [(UInt32, UInt32)] = [
                (0x0028, 0x0029), (0x005B, 0x005D), (0x007B, 0x007D), (0x0F3A, 0x0F3B),
                (0x0F3C, 0x0F3D), (0x169B, 0x169C), (0x2045, 0x2046), (0x207D, 0x207E),
                (0x208D, 0x208E), (0x2308, 0x2309), (0x230A, 0x230B), (0x2329, 0x232A),
                (0x2768, 0x2769), (0x276A, 0x276B), (0x276C, 0x276D), (0x276E, 0x276F),
                (0x2770, 0x2771), (0x2772, 0x2773), (0x2774, 0x2775), (0x27C5, 0x27C6),
                (0x27E6, 0x27E7), (0x27E8, 0x27E9), (0x27EA, 0x27EB), (0x27EC, 0x27ED),
                (0x27EE, 0x27EF), (0x2983, 0x2984), (0x2985, 0x2986), (0x2987, 0x2988),
                (0x2989, 0x298A), (0x298B, 0x298C), (0x298D, 0x2990), (0x298F, 0x298E),
                (0x2991, 0x2992), (0x2993, 0x2994), (0x2995, 0x2996), (0x2997, 0x2998),
                (0x29D8, 0x29D9), (0x29DA, 0x29DB), (0x29FC, 0x29FD), (0x2E22, 0x2E23),
                (0x2E24, 0x2E25), (0x2E26, 0x2E27), (0x2E28, 0x2E29), (0x2E55, 0x2E56),
                (0x2E57, 0x2E58), (0x2E59, 0x2E5A), (0x2E5B, 0x2E5C), (0x3008, 0x3009),
                (0x300A, 0x300B), (0x300C, 0x300D), (0x300E, 0x300F), (0x3010, 0x3011),
                (0x3014, 0x3015), (0x3016, 0x3017), (0x3018, 0x3019), (0x301A, 0x301B),
                (0xFE59, 0xFE5A), (0xFE5B, 0xFE5C), (0xFE5D, 0xFE5E), (0xFF08, 0xFF09),
                (0xFF3B, 0xFF3D), (0xFF5B, 0xFF5D), (0xFF5F, 0xFF60), (0xFF62, 0xFF63),
            ]
            var result: [UInt32: Bracket] = [:]
            for (opening, closing) in values {
                // BD16 treats U+2329/U+232A and U+3008/U+3009 as equivalent.
                let key = closing == 0x232A ? 0x3009 : closing
                result[opening] = .open(key)
                result[closing] = .close(key)
            }
            return result
        }()
    }

    /// Isolate contents have already been resolved recursively. Within the remaining
    /// sequence an explicit change of embedding level starts a new level run.
    static func resolveBrackets(
        _ types: inout [BidiClass],
        indices: [Int],
        scalars: [UInt32],
        original: [BidiClass],
        levels: [UInt8],
        baseLevel: UInt8
    ) {
        var start = 0
        var preceding = baseLevel
        while start < indices.count {
            let level = levels[indices[start]]
            var end = start + 1
            while end < indices.count && levels[indices[end]] == level { end += 1 }
            let run = start..<end
            let pairs = bracketPairs(in: run, types: types, indices: indices, scalars: scalars)
            let embedding: BidiClass = level & 1 == 0 ? .l : .r
            let sos: BidiClass = max(preceding, level) & 1 == 0 ? .l : .r

            // N0 processes outer pairs first. Later pairs see already resolved
            // brackets when looking back for a strong character.
            for (opening, closing) in pairs {
                var direction: BidiClass?
                for i in (opening + 1)..<closing {
                    guard let strong = bracketDirection(types[i]) else { continue }
                    direction = strong
                    if strong == embedding { break }
                }
                guard var resolved = direction else { continue }
                if resolved != embedding {
                    resolved = sos
                    for i in (start..<opening).reversed() {
                        if let strong = bracketDirection(types[i]) {
                            resolved = strong
                            break
                        }
                    }
                }
                for position in [opening, closing] {
                    types[position] = resolved
                    var next = position + 1
                    while next < end && original[indices[next]] == .nsm {
                        types[next] = resolved
                        next += 1
                    }
                }
            }
            preceding = level
            start = end
        }
    }

    private static func bracketDirection(_ type: BidiClass) -> BidiClass? {
        switch type {
        case .r, .en, .an: .r
        case .l: .l
        default: nil
        }
    }

    private static func bracketPairs(
        in run: Range<Int>,
        types: [BidiClass],
        indices: [Int],
        scalars: [UInt32]
    ) -> [(Int, Int)] {
        var stack: [(key: UInt32, index: Int)] = []
        var result: [(Int, Int)] = []
        for i in run where types[i] == .on {
            switch Bracket.pairs[scalars[indices[i]]] {
            case .open(let key):
                // UAX #9 BD16 mandates an empty result on overflow, even for
                // pairs already completed in this isolating run sequence.
                guard stack.count < 63 else { return [] }
                stack.append((key, i))
            case .close(let key):
                guard let match = stack.lastIndex(where: { $0.key == key }) else { continue }
                result.append((stack[match].index, i))
                stack.removeSubrange(match...)
            case nil: break
            }
        }
        return result.sorted { $0.0 < $1.0 }
    }
}
