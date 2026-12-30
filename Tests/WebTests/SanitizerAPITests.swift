import Foundation
import Networking
import Testing

@testable import Web

@Suite("W3C Sanitizer API")
struct SanitizerAPITests {
    private func run(_ script: String) async throws -> String {
        let page = Page(
            html: """
                <!DOCTYPE html>
                <div id="host"></div>
                <script>
                try {
                  \(script)
                } catch (e) {
                  document.title = 'ERR:' + e.name + ':' + e.message;
                }
                </script>
                """,
            url: URL(string: "https://sanitizer.example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        return page.title
    }

    @Test func sanitizerConstructorValidationAndGetRoundTrip() async throws {
        let title = try await run(
            """
            function errName(fn) {
              try { fn(); return 'none'; } catch (e) { return e.name; }
            }

            const def1 = new Sanitizer();
            const def2 = new Sanitizer('default');
            const defConfig = def1.get();
            const roundTripped = new Sanitizer(defConfig);

            const empty = new Sanitizer({});
            const emptyConfig = empty.get();

            const custom = new Sanitizer({
              elements: [
                'p',
                { name: 'a', attributes: ['href'] },
                { name: 'svg', namespace: 'http://www.w3.org/2000/svg' },
              ],
              replaceWithChildrenElements: ['b'],
              attributes: ['class', { name: 'href', namespace: 'http://www.w3.org/1999/xlink' }],
              comments: true,
              dataAttributes: true,
            });
            const customRoundTrip = new Sanitizer(custom.get()).get();

            const errors = [
              errName(() => Sanitizer()),
              errName(() => new Sanitizer('invalid')),
              errName(() => new Sanitizer(42)),
              errName(() => new Sanitizer({ elements: ['div'], removeElements: ['p'] })),
              errName(() => new Sanitizer({ attributes: ['id'], removeAttributes: ['class'] })),
              errName(() => new Sanitizer({ dataAttributes: true })),
              errName(() => new Sanitizer({ removeAttributes: ['id'], dataAttributes: false })),
              errName(() => new Sanitizer({ elements: ['div', 'div'] })),
              errName(() => new Sanitizer({ elements: ['div', { name: 'div' }] })),
              errName(() => new Sanitizer({ elements: ['div'], replaceWithChildrenElements: ['div'] })),
              errName(() => new Sanitizer({ removeElements: ['div'], replaceWithChildrenElements: ['div'] })),
              errName(() => new Sanitizer({ elements: [{ name: 'a', attributes: ['href'], removeAttributes: ['id'] }] })),
              errName(() => new Sanitizer({ elements: [{}] })),
              errName(() => new Sanitizer({ attributes: ['id', { name: 'id', namespace: null }] })),
              errName(() => Sanitizer.prototype.get.call({})),
            ];

            const checks = [
              typeof Sanitizer === 'function',
              Sanitizer.length === 0,
              Element.prototype.setHTML.length === 1,
              ShadowRoot.prototype.setHTML.length === 1,
              Document.parseHTML.length === 1,
              Array.isArray(defConfig.elements) && defConfig.elements.length > 20,
              defConfig.elements.some(e => e.name === 'div' && e.namespace === 'http://www.w3.org/1999/xhtml'),
              !defConfig.elements.some(e => e.name === 'script'),
              defConfig.comments === false && defConfig.dataAttributes === false,
              JSON.stringify(def1.get()) === JSON.stringify(def2.get()),
              JSON.stringify(def1.get()) === JSON.stringify(roundTripped.get()),
              Array.isArray(emptyConfig.removeElements) && emptyConfig.removeElements.length === 0,
              Array.isArray(emptyConfig.removeAttributes) && emptyConfig.removeAttributes.length === 0,
              !('dataAttributes' in emptyConfig),
              JSON.stringify(custom.get()) === JSON.stringify(customRoundTrip),
            ];

            document.title = [checks.every(Boolean), ...errors].join('|');
            """
        )
        #expect(
            title
                == [
                    "true",
                    "TypeError", "TypeError", "TypeError", "TypeError", "TypeError",
                    "TypeError", "TypeError", "TypeError", "TypeError", "TypeError",
                    "TypeError", "TypeError", "TypeError", "TypeError", "TypeError",
                ].joined(separator: "|")
        )
    }

    @Test func sanitizerMutatorMethodsReturnChangeStatus() async throws {
        let title = try await run(
            """
            const s = new Sanitizer({
              elements: ['div', 'script'],
              attributes: ['id', 'onclick'],
              comments: false,
              dataAttributes: false,
            });

            const results = [
              s.allowElement('p'),
              s.allowElement('p'),
              s.allowElement({ name: 'a', attributes: ['href'] }),
              s.removeElement('div'),
              s.removeElement('div'),
              s.replaceElementWithChildren('p'),
              s.replaceElementWithChildren('p'),
              s.allowAttribute('class'),
              s.allowAttribute('class'),
              s.removeAttribute('id'),
              s.removeAttribute('id'),
              s.setComments(true),
              s.setComments(true),
              s.setDataAttributes(true),
              s.setDataAttributes(true),
              s.removeUnsafe(),
              s.removeUnsafe(),
            ];

            const cfg = s.get();
            const removeListSanitizer = new Sanitizer({ removeElements: ['span'], removeAttributes: ['title'] });
            const removeListResults = [
              removeListSanitizer.allowElement('span'),
              removeListSanitizer.allowElement('span'),
              removeListSanitizer.removeElement('iframe'),
              removeListSanitizer.allowAttribute('title'),
              removeListSanitizer.removeAttribute('style'),
              removeListSanitizer.setDataAttributes(true),
              removeListSanitizer.removeUnsafe(),
              removeListSanitizer.removeUnsafe(),
            ];

            document.title = [
              results.join(','),
              cfg.elements.map(e => e.name).join(','),
              cfg.replaceWithChildrenElements.map(e => e.name).join(','),
              cfg.attributes.map(a => a.name).join(','),
              cfg.comments,
              cfg.dataAttributes,
              removeListResults.join(','),
              ['onpagereveal', 'onpageswap'].every(name =>
                removeListSanitizer.get().removeAttributes.some(a => a.name === name)),
            ].join('|');
            """
        )
        #expect(
            title
                == [
                    "true,false,true,true,false,true,false,true,false,true,false,true,false,true,false,true,false",
                    "a",
                    "p",
                    "class",
                    "true",
                    "true",
                    "true,false,true,true,true,false,true,false",
                    "true",
                ].joined(separator: "|")
        )
    }

