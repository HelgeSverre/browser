import CoreGraphics
import CoreText
import Foundation
import Testing

@testable import CSS
@testable import DOM
@testable import Graphics
@testable import HTML
@testable import Layout

@Suite("CSS Fonts 4 font-synthesis-position and font-variant-emoji")
struct FontSynthesisPositionAndEmojiTests {
    @Test(
        "font-synthesis-position and font-variant-emoji parse, expand shorthands, inherit, and report initial values"
    )
    func cssParsingShorthandsAndInheritance() {
        for (property, input, expected) in [
            ("font-synthesis-position", "auto", "auto"),
            ("font-synthesis-position", "NONE", "none"),
            ("font-synthesis-position", "bogus", nil),
            ("font-synthesis", "position", "position"),
            ("font-synthesis", "position weight", "weight position"),
            ("font-synthesis", "weight style small-caps position", "weight style small-caps position"),
            ("font-synthesis", "position position", nil),
            ("font-variant-emoji", "normal", "normal"),
            ("font-variant-emoji", "TEXT", "text"),
            ("font-variant-emoji", "emoji", "emoji"),
            ("font-variant-emoji", "Unicode", "unicode"),
            ("font-variant-emoji", "text emoji", nil),
            ("font-variant-emoji", "none", nil),
            ("font-variant", "emoji", "emoji"),
            ("font-variant", "small-caps text", "small-caps text"),
            ("font-variant", "emoji text", nil),
        ] {
            #expect(
                CSSParser.normalizedValue(input, for: property) == expected,
                "\(property): \(input)"
            )
        }

        // Initial values and inheritance via StyleSheet + CSSResolvedStyle.
        let sheet = StyleSheet(
            """
            .parent { font-synthesis: weight position; font-variant: small-caps emoji; }
            .parent-no-pos { font-synthesis: weight style; }
            .reset-variant { font-variant: normal; }
            .reset-font { font: 16px sans-serif; }
            .no-pos { font-synthesis-position: none; font-variant-emoji: text; }
            """,
            viewportWidth: 400
        )
        let parent = sheet.style(for: Node(tag: "div", attributes: ["class": "parent"]))
        // Initial values ("auto") are elided in ComputedStyle (represented as nil); non-initial ("none") is stored.
        #expect(parent["font-synthesis-weight"] == nil)
        #expect(parent["font-synthesis-style"] == "none")
        #expect(parent["font-synthesis-small-caps"] == "none")
        #expect(parent["font-synthesis-position"] == nil)
        #expect(parent["font-variant-emoji"] == "emoji")

        let parentNoPos = sheet.style(for: Node(tag: "div", attributes: ["class": "parent-no-pos"]))
        #expect(parentNoPos["font-synthesis-position"] == "none")

        // Inherited by child.
        let child = sheet.style(for: Node(tag: "span"), inheriting: parent)
        #expect(child["font-variant-emoji"] == "emoji")
        let childNoPos = sheet.style(for: Node(tag: "span"), inheriting: parentNoPos)
        #expect(childNoPos["font-synthesis-position"] == "none")

        // font-variant: normal resets font-variant-emoji back to initial (normal).
        let resetVariant = sheet.style(
            for: Node(tag: "span", attributes: ["class": "reset-variant"]),
            inheriting: parent
        )
        #expect(resetVariant["font-variant-emoji"] == nil)

        // font shorthand resets font-variant-emoji back to initial, while preserving font-synthesis-position.
        let resetFont = sheet.style(
            for: Node(tag: "span", attributes: ["class": "reset-font"]),
            inheriting: parent
        )
        #expect(resetFont["font-variant-emoji"] == nil)
        let resetFontNoPos = sheet.style(
            for: Node(tag: "span", attributes: ["class": "reset-font"]),
            inheriting: parentNoPos
        )
        #expect(resetFontNoPos["font-synthesis-position"] == "none")

        // CSSResolvedStyle initial values and shorthand serialization.
        let emptyResolved = CSSResolvedStyle(style: [:], viewport: .zero, rootFontSize: { 16 }, box: nil)
        #expect(emptyResolved.value(for: "font-synthesis-position") == "auto")
        #expect(emptyResolved.value(for: "font-variant-emoji") == "normal")
        #expect(emptyResolved.value(for: "font-synthesis") == "weight style small-caps position")

        let noPos = sheet.style(for: Node(tag: "div", attributes: ["class": "no-pos"]))
        let noPosResolved = CSSResolvedStyle(style: noPos, viewport: .zero, rootFontSize: { 16 }, box: nil)
        #expect(noPosResolved.value(for: "font-synthesis-position") == "none")
        #expect(noPosResolved.value(for: "font-variant-emoji") == "text")
        #expect(noPosResolved.value(for: "font-synthesis") == "weight style small-caps")
        #expect(noPosResolved.value(for: "font-variant") == "text")

