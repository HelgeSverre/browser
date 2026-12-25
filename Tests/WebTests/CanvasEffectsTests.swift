import Foundation
import Networking
import Testing
import Web

@Suite struct CanvasEffectsTests {
    private let url = URL(string: "https://example.test/")!

    /// Runs the checks on an element, an offscreen canvas and an offscreen canvas in a worker.
    private func expectPass(_ checks: String, sourceLocation: SourceLocation = #_sourceLocation) async throws
    {
        let script = """
            function run(make) {
              const failures = [];
              const check = (name, value) => { if (!value) failures.push(name); };
              const context = (width, height) => make(width, height).getContext('2d');
              const pixel = (ctx, x, y) => [...ctx.getImageData(x, y, 1, 1).data];
              const near = (name, actual, expected, tolerance = 0) => check(
                `${name}: ${actual} is not ${expected}`,
                actual.every((value, index) => Math.abs(value - expected[index]) <= tolerance)
              );
              // The alpha at a pixel of a blurred opaque area that covers every pixel before `edge`.
              const blurredEdge = (x, edge, sigma) => {
                let inside = 0, total = 0;
                for (let k = -Math.ceil(3 * sigma); k <= Math.ceil(3 * sigma); k++) {
                  const weight = Math.exp(-k * k / (2 * sigma * sigma));
                  total += weight;
                  if (x + k < edge) inside += weight;
                }
                return 255 * inside / total;
              };
              \(checks)
              return failures.join('; ') || 'pass';
            }
            """
        let page = Page(
            html: """
                <script>
                  \(script)
                  const element = (width, height) => {
                    const canvas = document.createElement('canvas');
                    canvas.width = width;
                    canvas.height = height;
                    return canvas;
                  };
                  const results = [run(element), run((width, height) => new OffscreenCanvas(width, height))];
                  new Worker('worker.js').onmessage = ({ data }) => document.title = [...results, data].join('|');
                </script>
                """,
            url: url
        )
        defer { page.close() }
        page.workerScriptLoader = { _ in
            script + "postMessage(run((width, height) => new OffscreenCanvas(width, height)));"
        }
        let session = BrowserSession()
        try await page.prepare(session: session)
        try await waitForResult(on: page, session: session) {
            $0.title != url.absoluteString || !$0.diagnostics.isEmpty
        }
        #expect(page.diagnostics.isEmpty, sourceLocation: sourceLocation)
        #expect(page.title == "pass|pass|pass", sourceLocation: sourceLocation)
    }

    @Test func shadowsFollowTheirOffsetColorAndAlpha() async throws {
        try await expectPass(
            """
            const ctx = context(12, 12);
            check('defaults', [ctx.shadowColor, ctx.shadowBlur, ctx.shadowOffsetX, ctx.shadowOffsetY].join('|')
              === 'rgba(0, 0, 0, 0)|0|0|0');
            ctx.save();
            ctx.shadowColor = '#00f';
            ctx.shadowColor = 'not a color';
            ctx.shadowOffsetX = 4;
            ctx.shadowOffsetY = 3;
            ctx.shadowBlur = -1;
            ctx.shadowOffsetX = NaN;
            ctx.shadowOffsetY = Infinity;
            check('invalid values', [ctx.shadowColor, ctx.shadowBlur, ctx.shadowOffsetX, ctx.shadowOffsetY].join('|')
              === '#0000ff|0|4|3');
            // The transform moves the shape but not the offset.
            ctx.scale(2, 2);
            ctx.fillStyle = '#f00';
            ctx.fillRect(1, 1, 1, 1);
            near('shape', pixel(ctx, 3, 3), [255, 0, 0, 255]);
            near('shadow', pixel(ctx, 6, 5), [0, 0, 255, 255]);
            near('shadow end', pixel(ctx, 7, 6), [0, 0, 255, 255]);
            near('gap', pixel(ctx, 4, 3), [0, 0, 0, 0]);
            near('after the shadow', pixel(ctx, 8, 6), [0, 0, 0, 0]);
            ctx.clearRect(0, 0, 6, 6);
            near('cleared', pixel(ctx, 6, 5), [0, 0, 0, 0]);
            // The shape's alpha, the shadow's alpha and the global alpha multiply.
            ctx.globalAlpha = 0.5;
            ctx.fillStyle = 'rgba(255, 0, 0, 0.8)';
            ctx.shadowColor = 'rgba(0, 0, 255, 0.5)';
            ctx.fillRect(1, 1, 1, 1);
            near('faint shape', pixel(ctx, 2, 2), [255, 0, 0, 102], 1);
            near('faint shadow', pixel(ctx, 6, 5), [0, 0, 255, 51], 1);
            ctx.restore();
            check('restored', ctx.shadowColor === 'rgba(0, 0, 0, 0)' && ctx.shadowOffsetX === 0);
            ctx.save();
            ctx.shadowColor = 'currentColor';
            check('current color', ctx.shadowColor === '#000000');
            // Distances that lose integer precision, or overflow when they add up, still draw the shape.
            for (const far of [2 ** 53 + 2, 1e17, 1e300, Number.MAX_VALUE]) {
              for (const sign of [1, -1]) {
                ctx.reset();
                ctx.shadowColor = '#00f';
                ctx.shadowOffsetX = ctx.shadowOffsetY = sign * far;
                ctx.filter = `drop-shadow(${sign * far}px ${sign * far}px 1px red) drop-shadow(${sign * far}px 0 red)`;
                ctx.fillRect(1, 1, 1, 1);
                near('shape with distant shadows', pixel(ctx, 1, 1), [0, 0, 0, 255]);
                ctx.fillRect(-sign * far, -sign * far, 7, 7);
                ctx.fillRect(-sign * far, -sign * far, 2 * far, 2 * far);
                ctx.shadowBlur = far;
                ctx.fillRect(4, 4, 1, 1);
                near('shape with a wide shadow', pixel(ctx, 4, 4), [0, 0, 0, 255]);
              }
            }
            ctx.reset();
            ctx.clearRect(0, 0, 12, 12);
            ctx.shadowOffsetX = 4;
            ctx.fillRect(1, 1, 1, 1);
            near('transparent shadow', pixel(ctx, 5, 1), [0, 0, 0, 0]);
            // Shadows obey the clip and the operator.
            ctx.shadowColor = '#00f';
            ctx.beginPath();
            ctx.rect(0, 0, 6, 12);
            ctx.clip();
            ctx.fillRect(1, 1, 3, 1);
            near('inside the clip', pixel(ctx, 5, 1), [0, 0, 255, 255]);
            near('outside the clip', pixel(ctx, 6, 1), [0, 0, 0, 0]);
            ctx.globalCompositeOperation = 'copy';
            ctx.fillRect(2, 4, 1, 1);
            near('copied shape', pixel(ctx, 2, 4), [0, 0, 0, 255]);
            near('overwritten shadow', pixel(ctx, 5, 1), [0, 0, 0, 0]);
            """
        )
    }

    /// The blur is a Gaussian whose deviation is half of `shadowBlur`. The shape itself is
    /// outside the canvas.
    @Test(arguments: [(8, 1), (90, 3)])
    func shadowBlurIsGaussian(blur: Int, tolerance: Int) async throws {
        try await expectPass(
            """
            const ctx = context(100, 2);
            ctx.shadowColor = 'black';
            ctx.shadowBlur = \(blur);
            ctx.shadowOffsetX = 2000;
            ctx.fillRect(-3000, -1000, 1050, 2000);
            for (const x of [5, 40, 47, 49, 50, 53, 60, 95])
              near('pixel ' + x, [pixel(ctx, x, 1)[3]], [blurredEdge(x, 50, \(blur) / 2)], \(tolerance));
            """
        )
    }

    @Test func everyKindOfDrawingCastsAShadow() async throws {
        try await expectPass(
            """
            const source = context(4, 4);
            source.fillStyle = 'rgba(0, 128, 0, 0.6)';
            source.fillRect(0, 0, 3, 4);
            const drawings = {
              fill: ctx => { ctx.beginPath(); ctx.arc(12, 12, 7, 0, 7); ctx.fill(); },
              stroke: ctx => { ctx.lineWidth = 3; ctx.strokeRect(5, 5, 12, 12); },
              fillText: ctx => { ctx.font = '18px sans-serif'; ctx.fillText('Ag', 1, 18); },
              strokeText: ctx => { ctx.font = '18px sans-serif'; ctx.strokeText('Ag', 1, 18); },
              image: ctx => ctx.drawImage(source.canvas, 6, 6),
              pattern: ctx => { ctx.fillStyle = ctx.createPattern(source.canvas, 'repeat'); ctx.fillRect(2, 2, 9, 9); },
            };
            for (const [name, draw] of Object.entries(drawings)) {
              const direct = context(24, 24), shadow = context(24, 24);
              draw(direct);
              shadow.shadowColor = '#123456';
              shadow.shadowOffsetX = 200;
              shadow.translate(-200, 0);
              draw(shadow);
              const expected = direct.getImageData(0, 0, 24, 24).data;
              const actual = shadow.getImageData(0, 0, 24, 24).data;
              let ink = 0, difference = 0;
              for (let i = 3; i < expected.length; i += 4) {
                ink += expected[i];
                difference = Math.max(difference, Math.abs(expected[i] - actual[i]));
              }
              check(name + ' ' + ink + ' ' + difference, ink > 0 && difference <= 1);
            }
            """
        )
    }

    @Test func filterFunctionsTransformColorsInOrder() async throws {
        try await expectPass(
            """
            const ctx = context(8, 2);
            const filtered = filter => {
              ctx.reset();
              ctx.filter = filter;
              ctx.fillStyle = 'rgb(32, 64, 96)';
              ctx.fillRect(0, 0, 2, 2);
              return pixel(ctx, 0, 0);
            };
            // Filter Effects 1 defines each function as a matrix over the three channels.
            for (const [filter, expected] of [
              ['none', [32, 64, 96, 255]],
              ['brightness(2)', [64, 128, 192, 255]],
              ['contrast(0)', [127.5, 127.5, 127.5, 255]],
              ['grayscale(1)', [59.5, 59.5, 59.5, 255]],
              ['hue-rotate(180deg)', [87, 55, 23, 255]],
              ['invert(100%)', [223, 191, 159, 255]],
              ['opacity(0.5)', [32, 64, 96, 127.5]],
              ['saturate(0)', [59.5, 59.5, 59.5, 255]],
              ['sepia(1)', [80, 71, 55, 255]],
              ['brightness(2) invert(1)', [191, 127, 63, 255]],
              ['invert(1) brightness(0.5)', [111.5, 95.5, 79.5, 255]],
            ]) near(filter, filtered(filter), expected, filter === 'none' ? 0 : 2);

            ctx.reset();
            check('default', ctx.filter === 'none');
            ctx.save();
            ctx.filter = 'blur( 5px )';
            for (const invalid of ['', 'inherit', 'blur', 'blur(5)', 'blur(-1px)', 'invert(1), invert(1)'])
              ctx.filter = invalid;
            check('kept text', ctx.filter === 'blur( 5px )');
            ctx.restore();
            check('restored', ctx.filter === 'none');

            // A filter list applies to images, and its result casts the canvas shadow.
            const source = context(1, 1);
            source.fillRect(0, 0, 1, 1);
            ctx.filter = 'invert(1) opacity(0.4)';
            ctx.shadowColor = '#00f';
            ctx.shadowOffsetX = 3;
            ctx.drawImage(source.canvas, 1, 0);
            near('image', pixel(ctx, 1, 0), [255, 255, 255, 102], 1);
            near('shadow of the result', pixel(ctx, 4, 0), [0, 0, 255, 102], 1);
            """
        )
    }

    @Test func spatialFiltersReachOutsideTheShape() async throws {
        try await expectPass(
            """
            const ctx = context(40, 2);
            ctx.filter = 'blur(3px)';
            // The filter follows neither the transform nor the canvas edge.
            ctx.scale(2, 2);
            ctx.fillRect(-50, -50, 60, 100);
            for (const x of [0, 14, 19, 20, 25])
              near('blur at ' + x, [pixel(ctx, x, 1)[3]], [blurredEdge(x, 20, 3)], 1);
            ctx.reset();
            ctx.filter = 'drop-shadow(500px 0 #00f) drop-shadow(0.05in 0 0 red) drop-shadow(-1px 1px)';
            ctx.fillRect(-490, 0, 1, 1);
            near('blue', pixel(ctx, 10, 0), [0, 0, 255, 255]);
            // 0.05in is 4.8px, so the red shadow covers a fifth of one pixel and the rest of the next.
            near('fraction', pixel(ctx, 14, 0), [255, 0, 0, 51], 1);
            near('red', pixel(ctx, 15, 0), [255, 0, 0, 204], 1);
            near('shadow of a shadow', pixel(ctx, 9, 1), [0, 0, 0, 255]);
            """
        )
    }

    @Test func longFilterListsKeepTheirSurfacesSmall() async throws {
        try await expectPass(
            """
            const ctx = context(40, 2);
            const draw = (filter, ...rectangles) => {
              ctx.reset();
              ctx.filter = filter;
              ctx.beginPath();
              for (const rectangle of rectangles) ctx.rect(...rectangle);
              ctx.fill();
            };
            // The last of 25 shadows of shadows ends at x = 25. The rectangle on the right keeps
            // the drawn area in reach of every stage.
            draw('drop-shadow(301px 0 red) '.repeat(25), [-1e5, 0, 1e5 - 7500, 2], [1e5, 0, 1, 2]);
            near('last shadow', pixel(ctx, 24, 0), [255, 0, 0, 255]);
            near('after the last shadow', pixel(ctx, 25, 0), [0, 0, 0, 0]);

            // Each stage doubles the number of areas that contribute to the canvas.
            const distances = Array.from({ length: 24 }, (_, index) => `drop-shadow(${300 * 2 ** index}px 0 red)`);
            draw(distances.join(' '), [3, 0, 2, 2], [-1e10, 0, 1, 2], [1e10, 0, 1, 2]);
            near('shape', pixel(ctx, 3, 0), [0, 0, 0, 255]);
            near('beside the shape', pixel(ctx, 5, 0), [0, 0, 0, 0], 1);

            // The variances of consecutive blurs add up, with or without other functions between them.
            for (const [filter, count, sigma] of [['blur(16px) ', 500, 16 * Math.sqrt(500)], ['blur(16px) opacity(1) ', 9, 48]]) {
              draw(filter.repeat(count), [-5000, -5000, 5020, 10000]);
              for (const x of [0, 19, 39])
                near(`${count} blurs at ${x}`, [pixel(ctx, x, 1)[3]], [blurredEdge(x, 20, sigma)], 2);
            }

            // A wide blur reads an area that holds millions of pattern tiles.
            const tile = context(2, 1);
            tile.fillRect(0, 0, 1, 1);
            ctx.reset();
            ctx.filter = 'blur(3000px)';
            ctx.fillStyle = ctx.createPattern(tile.canvas, 'repeat');
            ctx.fillRect(-1e5, -1e5, 2e5, 2e5);
            near('average of a pattern', pixel(ctx, 20, 1), [0, 0, 0, 127.5], 2);
            """
        )
    }

    @Test func relativeLengthsAndColorsUseTheCanvasElementStyle() async throws {
        let page = Page(
            html: """
                <canvas width=20 height=1 style="font-size: 4px; color: lime"></canvas><script>
                  const canvas = document.querySelector('canvas'), ctx = canvas.getContext('2d');
                  const pixel = x => ctx.getImageData(x, 0, 1, 1).data.join('/');
                  ctx.font = '9px serif';
                  ctx.filter = 'drop-shadow(1em 0)';
                  ctx.fillRect(0, 0, 1, 1);
                  canvas.style.fontSize = '8px';
                  ctx.fillRect(0, 0, 1, 1);
                  ctx.fillStyle = 'color-mix(in srgb, currentcolor 50%, blue)';
                  ctx.strokeStyle = 'currentcolor';
                  document.title = [pixel(4), pixel(8), pixel(9), ctx.fillStyle, ctx.strokeStyle].join('|');
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "0/255/0/255|0/255/0/255|0/0/0/0|#008080|#00ff00")
    }

    @Test func conicGradientsSweepClockwiseFromTheStartAngle() async throws {
        try await expectPass(
            """
            const ctx = context(40, 40);
            const error = body => { try { body(); } catch (error) { return error.name; } };
            check('finite', error(() => ctx.createConicGradient(NaN, 0, 0)) === 'TypeError');
            check('arguments', error(() => ctx.createConicGradient(0, 0)) === 'TypeError');
            for (const start of [0, 1, -Math.PI / 2]) {
              const gradient = ctx.createConicGradient(start, 10, 10);
              check('interface', gradient instanceof CanvasGradient);
              gradient.addColorStop(0, 'red');
              gradient.addColorStop(1, 'blue');
              ctx.fillStyle = gradient;
              ctx.setTransform(1, 0, 0, 1, 10, 10);
              ctx.fillRect(-10, -10, 40, 40);
              for (const [x, y] of [[37, 25], [30, 38], [12, 37], [2, 21], [5, 6], [22, 3], [36, 9]]) {
                const turn = (Math.atan2(y + 0.5 - 20, x + 0.5 - 20) - start) / (2 * Math.PI);
                const offset = turn - Math.floor(turn);
                near(`${start} at ${x},${y}`, pixel(ctx, x, y), [255 * (1 - offset), 0, 255 * offset, 255], 3);
              }
            }
            // The outer stops extend to both ends of the turn.
            const partial = ctx.createConicGradient(0, 10, 10);
            partial.addColorStop(0.25, 'red');
            partial.addColorStop(0.75, 'blue');
            ctx.fillStyle = partial;
            ctx.fillRect(-10, -10, 40, 40);
            near('before the first stop', pixel(ctx, 35, 30), [255, 0, 0, 255], 1);
            near('after the last stop', pixel(ctx, 35, 10), [0, 0, 255, 255], 1);
            """
        )
    }

    @Test func smoothingRemovesDetailFinerThanAPixel() async throws {
        try await expectPass(
            """
            // A wave that is too fine for the reduced image has to average out to its middle value.
            const source = context(48, 48);
            for (let x = 0; x < 48; x++) {
              const level = 127.5 + 120 * Math.sin(2 * Math.PI * (x + 0.5) / 2.4);
              source.fillStyle = `rgb(${level}, ${level}, ${level})`;
              source.fillRect(x, 0, 1, 48);
            }
            const ctx = context(16, 16);
            const falsePattern = () => {
              ctx.drawImage(source.canvas, 0, 0, 16, 16);
              const { data } = ctx.getImageData(2, 8, 12, 1);
              return Math.max(...data.filter((_, index) => index % 4 === 0).map(value => Math.abs(value - 127)));
            };
            check('default', ctx.imageSmoothingQuality === 'low');
            const errors = [falsePattern()];
            check('default ' + errors, errors[0] < 10);
            for (const quality of ['low', 'medium', 'high']) {
              ctx.save();
              ctx.imageSmoothingQuality = quality;
              ctx.imageSmoothingQuality = 'best';
              check('invalid quality', ctx.imageSmoothingQuality === quality);
              errors.push(falsePattern());
              ctx.restore();
            }
            check('order ' + errors, errors.every((error, index) => !index || error <= errors[index - 1]));
            ctx.imageSmoothingEnabled = false;
            check('nearest pixels', falsePattern() > 50);
            check('restored', ctx.imageSmoothingQuality === 'low');
            check('context', ctx.isContextLost() === false);
            """
        )
    }

    @Test func textStylesChangeMeasuredAndDrawnText() async throws {
        try await expectPass(
            """
            const ctx = context(80, 24);
            const names = ['letterSpacing', 'wordSpacing', 'fontKerning', 'fontStretch', 'fontVariantCaps', 'textRendering'];
            const values = () => names.map(name => ctx[name]).join();
            const width = text => ctx.measureText(text).width;
            const equal = (name, actual, expected) => near(name, [actual], [expected], 0.01);
            check('defaults ' + values(), values() === '0px,0px,auto,normal,normal,auto');
            ctx.save();
            ctx.font = '20px sans-serif';
            const words = width('AV ab');

            for (const [value, serialized, pixels] of [
              ['3px', '3px', 3], ['-1PX', '-1px', -1], [' 0.1em ', '0.1em', 2], ['0', '0px', 0],
              ['calc(1px + 0.125in)', 'calc(13px)', 13],
            ]) {
              ctx.letterSpacing = value;
              check('letter spacing ' + ctx.letterSpacing, ctx.letterSpacing === serialized);
              equal('spaced by ' + value, width('AV ab'), words + 5 * pixels);
            }
            ctx.letterSpacing = '1em';
            for (const invalid of ['normal', '1', '10%', 'inherit', '']) ctx.letterSpacing = invalid;
            check('invalid spacing', ctx.letterSpacing === '1em');
            ctx.font = '10px sans-serif';
            equal('relative spacing', width('ii') - 2 * width('i'), 0);
            ctx.letterSpacing = '0px';
            ctx.font = '20px sans-serif';
            ctx.wordSpacing = '7px';
            equal('word spacing', width('AV ab'), words + 7);
            ctx.wordSpacing = '0px';

            // Drawing uses the same advances: only the second letter moves.
            const ink = (from, count) => {
              const { data } = ctx.getImageData(from, 0, count, 24);
              return data.some((value, index) => index % 4 === 3 && value);
            };
            ctx.letterSpacing = '40px';
            ctx.fillText('ii', 2, 20);
            check('drawn spacing', ink(0, 10) && !ink(10, 30) && ink(40, 20));
            ctx.letterSpacing = '0px';

            const kerned = width('AV');
            ctx.fontKerning = 'none';
            equal('kerning', width('AV'), width('A') + width('V'));
            check('kerned pair', kerned < width('AV') - 0.5);
            ctx.fontKerning = 'auto';
            ctx.textRendering = 'optimizeSpeed';
            equal('fast text', width('AV'), width('A') + width('V'));
            ctx.fontKerning = 'normal';
            equal('requested kerning', width('AV'), kerned);
            ctx.textRendering = 'geometricPrecision';

            // This family has no small capitals, so reduced capitals stand in for them.
            const small = text => { ctx.font = '14px sans-serif'; const result = width(text); ctx.font = '20px sans-serif'; return result; };
            const caps = { 'small-caps': ['A', 'B'], 'all-small-caps': ['', 'AB'], 'unicase': ['b', 'A'], 'titling-caps': ['Ab', ''] };
            for (const [value, [normal, reduced]] of Object.entries(caps)) {
              ctx.fontVariantCaps = 'normal';
              const expected = width(normal) + small(reduced);
              ctx.fontVariantCaps = value;
              equal(value, width('Ab'), expected);
            }
            ctx.fontVariantCaps = 'normal';
            ctx.font = 'small-caps 20px sans-serif';
            const shorthand = width('Ab');
            equal('font shorthand', shorthand, small('B') + width('A'));

            ctx.font = '20px system-ui';
            const regular = width('mmmm');
            // This family has its own small capitals. They leave capitals alone.
            const capitals = width('MM');
            ctx.fontVariantCaps = 'small-caps';
            check('small capital glyphs', width('mmmm') !== regular && width('MM') === capitals);
            ctx.fontVariantCaps = 'normal';
            ctx.fontStretch = 'ultra-condensed';
            const condensed = width('mmmm');
            ctx.fontStretch = 'expanded';
            check('stretch ' + [condensed, regular, width('mmmm')], condensed < regular && regular < width('mmmm'));
            for (const name of names.slice(2)) ctx[name] = 'other';
            check('invalid keywords ' + values(), values() === '0px,0px,normal,expanded,normal,geometricPrecision');
            ctx.restore();
            check('restored', values() === '0px,0px,auto,normal,normal,auto');
            """
        )
    }
}