    @Test func elementSetHTMLSanitizesDefaultAndCustomConfigsSafely() async throws {
        let title = try await run(
            """
            const host = document.getElementById('host');
            window.xssTriggered = false;

            // Default sanitization strips scripts, iframes, handlers, javascript: URLs, comments, and data-*.
            host.setHTML(
              '<p id="ok" class="txt" data-x="1" onclick="window.xssTriggered=true">Hello</p>' +
              '<!-- secret -->' +
              '<a id="badlink" href="  JaVa&#x09;ScRiPt:alert(1)">bad</a>' +
              '<a id="goodlink" href="https://example.test/page">good</a>' +
              '<script>window.xssTriggered = true;<\\/script>' +
              '<iframe src="https://example.test/"></iframe>' +
              '<template id="tpl"><script>window.xssTriggered = true;<\\/script><b onclick="bad()">inside</b></template>'
            );

            const p = host.querySelector('p');
            const badLink = host.querySelector('#badlink');
            const goodLink = host.querySelector('#goodlink');
            const tpl = host.querySelector('#tpl');
            const defaultChecks = [
              !window.xssTriggered,
              p !== null && p.getAttribute('id') === 'ok' && p.getAttribute('class') === 'txt',
              p.getAttribute('data-x') === null && p.getAttribute('onclick') === null,
              host.querySelector('script') === null && host.querySelector('iframe') === null,
              badLink !== null && badLink.getAttribute('href') === null,
              goodLink !== null && goodLink.getAttribute('href') === 'https://example.test/page',
              !Array.from(host.childNodes).some(n => n.nodeType === 8),
              tpl !== null && tpl.content.querySelector('script') === null,
              tpl.content.querySelector('b')?.textContent === 'inside' &&
                tpl.content.querySelector('b')?.getAttribute('onclick') === null,
            ];

            // Safe mode always enforces removeUnsafe without mutating the passed Sanitizer instance.
            const permissive = new Sanitizer({
              elements: ['div', 'script', { name: 'a', attributes: ['href'] }],
              attributes: ['onclick', 'class'],
              comments: true,
              dataAttributes: true,
            });
            host.setHTML(
              '<div class="box" data-k="v" onclick="window.xssTriggered=true"><!-- kept --><script>1<\\/script><a href="https://example.test/" id="drop">go</a></div>',
              { sanitizer: permissive }
            );
            const div = host.querySelector('div');
            const customChecks = [
              permissive.get().elements.some(e => e.name === 'script'),
              permissive.get().attributes.some(a => a.name === 'onclick'),
              div !== null && div.getAttribute('class') === 'box' && div.getAttribute('data-k') === 'v',
              div.getAttribute('onclick') === null,
              host.querySelector('script') === null,
              Array.from(div.childNodes).some(n => n.nodeType === 8 && n.data === ' kept '),
              div.querySelector('a')?.getAttribute('href') === 'https://example.test/',
              div.querySelector('a')?.getAttribute('id') === null,
            ];

            // replaceWithChildrenElements lifts nested children and sanitizes them.
            host.setHTML(
              '<div><b><i><script>bad<\\/script><span class="c" onclick="x">text</span></i></b></div>',
              {
                sanitizer: {
                  elements: ['div', 'span'],
                  replaceWithChildrenElements: ['b', 'i'],
                  attributes: ['class'],
                },
              }
            );
            const replaceCheck = host.innerHTML === '<div><span class="c">text</span></div>';

            // Unsafe context element (<script>) must not receive executable text via setHTML.
            const scriptEl = document.createElement('script');
            scriptEl.setHTML('window.xssTriggered = true;');
            const scriptContextCheck = scriptEl.textContent === '' && !window.xssTriggered;

            document.title = [
              defaultChecks.every(Boolean),
              customChecks.every(Boolean),
              replaceCheck,
              scriptContextCheck,
            ].join('|');
            """
        )
        #expect(title == "true|true|true|true")
    }

