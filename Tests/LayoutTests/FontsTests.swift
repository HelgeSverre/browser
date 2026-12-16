import AppKit
import CoreText
import Foundation
import Testing

@testable import Layout

@Suite("CSS font resolution")
struct FontsTests {
    @Test("CSS font-family parser retains quoted commas and removes quotes")
    func parsesFamilyList() {
        #expect(
            FontBook.cssFamilyList("'Example, Sans', Menlo, system-ui") == [
                "Example, Sans", "Menlo", "system-ui",
            ]
        )
    }

    @Test("generic monospace resolves to a usable font")
    func resolvesGeneric() {
        let font = FontBook(fonts: [:]).font(family: "monospace", size: 17, weight: 400, italic: false)
        #expect(CTFontGetSize(font) == 17)
        #expect((CTFontCopyFamilyName(font) as String) != "LastResort")
    }

    @Test("a missing family moves through fallback list")
    func fallsBack() {
        let font = FontBook(fonts: [:]).font(
            family: "Definitely Missing Browser Face, Menlo",
            size: 13,
            weight: 700,
            italic: true
        )
        #expect(CTFontGetSize(font) == 13)
        #expect((CTFontCopyFamilyName(font) as String) == "Menlo")
        #expect(CTFontGetSymbolicTraits(font).contains([.traitBold, .traitItalic]))
    }

    @Test("system UI aliases use native macOS weights at the requested CSS size")
    func resolvesSystemUI() {
        let book = FontBook(fonts: [:])
        for (family, weight, nativeWeight) in [
            ("system-ui", 400.0, NSFont.Weight.regular), ("BlinkMacSystemFont", 700.0, .bold),
            ("Absent Family, ui-sans-serif", 700.0, .bold),
        ] {
            let font = book.font(family: family, size: 15, weight: weight, italic: false)
            let expected = NSFont.systemFont(ofSize: 15, weight: nativeWeight)
            #expect(CTFontGetSize(font) == 15)
            #expect(
                CTFontCopyPostScriptName(font) as String == CTFontCopyPostScriptName(expected as CTFont)
                    as String
            )
        }
    }

    @Test("a variable face preserves intermediate CSS weights on its OpenType wght axis")
    func selectsVariableWeight() throws {
        let system = NSFont.systemFont(ofSize: 15) as CTFont
        let url = try #require(CTFontCopyAttribute(system, kCTFontURLAttribute) as? URL)
        let book = FontBook(fonts: ["Test Face": [try Data(contentsOf: url)]])
        let weightAxis = NSNumber(value: UInt32(0x7767_6874))
        for weight in [350.0, 625.0] {
            let font = book.font(family: "Test Face", size: 19, weight: weight, italic: false)
            let coordinates = try #require(CTFontCopyVariation(font) as? [NSNumber: NSNumber])
            #expect(coordinates[weightAxis]?.doubleValue == weight)
        }
    }
}
