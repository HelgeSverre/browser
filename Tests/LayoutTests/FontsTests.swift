import CoreText
import Foundation
import Testing
@testable import Layout

@Suite("CSS font resolution")
struct FontsTests {
    @Test("CSS font-family parser retains quoted commas and removes quotes")
    func parsesFamilyList() {
        #expect(FontBook.cssFamilyList("'Example, Sans', Menlo, system-ui") == ["Example, Sans", "Menlo", "system-ui"])
    }

    @Test("generic monospace resolves to a usable font")
    func resolvesGeneric() {
        let font = FontBook(fonts: [:]).font(family: "monospace", size: 17, weight: 400, italic: false)
        #expect(CTFontGetSize(font) == 17)
        #expect((CTFontCopyFamilyName(font) as String) != "LastResort")
    }

    @Test("a missing family moves through fallback list")
    func fallsBack() {
        let font = FontBook(fonts: [:]).font(family: "Definitely Missing Browser Face, Menlo", size: 13, weight: 700, italic: true)
        #expect(CTFontGetSize(font) == 13)
        #expect((CTFontCopyFamilyName(font) as String) != "LastResort")
    }

    @Test("system UI font always resolves")
    func resolvesSystemUI() {
        let font = FontBook(fonts: [:]).font(family: "system-ui", size: 15, weight: 400, italic: false)
        #expect(CTFontGetSize(font) == 15)
    }

    @Test("OpenType variable wght axis uses CSS coordinates directly")
    func selectsVariableWeight() throws {
        let url = URL(fileURLWithPath: "agent/fixtures/homepage/assets/terminal/fonts/ObelMono-VF.woff2")
        let data = try Data(contentsOf: url)
        let book = FontBook(fonts: ["Obel Mono": [data]])

        let expected = [
            (100.0, "ObelMono-Thin"),
            (400.0, "ObelMono-Regular"),
            (500.0, "ObelMono-Medium"),
            (600.0, "ObelMono-SemiBold"),
            (700.0, "ObelMono-Bold"),
            (800.0, "ObelMono-ExtraBold"),
            (900.0, "ObelMono-Black"),
        ]
        for (weight, postScriptName) in expected {
            let font = book.font(family: "Obel Mono", size: 19, weight: weight, italic: false)
            #expect(CTFontGetSize(font) == 19)
            #expect(CTFontCopyPostScriptName(font) as String == postScriptName)
        }
    }
}