        // Typed FontDetails fields.
        let details = FontDetails(style: noPos)
        #expect(details?.synthesizesPosition == false)
        #expect(details?.emojiVariant == .text)
        #expect(details?.positionVariant == .normal)
    }

    @Test(
        "font-synthesis-position synthesizes scaled/shifted sub and super glyphs when subs/sups is absent and suppresses when none"
    )
    func syntheticSubAndSuperPosition() throws {
        // Helvetica lacks OpenType subs/sups tables on macOS, exercising synthetic fallback.
        let baseFont = CTFontCreateWithName("Helvetica" as CFString, 20, nil)
        let normalExtent = lineExtent(of: baseFont)

        var superDetails = FontDetails()
        superDetails.positionVariant = .super
        superDetails.synthesizesPosition = true
        let superStyled = StyledFont(baseFont, details: superDetails, synthesis: FontSynthesis())
        let superSynth = try #require(fontSynthesis(of: superStyled.font))
        #expect(CTFontGetSize(superStyled.font) < 20)
        #expect(superSynth.positionScale != nil)
        #expect(superSynth.baselineOffset > 0)
        // Line extent preserves the unscaled line box height.
        let superExtent = lineExtent(of: superStyled.font)
        #expect(abs(superExtent.ascent - normalExtent.ascent) < 0.5)
        #expect(abs(superExtent.descent - normalExtent.descent) < 0.5)

        var subDetails = FontDetails()
        subDetails.positionVariant = .sub
        subDetails.synthesizesPosition = true
        let subStyled = StyledFont(baseFont, details: subDetails, synthesis: FontSynthesis())
        let subSynth = try #require(fontSynthesis(of: subStyled.font))
        #expect(CTFontGetSize(subStyled.font) < 20)
        #expect(subSynth.positionScale != nil)
        #expect(subSynth.baselineOffset < 0)

        // Glyph outline bounds shift vertically: super sits higher than normal, sub sits lower.
        let normalLine = CTLineCreateWithAttributedString(
            attributedText("2", font: baseFont, spacing: TextSpacing())
        )
        let superLine = CTLineCreateWithAttributedString(
            attributedText("2", font: superStyled.font, spacing: TextSpacing())
        )
        let subLine = CTLineCreateWithAttributedString(
            attributedText("2", font: subStyled.font, spacing: TextSpacing())
        )
        let normalBounds = outlineBounds(of: normalLine)
        let superBounds = outlineBounds(of: superLine)
        let subBounds = outlineBounds(of: subLine)
        #expect(superBounds.minY > normalBounds.minY)
        #expect(subBounds.minY < normalBounds.minY)

        // font-synthesis-position: none suppresses fallback scaling and baseline shift.
        var suppressedDetails = FontDetails()
        suppressedDetails.positionVariant = .super
        suppressedDetails.synthesizesPosition = false
        let suppressedStyled = StyledFont(baseFont, details: suppressedDetails, synthesis: FontSynthesis())
        #expect(abs(CTFontGetSize(suppressedStyled.font) - 20) < 0.01)
        #expect(fontSynthesis(of: suppressedStyled.font)?.baselineOffset ?? 0 == 0)
        #expect(fontSynthesis(of: suppressedStyled.font)?.positionScale == nil)
    }

    @Test(
        "font-variant-emoji switches between color emoji and monochrome text presentation while honoring variation selectors and ASCII"
    )
    func fontVariantEmojiPresentation() throws {
        func runFonts(for text: String, variant: FontEmojiVariant, family: String = "Helvetica") -> [CTFont] {
            var details = FontDetails()
            details.emojiVariant = variant
            let cascade = systemFontCascade(
                for: FontRequest(family: family, size: 20, details: details)
            )
            var fonts: [CTFont] = []
            cascade.forEachRun(in: text) { _, font in
                fonts.append(font)
            }
            return fonts
        }

        // 1. Text-default emoji (U+2764 HEAVY BLACK HEART): emoji -> color font, text -> non-color font.
        let heartEmoji = try #require(runFonts(for: "\u{2764}", variant: .emoji).first)
        let heartText = try #require(runFonts(for: "\u{2764}", variant: .text).first)
        #expect(CTFontGetSymbolicTraits(heartEmoji).contains(.traitColorGlyphs))
        #expect(!CTFontGetSymbolicTraits(heartText).contains(.traitColorGlyphs))

        // 2. Emoji-default character (U+26A1 HIGH VOLTAGE SIGN): emoji -> color font, text -> monochrome font.
        let boltEmoji = try #require(runFonts(for: "\u{26A1}", variant: .emoji).first)
        let boltText = try #require(runFonts(for: "\u{26A1}", variant: .text).first)
        #expect(CTFontGetSymbolicTraits(boltEmoji).contains(.traitColorGlyphs))
        #expect(!CTFontGetSymbolicTraits(boltText).contains(.traitColorGlyphs))

        // 3. Plain ASCII digits/symbols stay in the primary text font even under font-variant-emoji: emoji.
        let asciiFonts = runFonts(for: "123#*", variant: .emoji)
        #expect(!asciiFonts.isEmpty)
        #expect(asciiFonts.allSatisfy { !CTFontGetSymbolicTraits($0).contains(.traitColorGlyphs) })

        // 4. Explicit variation selectors are never overridden by font-variant-emoji.
        let baseFont = CTFontCreateWithName("Helvetica" as CFString, 20, nil)
        var emojiDetails = FontDetails()
        emojiDetails.emojiVariant = .emoji
        let styledEmoji = StyledFont(baseFont, details: emojiDetails, synthesis: FontSynthesis())
        #expect(styledEmoji.emojiPresentationFont(for: "\u{2764}\u{FE0E}") == nil)

        var textDetails = FontDetails()
        textDetails.emojiVariant = .text
        let styledText = StyledFont(baseFont, details: textDetails, synthesis: FontSynthesis())
        #expect(styledText.emojiPresentationFont(for: "\u{2764}\u{FE0F}") == nil)
    }
}
