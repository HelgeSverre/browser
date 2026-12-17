import DOM
import Foundation
import Testing

struct TextGranularityTests {
    @Test(arguments: ["e\u{301}", "👩🏽‍🔬", "🇫🇷", "\r\n"])
    func characterBoundariesEncloseEveryUTF16Unit(_ cluster: String) {
        let text = "a\(cluster)b"
        let end = 1 + cluster.utf16.count
        for index in 1..<end {
            #expect(TextGranularity.character.range(containing: index, in: text) == 1..<end)
            #expect(TextGranularity.character.destination(from: index, in: text, backward: false) == end)
            #expect(TextGranularity.character.destination(from: index + 1, in: text, backward: true) == 1)
        }
    }

    @Test func wordSelectionDistinguishesSeparatorsThatMovementSkips() {
        let text = "déjà\t  !!don't\nend"
        let unit = TextGranularity.word
        #expect(unit.range(containing: 2, in: text) == 0..<4)
        #expect(unit.range(containing: 6, in: text) == 4..<7)
        #expect(unit.range(containing: 7, in: text) == 7..<8)
        #expect(unit.range(containing: 12, in: text) == 9..<14)
        #expect(unit.range(containing: 14, in: text) == 14..<15)
        #expect(unit.range(containing: 2, in: "x\r\n" as NSString) == 1..<3)
        #expect(unit.range(containing: .min, in: "") == 0..<0)
        #expect(unit.destination(from: 4, in: text, backward: false) == 14)
        #expect(unit.destination(from: 9, in: text, backward: true) == 0)
        #expect(unit.destination(from: 14, in: text, backward: false) == 18)
        #expect(unit.range(containing: .max, in: text) == 15..<18)
    }

    @Test func paragraphSelectionIncludesItsTerminatorButMovementStopsBeforeIt() {
        let text = "ab\r\n\ncd\n"
        let unit = TextGranularity.paragraph
        #expect(unit.range(containing: 3, in: text) == 0..<4)
        #expect(unit.range(containing: 4, in: text) == 4..<5)
        #expect(unit.range(containing: 8, in: text) == 8..<8)
        #expect(unit.destination(from: 0, in: text, backward: false) == 2)
        #expect(unit.destination(from: 2, in: text, backward: false) == 4)
        #expect(unit.destination(from: 4, in: text, backward: false) == 7)
        #expect(unit.destination(from: 5, in: text, backward: true) == 4)
        #expect(unit.destination(from: 4, in: text, backward: true) == 0)
    }

    @Test func longWordsAndSeparatorsKeepTheirFullExtentInsideALargeDocument() {
        let prefix = String(repeating: "a 🪴 ", count: 20_000)
        let word = String(repeating: "ä", count: 320)
        let text = prefix + word + String(repeating: " ", count: 500) + "z"
        let start = prefix.utf16.count
        let unit = TextGranularity.word
        #expect(unit.range(containing: start + 150, in: text as NSString) == start..<(start + 320))
        #expect(unit.destination(from: start + 320, in: text, backward: false) == text.utf16.count)
        #expect(unit.destination(from: text.utf16.count - 1, in: text, backward: true) == start)
    }
}
