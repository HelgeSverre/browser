import Testing

@testable import Layout

struct BidiPairedBracketsTests {
    private func levels(_ text: String, base: UInt8 = 0) -> [UInt8] {
        Bidi.resolveLevels(
            classes: text.unicodeScalars.map(Bidi.bidiClass),
            scalars: text.unicodeScalars.map(\.value),
            baseLevel: base
        )
    }

    @Test func matchingPairsTakeTheEstablishedDirection() {
        for pair in ["()", "[]", "⟦⟧", "〈〉", "〈〉", "「」", "⦍⦐", "⦏⦎"] {
            #expect(levels("א\(pair.first!)ב\(pair.last!)a") == [1, 1, 1, 1, 0], "\(pair)")
        }
        #expect(levels("a(b)א", base: 1) == [2, 2, 2, 2, 1])
        #expect(levels("א(1)a") == [1, 1, 2, 1, 0])
        #expect(levels("א(\u{301}ב)\u{301}\u{302}a") == [1, 1, 1, 1, 1, 1, 1, 0])
    }

    @Test func boundariesAndNestedPairs() {
        #expect(levels("א(בa)ב") == [1, 0, 1, 0, 0, 1])
        #expect(levels("א(ב]a") == [1, 1, 1, 0, 0])
        #expect(levels("א(ב[ג)a") == [1, 1, 1, 1, 1, 1, 0])
        #expect(levels("א(ב)\u{2066}א[ב]a\u{2069}a")[5...9] == [3, 3, 3, 3, 2])
    }

    @Test func stackOverflowDiscardsEvenCompletedPairs() {
        for depth in [63, 64] {
            let line = "א(ב)a" + String(repeating: "[", count: depth)
            #expect(levels(line)[3] == (depth == 63 ? 1 : 0))
        }
    }
}