    @Test func shadowRootSetHTMLAndDocumentParseHTML() async throws {
        let title = try await run(
            """
            const host = document.getElementById('host');
            const shadow = host.attachShadow({ mode: 'open' });
            shadow.setHTML(
              '<p class="s" onclick="bad()">shadow</p><script>bad()<\\/script><template shadowrootmode="open"><p>dsd</p></template>'
            );
            const shadowChecks = [
              shadow.querySelector('p')?.textContent === 'shadow',
              shadow.querySelector('p')?.getAttribute('class') === 's',
              shadow.querySelector('p')?.getAttribute('onclick') === null,
              shadow.querySelector('script') === null,
              shadow.querySelector('template') !== null,
            ];

            // ShadowRoot.setHTML with custom sanitizer config.
            shadow.setHTML('<b><em>kept</em></b><u>drop</u>', {
              sanitizer: { elements: ['em'], replaceWithChildrenElements: ['b'] },
            });
            const shadowCustomCheck = shadow.innerHTML === '<em>kept</em>';

            // Document.parseHTML with default sanitizer preserves document structure and strips XSS.
            const doc1 = Document.parseHTML(
              '<!DOCTYPE html><html><head><title>Safe</title><script>evil()<\\/script></head>' +
              '<body><p onclick="evil()">Hi</p><a href="javascript:evil()">x</a></body></html>'
            );
            const doc1Checks = [
              doc1 instanceof Document,
              doc1.title === 'Safe',
              doc1.querySelector('script') === null,
              doc1.body?.querySelector('p')?.textContent === 'Hi',
              doc1.body?.querySelector('p')?.getAttribute('onclick') === null,
              doc1.body?.querySelector('a')?.getAttribute('href') === null,
            ];

            // Document.parseHTML with custom allowlist including vs omitting html/body.
            const doc2 = Document.parseHTML('<p>only p</p><div>drop</div>', {
              sanitizer: { elements: ['html', 'body', 'p'] },
            });
            const doc3 = Document.parseHTML('<p>no html</p>', {
              sanitizer: { elements: ['p'] },
            });
            const docCustomChecks = [
              doc2.body?.innerHTML === '<p>only p</p>',
              doc3.documentElement === null && doc3.body === null,
            ];

            document.title = [
              shadowChecks.every(Boolean),
              shadowCustomCheck,
              doc1Checks.every(Boolean),
              docCustomChecks.every(Boolean),
            ].join('|');
            """
        )
        #expect(title == "true|true|true|true")
    }

    @Test func deeplyNestedSanitizationIsIterativeAndStackSafe() async throws {
        let title = try await run(
            """
            const depth = 1500;
            const host = document.getElementById('host');
            const deepHTML = '<div>'.repeat(depth) +
              '<script>evil()<\\/script><span onclick="evil()" class="leaf">ok</span>' +
              '</div>'.repeat(depth);
            host.setHTML(deepHTML);
            const leaf = host.querySelector('.leaf');
            const deepCheck = leaf !== null && leaf.textContent === 'ok' &&
              leaf.getAttribute('onclick') === null && host.querySelector('script') === null;

            const deepReplace = '<b>'.repeat(400) + '<span class="r">lifted</span><script>x<\\/script>' + '</b>'.repeat(400);
            host.setHTML(deepReplace, {
              sanitizer: { elements: ['span'], replaceWithChildrenElements: ['b'], attributes: ['class'] },
            });
            const replaceCheck = host.innerHTML === '<span class="r">lifted</span>';

            document.title = [deepCheck, replaceCheck].join('|');
            """
        )
        #expect(title == "true|true")
    }
}
