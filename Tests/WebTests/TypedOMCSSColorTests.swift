import Foundation
import Networking
import Testing

@testable import Web

@Suite("CSS Typed OM CSSColor")
struct TypedOMCSSColorTests {
    private func check(_ script: String) async throws {
        let page = Page(
            html: """
                <div id="swatch"></div>
                <script>
                  function check(ok, message) { if (!ok) throw new Error(message); }
                  function rejects(name, action) {
                    try { action(); } catch (error) { return error.name === name; }
                    return false;
                  }
                  const approx = (a, b, eps = 1e-4) => Math.abs(a - b) <= eps;
                  try {
                    \(script)
                    document.title = "passed";
                  } catch (error) { document.title = String(error); }
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "passed")
    }

    @Test("CSSColor constructs, mutates colorSpace/channels/alpha, and serializes canonically")
    func constructMutateSerialize() async throws {
        try await check(
            """
            const c = new CSSColor('display-p3', [1, 0.5, CSS.percent(25)]);
            check(c instanceof CSSColor && c instanceof CSSColorValue && c instanceof CSSStyleValue, 'inheritance');
            check(c.colorSpace instanceof CSSKeywordValue && c.colorSpace.value === 'display-p3', 'colorSpace getter');
            check(c.channels.length === 3 && c.channels[0].value === 1 && c.channels[1].value === 0.5 && c.channels[2].unit === 'percent', 'channels values');
            check(c.alpha.value === 1, 'default alpha');
            check(c.toString() === 'color(display-p3 1 0.5 25%)', 'canonical serialization: ' + c.toString());

            // Live channel mutation and alpha mutation
            c.channels[0] = 'none';
            c.channels[1] = 0.25;
            c.alpha = 0.75;
            check(c.toString() === 'color(display-p3 none 0.25 25% / 0.75)', 'mutated channels/alpha: ' + c.toString());

            // Replacing channels and colorSpace
            c.colorSpace = new CSSKeywordValue('xyz');
            c.channels = [0.2, 0.3, 0.4];
            c.alpha = 1;
            check(c.colorSpace.value === 'xyz-d65', 'xyz canonicalizes to xyz-d65');
            check(c.toString() === 'color(xyz-d65 0.2 0.3 0.4)', 'xyz serialization: ' + c.toString());

            // Iteration and array methods on channels
            const mapped = [...c.channels].map(v => v.value);
            check(mapped.join(',') === '0.2,0.3,0.4', 'channels iteration');

            // Validation errors
            check(rejects('TypeError', () => new CSSColor('invalid-space', [1, 0, 0])), 'invalid colorSpace');
            check(rejects('TypeError', () => new CSSColor('display-p3', [CSS.px(10), 0, 0])), 'invalid channel unit');
            check(rejects('TypeError', () => { c.channels[0] = CSS.deg(90); }), 'invalid channel mutation');
            check(rejects('TypeError', () => { c.colorSpace = 'not-a-space'; }), 'invalid colorSpace mutation');
            """
        )
    }

    @Test("CSSColorValue.parse and CSSStyleValue.parse parse color() without gamut clipping")
    func parseUnclampedWideGamut() async throws {
        try await check(
            """
            const p3 = CSSColorValue.parse('color(display-p3 0 1 0)');
            check(p3 instanceof CSSColor && p3.colorSpace.value === 'display-p3', 'parse display-p3');
            check(p3.channels[0].value === 0 && p3.channels[1].value === 1 && p3.channels[2].value === 0, 'unclamped p3 green');
            check(p3.toString() === 'color(display-p3 0 1 0)', 'p3 toString');

            // Out-of-gamut and negative channel values preserved without clipping
            const extended = CSSColorValue.parse('color(srgb 1.25 -0.15 0.5 / 0.6)');
            check(extended instanceof CSSColor && approx(extended.channels[0].value, 1.25) && approx(extended.channels[1].value, -0.15) && approx(extended.alpha.value, 0.6), 'unclamped extended srgb');

            // xyz alias canonicalizes to xyz-d65
            const xyz = CSSColorValue.parse('color(XYZ 0.1 0.2 0.3)');
            check(xyz instanceof CSSColor && xyz.colorSpace.value === 'xyz-d65' && xyz.toString() === 'color(xyz-d65 0.1 0.2 0.3)', 'xyz parse');

            // CSSStyleValue.parse integration on color properties and StylePropertyMap
            const styleColor = CSSStyleValue.parse('background-color', 'color(rec2020 0.8 0.2 0.1)');
            check(styleColor instanceof CSSColor && styleColor.colorSpace.value === 'rec2020', 'CSSStyleValue.parse color()');

            const map = document.getElementById('swatch').attributeStyleMap;
            map.set('color', new CSSColor('display-p3', [1, 0, 0]));
            const got = map.get('color');
            check(got instanceof CSSColorValue, 'StylePropertyMap accepts CSSColor');

            // Invalid color() syntax throws SyntaxError
            check(rejects('SyntaxError', () => CSSColorValue.parse('color(display-p3 1 0)')), 'too few channels');
            check(rejects('SyntaxError', () => CSSColorValue.parse('color(display-p3 1 0 0 0)')), 'too many channels');
            check(rejects('SyntaxError', () => CSSColorValue.parse('color(bogus 1 0 0)')), 'unknown predefined space');
            check(rejects('SyntaxError', () => CSSColorValue.parse('color(display-p3 1, 0, 0)')), 'comma syntax rejected');
            """
        )
    }

    @Test(
        "bidirectional .to() conversions preserve wide-gamut colors across all 9 predefined and 7 subclass spaces"
    )
    func wideGamutConversions() async throws {
        try await check(
            """
            // Display-P3 pure green is out of sRGB gamut; srgb channels must NOT be clipped and must round-trip cleanly.
            const p3Green = new CSSColor('display-p3', [0, 1, 0], 0.8);
            const srgb = p3Green.to('srgb');
            check(srgb instanceof CSSColor && srgb.colorSpace.value === 'srgb', 'to(srgb) returns CSSColor');
            check(srgb.channels[0].value < -0.4 && srgb.channels[1].value > 1.0 && srgb.channels[2].value < -0.2, 'out-of-gamut srgb unclamped');
            check(approx(srgb.alpha.value, 0.8), 'alpha preserved');

            const backToP3 = srgb.to('display-p3');
            check(approx(backToP3.channels[0].value, 0, 1e-3) && approx(backToP3.channels[1].value, 1, 1e-3) && approx(backToP3.channels[2].value, 0, 1e-3), 'srgb -> display-p3 round-trip');

            // Chain across ALL 9 predefined color() spaces and all 7 subclasses
            const spaces = [
              'srgb', 'srgb-linear', 'display-p3', 'a98-rgb',
              'prophoto-rgb', 'rec2020', 'xyz', 'xyz-d50', 'xyz-d65'
            ];
            let current = new CSSColor('display-p3', [0.85, 0.35, 0.15], 0.65);
            for (const space of spaces) {
              current = current.to(space);
              check(current instanceof CSSColor, 'predefined target is CSSColor: ' + space);
              const expectedName = space === 'xyz' ? 'xyz-d65' : space;
              check(current.colorSpace.value === expectedName, 'space name ' + expectedName);
              check(approx(current.alpha.value, 0.65), 'alpha preserved in ' + space);
            }
            // Through subclasses (rgb, hsl, hwb, lab, lch, oklab, oklch) and back to display-p3
            const viaSubclasses = current
              .to('oklch')
              .to('oklab')
              .to('lch')
              .to('lab')
              .to('rgb')
              .to('hsl')
              .to('hwb')
              .to('display-p3');
            check(viaSubclasses instanceof CSSColor && viaSubclasses.colorSpace.value === 'display-p3', 'back to CSSColor');
            check(
              approx(viaSubclasses.channels[0].value, 0.85, 1e-2) &&
              approx(viaSubclasses.channels[1].value, 0.35, 1e-2) &&
              approx(viaSubclasses.channels[2].value, 0.15, 1e-2) &&
              approx(viaSubclasses.alpha.value, 0.65, 1e-4),
              'full 16-space round-trip accuracy: ' + viaSubclasses.toString()
            );

            // CSSRGB.to('display-p3') and CSSKeywordValue argument to .to()
            const fromRGB = new CSSRGB(1, 0, 0).to(new CSSKeywordValue('display-p3'));
            check(fromRGB instanceof CSSColor && approx(fromRGB.channels[0].value, 0.9175, 1e-3) && approx(fromRGB.channels[1].value, 0.2003, 1e-3) && approx(fromRGB.channels[2].value, 0.1386, 1e-3), 'sRGB red -> display-p3');
            """
        )
    }

    @Test("dashed-ident custom color spaces preserve case, arbitrary channel count, and serialization")
    func dashedIdentCustomSpaces() async throws {
        try await check(
            """
            const cmyk = new CSSColor('--Device-CMYK', [0, 0.5, 1, 0.2], 0.9);
            check(cmyk instanceof CSSColor, 'custom space CSSColor');
            check(cmyk.colorSpace.value === '--Device-CMYK', 'dashed-ident preserves case');
            check(cmyk.channels.length === 4, '4 channels preserved');
            check(cmyk.toString() === 'color(--Device-CMYK 0 0.5 1 0.2 / 0.9)', 'custom space serialization: ' + cmyk.toString());

            // Parsing dashed-ident color()
            const parsed = CSSColorValue.parse('color(--Brand-Spot 0.4 0.8 none / 50%)');
            check(parsed instanceof CSSColor && parsed.colorSpace.value === '--Brand-Spot', 'parse custom space');
            check(parsed.channels.length === 3 && parsed.channels[2] instanceof CSSKeywordValue && parsed.channels[2].value === 'none', 'custom space none channel');
            check(parsed.toString() === 'color(--Brand-Spot 0.4 0.8 none / 50%)', 'parsed custom serialization');

            // Same-space conversion clones; cross-space conversion throws TypeError
            const cloned = cmyk.to('--Device-CMYK');
            check(cloned instanceof CSSColor && cloned !== cmyk && cloned.colorSpace.value === '--Device-CMYK' && cloned.channels.length === 4, 'same custom space clone');
            check(rejects('TypeError', () => cmyk.to('srgb')), 'custom -> predefined rejects');
            check(rejects('TypeError', () => new CSSRGB(1, 0, 0).to('--Device-CMYK')), 'predefined -> custom rejects');
            """
        )
    }
}
