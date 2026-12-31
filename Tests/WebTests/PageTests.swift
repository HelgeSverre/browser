import DOM
import Foundation
import Graphics
import ImageIO
import Layout
import Networking
import Synchronization
import Testing
import Web

@Suite struct PageTests {
    let origin = URL(string: "https://example.org/start")!

    @Test func windowNavigatorHasReadOnlyIdentityAndFrozenPreferences() async throws {
        let page = Page(
            html: """
                <script>
                  const n = navigator, proto = Navigator.prototype;
                  const get = Object.getOwnPropertyDescriptor(proto, "language").get;
                  const languages = n.languages;
                  window.navigator = null;
                  n.language = "changed";
                  let rejected = false;
                  try { get.call(Object.create(proto)); } catch (e) { rejected = e instanceof TypeError; }
                  let methodRejected = false;
                  try { proto.javaEnabled.call({}); } catch (e) { methodRejected = e instanceof TypeError; }
                  let pluginRejected = false;
                  try { PluginArray.prototype.item.call({}); } catch (e) { pluginRejected = e instanceof TypeError; }
                  let missingArgRejected = false;
                  try { n.plugins.item(); } catch (e) { missingArgRejected = e instanceof TypeError; }
                  let symbolArgRejected = false;
                  try { n.plugins.item(Symbol()); } catch (e) {
                    try { n.plugins.namedItem(Symbol()); } catch (e2) {
                      symbolArgRejected = e instanceof TypeError && e2 instanceof TypeError;
                    }
                  }
                  let constructPluginRejected = false;
                  try { new PluginArray(); } catch (e) { constructPluginRejected = e instanceof TypeError; }
                  const plugins = n.plugins, mimeTypes = n.mimeTypes;
                  const pluginChecks =
                    plugins instanceof PluginArray && plugins === n.plugins &&
                    plugins.length === 0 && plugins.item(0) === null &&
                    plugins.namedItem("PDF Viewer") === null && plugins.refresh() === undefined &&
                    Array.from(plugins).length === 0 &&
                    PluginArray.prototype[Symbol.iterator] === Array.prototype.values &&
                    mimeTypes instanceof MimeTypeArray && mimeTypes === n.mimeTypes &&
                    mimeTypes.length === 0 && mimeTypes.item(0) === null &&
                    mimeTypes.namedItem("application/pdf") === null &&
                    !("refresh" in MimeTypeArray.prototype) &&
                    Array.from(mimeTypes).length === 0 &&
                    MimeTypeArray.prototype[Symbol.iterator] === Array.prototype.values &&
                    Plugin.prototype[Symbol.iterator] === Array.prototype.values &&
                    !(Symbol.iterator in MimeType.prototype) &&
                    typeof Plugin === "function" && typeof MimeType === "function";
                  const idChecks =
                    n.appCodeName === "Mozilla" && n.appName === "Netscape" &&
                    n.appVersion === "5.0 (Macintosh)" &&
                    n.product === "Gecko" && n.productSub === "20100101" &&
                    n.vendor === "" && n.vendorSub === "" &&
                    n.oscpu === "macOS" && n.taintEnabled() === false &&
                    n.cookieEnabled === true && n.webdriver === false &&
                    n.maxTouchPoints === 0 && n.pdfViewerEnabled === false &&
                    n.javaEnabled() === false &&
                    Number.isInteger(n.hardwareConcurrency) && n.hardwareConcurrency >= 1;
                  const replaceableClientInfo = (() => {
                    const before = Object.getOwnPropertyDescriptor(window, "clientInformation");
                    const initial = window.clientInformation === n &&
                      typeof before?.get === "function" && typeof before?.set === "function" &&
                      before.enumerable && before.configurable && !("value" in before);
                    window.clientInformation = 1;
                    const after = Object.getOwnPropertyDescriptor(window, "clientInformation");
                    return initial && window.clientInformation === 1 &&
                      after?.value === 1 && after.writable && after.enumerable && after.configurable &&
                      !("get" in after) && window.navigator === n;
                  })();
                  if (rejected && methodRejected && pluginRejected && missingArgRejected &&
                      symbolArgRejected && constructPluginRejected && pluginChecks && idChecks &&
                      replaceableClientInfo &&
                      n === window.navigator && Object.getPrototypeOf(n) === proto &&
                      typeof WorkerNavigator === "undefined" && n.platform === "MacIntel" &&
                      n.onLine && n.language === languages[0] && Object.isFrozen(languages) &&
                      languages === n.languages) {
                    try { new Navigator(); } catch (e) {
                      if (e instanceof TypeError) document.title = languages.join(",");
                    }
                  }
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == PreferredLanguages.current.joined(separator: ","))
    }

    @Test func mutationObserversBatchFilteredRecordsAtTheMicrotaskCheckpoint() async throws {
        let page = Page(
            html: """
                <script>
                  const target = document.createElement('section');
                  document.body.appendChild(target);
                  target.setAttribute('data-state', 'cold');
                  let delivered = '';
                  const observer = new MutationObserver((records, receiver) => {
                    const added = records[0];
                    const attribute = records[1];
                    const characterData = records[2];
                    delivered = [records.length, receiver === observer,
                      added.type, added.target === target, added.addedNodes.length,
                      added.addedNodes.item(0) === text, attribute.attributeName,
                      attribute.oldValue, characterData.type, characterData.oldValue,
                      added.constructor === MutationRecord].join('|');
                  });
                  observer.observe(target, {
                    childList: true, attributes: true, characterData: true, subtree: true,
                    attributeOldValue: true, characterDataOldValue: true,
                    attributeFilter: Array(17000).fill('IGNORED').concat('data-state')
                  });
                  const text = document.createTextNode('before');
                  target.appendChild(text);
                  target.setAttribute('data-state', 'warm');
                  target.setAttribute('ignored', 'value');
                  text.textContent = 'after';
                  Promise.resolve().then(() => { document.title = delivered; });
                </script>
                """,
            url: origin
        )

        try await page.prepare(session: BrowserSession())

        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "3|true|childList|true|1|true|data-state|cold|characterData|before|true")
    }

    @Test func mutationObserversKeepDetachedSubtreesObservableUntilDelivery() async throws {
        let page = Page(
            html: """
                <script>
                  const root = document.createElement('section');
                  const branch = document.createElement('i');
                  const text = document.createTextNode('before');
                  branch.appendChild(text);
                  root.appendChild(branch);
                  document.body.appendChild(root);
                  let delivered = '';
                  const observer = new MutationObserver(records => {
                    delivered = records[0].type + ',' + records[1].type;
                    text.textContent = 'after-delivery';
                  });
                  observer.observe(root, { childList: true, characterData: true, subtree: true });
                  root.removeChild(branch);
                  text.textContent = 'before-delivery';
                  Promise.resolve().then(() => { document.title = delivered; });
                </script>
                """,
            url: origin
        )

        try await page.prepare(session: BrowserSession())

        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "childList,characterData")
    }

    @Test func base64UsesBinaryStringsAndForgivingDecoding() async throws {
        let page = Page(
            html: #"""
                <script>
                  const binary = "\x00\x80\xff";
                  const invalid = [() => btoa("\u0100"), () => btoa("\ud800"),
                    ...["a", "YQ=", "YQ===", "Y-Q_", "Y\vQ=="].map(s => () => atob(s))];
                  function fails(fn, kind) {
                    try { fn(); } catch (e) { return e instanceof kind; }
                    return false;
                  }
                  if (btoa.length === 1 && atob.length === 1 &&
                      btoa(binary) === "AID/" && atob("AID/") === binary &&
                      atob(" Y\tQ\n=\r=\f") === "a" && atob("YQ") === "a" && atob("YWI") === "ab" &&
                      btoa({toString: () => "a"}) === "YQ==" && atob(btoa(null)) === "null" &&
                      fails(() => atob(), TypeError) && fails(() => btoa(), TypeError) &&
                      fails(() => btoa(Symbol()), TypeError) &&
                      invalid.every(fn => {
                        try { fn(); } catch (e) {
                          return e instanceof DOMException && e.name === "InvalidCharacterError" && e.code === 5;
                        }
                        return false;
                      })) document.title = "ok";
                </script>
                """#,
            url: origin
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "ok")
    }

    @Test func textEncodingUsesUint8ViewsAndStreamingUTF8State() async throws {
        let page = Page(
            html: """
                <script>
                  const encoder = new TextEncoder();
                  const bytes = encoder.encode('A¢');
                  const target = new Uint8Array(4);
                  const into = encoder.encodeInto('A¢€', target);
                  const emoji = encoder.encodeInto('😀', new Uint8Array(4));
                  const decoder = new TextDecoder('UTF8');
                  const bom = decoder.decode(new Uint8Array([239, 187, 191, 65]));
                  const first = decoder.decode(new Uint8Array([226, 130]), { stream: true });
                  const second = decoder.decode(new Uint8Array([172]));
                  const incomplete = new TextDecoder().decode(new Uint8Array([226, 130]));
                  const offset = new Uint8Array([0, 66, 0]).subarray(1, 2);
                  let fatal = false;
                  try { new TextDecoder('utf-8', { fatal: true }).decode(new Uint8Array([255])); }
                  catch (error) { fatal = error instanceof TypeError; }
                  let receiver = false;
                  try { TextDecoder.prototype.decode.call({}); }
                  catch (error) { receiver = error instanceof TypeError; }
                  const mutated = decoder.decode(offset, { get stream() { offset[0] = 67; return false; } });
                  document.title = [encoder.encoding, bytes[0], bytes[1], bytes[2],
                    into.read, into.written, emoji.read, emoji.written, target[0], target[1], target[2], bom,
                    first.length, second, incomplete.length, mutated, fatal, receiver].join('|');
                </script>
                """,
            url: origin
        )

        try await page.prepare(session: BrowserSession())

        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "utf-8|65|194|162|2|3|2|4|65|194|162|A|0|€|1|C|true|true")
    }

    @Test func textDecoderLabelsUseASCIIWhitespace() async throws {
        let page = Page(
            html: #"""
                <script>
                  document.title = ['unicode11utf8', '\tUnicode20UTF8\r', ' X-unicode20utf8\f',
                                    'unicode-1-1-utf-8', '\vutf8', 'utf-8\u00a0', 'utf-16'].map(label => {
                    try { return new TextDecoder(label).encoding; }
                    catch (error) { return error.name; }
                  }).join('|');
                </script>
                """#,
            url: origin
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "utf-8|utf-8|utf-8|utf-8|RangeError|RangeError|utf-16le")
    }

    @Test func encodingSeesAnEmptyViewAfterTransferDuringOptionConversion() async throws {
        let page = Page(
            html: """
                <script>
                  const view = new Uint8Array([65]);
                  const text = new TextDecoder().decode(view, { get stream() {
                    structuredClone(view.buffer, {transfer: [view.buffer]});
                    return false;
                  }});
                  const {read, written} = new TextEncoder().encodeInto('x', view);
                  document.title = [text.length, read, written].join(',');
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.title == "0,0,0")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func malformedUTF8ConsumesOnlyTheValidPrefixAndResetsAfterFatalErrors() async throws {
        let page = Page(
            html: """
                <script>
                  const decoder = new TextDecoder();
                  const stream = {stream: true};
                  const prefix = decoder.decode(new Uint8Array([0xf0, 0x91]), stream);
                  const broken = decoder.decode(new Uint8Array([65, 0xed, 0xa0]), stream);
                  const bom = new Uint8Array([0xef, 0xbb, 0xbf]);
                  const tail = decoder.decode(bom);
                  const truncated = decoder.decode(new Uint8Array([0xe1, 66]));
                  const afterError = decoder.decode(new Uint8Array([0xff, 0xef, 0xbb, 0xbf]));
                  const fatal = new TextDecoder('utf-8', {fatal: true});
                  fatal.decode(bom, stream);
                  let errorName;
                  try { fatal.decode(new Uint8Array([0xff]), stream); }
                  catch (error) { errorName = error.name; }
                  document.title = [prefix, broken, tail.length, truncated, afterError.length,
                                    errorName, fatal.decode(bom).length].join('|');
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "|�A��|1|�B|2|TypeError|0")
    }

    @Test func domExceptionsExposeTheirWebIDLIdentity() async throws {
        let page = Page(
            html: """
                <script>
                  const probe = document.createElement('i');
                  const Exception = DOMException;
                  const constructed = new Exception('missing', 'NotFoundError');
                  window.DOMException = null;
                  let selector, hierarchy;
                  try { document.querySelector('#12'); } catch (error) {
                    selector = [error instanceof Exception, error instanceof Error,
                      error.name, error.code === Exception.SYNTAX_ERR].join('|');
                  }
                  try { probe.appendChild(probe); } catch (error) {
                    hierarchy = [error instanceof Exception, error.name, error.code].join('|');
                  }
                  document.title = [selector, hierarchy,
                    String(constructed), constructed.code, constructed.constructor === Exception].join('/');
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title
                == "true|true|SyntaxError|true/true|HierarchyRequestError|3/NotFoundError: missing/8/true"
        )
    }

    @Test func quotaErrorsRetainTheirOwnPrototypeAndValidateAmounts() async throws {
        let page = Page(
            html: """
                <script>
                  const Quota = QuotaExceededError;
                  const custom = new Quota("limit", {quota: "16", requested: 20});
                  const plain = new DOMException("limit", "QuotaExceededError");
                  const errors = [];
                  for (const options of [{quota: -1}, {requested: -1}, {quota: 2, requested: 1}, {quota: NaN}]) {
                    try { new Quota("", options); } catch (e) { errors.push(e.name); }
                  }
                  window.QuotaExceededError = null;
                  try { crypto.getRandomValues(new Uint8Array(65537)); } catch (e) {
                    if (e.constructor === Quota && e instanceof DOMException && e.code === 22 &&
                        e.quota === null && e.requested === null && !(plain instanceof Quota) &&
                        custom.message === "limit" && custom.quota === 16 && custom.requested === 20)
                      document.title = errors.join();
                  }
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "RangeError,RangeError,RangeError,TypeError")
    }

    @Test func windowNamesAndElementCollectionsTrackTheDocument() async throws {
        let page = Page(
            html: """
                <section id=group><i id=first></i></section>
                <script>
                  window.stamp = 7;
                  var visible = stamp;
                  const live = group.getElementsByTagName("I");
                  const before = live[0] === first && live.item(0) === first && live.length === 1;
                  const added = document.createElement("i");
                  added.id = "second";
                  group.appendChild(added);
                  const found = live[1] === second && live.namedItem("second") === added;
                  group.removeChild(first);
                  if (before && found && live.length === 1 && live[0] === added &&
                      typeof first === "undefined" && document.getElementsByTagName("i").length === 1 &&
                      window.visible === 7 && this === window && self === top && parent === window &&
                      document.defaultView === globalThis) document.title = "ok";
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "ok")
    }

    @Test func classListMutationsValidateBeforeChangingOrderedTokens() async throws {
        let page = Page(
            html: #"""
                <style>.wide { width: 42px }</style><div class="a b a"></div>
                <script>
                  const box = document.querySelector('div'), list = box.classList;
                  const results = [list.length, String(list)];
                  for (const invalid of ['', 'x\r\ny']) {
                    try { list.remove('a', invalid); } catch (e) { results.push(e.name); }
                  }
                  results.push(list.value);
                  list.add('b', 'c', 'd');
                  results.push(list.replace('a', 'c'), list.value);
                  list.remove('b', 'c');
                  results.push(list.toggle('d', false), list.toggle('wide', undefined), list.toggle('wide', true));
                  results.push(box.className);
                  list.value = 'wide\u00a0box wide wide';
                  results.push(list.length, list.contains('wide\u00a0box'));
                  document.title = results.join('|');
                </script>
                """#,
            url: origin
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title
                == "2|a b a|SyntaxError|InvalidCharacterError|a b a|true|c b d|false|true|true|wide|2|true"
        )
        let box = try #require(page.document.descendants.first { $0.tag == "div" })
        let result = page.layout(viewport: CGSize(width: 100, height: 100))
        #expect(result.frames[ObjectIdentifier(box)]?.width == 42)
    }

    @Test func classListRetainsMutationsWithoutInvalidatingUnchangedGeometry() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <style>.active { width: 17px } .ready { width: 31px }</style>
                <div id=stable class=active></div><div id=noncanonical class="active active"></div>
                <script>
                  const stable = document.getElementById('stable');
                  const noncanonical = document.getElementById('noncanonical');
                  const stableChanges = new MutationObserver(() => {});
                  const noncanonicalChanges = new MutationObserver(() => {});
                  stableChanges.observe(stable, {attributes: true});
                  noncanonicalChanges.observe(noncanonical, {attributes: true});
                  setTimeout(() => {
                    stable.classList.add('active');
                    document.title = 'same/' + stableChanges.takeRecords().length;
                    setTimeout(() => {
                      noncanonical.classList.add('active');
                      stable.classList.add('ready');
                      document.title += '/normalized/' + noncanonicalChanges.takeRecords().length
                        + '/changed/' + stableChanges.takeRecords().length;
                    }, 0);
                  }, 0);
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: session)
        let viewport = CGSize(width: 100, height: 100)
        let stable = try #require(page.document.descendants.first { $0["id"] == "stable" })
        #expect(page.layout(viewport: viewport).frames[ObjectIdentifier(stable)]?.width == 17)

        let unchanged = try #require(try await page.runDueTask(session: session))
        #expect(!unchanged.needsLayout)
        #expect(page.title == "same/1")

        let changed = try #require(try await page.runDueTask(session: session))
        #expect(changed.needsLayout)
        #expect(page.title == "same/1/normalized/1/changed/1")
        #expect(page.document.descendants.first { $0["id"] == "noncanonical" }?["class"] == "active")
        #expect(page.layout(viewport: viewport).frames[ObjectIdentifier(stable)]?.width == 31)
        #expect(page.diagnostics.isEmpty)
    }

    @Test func unusedDataAttributePreservesSynchronousGeometry() async throws {
        let session = BrowserSession()
        let page = Page(
            html: "<style>div { width: 17px } [data-width] { width: 23px }</style><div></div>",
            url: origin
        )
        try await page.prepare(
            session: session,
            viewport: .init(size: CGSize(width: 100, height: 100))
        )

        defer { page.close() }
        let unaffected = try #require(
            try await page.evaluateConsole(
                """
                const target = document.querySelector('div');
                const before = target.getBoundingClientRect().width;
                target.dataset.requestState = 'ready';
                const after = target.getBoundingClientRect().width;
                document.title = before + '/' + after;
                """,
                in: page.console,
                session: session
            )
        )

        var retained: LayoutEngine?
        #expect(!unaffected.applyLayout(to: &retained))
        #expect(page.title == "17/17")

        let affecting = try #require(
            try await page.evaluateConsole(
                """
                target.dataset.width = 'wide';
                document.title += '/' + target.getBoundingClientRect().width;
                """,
                in: page.console,
                session: session
            )
        )
        #expect(affecting.applyLayout(to: &retained))
        #expect(page.title == "17/17/23")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func unchangedStylePropertiesPreserveAttributeTextAndLayout() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <div style="width:17px;height:19px!important"></div>
                <script>
                  const box = document.querySelector('div');
                  const changes = new MutationObserver(() => {});
                  changes.observe(box, { attributes: true });
                  setTimeout(() => {
                    box.style.width = '17px';
                    box.style.setProperty('height', '19px', 'important');
                    document.title = changes.takeRecords().length + '/' + box.getAttribute('style');
                    setTimeout(() => {
                      box.style.height = '19px';
                      box.style.width = '23px';
                      box.style.cssText = box.style.cssText;
                      document.title += '/' + changes.takeRecords().length;
                    }, 0);
                  }, 0);
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: session)
        let viewport = CGSize(width: 100, height: 100)
        let box = try #require(page.document.descendants.first { $0.tag == "div" })
        #expect(page.layout(viewport: viewport).frames[ObjectIdentifier(box)]?.width == 17)

        let unchanged = try #require(try await page.runDueTask(session: session))
        #expect(!unchanged.needsLayout)
        #expect(page.title == "0/width:17px;height:19px!important")

        let changed = try #require(try await page.runDueTask(session: session))
        #expect(changed.needsLayout)
        #expect(page.title.hasSuffix("/3"))
        #expect(page.layout(viewport: viewport).frames[ObjectIdentifier(box)]?.width == 23)
        #expect(page.diagnostics.isEmpty)
    }

    @Test func parentAppendAndLiveCollectionViewsFollowDocumentMutations() async throws {
        let page = Page(
            html: """
                <section id=container class="first second"><i id=one></i></section>
                <script>
                  const container = document.getElementById('container');
                  const collection = container.getElementsByTagName('i');
                  const snapshot = document.querySelectorAll('i');
                  const originalClasses = document.getElementsByClassName('first second');
                  const added = document.createElement('i');
                  added.id = 'two';
                  const appended = container.append('start', added, 'end');
                  let live = '';
                  for (const node of collection) live += node.id;
                  let classes = '';
                  for (const token of container.classList) classes += token + ',';
                  container.className = 'third fourth';
                  const updatedClasses = document.getElementsByClassName('third fourth');
                  const beforeRejectedAppend = container.textContent;
                  const rejected = (() => {
                    try { container.append(container); return false; }
                    catch (error) { return error.name === 'HierarchyRequestError'; }
                  })();
                  if (appended === undefined && snapshot.length === 1 && collection.length === 2 &&
                      collection.item(2) === null && live === 'onetwo' && classes === 'first,second,' &&
                      container.classList[0] === 'third' && container.classList.item(1) === 'fourth' &&
                      container.classList.item(2) === null && container.classList.contains('fourth') &&
                      originalClasses.length === 0 && updatedClasses.length === 1 &&
                      updatedClasses[0] === container && document.getElementsByClassName(' ').length === 0 &&
                      rejected && container.textContent === beforeRejectedAppend &&
                      container.textContent === 'startend') document.title = 'ok';
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "ok")
    }

    @Test func computedStyleUsesTheCascadeAndUpdatesLive() async throws {
        let page = Page(
            html: """
                <style>
                  .ancestor { color: #010203; }
                  .sample { color: green; background-color: blue; --tone: calm; --Tone: sharp; }
                </style>
                <div class=ancestor><span id=inherited></span><span id=sample class=sample></span></div>
                <script>
                  const node = document.getElementById('sample');
                  const style = getComputedStyle(node);
                  if ('--tone' in style || typeof style.paddingInlineEnd !== 'string') {
                    throw new Error('CSS custom properties are not IDL members');
                  }
                  const inherited = getComputedStyle(document.getElementById('inherited')).color;
                  const initial = style.transform + ':' + style.contentVisibility;
                  const before = inherited + ':' + style.color + ':' + style.backgroundColor + ':' +
                    style.getPropertyValue('--tone') + ':' + style.getPropertyValue('--Tone');
                  node.setAttribute('style', 'color: red; --tone: warm');
                  document.title = initial + ':' + before + ':' + style.color + ':' +
                    style.getPropertyValue('--tone') + ':' + getComputedStyle(node).color;
                </script>
                """,
            url: origin
        )

        try await page.prepare(session: BrowserSession())

        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title
                == "none:visible:rgb(1, 2, 3):rgb(0, 128, 0):rgb(0, 0, 255):calm:sharp:rgb(255, 0, 0):warm:rgb(255, 0, 0)"
        )
    }

    @Test func scriptReadsFontSizeKeywordsAndRuleAttributesAsLengths() async throws {
        let page = Page(
            html: #"""
                <!doctype html>
                <style>
                  p { font-size: 24px }
                  p::before { content: "A"; font-size: smaller }
                  i { animation: grow 2s linear -1s paused }
                  @keyframes grow { from { font-size: x-large } to { font-size: xx-large } }
                  b { font-size: 10px; animation: relative 2s linear -1s paused }
                  @keyframes relative { from { font-size: smaller } to { font-size: 150% } }
                  tt { animation: family 2s linear -1s paused }
                  @keyframes family { from { font-size: large } to { font-size: initial } }
                </style>
                <p><b>x</b><tt>x</tt><s>x</s></p><i>x</i><hr>
                <script>
                  const [p, i, hr] = document.querySelectorAll("p, i, hr");
                  const log = [getComputedStyle(p, "::before").fontSize, getComputedStyle(i).fontSize];
                  const style = getComputedStyle(hr);
                  log.push(hr.offsetHeight);
                  hr.size = "6";
                  hr.color = "#00f";
                  log.push(hr.offsetHeight, style.color, style.borderTopStyle);
                  const [b, tt, s] = p.children;
                  const effect = s.animate({ fontSize: ["larger", "medium"] }, 1000);
                  effect.pause();
                  effect.currentTime = 500;
                  for (const element of [b, tt, s]) log.push(parseFloat(getComputedStyle(element).fontSize));
                  document.title = log.join("|");
                </script>
                """#,
            url: origin
        )
        try await page.prepare(
            session: BrowserSession(),
            viewport: .init(size: CGSize(width: 240, height: 160))
        )
        #expect(page.diagnostics.isEmpty)
        // 24px / 1.2, and halfway from 24px to 32px.
        // Relative sizes refer to the 24px of the parent: 20px to 36px, and 28.8px to 16px. The keywords are
        // 16px and 13px for a monospace family.
        #expect(page.title == "20px|28px|2|6|rgb(0, 0, 255)|solid|28|14.5|22.4")
    }

    @Test func typedAttributeValuesFollowTheirOwnElementAndFallback() async throws {
        let page = Page(
            html: """
                <!doctype html><style>
                  body { margin:0; font-size:10px; color:purple }
                  div { width:80px; width:attr(data-width px, 12px);
                    margin-left:attr(data-gap type(<length>), 1px);
                    color:blue; color:attr(data-ink type(<color>), red) }
                </style>
                <div data-width=36 data-gap=2em data-ink=lime></div>
                <div data-width=28 data-gap=3px data-ink="#112233"></div>
                <aside style="width:attr(data-size em, 1em)"></aside>
                <script>
                  const [a, b] = document.querySelectorAll('div');
                  const c = document.querySelector('aside'), style = getComputedStyle(a);
                  const log = [];
                  function read() {
                    log.push(style.width, a.offsetWidth, a.offsetLeft, style.color,
                             b.offsetWidth, b.offsetLeft, getComputedStyle(b).color, c.offsetWidth);
                  }
                  read();
                  a.setAttribute('data-width','44');
                  a.setAttribute('data-gap','wrong');
                  a.setAttribute('data-ink','purple');
                  c.setAttribute('data-size','3');
                  read();
                  a.removeAttribute('data-width');
                  a.removeAttribute('data-gap');
                  a.setAttribute('data-ink','wrong');
                  c.removeAttribute('data-size');
                  read();
                  log.push(CSS.supports('width','attr(data-width px, 12px)'),
                           CSS.supports('color','attr(data-ink type(<color>), red)'));
                  document.title = log.join('|');
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        try await page.prepare(
            session: BrowserSession(),
            viewport: .init(size: CGSize(width: 240, height: 160))
        )
        #expect(page.diagnostics.isEmpty)
        let peer = "28|3|rgb(17, 34, 51)"
        #expect(
            page.title == "36px|36|20|rgb(0, 255, 0)|\(peer)|10|"
                + "44px|44|1|rgb(128, 0, 128)|\(peer)|30|"
                + "12px|12|1|rgb(255, 0, 0)|\(peer)|10|true|true"
        )
    }

    @Test func computedPseudoStylesInheritFromTheirOriginAndStayLive() async throws {
        let page = Page(
            html: #"""
                <style>
                  p::before { color: var(--ink); content: "A" }
                  p:after { background-color: currentColor; content: attr(data-mark) '!' }
                  p.active::before { --ink: blue }
                </style>
                <p style="color: red; --ink: green; position: relative"></p>
                <script>
                  const p = document.querySelector("p");
                  const before = getComputedStyle(p, ":be\\66 ore");
                  const after = getComputedStyle(p, {toString() { return "::AFTER"; }});
                  const log = [before.color, before.content, after.backgroundColor, after.position, after.content];
                  p.className = "active";
                  p.setAttribute("data-mark", "B");
                  log.push(before.getPropertyValue("--ink"), before.color, getComputedStyle(p).color, after.content);
                  document.styleSheets[0].cssRules[1].style.color = "purple";
                  log.push(after.color, after.backgroundColor);
                  document.title = log.join("|");
                </script>
                """#,
            url: origin
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title == #"rgb(0, 128, 0)|"A"|rgb(255, 0, 0)|static|"" "!"|blue|rgb(0, 0, 255)|"#
                + #"rgb(255, 0, 0)|"B" "!"|rgb(128, 0, 128)|rgb(128, 0, 128)"#
        )
    }

    @Test func documentScriptsCollectionIsLiveAndTreeOrdered() async throws {
        let page = Page(
            html: """
                <script id=first></script>
                <script id=second></script>
                <script id=probe>
                  const scripts = document.scripts;
                  const log = [
                    scripts === document.scripts, scripts instanceof HTMLCollection, scripts.length,
                    scripts[0].id, scripts.item(1).id, scripts[2].id, scripts.namedItem('first') === scripts[0]
                  ];
                  const added = document.createElement('script');
                  added.id = 'added';
                  document.head.appendChild(added);
                  log.push(scripts.length, scripts[3].id);
                  added.remove();
                  log.push(scripts.length, scripts[3]);
                  document.title = log.join();
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "true,true,3,first,second,probe,true,4,added,3,")
    }

    @Test func computedStyleOnlyParsesArgumentsStartingWithAColon() async throws {
        let page = Page(
            html: """
                <section style="color: green"></section>
                <script>
                  const node = document.querySelector("section");
                  const read = pseudo => getComputedStyle(node, pseudo);
                  const ordinary = [null, undefined, "", "before", " ::after"];
                  const invalid = [":hover", "::unknown", "::before ", "::after()", ":hover::before", "::part(x)"];
                  document.title = ordinary.every(name => read(name).color === "rgb(0, 128, 0)") &&
                    invalid.every(name => {
                      const style = read(name);
                      return style.length === 0 && style.color === "" && style.getPropertyValue("opacity") === "";
                    });
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "true")
    }

    @Test func computedFontWeightTracksTheParentWithoutRepeatingRelativeSteps() async throws {
        let page = Page(
            html: """
                <section><span style="font-weight: bolder"><i></i></span></section>
                <script>
                  const parent = document.querySelector('section');
                  const child = document.querySelector('span');
                  const descendant = getComputedStyle(document.querySelector('i'));
                  const read = () => [getComputedStyle(parent).fontWeight,
                    getComputedStyle(child).getPropertyValue('font-weight'), descendant.fontWeight].join('/');
                  const initial = read();
                  parent.style.fontWeight = 'bold';
                  const heavier = read();
                  child.style.fontWeight = 'lighter';
                  document.title = [initial, heavier, child.style.fontWeight, read()].join('|');
                </script>
                """,
            url: origin
        )

        try await page.prepare(session: BrowserSession())

        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "400/700/700|700/900/900|lighter|700/400/400")
    }

    @Test func computedStyleSerializesWhiteSpaceAndFloatAfterSiblingRemoval() async throws {
        let page = Page(
            html: """
                <style>
                  section { white-space: pre; }
                  .item { float: LEFT; float: unsupported; }
                  .item:last-child { float: right; white-space: pre-line; }
                </style>
                <section><i id=first class=item></i><i id=last class=item></i></section>
                <script>
                  const first = document.getElementById('first');
                  const last = document.getElementById('last');
                  const resolved = getComputedStyle(first);
                  const read = () => [resolved.whiteSpace, resolved.getPropertyValue('white-space'),
                    resolved.cssFloat, resolved.getPropertyValue('float')].join('|');
                  const before = read();
                  last.remove();
                  const after = read();
                  first.style.whiteSpace = 'pre-wrap';
                  first.style.whiteSpace = 'invalid';
                  first.style.textWrapMode = 'nowrap';
                  first.style.cssFloat = 'inline-end';
                  first.style.cssFloat = 'invalid';
                  const edited = read();
                  first.removeAttribute('style');
                  first.style.position = 'absolute';
                  document.title = [before, after, edited, read()].join('/');
                </script>
                """,
            url: origin
        )

        try await page.prepare(session: BrowserSession())

        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title == "pre|pre|left|left/pre-line|pre-line|right|right/pre|pre|inline-end|inline-end/"
                + "pre-line|pre-line|none|none"
        )
    }

    @Test func scriptMutatesLayoutAndCookies() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <style>.active { height: 32px; background: #ff0000 }</style>
                <svg><title>Icon</title></svg><p id="greeting">Before</p>
                <script>
                  let p = document.getElementById('greeting');
                  p.className = 'active';
                  p.textContent = 'Hello ' + (2 + 2);
                  document.title = '  ' + p.textContent + '   test  ';
                  document.cookie = 'theme=dark; Path=/';
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: session)
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "Hello 4 test")
        #expect(page.document.descendants.first { $0.tag == "svg" }?.textContent == "Icon")
        let node = try #require(page.document.descendants.first { $0["id"] == "greeting" })
        #expect(node.textContent == "Hello 4")
        let result = page.layout(viewport: CGSize(width: 400, height: 250))
        #expect(result.frames[ObjectIdentifier(node)]?.height == 32)
        #expect(
            result.displayList.commands.contains { command in
                if case .fill(_, let color, _) = command { return color == Color(1, 0, 0, 1) }
                return false
            }
        )
        #expect(await session.documentCookie(for: origin) == "theme=dark")
    }

    @Test func adoptedSheetsCascadeWithinTheirTreeAndShareLiveRules() async throws {
        let page = Page(
            html: """
                <style>p { width: 10px; height: 21px }</style>
                <p></p><div></div>
                <script>
                  const root = document.querySelector("div").attachShadow({mode: "open"});
                  const inner = document.createElement("p");
                  root.appendChild(inner);
                  const outerStyle = getComputedStyle(document.querySelector("p"));
                  const innerStyle = getComputedStyle(inner);
                  const shared = new CSSStyleSheet();
                  const list = shared.cssRules;
                  shared.replaceSync("p { width: 30px }");
                  const old = list[0];
                  const local = new CSSStyleSheet({ disabled: true });
                  local.replaceSync("p { height: 45px }");
                  const style = document.createElement("style");
                  style.textContent = "p { height: 15px }";
                  root.appendChild(style);
                  const adopted = root.adoptedStyleSheets;
                  document.adoptedStyleSheets = [shared];
                  root.adoptedStyleSheets = [shared, local];
                  const values = [document.styleSheets[0] instanceof CSSStyleSheet,
                    document.styleSheets.length, outerStyle.width, innerStyle.width,
                    outerStyle.height, innerStyle.height];
                  local.disabled = false;
                  values.push(adopted === root.adoptedStyleSheets, root.styleSheets.length, innerStyle.height);
                  shared.replaceSync("p { width: 40px }");
                  list[0].style.width = "55px";
                  values.push(old.parentStyleSheet === null, outerStyle.width, innerStyle.width);
                  document.adoptedStyleSheets = [];
                  values.push(outerStyle.width, innerStyle.width);
                  document.title = values.join("|");
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "true|1|30px|30px|21px|15px|true|1|45px|true|55px|55px|10px|55px")
        let result = page.layout(viewport: CGSize(width: 320, height: 160))
        let host = try #require(page.document.descendants.first { $0.tag == "div" })
        let inner = try #require(host.shadowRoot?.children.first)
        #expect(result.frames[ObjectIdentifier(inner)]?.size == CGSize(width: 55, height: 45))
    }

    @Test func scrollAnchoringPreservesPositionAcrossRelayout() async throws {
        let session = BrowserSession()
        let viewport = CGSize(width: 320, height: 200)
        let page = Page(
            html: """
                <style>
                  body { margin: 0; }
                  #top { height: 200px; }
                  #anchor { height: 100px; }
                  #tail { height: 500px; }
                </style>
                <div id="top"></div>
                <div id="anchor"></div>
                <div id="tail"></div>
                """,
            url: origin
        )
        defer { page.close() }
        try await page.prepare(session: session)

        func currentScroll() async throws -> String {
            _ = try await page.evaluateConsole(
                "document.title = String(window.scrollY)",
                in: page.console,
                session: session
            )
            return page.title
        }

        // At scroll == 0, growing content above does not shift scroll.
        _ = page.layout(viewport: viewport, scroll: 0)
        _ = try await page.evaluateConsole(
            "document.getElementById('top').style.height = '260px'",
            in: page.console,
            session: session
        )
        _ = page.layout(viewport: viewport)
        #expect(try await currentScroll() == "0")

        // Scroll down to 280 so #anchor (now at 260..360) is the anchor.
        _ = page.layout(viewport: viewport, scroll: 280)
        #expect(try await currentScroll() == "280")

        // Insert a 90px element above #anchor; relayout shifts scroll to 370.
        _ = try await page.evaluateConsole(
            "const el = document.createElement('div'); el.style.height = '90px'; document.body.prepend(el);",
            in: page.console,
            session: session
        )
        _ = page.layout(viewport: viewport)
        #expect(try await currentScroll() == "370")

        // Explicit scroll skips anchoring and resets the anchor at the explicit offset.
        _ = page.layout(viewport: viewport, scroll: 200)
        #expect(try await currentScroll() == "200")

        // overflow-anchor: none on body suppresses adjustment across relayout.
        _ = try await page.evaluateConsole(
            """
            document.body.style.overflowAnchor = 'none';
            const el2 = document.createElement('div');
            el2.style.height = '50px';
            document.body.prepend(el2);
            """,
            in: page.console,
            session: session
        )
        _ = page.layout(viewport: viewport)
        #expect(try await currentScroll() == "200")

        // A second relayout with overflow-anchor: none (scrollAnchor is now nil) still preserves scroll.
        _ = page.layout(viewport: viewport)
        #expect(try await currentScroll() == "200")
    }

    @Test func scriptedScrollAnchorsAcrossAResizeBeforeOrAfterPaint() async throws {
        let session = BrowserSession()
        let viewport = CGSize(width: 320, height: 200)

        func position(
            shrinkingBy amount: Int,
            paintFirst: Bool = false,
            consumeRequest: Bool = false,
            anchoring: Bool = true,
            laterScroll: Bool = false
        ) async throws -> String {
            let page = Page(
                html: """
                    <style>
                      html { overflow-anchor: \(anchoring ? "auto" : "none") }
                      body { margin:0 } header { position:sticky; top:0; height:80px }
                      main { height:600px }
                    </style>
                    <div style="height:200px"></div><header></header><main></main>
                    <script>
                      addEventListener("scroll", () => {
                        document.querySelector("header").style.height = "\(80 - amount)px";
                        \(laterScroll ? "scrollTo(0, 280)" : "")
                      }, {once:true});
                    </script>
                    """,
                url: origin
            )
            defer { page.close() }
            try await page.prepare(session: session, viewport: .init(size: viewport))
            _ = page.layout(viewport: viewport, scroll: 0)
            _ = try await page.evaluateConsole("scrollTo(0,240)", in: page.console, session: session)
            // A host can consume a request before drawing, or take it at paint time.
            let current = consumeRequest || paintFirst ? try #require(page.takeRequestedScroll()) : 0
            if paintFirst { _ = page.makeLayout(viewport: viewport).paint(scroll: current) }
            while try await page.runDueTask(session: session) != nil {}
            let layout = page.makeLayout(viewport: viewport)
            let offset = page.takeRequestedScroll(in: layout, preserving: current) ?? current
            _ = layout.paint(scroll: offset)
            _ = try await page.evaluateConsole(
                "document.title = [scrollY, document.querySelector('main').getBoundingClientRect().top].join(',')",
                in: page.console,
                session: session
            )
            #expect(page.diagnostics.isEmpty)
            return page.title
        }

        // The first row starts 40px below the viewport edge at the requested offset.
        #expect(try await position(shrinkingBy: 20) == "220,40")
        #expect(try await position(shrinkingBy: 32, consumeRequest: true) == "208,40")
        #expect(try await position(shrinkingBy: 32, paintFirst: true) == "208,40")
        #expect(try await position(shrinkingBy: 32, anchoring: false) == "240,8")
        #expect(try await position(shrinkingBy: 20, laterScroll: true) == "280,-20")
    }

    @Test func cssEscapeSerializesIdentifiersForSelectors() async throws {
        let page = Page(
            html: """
                <select>
                  <option value="123">numeric</option>
                  <option value="-1abc">negative</option>
                  <option value="two words">space</option>
                  <option value="a.b">dot</option>
                  <option value="a\\b">slash</option>
                  <option value="a&quot;b">quote</option>
                  <option value="é😀">unicode</option>
                </select>
                <script>
                  const escapes = [
                    CSS.escape("123"), CSS.escape("-1abc"), CSS.escape("-"), CSS.escape("--x"),
                    CSS.escape("two words"), CSS.escape("a.b"), CSS.escape("a\\\\b"),
                    CSS.escape('a"b'), CSS.escape("\\u0000"), CSS.escape("\\u0001"),
                    CSS.escape("\\u007f"), CSS.escape("é😀"), CSS.escape("a\\nb")
                  ];
                  const values = ["123", "-1abc", "two words", "a.b", "a\\\\b", 'a"b', "é😀"];
                  const matches = values.map(value => {
                    const option = document.querySelector(`option[value="${CSS.escape(value)}"]`);
                    return option ? option.textContent : "missing";
                  });
                  let missing = "";
                  try { CSS.escape(); } catch (error) { missing = error.name; }
                  document.title = [CSS.escape.length, ...escapes, matches.join(","), missing].join("|");
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title
                == "1|\\31 23|-\\31 abc|\\-|--x|two\\ words|a\\.b|a\\\\b|a\\\"b|�|\\1 |\\7f |é😀|a\\a b|numeric,negative,space,dot,slash,quote,unicode|TypeError"
        )
    }

    @Test func synchronousTextMeasurementsRespectLineBreaksAndChildSelectors() async throws {
        let page = Page(
            html: """
                <style>
                  main { line-height: 20px }
                  section, div { display: contents }
                  section { white-space: pre }
                  article:empty { height: 7px }
                  article:has(> i) + aside { height: 11px }
                </style>
                <main><section><div><article>a<i>!</i></article><aside></aside></div></section></main>
                <script>
                  const box = document.querySelector('article'), suffix = box.lastChild;
                  const sibling = box.nextElementSibling;
                  const values = [box.offsetHeight, sibling.offsetHeight];
                  box.textContent = 'b\\nc';
                  box.appendChild(suffix);
                  values.push(box.offsetHeight, sibling.offsetHeight);
                  box.textContent = 'd';
                  values.push(box.offsetHeight, sibling.offsetHeight);
                  box.textContent = 'e\\nf';
                  values.push(box.offsetHeight);
                  box.textContent = '';
                  values.push(box.offsetHeight);
                  const wrapper = box.parentNode, outer = document.querySelector('main');
                  wrapper.textContent = 'x';
                  values.push(outer.offsetHeight);
                  wrapper.textContent = 'y\\nz';
                  values.push(outer.offsetHeight);
                  document.title = values.join(',');
                </script>
                """,
            url: origin
        )
        try await page.prepare(
            session: BrowserSession(),
            viewport: .init(size: CGSize(width: 200, height: 100))
        )
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "20,11,40,11,20,0,40,7,20,40")
    }

    @Test func nestedShadowHostsCascadeAcrossContextsAndInheritCustomProperties() async throws {
        let page = Page(
            html: """
                <style>@layer base { div { width: 60px } }</style>
                <div style="height: 11px !important"></div><div></div>
                <script>
                  const outer = document.querySelector("div"), other = outer.nextElementSibling;
                  const sheet = new CSSStyleSheet();
                  sheet.replaceSync(`:host { --unit: 13px; height: 20px !important }
                    :host([wide]) { --unit: 22px; width: 90px }
                    :host > section { width: var(--unit) }`);
                  const root = outer.attachShadow({mode:"open"});
                  root.adoptedStyleSheets = [sheet];
                  other.attachShadow({mode:"open"}).adoptedStyleSheets = [sheet];
                  const inner = document.createElement("section");
                  root.appendChild(inner);
                  const nested = new CSSStyleSheet();
                  nested.replaceSync(":host { width: 80px; height: var(--unit) }");
                  inner.attachShadow({mode:"closed"}).adoptedStyleSheets = [nested];
                  const values = [inner.offsetWidth, inner.offsetHeight];
                  outer.setAttribute("wide", "");
                  values.push(outer.offsetWidth, outer.offsetHeight, inner.offsetWidth, inner.offsetHeight,
                    getComputedStyle(other).getPropertyValue("--unit"));
                  document.title = values.join("|");
                </script>
                """,
            url: origin
        )
        try await page.prepare(
            session: BrowserSession(),
            viewport: .init(size: CGSize(width: 320, height: 160))
        )
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "13|13|60|20|22|22|13px")
    }

    @Test func replacingConstructedSheetsLocksMutationsUntilResolution() async throws {
        let page = Page(
            html: """
                <style>p { width: 10px }</style><p></p>
                <script>
                  const sheet = new CSSStyleSheet();
                  const existing = document.styleSheets[0];
                  const result = [];
                  try { document.adoptedStyleSheets = [existing]; } catch (e) { result.push(e.name); }
                  const other = document.implementation.createHTMLDocument();
                  try { other.adoptedStyleSheets.push(sheet); } catch (e) { result.push(e.name); }
                  try { existing.replaceSync(""); } catch (e) { result.push(e.name); }
                  document.adoptedStyleSheets.push(sheet);
                  const pending = sheet.replace("@import 'ignored.css'; p { width: 25px }");
                  try { sheet.insertRule("p {}"); } catch (e) { result.push(e.name); }
                  pending.then(value => {
                    result.push(value === sheet, sheet.cssRules.length,
                      getComputedStyle(document.querySelector("p")).width);
                    document.title = result.join("|");
                  });
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "NotAllowedError|NotAllowedError|NotAllowedError|NotAllowedError|true|1|25px")
    }

    @Test func styleRulesExposeSpecifiedValuesWithoutResolvingTheCascade() async throws {
        let page = Page(
            html: """
                <style>.tile, .other {
                    color: red;
                    color: blue !important;
                    background-color: lime;
                    --accent: teal;
                }</style>
                <style>.later { color: black; }</style>
                <script>
                    const sheet = document.styleSheets.item(0);
                    const later = document.styleSheets.item(1);
                    const rule = sheet.cssRules.item(0);
                    const declaration = rule.style;
                    document.title = document.styleSheets.length + '|' +
                        (sheet === document.querySelector('style').sheet) + '|' +
                        later.cssRules.item(0).selectorText + '|' +
                        (rule === sheet.cssRules.item(0)) + '|' +
                        rule.selectorText + '|' + declaration.color + '|' +
                        declaration.backgroundColor + '|' +
                        declaration.getPropertyValue('--accent') + '|' +
                        declaration.getPropertyPriority('color') + '|' +
                        declaration.item(0) + '|' + declaration.length;
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: BrowserSession())

        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "2|true|.later|true|.tile, .other|blue|lime|teal|important|color|3")
    }

    @Test func editingStyleRulesKeepsLiveReferencesAndOriginalText() async throws {
        let page = Page(
            html: """
                <style>
                  aside { color: red }
                  @layer base, theme;
                  @property --size { syntax: "*"; inherits: false; initial-value: 37px; }
                  @layer theme { @media all { p { height: var(--size, 21px) } } }
                  @layer base { p { height: 12px } }
                </style><p></p>
                <script>
                  const node = document.querySelector("style");
                  const source = node.textContent;
                  const sheet = node.sheet;
                  const rules = sheet.cssRules;
                  const rule = rules[0];
                  const declaration = rule.style;
                  const computed = getComputedStyle(document.querySelector("p"));
                  const initialHeight = computed.height;
                  rule.selectorText = "p";
                  rule.selectorText = "[";
                  const start = computed.color;
                  const index = sheet.insertRule("p { color: green !important }");
                  const inserted = rules[0];
                  const insertedColor = computed.color;
                  const stable = rules[1] === rule && rule.style === declaration;
                  sheet.deleteRule(index);
                  inserted.style.color = "red";
                  declaration.cssText = "color: blue; width: 35px";
                  declaration.setProperty("width", "71px; color: red");
                  const end = computed.color;
                  let errors = [];
                  try { sheet.insertRule("p{}aside{}"); } catch (e) { errors.push(e instanceof DOMException, e.name); }
                  try { sheet.deleteRule(100); } catch (e) { errors.push(e.name, e.code); }
                  document.title = [start, insertedColor, stable, end, initialHeight, computed.height,
                    rule.cssText, source === node.textContent, errors.join(",")].join("|");
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title == "rgb(255, 0, 0)|rgb(0, 128, 0)|true|rgb(0, 0, 255)|37px|37px|"
                + "p { color: blue; width: 35px; }|true|true,SyntaxError,IndexSizeError,1"
        )
        let result = page.layout(viewport: CGSize(width: 320, height: 160))
        let paragraph = try #require(page.document.descendants.first { $0.tag == "p" })
        #expect(result.frames[ObjectIdentifier(paragraph)]?.size == CGSize(width: 35, height: 37))
    }

    @Test func nestedRulesKeepDeclarationOrderAndParentIdentity() async throws {
        let page = Page(
            html: """
                <style>
                  .frame {
                    height: 12px;
                    > .item { width: 24px }
                    height: 37px;
                  }
                  .item { width: 15px }
                </style>
                <div class="frame"><i class="item"></i></div><i class="item"></i>
                <script>
                  const sheet = document.styleSheets[0];
                  const parent = sheet.cssRules[0];
                  const list = parent.cssRules;
                  const child = list[0], trailing = list[1];
                  const widths = document.querySelectorAll('i');
                  const item = getComputedStyle(widths[0]);
                  const frame = getComputedStyle(document.querySelector('div'));
                  const before = [item.width, getComputedStyle(widths[1]).width, frame.height];
                  child.style.width = '30px';
                  trailing.style.height = '41px';
                  const index = parent.insertRule('& > .item { width: 62px }', 1);
                  const temporary = list[index], inserted = item.width;
                  parent.deleteRule(index);
                  document.title = [...before, inserted, temporary.parentRule === null,
                    item.width, frame.height, parent.style.height,
                    child.selectorText, child.parentRule === parent, list === parent.cssRules,
                    trailing instanceof CSSNestedDeclarations, trailing.parentStyleSheet === sheet].join('|');
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "24px|15px|37px|62px|true|30px|41px|12px|& > .item|true|true|true|true")
    }

    @Test func connectedStyleChangesUpdateTheCascadeAndRetainedSheetList() async throws {
        let page = Page(
            html: """
                <style>p { color: blue }</style><p></p>
                <script>
                  const sheets = document.styleSheets;
                  const text = getComputedStyle(document.querySelector('p'));
                  const added = document.createElement("style");
                  added.textContent = "p { color: red }";
                  const initial = text.color;
                  document.head.appendChild(added);
                  const appended = text.color + '/' + sheets.length;
                  added.textContent = "p { color: green }";
                  const changed = text.color + '/' + added.sheet.cssRules[0].style.color;
                  added.remove();
                  document.title = [initial, appended, changed, text.color, sheets.length].join('|');
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "rgb(0, 0, 255)|rgb(255, 0, 0)/2|rgb(0, 128, 0)/green|rgb(0, 0, 255)|1")
    }

    @Test func getComputedStyleResolvesContainerQueriesAndUnits() async throws {
        let page = Page(
            html: """
                <style>
                  .box {
                    container-type: size;
                    width: 300px;
                    height: 200px;
                    --theme: dark;
                  }
                  .box::before { content: "x"; color: rgb(0, 0, 0); }
                  .child {
                    color: rgb(1, 2, 3);
                    font-size: 10cqw;
                    line-height: 10cqh;
                    padding-left: 10cqi;
                    padding-top: 10cqb;
                    border-top-left-radius: 10cqmin;
                    letter-spacing: 10cqmax;
                  }
                  .hidden { display: none; color: rgb(1, 2, 3); font-size: 10cqw; }
                  @container (min-width: 200px) {
                    .child, .hidden { color: rgb(10, 20, 30); }
                    .box::before { color: rgb(50, 60, 70); }
                  }
                  @container style(--theme: dark) {
                    .child { background-color: rgb(4, 5, 6); }
                  }
                  @container style(--theme: light) {
                    .child { background-color: rgb(7, 8, 9); }
                  }
                </style>
                <div class="box"><div class="child">a</div><div class="hidden">b</div></div>
                <script>
                  const box = document.querySelector('.box');
                  const child = document.querySelector('.child');
                  const hidden = document.querySelector('.hidden');
                  const before = getComputedStyle(box, '::before');
                  const cs = getComputedStyle(child);
                  const hs = getComputedStyle(hidden);
                  const initial = [
                    cs.color, cs.backgroundColor, cs.fontSize, cs.lineHeight,
                    cs.paddingLeft, cs.paddingTop, cs.borderTopLeftRadius, cs.letterSpacing,
                    before.color, hs.color, hs.fontSize
                  ].join(',');
                  box.style.width = '120px';
                  box.style.setProperty('--theme', 'light');
                  const resized = [cs.color, cs.backgroundColor, cs.fontSize, before.color, hs.color].join(',');
                  document.title = initial + '|' + resized;
                </script>
                """,
            url: origin
        )
        try await page.prepare(
            session: BrowserSession(),
            viewport: .init(size: CGSize(width: 600, height: 400))
        )
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title
                == "rgb(10, 20, 30),rgb(4, 5, 6),30px,20px,30px,20px,20px,30px,rgb(50, 60, 70),rgb(10, 20, 30),30px"
                + "|rgb(1, 2, 3),rgb(7, 8, 9),12px,rgb(0, 0, 0),rgb(1, 2, 3)"
        )
    }

    @Test func computedStyleOnlyMeasuresContainersForDependentElements() async throws {
        let page = Page(
            html: """
                <style>
                  main { container-type: inline-size; direction: ltr }
                  @container (width > 100px) { .conditional { direction: rtl } }
                  small { font-size: 10cqw }
                </style>
                <main><div><span></span></div><small></small></main>
                <script>
                  const box = document.querySelector('main');
                  const text = getComputedStyle(document.querySelector('span'));
                  box.style.width = '150px';
                  document.title = text.direction;
                  setTimeout(() => {
                    box.firstElementChild.className = 'conditional';
                    const wide = text.direction;
                    box.style.width = '80px';
                    const narrow = text.direction;
                    box.style.width = '120px';
                    const font = getComputedStyle(document.querySelector('small')).fontSize;
                    document.title = [wide, narrow, font].join(',');
                  }, 0);
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        let session = BrowserSession()
        let trace = ForcedLayoutTrace()
        page.forcedLayoutTrace = trace
        try await page.prepare(session: session, viewport: .init(size: CGSize(width: 320, height: 200)))
        #expect(page.title == "ltr")
        #expect(trace.count == 0)
        #expect(try await page.runDueTask(session: session)?.title == "rtl,ltr,12px")
    }

    @Test func onlyTheActiveDocumentStartsVisible() async throws {
        let page = Page(
            html: """
                <script>
                  const detached = document.implementation.createHTMLDocument('');
                  const parsed = new DOMParser().parseFromString('<p>text', 'text/html');
                  document.hidden = true;
                  document.visibilityState = 'hidden';
                  document.title = [document, detached, parsed]
                    .map(d => d.visibilityState + '/' + d.hidden).join(' ');
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "visible/false hidden/true hidden/true")
    }

    @Test func visualViewportTracksResizeAndScroll() async throws {
        let page = Page(
            html: """
                <div style="height:2000px"></div>
                <script>
                  const vv = window.visualViewport;
                  const heightGetter = Object.getOwnPropertyDescriptor(VisualViewport.prototype, 'height').get;
                  let rejected = false;
                  try { heightGetter.call(window); } catch (e) { rejected = e instanceof TypeError; }
                  if (rejected && vv instanceof VisualViewport && vv instanceof EventTarget && vv === visualViewport) {
                    document.title = [vv.offsetLeft, vv.offsetTop, vv.pageLeft, vv.pageTop, vv.width, vv.height, vv.scale].join('/');
                  }
                  vv.addEventListener('resize', e => {
                    if (e.target === vv && !e.bubbles) {
                      document.title += '/r:' + vv.width + 'x' + vv.height;
                      window.scrollTo(0, 120);
                    }
                  });
                  vv.onscroll = e => {
                    if (e.target === vv && !e.bubbles) document.title += '/s:' + vv.pageTop;
                  };
                </script>
                """,
            url: origin
        )
        let session = BrowserSession()
        try await page.prepare(
            session: session,
            viewport: .init(size: CGSize(width: 320, height: 240))
        )
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "0/0/0/0/320/240/1")
        _ = page.layout(viewport: CGSize(width: 480, height: 360))
        #expect(try await page.runDueTask(session: session)?.title == "0/0/0/0/320/240/1/r:480x360")
        while let update = try await page.runDueTask(session: session) {
            if update.title?.contains("/s:120") == true { break }
        }
        #expect(page.title == "0/0/0/0/320/240/1/r:480x360/s:120")
    }

    @Test func getAnimationsReturnsArrayOnElementDocumentAndShadowRoot() async throws {
        let page = Page(
            html: """
                <div id="host"></div>
                <script>
                  const host = document.getElementById('host');
                  const shadow = host.attachShadow({ mode: 'open' });
                  let badReceiver = false;
                  try { Element.prototype.getAnimations.call({}); } catch (e) { badReceiver = e instanceof TypeError; }
                  let badOptions = false;
                  try { host.getAnimations(42); } catch (e) { badOptions = e instanceof TypeError; }
                  const a = host.getAnimations({ subtree: true });
                  const b = document.getAnimations();
                  const c = shadow.getAnimations();
                  if (badReceiver && badOptions && Array.isArray(a) && Array.isArray(b) && Array.isArray(c)) {
                    document.title = [a.length, b.length, c.length].join('/');
                  }
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "0/0/0")
    }

    @Test func screenIsIndependentOfWindowResize() async throws {
        let page = Page(
            html: """
                <script>
                  const display = window.screen, rotation = display.orientation;
                  const width = Object.getOwnPropertyDescriptor(Screen.prototype, 'width').get;
                  let rejected = false;
                  try { width.call(rotation); } catch (e) { rejected = e instanceof TypeError; }
                  display.width = 1;
                  display.orientation = null;
                  rotation.type = 'changed';
                  if (rejected && display instanceof Screen && rotation instanceof ScreenOrientation &&
                      rotation instanceof EventTarget && screen === display && rotation === screen.orientation) {
                    document.title = [display.width, display.height, display.availWidth, display.availHeight,
                      display.availLeft, display.availTop,
                      display.colorDepth, display.pixelDepth, rotation.type, rotation.angle].join('/');
                  }
                  onresize = () => document.title += '/' + innerWidth + ':' + display.width + ':' + devicePixelRatio;
                  display.onchange = () => document.title += '/screen:' + screen.width;
                  rotation.addEventListener('change', e => {
                    if (e.target === rotation && !e.bubbles && !e.cancelable)
                      document.title += '/' + rotation.type + ':' + rotation.angle;
                  });
                </script>
                """,
            url: origin
        )
        let session = BrowserSession()
        try await page.prepare(
            session: session,
            viewport: .init(size: CGSize(width: 160, height: 300)),
            screen: ScreenMetrics(
                size: CGSize(width: 800, height: 600),
                availableSize: CGSize(width: 800, height: 575),
                availableOrigin: CGPoint(x: 0, y: 25),
                colorDepth: 30
            )
        )
        #expect(page.diagnostics.isEmpty)
        let initial = "800/600/800/575/0/25/30/30/landscape-primary/0"
        #expect(page.title == initial)
        _ = page.layout(viewport: CGSize(width: 300, height: 160), scale: 2)
        let resized = initial + "/300:800:2"
        #expect(try await page.runDueTask(session: session)?.title == resized)
        #expect(try await page.runDueTask(session: session) == nil)
        let portrait = ScreenMetrics(size: CGSize(width: 600, height: 800), angle: 90)
        page.updateScreen(portrait)
        #expect(page.title == resized)
        _ = try await page.runDueTask(session: session)
        let rotated = resized + "/screen:600/portrait-primary:90"
        #expect(page.title == rotated)
        page.updateScreen(portrait)
        #expect(try await page.runDueTask(session: session) == nil)
        page.updateScreen(ScreenMetrics(size: CGSize(width: 400, height: 680), angle: 90))
        _ = try await page.runDueTask(session: session)
        #expect(page.title == rotated + "/screen:400")
        page.updateScreen(ScreenMetrics(size: CGSize(width: 400, height: 680), angle: -90))
        _ = try await page.runDueTask(session: session)
        #expect(page.title == rotated + "/screen:400/screen:400/portrait-secondary:270")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func deviceMediaFeaturesFollowScreenSizeAcrossStyleAndMatchMedia() async throws {
        let page = Page(
            html: """
                <style>
                  body { margin: 0; color: rgb(0, 0, 0); }
                  @media (device-width: 1200px) and (device-height: 800px) {
                    body { color: rgb(1, 2, 3); }
                  }
                  @media (device-aspect-ratio: 4/3) {
                    body { color: rgb(4, 5, 6); }
                  }
                </style>
                <body>
                <script>
                  const events = [];
                  const qWide = matchMedia('(min-device-width: 1000px)');
                  const qRatio = matchMedia('(device-aspect-ratio: 4/3)');
                  qWide.addEventListener('change', e => events.push('w:' + e.matches));
                  qRatio.addEventListener('change', e => events.push('r:' + e.matches));
                  window.report = () => [
                    getComputedStyle(document.body).color,
                    matchMedia('(device-width: 1200px)').matches,
                    matchMedia('(width: 400px)').matches,
                    qWide.matches,
                    qRatio.matches,
                    events.join(',')
                  ].join('|');
                </script>
                </body>
                """,
            url: URL(string: "https://example.test/")!
        )
        let session = BrowserSession()
        try await page.prepare(
            session: session,
            viewport: .init(size: CGSize(width: 400, height: 600)),
            screen: ScreenMetrics(size: CGSize(width: 1200, height: 800))
        )
        let before = try await page.automationEvaluate(
            expression: "report()",
            awaitPromise: false,
            returnByValue: true,
            session: session,
            timeout: .seconds(5)
        )
        #expect(before.result.value == .string("rgb(1, 2, 3)|true|true|true|false|"))

        // Changing screen size updates @media and fires matchMedia change events even with unchanged viewport.
        page.updateScreen(ScreenMetrics(size: CGSize(width: 800, height: 600)))
        while try await page.runDueTask(session: session) != nil {}
        let after = try await page.automationEvaluate(
            expression: "report()",
            awaitPromise: false,
            returnByValue: true,
            session: session,
            timeout: .seconds(5)
        )
        #expect(after.result.value == .string("rgb(4, 5, 6)|false|true|false|true|w:false,r:true"))
        #expect(page.diagnostics.isEmpty)
    }

    @Test(arguments: [true, false])
    func windowResizeUsesTheCurrentCSSViewport(initialViewport: Bool) async throws {
        let page = Page(
            html: """
                <style>body{margin:0;height:100vh} body[data-height]{color:navy}</style><body><script>
                  document.title = window.innerWidth + 'x' + innerHeight;
                  const narrow = matchMedia('(max-width: 200px)');
                  function removed() { document.title += '!'; }
                  window.onresize = function(event) {
                    if (event.target === window && this === window && !event.bubbles && !event.cancelable)
                      document.title += '/' + event.target.innerWidth + 'x' + document.body.getBoundingClientRect().height
                        + ':' + narrow.matches;
                    window.removeEventListener('resize', removed);
                  };
                  addEventListener('resize', removed);
                  addEventListener('resize', () => document.body.dataset.height = innerHeight, {once:true});
                </script>
                """,
            url: origin
        )
        let size = CGSize(width: 240, height: 120)
        let session = BrowserSession()
        try await page.prepare(session: session, viewport: initialViewport ? .init(size: size) : nil)
        let initial = initialViewport ? "240x120" : "0x0"
        #expect(page.title == initial)
        _ = page.layout(viewport: size)
        _ = page.layout(viewport: size, scale: 2)
        while try await page.runDueTask(session: session) != nil {}
        #expect(page.title == initial)
        _ = page.layout(viewport: CGSize(width: 240, height: 90), scale: 2)
        let update = try await page.runDueTask(session: session)
        #expect(update?.title == initial + "/240x90:false")
        #expect(update?.styleAttributesChanged == true)
        _ = page.layout(viewport: CGSize(width: 180, height: 80))
        _ = try await page.runDueTask(session: session)
        #expect(page.title == initial + "/240x90:false/180x80:true")
        #expect(page.document.descendants.first { $0.tag == "body" }?["data-height"] == "90")
        #expect(page.diagnostics.isEmpty)
        page.close()
        _ = page.layout(viewport: size)
        #expect(page.title == initial + "/240x90:false/180x80:true")
    }

    @Test func windowClientMetricsUseTheTopLevelViewportAcrossFrames() async throws {
        let page = Page(
            html: """
                <iframe id="blank"></iframe><iframe id="loaded" srcdoc="<p>child</p>"></iframe>
                <script>
                  const blank = document.querySelector('#blank');
                  const frame = document.querySelector('#loaded');
                  screen.onchange = () => document.title = 'unexpected screen event';
                  frame.onload = () => {
                    const child = frame.contentWindow;
                    document.title = [
                      outerWidth, outerHeight, screenX, screenY, screenLeft, screenTop,
                      blank.contentWindow.outerWidth, child.outerWidth, child.outerHeight, child.screenX, child.screenY
                    ].join('/');
                  };
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(
            session: session,
            viewport: .init(size: CGSize(width: 240, height: 120))
        )
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "240/120/0/0/0/0/240/240/120/0/0")
        _ = page.layout(viewport: CGSize(width: 300, height: 150))
        _ = try await page.evaluateConsole(
            "document.title = [outerWidth, outerHeight, document.querySelector('#blank').contentWindow.outerWidth, document.querySelector('#loaded').contentWindow.outerWidth].join('/')",
            in: page.console,
            session: session
        )
        #expect(page.title == "300/150/300/300")
        page.updateWindowMetrics(.init(x: 15, y: 27, width: 310, height: 230))
        _ = try await page.evaluateConsole(
            "document.title = [outerWidth, outerHeight, screenX, screenY, screenLeft, screenTop, document.querySelector('#blank').contentWindow.outerWidth, document.querySelector('#loaded').contentWindow.outerWidth].join('/')",
            in: page.console,
            session: session
        )
        #expect(page.title == "310/230/15/27/15/27/310/310")
    }

    @Test func mediaQueriesReportOnlyMatchingStateTransitions() async throws {
        let page = Page(
            html: """
                <title>unset</title><script>
                  const query = matchMedia(' (min-width: 500px) ');
                  const later = matchMedia('(max-width: 450px)');
                  const hover = matchMedia('(hover: hover)');
                  const pointer = matchMedia('(pointer: fine)');
                  function removed() { document.title += ':removed'; }
                  function changed(event) {
                    const fresh = matchMedia('(max-width: 450px)');
                    document.title += ':' + event.matches + ':' + event.media + ':' +
                      (event.target === query) + ':' + (event.currentTarget === query) +
                      ':' + later.matches + ':' + fresh.matches;
                    query.removeEventListener('change', changed);
                    query.onchange = null;
                  }
                  query.addEventListener('change', changed);
                  query.addListener(removed);
                  query.removeListener(removed);
                  document.title = query.matches && hover.matches && pointer.matches &&
                    query.media === '(min-width: 500px)' ? 'initial' : 'wrong';
                </script>
                """,
            url: origin
        )
        let session = BrowserSession()
        try await page.prepare(session: session, viewport: .init(size: CGSize(width: 600, height: 200)))
        #expect(page.title == "initial")

        _ = page.viewportDidResize(to: CGSize(width: 400, height: 100))
        _ = page.viewportDidResize(to: CGSize(width: 600, height: 100))
        #expect(try await page.runDueTask(session: session)?.title == nil)
        #expect(page.title == "initial")
        _ = page.viewportDidResize(to: CGSize(width: 400, height: 100))
        #expect(page.title == "initial")
        let update = try await page.runDueTask(session: session)
        #expect(update?.title == "initial:false:(min-width: 500px):true:true:true:true")
        #expect(update?.needsLayout == false)
        for width in [300, 600] {
            _ = page.viewportDidResize(to: CGSize(width: width, height: 100))
            #expect(try await page.runDueTask(session: session)?.title == nil)
        }
        #expect(page.title == "initial:false:(min-width: 500px):true:true:true:true")

        page.close()
        #expect(page.viewportDidResize(to: CGSize(width: 400, height: 100)) == false)
        #expect(page.title == "initial:false:(min-width: 500px):true:true:true:true")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func mediaQueryChangesReportLayoutMutations() async throws {
        let page = Page(
            html: """
                <style>body { margin:0; height:100vh }</style><p id=target>before</p><script>
                  const target = document.getElementById('target');
                  const before = document.body.getBoundingClientRect();
                  matchMedia('(min-width: 500px)').addEventListener('change', event => {
                    const current = document.body.getBoundingClientRect();
                    if (!event.matches) target.textContent = [before.width, before.height, current.width, current.height].join();
                  });
                </script>
                """,
            url: origin
        )
        let session = BrowserSession()
        try await page.prepare(session: session, viewport: .init(size: CGSize(width: 600, height: 200)))
        _ = page.viewportDidResize(to: CGSize(width: 400, height: 100))
        #expect(try await page.runDueTask(session: session)?.needsLayout == true)
        #expect(page.document.descendants.first { $0["id"] == "target" }?.textContent == "600,200,400,100")
        _ = page.viewportDidResize(to: CGSize(width: 300, height: 100))
        #expect(try await page.runDueTask(session: session) == nil)
    }

    @Test func selectorsUseDocumentOrderScopeAndStableNodeIdentity() async throws {
        let page = Page(
            html: """
                <section id=scope><p id=first class=pick>first</p><div><p id=second class=pick>second</p></div></section>
                <p id=outside class=pick>outside</p>
                <script>
                  let scope = document.querySelector('#scope');
                  let first = scope.querySelector(':scope > .pick');
                  let all = document.querySelectorAll('.pick');
                  let contained = scope.querySelectorAll('.pick');
                  let direct = scope.querySelectorAll(':is(:scope) > .pick');
                  first.className = 'chosen';
                  let chosen = document.querySelectorAll('.chosen');
                  let invalid = (() => { try { document.querySelector('['); return 'missed'; } catch (error) { return error.name; } })();
                  if (all.length === 3 && contained.length === 2 && direct.length === 1 &&
                      first === all[0] && first === direct.item(0) && all.item(3) === null &&
                      scope.querySelector('#scope') === null && first.matches('.chosen:scope') &&
                      first.closest('#scope') === scope && chosen[0] === first)
                    document.title = all[1].id + ':' + invalid;
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.title == "second:SyntaxError")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func scriptMutatesTheDocumentTreeAndAttributesWithInertFragmentScripts() async throws {
        let page = Page(
            html: """
                <style>#created.live { height: 27px; background: #00ff00 }</style>
                <div id=source><span id=moved>old</span></div>
                <script>
                  let created = document.createElement('SECTION');
                  let text = document.createTextNode('new');
                  created.setAttribute('id', 'created');
                  created.setAttribute('class', 'live');
                  let moved = document.getElementById('moved');
                  let source = document.getElementById('source');
                  let appendResult = created.appendChild(text);
                  created.appendChild(moved);
                  document.body.appendChild(created);
                  let same = document.documentElement.querySelector('#created') === created && appendResult === text &&
                    created.querySelector('#moved') === moved && moved.parentNode === created;
                  created.removeChild(moved);
                  source.appendChild(moved);
                  let transient = document.createElement('i');
                  created.appendChild(transient); transient.remove();
                  created.removeAttribute('class');
                  let attributeRemoved = !created.hasAttribute('class');
                  created.setAttribute('class', 'live');
                  if (same && document.body.parentNode === document.documentElement &&
                      moved.parentNode === source && transient.parentNode === null &&
                      created.hasAttribute('class') && attributeRemoved && created.getAttribute('missing') === null &&
                      created.querySelector('i') === null) document.title = created.textContent;
                  const fragment = document.createElement('div');
                  fragment.innerHTML = "<script>document.title = 'unexpected'<" + "/script>";
                  document.body.appendChild(fragment.firstChild);
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.title == "new")
        #expect(page.diagnostics.isEmpty)
        let created = try #require(page.document.descendants.first { $0["id"] == "created" })
        let result = page.layout(viewport: CGSize(width: 200, height: 100))
        #expect(result.frames[ObjectIdentifier(created)]?.height == 27)
        #expect(
            result.displayList.commands.contains {
                if case .fill(_, let color, _) = $0 { return color == Color(0, 1, 0, 1) }
                return false
            }
        )
    }

    @Test func invalidMutationsPreserveTheOriginalTree() async throws {
        let page = Page(
            html: """
                <div id=outer><p id=inner></p></div>
                <script>
                  let parent = document.getElementById('outer');
                  let child = document.getElementById('inner');
                  let text = document.createTextNode('text');
                  let errors = [];
                  function check(operation) {
                    try { operation(); } catch (error) { errors.push(error.name); }
                  }
                  check(() => document.createElement('#document'));
                  check(() => child.setAttribute('a=b', 'c'));
                  check(() => child.appendChild(parent));
                  check(() => text.appendChild(child));
                  check(() => document.appendChild(text));
                  check(() => child.removeChild(text));
                  check(() => parent.appendChild({}));
                  if (child.parentNode === parent && parent.parentNode === document.body &&
                      text.parentNode === null && !child.hasAttribute('a=b')) document.title = errors.join(' ');
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: BrowserSession())
        #expect(
            page.title == "InvalidCharacterError InvalidCharacterError HierarchyRequestError "
                + "HierarchyRequestError HierarchyRequestError NotFoundError TypeError"
        )
        #expect(page.diagnostics.isEmpty)
    }

    @Test(arguments: [
        "document.body.replaceChildren('now')", "document.body.innerHTML = '<span>now</span>'",
        "node.outerHTML = 'now'",
    ])
    func laterTreeMutationInvalidatesThePageForLayout(_ replace: String) async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <style>p { margin: 0 } .later { height: 19px }</style>
                <script>
                  setTimeout(() => {
                    let node = document.createElement('p');
                    node.setAttribute('class', 'later');
                    node.appendChild(document.createTextNode('later'));
                    document.body.appendChild(node);
                    setTimeout(() => \(replace), 0);
                  }, 0);
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: session)
        #expect(try await page.runDueTask(session: session)?.needsLayout == true)
        let node = try #require(page.document.descendants.first { $0.tag == "p" })
        #expect(node.textContent == "later")
        let viewport = CGSize(width: 120, height: 80)
        #expect(page.layout(viewport: viewport).frames[ObjectIdentifier(node)]?.height == 19)
        #expect(try await page.runDueTask(session: session)?.needsLayout == true)
        let replaced = page.layout(viewport: viewport)
        #expect(replaced.frames[ObjectIdentifier(node)] == nil)
        #expect(
            replaced.displayList.commands.contains {
                if case .text("now", _, _, _, _) = $0 { return true }
                return false
            }
        )
        #expect(page.diagnostics.isEmpty)
    }

    @Test(arguments: [
        "<script type='application/json'>", "<script type='application/ld+json'>", "<script nomodule>",
    ])
    func nonExecutableScripts(_ opening: String) async throws {
        let page = Page(html: "<title>OK</title>" + opening + "document.title='bad'</script>", url: origin)
        try await page.prepare(session: BrowserSession())
        #expect(page.title == "OK")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func classicDataURLScriptsDecodeBeforeTheFollowingParserScript() async throws {
        let page = Page(
            html: """
                <title>start</title>
                <script src="data:text/javascript,document.title%20%2B%3D%20%27P%27%3B"></script>
                <script src="data:text/javascript;charset=utf-8;base64,ZG9jdW1lbnQudGl0bGUgKz0gJ0InOw%3D%3D%0A"></script>
                <script src="data:text/javascript;base64,ZG9jdW1lbnQudGl0bGUgKz0gJ1UnOw"></script>
                <script>document.title += 'I';</script>
                """,
            url: origin
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.title == "startPBUI")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func classicDataURLScriptsRequireAPermittedSchemeAndValidEncoding() async throws {
        let allowed = Page(
            html:
                "<title>start</title><script src=\"data:text/javascript,document.title%3D%27ok%27%3B\"></script>",
            url: origin
        )
        try await allowed.prepare(session: BrowserSession(), policyHeaders: ["script-src data:"])
        #expect(allowed.title == "ok")
        #expect(allowed.diagnostics.isEmpty)

        let rejected = Page(
            html:
                "<title>start</title><script src=\"data:text/javascript,document.title%3D%27blocked%27%3B\"></script>",
            url: origin
        )
        try await rejected.prepare(session: BrowserSession(), policyHeaders: ["script-src 'self'"])
        #expect(rejected.title == "start")
        #expect(rejected.diagnostics == [.scriptPolicyRejected])

        let invalid = Page(
            html:
                "<title>start</title><script src=\"data:text/javascript;base64,Zg===\"></script><script>document.title += 'I';</script>",
            url: origin
        )
        try await invalid.prepare(session: BrowserSession())
        #expect(invalid.title == "startI")
        #expect(invalid.diagnostics == [.resourceLoadFailure])
    }

    @Test func consoleWorksBeforeSubscriptionAndAcrossCallbacks() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <title>start</title>
                <script>
                  console.info('ready', 2);
                  setTimeout(() => { console.warn('later'); document.title += '!'; }, 0);
                  missingCall();
                </script>
                <script>console.log('continued'); document.title += 'ed';</script>
                <script>let malformed = ;</script>
                """,
            url: origin
        )
        try await page.prepare(session: session)
        #expect(page.title == "started")
        let console = page.console
        var first = console.updates().makeAsyncIterator()
        var second = console.updates().makeAsyncIterator()
        #expect(await first.next() != nil)
        let startup = console.snapshot
        #expect(startup.map(\.text) == ["ready 2", "ReferenceError", "continued", "Script syntax failure"])
        #expect(startup.map(\.origin) == [.console, .exception, .console, .diagnostic])
        #expect(startup.map(\.level) == [.info, .error, .log, .error])
        #expect(startup.last?.position?.line == 8)
        #expect(startup.last?.errorClass == "SyntaxError")
        #expect(startup.first { $0.origin == .exception }?.message?.contains("missingCall") == true)
        console.clear()
        #expect(console.snapshot.isEmpty)
        _ = try await page.runDueTask(session: session)
        #expect(page.title == "started!")
        #expect(await first.next() != nil)
        let later = try #require(console.snapshot.first)
        #expect(later.level == .warn && later.text == "later")
        let last = try #require(startup.last)
        #expect(later.id > last.id)
        try await page.prepare(session: session)
        #expect(page.console !== console)
        #expect(console.snapshot.isEmpty)
        #expect(await first.next() == nil)
        // A late reader receives one buffered signal, even after multiple changes.
        #expect(await second.next() != nil)
        #expect(await second.next() == nil)
    }

    @Test func consoleTracksNestedCallsAndStylesheetWarnings() async throws {
        let page = Page(
            html: """
                <style>p { color: red; unknown-property: 1; }</style>
                <script>
                  function inner() {
                    console.warn('check');
                    console.trace('path');
                    throw new TypeError('bad input');
                  }
                  function outer() { inner(); }
                  outer();
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: BrowserSession())
        let entries = page.console.snapshot
        let css = try #require(entries.first { $0.category == .css })
        #expect(css.text == "Unsupported CSS property: unknown-property")
        #expect(css.position == .init(address: origin.absoluteString, line: 1, column: 24))
        let script = entries.filter { $0.category == .js }
        #expect(script.map(\.text) == ["check", "path", "TypeError"])
        #expect(script.map(\.position?.line) == [4, 5, 6])
        #expect(script.first?.position?.column == 5)
        let error = try #require(script.last)
        #expect(error.errorClass == "TypeError")
        #expect(error.message == "bad input")
        #expect(error.frames.map(\.functionName) == ["inner", "outer", nil])
        #expect(error.frames.map(\.position?.line) == [6, 8, 9])
        #expect(script.first { $0.text == "path" }?.frames.first?.functionName == "inner")
        #expect(entries.map(\.offset) == entries.map(\.offset).sorted())
        #expect(page.detailedDiagnosticSummary?.contains("bad input") == false)
        try await page.prepare(session: BrowserSession())
        #expect(page.console.snapshot.first { $0.category == .css }?.position == css.position)
    }

    @Test func consoleDoesNotInspectObjectsOrMixDocuments() async throws {
        let page = Page(
            html: """
                <title>safe</title><script>
                  function trap() { document.title = 'read'; throw 1; }
                  console.info('old');
                  console.clear();
                  console.log();
                  console.assert(true, 'ignored');
                  console.assert(false, 'failed', 5);
                  console.debug({ get name() { trap(); }, toString: trap }, new Proxy({}, { get: trap }));
                  console.error(null, undefined, true);
                </script>
                """,
            url: origin
        )
        let session = BrowserSession()
        try await page.prepare(session: session)
        #expect(page.title == "safe")
        #expect(page.diagnostics.isEmpty)
        let entries = page.console.snapshot
        #expect(entries.map(\.level) == [.error, .debug, .error])
        #expect(entries.last?.frames.first?.position?.line == 9)
        #expect(
            entries.map(\.text) == ["Assertion failed: failed 5", "[Object] [Object]", "null undefined true"]
        )

        let another = Page(
            html: """
                <script>
                  for (let i = 0; i < 256; i++) console.log(i);
                  function recurse(n) {
                    if (n === 0) { console.trace(); return; }
                    recurse(n - 1);
                  }
                  recurse(17);
                  console.log('a'.repeat(2047) + '🌿', 'tail');
                </script>
                """,
            url: origin
        )
        try await another.prepare(session: session)
        let recent = another.console.snapshot
        #expect(recent.count == 258)
        #expect(recent.first?.text == "0")
        #expect(
            recent.first { $0.text == "Trace" }?.frames.filter { $0.functionName == "recurse" }.count == 18
        )
        #expect(recent.last?.text == String(repeating: "a", count: 2047) + "🌿 tail")
        #expect(page.console.snapshot == entries)
    }

    @Test func diagnosticsUseRedactedCategoriesAndAllowLaterScripts() async throws {
        let page = Page(
            html: """
                <script type='module'>import 'missing-module'; document.title='unreachable'</script>
                <script>let malformed = ;</script>
                <script>missingCall()</script>
                <script>null.privateProperty</script>
                <script>throw {name: "RangeError", message: "secret"}</script>
                <script>missingAgain()</script>
                <script type=" TEXT/JAVASCRIPT ">document.title='finished'</script>
                """,
            url: URL(string: "https://user:secret@example.org/path?token=value#private")!
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.title == "finished")
        let site = try #require(page.console.snapshot.first { $0.errorClass == "TypeError" }?.position)
        #expect(site.resource == "path")
        #expect(site.address == "https://example.org/path?token=value#private")
        #expect(page.diagnostics == [.scriptSyntaxFailure, .scriptRuntimeFailure, .resourceLoadFailure])
        #expect(
            page.diagnosticSummary == "Script syntax failure, Script runtime failure, Resource load failure"
        )
        #expect(
            page.detailedDiagnosticSummary
                == "Script syntax failure, Script runtime failure (ReferenceError, TypeError, other exception), Resource load failure"
        )
    }

    @Test func uncaughtValuesKeepTheirNamesAndMessagesOnlyInTheConsole() async throws {
        let messageLength = 4096
        let page = Page(
            html: """
                <script>throw new Error('plain')</script>
                <script>throw new EvalError('eval')</script>
                <script>throw new URIError('uri')</script>
                <script>throw new AggregateError([], 'aggregate')</script>
                <script>throw 'a string'</script>
                <script>throw 42</script>
                <script>throw 'x'.repeat(\(messageLength))</script>
                """,
            url: origin
        )
        try await page.prepare(session: BrowserSession())
        let entries = page.console.snapshot
        #expect(
            entries.map(\.errorClass) == ["Error", "EvalError", "URIError", "AggregateError", nil, nil, nil]
        )
        #expect(
            entries.map(\.message) == [
                "plain", "eval", "uri", "aggregate", "a string", "42",
                String(repeating: "x", count: messageLength),
            ]
        )
        #expect(page.diagnosticSummary == "Script runtime failure")
        #expect(page.detailedDiagnosticSummary == "Script runtime failure (other exception)")
    }

    @Test func uncaughtExceptionsUseNativeBrandsWithoutInvokingScript() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <title>safe</title><script>
                  try { missing(); } catch (e) {}
                  function trap() { document.title = 'leak'; throw 1; }
                  const failure = new RangeError('private');
                  Object.defineProperty(failure, 'name', { get: trap });
                  Object.defineProperty(failure, 'message', { get: trap });
                  queueMicrotask(() => { throw failure; });
                  queueMicrotask(() => { throw { toString: trap }; });
                  queueMicrotask(() => { throw new Proxy(new Error(), { get: trap, getOwnPropertyDescriptor: trap }); });
                  addEventListener('load', () => { throw Object.assign(new Error(), {name: 'TypeError'}); });
                  setTimeout(() => {
                    location.href = '/next';
                    try { null.value; } catch (e) { e.name = 'RangeError'; throw e; }
                  }, 0);
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: session)
        #expect(page.title == "safe")
        #expect(page.detailedDiagnosticSummary == "Script runtime failure (RangeError, other exception)")
        let errors = page.console.snapshot.filter { $0.origin == .exception }
        #expect(errors.map(\.position?.line) == [7, 8, 9, 10])
        #expect(errors.map(\.errorClass) == ["RangeError", nil, nil, "Error"])
        #expect(errors.allSatisfy { $0.message == nil })
        let update = try await page.runDueTask(session: session)
        #expect(update?.navigation == .navigate(URL(string: "https://example.org/next")!))
        #expect(
            page.detailedDiagnosticSummary
                == "Script runtime failure (RangeError, other exception, TypeError)"
        )
    }

    @Test func unhandledRejectionsAreReportedAfterTheMicrotaskQueueDrains() async throws {
        let page = Page(
            html: """
                <title>safe</title><script>
                  function trap() { document.title = 'read'; }
                  Promise.reject('caught').catch(() => {});
                  const pending = Promise.reject('handled later');
                  for (let i = 0; i < 300; ++i) queueMicrotask(() => {});
                  queueMicrotask(() => pending.catch(() => {}));
                  Promise.reject(new Proxy({}, { get: trap, ownKeys: trap }));
                  async function fail() {
                    await 0;
                    throw new TypeError('bad value');
                  }
                  fail();
                  const hidden = new RangeError();
                  Object.defineProperty(hidden, 'message', { get: trap });
                  Promise.reject(hidden);
                  Promise.reject(new Error("plain"));
                  Promise.reject("reason");
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        #expect(page.console.snapshot.isEmpty)
        _ = try await page.runDueTask(session: session)
        #expect(page.title == "safe")
        let entries = page.console.snapshot
        #expect(entries.map(\.errorClass) == [nil, "RangeError", "Error", nil, "TypeError"])
        #expect(entries.map(\.position?.line) == [7, 15, 16, 17, 10])
        #expect(entries.map(\.message) == ["Proxy", nil, "plain", "reason", "bad value"])
        #expect(entries.first?.preview?.kind == .proxy)
        #expect(entries.last?.frames.first?.functionName == "fail")
        #expect(
            entries.allSatisfy { $0.category == .js && $0.origin == .exception && $0.preview?.handle == nil }
        )
        #expect(
            page.detailedDiagnosticSummary
                == "Script runtime failure (other exception, RangeError, TypeError)"
        )
        let previous = page.console
        let next = BrowserSession()
        try await page.prepare(session: next)
        _ = try await page.runDueTask(session: next)
        #expect(previous.snapshot.isEmpty)
        #expect(page.console.snapshot.map(\.errorClass) == entries.map(\.errorClass))
    }

    @Test func asyncTimersReceiveAllArguments() async throws {
        let page = Page(
            html: """
                <title>safe</title><script>
                  async function run() {
                    await 0;
                    setTimeout((...args) => document.title += args.length, 0, ...Array(257));
                  }
                  run().catch(() => document.title = 'caught');
                </script>
                <script>document.title += '!';</script>
                """,
            url: origin
        )
        let session = BrowserSession()
        try await page.prepare(session: session)
        #expect(page.title == "safe!")
        #expect(try await page.runDueTask(session: session)?.title == "safe!257")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func failedResourcesAreBoundedAndDoNotRevealTheirPaths() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let links = (0..<2).map { "<link rel='stylesheet' href='missing-\($0)?credential=private'>" }.joined()
        let page = Page(html: links, url: directory.appending(path: "index.html"))
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics == [.resourceLoadFailure])
        #expect(page.diagnosticSummary == PageDiagnostic.resourceLoadFailure.summary)
    }

    @Test func elementListenersSurviveLoadingAndDetachOnClose() async throws {
        let page = Page(
            html: """
                <title>ready</title><button id=action></button><script>
                  const target = document.getElementById('action');
                  function removed() { document.title = 'error'; }
                  target.addEventListener('click', removed);
                  target.removeEventListener('click', removed, {passive: true});
                  target.addEventListener('click', function(event) {
                    if (this === target) event.preventDefault();
                    throw new Error('during listener');
                  }, {once: true});
                  document.addEventListener('click', function(event) {
                    event.preventDefault();
                    if (event.target === target) document.title += '!';
                  }, {passive: true});
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: BrowserSession())
        let target = try #require(page.document.descendants.first { $0["id"] == "action" })
        func click() throws -> Bool {
            try target.dispatchEvent(DOMEvent(type: "click", bubbles: true, cancelable: true))
        }
        #expect(try !click())
        #expect(page.diagnostics == [.scriptRuntimeFailure])
        #expect(try click())
        #expect(page.title == "ready!!")
        page.close()
        #expect(try click())
        #expect(page.title == "ready!!")
    }

    @Test func bodyLoadHandlersUseWindowSemanticsAndKeepListenerOrder() async throws {
        let session = BrowserSession()
        let now = ContinuousClock.now
        let page = Page(
            html: """
                <title>start</title>
                <script>addEventListener('load', () => { document.title += 'A'; });</script>
                <body onload="document.title += this === window && event.target === document ? 'B' : '!'; setTimeout(() => { document.title += 'T'; }, 0)">
                <script>addEventListener('load', () => { document.title += 'L'; });</script>
                """,
            url: origin
        )
        try await page.prepare(session: session, now: { now })
        #expect(page.title == "startABL")
        #expect(try await page.runDueTask(session: session)?.needsLayout == false)
        #expect(page.title == "startABLT")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func windowLoadHandlersReplaceAndRemoveCallbacks() async throws {
        let page = Page(
            html: """
                <title>start</title><script>
                  window.onload = () => { document.title += 'old'; };
                  window.onload = null;
                  window.onload = function(event) {
                    document.title += this === window && event.target === document ? 'W' : '!';
                  };
                  addEventListener('load', () => { document.title += 'L'; });
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.title == "startWL")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func bodyLoadHandlersRespectScriptingAndPolicyFailures() async throws {
        let markup = "<title>safe</title><body onload=\"document.title = 'loaded'\">"
        let standalone = Page(html: markup, url: origin)
        try await standalone.prepare(session: BrowserSession())
        #expect(standalone.title == "loaded")
        #expect(standalone.diagnostics.isEmpty)

        let disabled = Page(html: markup, url: origin)
        try await disabled.prepare(session: BrowserSession(), scripting: false)
        #expect(disabled.title == "safe")
        #expect(disabled.diagnostics.isEmpty)

        let rejected = Page(html: markup, url: origin)
        try await rejected.prepare(
            session: BrowserSession(),
            policyHeaders: ["script-src-attr 'none'"]
        )
        #expect(rejected.title == "safe")
        #expect(rejected.diagnostics == [.scriptPolicyRejected])

        let syntax = Page(html: "<body onload='const ='>", url: origin)
        try await syntax.prepare(session: BrowserSession())
        #expect(syntax.diagnostics == [.scriptSyntaxFailure])

        let runtime = Page(html: "<body onload='throw new SyntaxError()'>", url: origin)
        try await runtime.prepare(session: BrowserSession())
        #expect(runtime.diagnostics == [.scriptRuntimeFailure])
        #expect(runtime.detailedDiagnosticSummary == "Script runtime failure (SyntaxError)")
    }

    @Test func microtasksShareThePromiseQueueBeforeTheNextScriptAndLoad() async throws {
        let page = Page(
            html: """
                <title>start</title>
                <script>
                  window.queueMicrotask(() => { document.title += 'A'; throw new Error('job'); });
                  Promise.resolve('B').then(value => { document.title += value; });
                  queueMicrotask(() => { document.title += 'C'; });
                  document.addEventListener('DOMContentLoaded', () => {
                    document.title += 'D';
                    queueMicrotask(() => { document.title += 'E'; });
                  });
                  document.addEventListener('DOMContentLoaded', () => { document.title += 'F'; });
                  addEventListener('load', () => { document.title += 'G'; });
                </script>
                <script>document.title += '-';</script>
                """,
            url: origin
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.title == "startABC-DEFG")
        #expect(page.diagnostics == [.scriptRuntimeFailure])
    }

    @Test func selfMessagesCloneDataAndRunAfterMicrotasks() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <title>initial</title><script>
                  const {port1, port2} = new MessageChannel();
                  const value = { nested: { count: 1 }, port: port2 };
                  value.self = value;
                  let received = '';
                  addEventListener('message', event => {
                    received += [event.data !== value, event.data.self === event.data,
                      event.data.nested.count, event.origin, event.source === window].join('|');
                    document.title += received;
                    if (event.data.port === event.ports[0] && event.data.port !== port2)
                      event.ports[0].postMessage('reply');
                  });
                  onmessage = event => { document.title += ':' + event.data.nested.count; };
                  port1.onmessage = event => { document.title += ':' + event.data; };
                  postMessage(value, {transfer: [port2]});
                  value.nested.count = 2;
                  Promise.resolve().then(() => { document.title = 'microtask:' + received; });
                </script>
                """,
            url: origin
        )

        try await page.prepare(session: session)
        #expect(page.title == "microtask:")
        #expect(try await page.runDueTask(session: session) != nil)
        #expect(page.title == "microtask:true|true|1|https://example.org|true:1")
        #expect(try await page.runDueTask(session: session) != nil)
        #expect(page.title.hasSuffix(":reply"))
        #expect(page.diagnostics.isEmpty)
    }

    @Test func selfMessagesFilterOriginsRejectInvalidArgumentsAndStopAtClose() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <title>initial</title><script>
                  let result = '';
                  addEventListener('message', event => { document.title += event.data; });
                  for (let i = 0; i < 260; ++i) postMessage('blocked', 'https://elsewhere.example');
                  postMessage('allowed', 'https://example.org');
                  postMessage('slash', '/');
                  postMessage('any', '*');
                  try { postMessage('bad', 'invalid origin'); }
                  catch (error) { result += error.name === 'SyntaxError' ? 'S' : 'x'; }
                  try { postMessage(() => {}); }
                  catch (error) { result += error.name === 'DataCloneError' ? 'D' : 'x'; }
                  document.title = result;
                </script>
                """,
            url: origin
        )

        try await page.prepare(session: session)
        #expect(page.title == "SD")
        for _ in 0..<260 { _ = try await page.runDueTask(session: session) }
        #expect(page.title == "SD")
        #expect(try await page.runDueTask(session: session) != nil)
        #expect(page.title == "SDallowed")
        #expect(try await page.runDueTask(session: session) != nil)
        #expect(page.title == "SDallowedslash")
        #expect(try await page.runDueTask(session: session) != nil)
        #expect(page.title == "SDallowedslashany")
        page.close()
        #expect(try await page.runDueTask(session: session) == nil)
        #expect(page.diagnostics.isEmpty)
    }

    @Test func documentAndTimerCanWalkDeepTrees() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <script>
                  function childCount(children) {
                    let count = 0;
                    for (const child of children) count += size(child);
                    return count;
                  }
                  function size(node) {
                    return node.children ? 1 + childCount(node.children) : 1;
                  }
                  let tree = {};
                  for (let i = 0; i < 160; ++i) tree = { children: [tree] };
                  document.title = String(size(tree));
                  setTimeout(() => {
                    const cyclic = {};
                    cyclic.children = [cyclic];
                    try { size(cyclic); }
                    catch (error) { document.title += "/" + error.name; }
                    document.title += "/" + size(tree);
                  }, 0);
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        try await page.prepare(session: session)
        #expect(page.title == "161")
        _ = try await page.runDueTask(session: session)
        #expect(page.title == "161/RangeError/161")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func animationFramesRunOneOrderedBatchBeforeLayout() async throws {
        let session = BrowserSession()
        let clock = Mutex(ContinuousClock.now)
        let page = Page(
            html: """
                <title>start</title><p>old</p><script>
                  setTimeout(() => document.title += "T", 0);
                  let first;
                  addEventListener("error", event => {
                    if (event.error.message === "sample") document.title += "E";
                  });
                  window.requestAnimationFrame(function (now) {
                    "use strict";
                    if (this === undefined && now >= 100 && now < 200) first = now;
                    document.title += "A";
                    cancelAnimationFrame(later);
                    queueMicrotask(() => { document.title += "M"; cancelAnimationFrame(other); });
                    requestAnimationFrame(next => {
                      if (next > first) document.title += "C";
                      requestAnimationFrame(unexpected);
                    });
                    throw new Error("sample");
                  });
                  function unexpected() { document.title = "unexpected"; }
                  const later = requestAnimationFrame(unexpected);
                  const other = requestAnimationFrame(unexpected);
                  requestAnimationFrame(now => {
                    if (now === first && document.title === "startTAEM") document.title += "B";
                    document.querySelector("p").textContent = "new";
                  });
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: session, now: { clock.withLock { $0 } })
        #expect(try await page.runDueTask(session: session)?.title == "startT")
        #expect(try await page.runDueTask(session: session) == nil)
        let frame = try #require(page.nextTaskDeadline)
        clock.withLock { $0 = frame + .milliseconds(100) }
        let update = try #require(try await page.runDueTask(session: session))
        #expect(update.needsLayout)
        #expect(update.title == "startTAEMB")
        #expect(page.document.descendants.first { $0.tag == "p" }?.textContent == "new")
        #expect(page.diagnostics == [.scriptRuntimeFailure])
        #expect(page.console.snapshot.map(\.message) == ["sample"])
        #expect(try await page.runDueTask(session: session) == nil)
        let next = try #require(page.nextTaskDeadline)
        clock.withLock { $0 = next }
        #expect(try await page.runDueTask(session: session)?.title == "startTAEMBC")
        #expect(page.nextTaskDeadline != nil)
        page.close()
        clock.withLock { $0 += .seconds(1) }
        #expect(page.nextTaskDeadline == nil)
        #expect(try await page.runDueTask(session: session) == nil)
    }

    @Test func cancellingTheLastAnimationFrameLeavesNoDeadline() async throws {
        let page = Page(
            html: """
                <script>
                  const errors = [];
                  try { requestAnimationFrame({}); } catch (e) { errors.push(e.name); }
                  try { cancelAnimationFrame(); } catch (e) { errors.push(e.name); }
                  const id = requestAnimationFrame(() => {});
                  cancelAnimationFrame(String(id));
                  cancelAnimationFrame(id);
                  if (Number.isInteger(id)) document.title = errors.join();
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.title == "TypeError,TypeError")
        #expect(page.diagnostics.isEmpty)
        #expect(page.nextTaskDeadline == nil)
    }

    @Test func postedMessagesYieldToVisibilityChangesAndTimeouts() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <script>
                  let remaining = 4;
                  onmessage = () => {
                    if (--remaining) postMessage(null, '*');
                    else document.title = document.visibilityState + '/' + signal.aborted;
                  };
                  postMessage(null, '*');
                  const signal = AbortSignal.timeout(0);
                </script>
                """,
            url: origin
        )
        let instant = ContinuousClock.now
        try await page.prepare(session: session, now: { instant })
        page.updateVisibility(hidden: true)
        while try await page.runDueTask(session: session) != nil {}
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "hidden/true")
    }

    @Test func overdueRenderingCanProceedBetweenPostedMessages() async throws {
        let start = ContinuousClock.now
        let clock = Mutex(start)
        let session = BrowserSession()
        let page = Page(
            html: """
                <title>start</title><script>
                  window.addEventListener("message", e => {
                    document.title += e.data;
                    if (e.data === "A") postMessage("B", "*");
                  });
                  postMessage("A", "*");
                  requestAnimationFrame(() => document.title += "F");
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: session, now: { clock.withLock { $0 } })
        #expect(try await page.runDueTask(session: session)?.title == "startA")
        clock.withLock { $0 += .milliseconds(50) }
        #expect(try await page.runDueTask(session: session)?.title == "startAF")
        #expect(try await page.runDueTask(session: session)?.title == "startAFB")
        #expect(page.nextTaskDeadline == nil)
    }

    @Test func animationFramesDeliverAllOutstandingRequests() async throws {
        let page = Page(
            html: """
                <script>
                  let count = 0;
                  function tick() { ++count; }
                  for (let i = 0; i < 1100; ++i) cancelAnimationFrame(requestAnimationFrame(tick));
                  for (let i = 0; i < 1100; ++i) requestAnimationFrame(tick);
                  requestAnimationFrame(() => document.title = String(count));
                </script>
                """,
            url: origin
        )
        let session = BrowserSession()
        let clock = Mutex(ContinuousClock.now)
        try await page.prepare(session: session, now: { clock.withLock { $0 } })
        clock.withLock { $0 += .milliseconds(50) }
        #expect(try await page.runDueTask(session: session)?.title == "1100")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func timersShareIDsAndRespectDeadlinesCancellationAndDocumentLifetime() async throws {
        let session = BrowserSession()
        let time = Mutex(ContinuousClock.now)
        let page = Page(
            html: """
                <title>ready</title><p id="label">old</p>
                <script>
                  clearInterval(window.setTimeout(() => { document.title = 'cancelled'; }, 0));
                  const interval = setInterval(function(value) {
                    if (this === window) document.title += value;
                    clearTimeout(interval);
                  }, "2", "A");
                  window.setTimeout(() => {
                    document.title += "B";
                    document.getElementById("label").textContent = document.cookie;
                    document.cookie = "result=yes; Path=/";
                  }, 2);
                  setTimeout(() => { queueMicrotask(() => { document.title += "0"; }); }, -5);
                  setTimeout(() => { document.title = 'late'; }, 20);
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: session, now: { time.withLock { $0 } })
        #expect(page.title == "ready")
        #expect(try await page.runDueTask(session: session)?.needsLayout == false)
        #expect(page.title == "ready0")
        #expect(try await page.runDueTask(session: session) == nil)
        await session.setDocumentCookie("message=new; Path=/", for: origin)
        time.withLock { $0 += .milliseconds(2) }
        #expect(try await page.runDueTask(session: session)?.needsLayout == false)
        #expect(try await page.runDueTask(session: session)?.needsLayout == true)
        #expect(page.title == "ready0AB")
        #expect(page.document.descendants.first { $0["id"] == "label" }?.textContent == "message=new")
        #expect(await session.documentCookie(for: origin) == "message=new; result=yes")
        #expect(page.nextTaskDeadline == time.withLock { $0 + .milliseconds(18) })
        page.close()
        time.withLock { $0 += .seconds(1) }
        #expect(page.nextTaskDeadline == nil)
        #expect(try await page.runDueTask(session: session) == nil)
        #expect(page.diagnostics.isEmpty)
    }

    @Test(arguments: [300, 2048])
    func microtasksRunToCompletionBeforeTheNextTimer(length: Int) async throws {
        let session = BrowserSession()
        let now = ContinuousClock.now
        let page = Page(
            html: """
                <title>start</title><script>
                  let count = 0;
                  function next() {
                    if (++count < \(length)) queueMicrotask(next);
                    else document.title += " jobs";
                  }
                  setTimeout(() => queueMicrotask(next), 0);
                  setTimeout(() => document.title += " timer", 0);
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: session, now: { now })
        _ = try await page.runDueTask(session: session)
        #expect(page.title == "start jobs")
        _ = try await page.runDueTask(session: session)
        #expect(page.title == "start jobs timer")
        #expect(page.nextTaskDeadline == nil)
        #expect(page.diagnostics.isEmpty)
    }

    @Test func nestedTimersClampTheirDelayWithManyPendingTasks() async throws {
        let now = ContinuousClock.now
        let session = BrowserSession()
        let page = Page(
            html: """
                <title>ticks</title><script>
                  const tick = () => { document.title += '.'; };
                  setInterval(tick, 0);
                  for (let i = 0; i < 1100; ++i) setTimeout(tick, 5000);
                  setTimeout(() => document.title += '!', 0);
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: session, now: { now })
        #expect(page.diagnostics.isEmpty)
        for _ in 0..<7 { _ = try await page.runDueTask(session: session) }
        #expect(page.title == "ticks.!.....")
        #expect(page.nextTaskDeadline == now + .milliseconds(4))
        #expect(try await page.runDueTask(session: session) == nil)
    }

    @Test func disabledScripts() async throws {
        let page = Page(html: "<title>safe</title><script>document.title='changed'</script>", url: origin)
        var loaded = false
        page.document.addEventListener("DOMContentLoaded") { _ in loaded = true }
        try await page.prepare(session: BrowserSession(), scripting: false)
        #expect(page.title == "safe")
        #expect(loaded)
    }

    @Test func metaPolicyAppliesToSubsequentScripts() async throws {
        let page = Page(
            html: """
                <script>document.title = 'before'</script>
                <meta http-equiv='Content-Security-Policy' content="DEFAULT-SRC 'none'">
                <script>document.title = 'blocked'</script><script>document.title = 'also blocked'</script>
                """,
            url: origin
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.title == "before")
        #expect(page.diagnostics == [.scriptPolicyRejected])
    }

    @Test(arguments: [true, false])
    func fallbackMarkupFollowsTheDocumentScriptingFlag(_ scripting: Bool) async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".html")
        defer { try? FileManager.default.removeItem(at: file) }
        try """
        <title>Static</title><body><noscript><a href="/plain">Alternative</a></noscript>
        <script>document.title = 'Dynamic';</script>
        """.write(to: file, atomically: true, encoding: .utf8)
        let page = try await Page.load(file, scripting: scripting)
        #expect(page.title == (scripting ? "Dynamic" : "Static"))
        let links = page.layout(viewport: CGSize(width: 300, height: 200)).links
        #expect(links.contains { $0.href == "/plain" } == !scripting)
    }

    @Test func cookieReadsApplyPolicyWithinOneScript() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <title>Initial</title>
                <script>
                    document.cookie = 'live=1; Path=/';
                    document.cookie = 'other=2; Domain=org';
                    document.cookie = 'hidden=3; Path=/admin';
                    document.cookie = 'forbidden=4; HttpOnly';
                    document.title = document.cookie;
                    document.cookie = 'live=; Max-Age=0; Path=/';
                    document.title = document.title + '/' + document.cookie;
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: session)
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "live=1/")
        #expect(await session.documentCookie(for: origin).isEmpty)
        #expect(await session.documentCookie(for: URL(string: "https://example.org/admin")!) == "hidden=3")
    }

    @Test func styleSheetLinksAndMedia() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try "p{height:42px}".write(
            to: directory.appending(path: "site.css"),
            atomically: true,
            encoding: .utf8
        )
        let page = Page(
            html: """
                <link rel="preload\tStyleSheet" as="style" href="site.css" media="(min-width: 360px)">
                <link rel="alternate stylesheet" href="other.css" title="Other">
                <link rel="stylesheet" disabled href="off.css">
                <link rel="preload" href="suggestion.css" as="style">
                <style media="print">p{height:100px}</style><p>Visible</p>
                """,
            url: directory.appending(path: "index.html")
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        let paragraph = try #require(page.document.descendants.first { $0.tag == "p" })
        let identifier = ObjectIdentifier(paragraph)
        #expect(page.layout(viewport: CGSize(width: 360, height: 300)).frames[identifier]?.height == 42)
        #expect(page.layout(viewport: CGSize(width: 320, height: 300)).frames[identifier]?.height ?? 0 < 42)
    }

    @Test func embeddedStylesAndEncodedFragments() async throws {
        let page = Page(
            html: """
                <link rel="stylesheet" href="data:text/css,body%7Bmargin%3A0%7D%20section%7Bheight%3A137px%7D">
                <section></section><section id="letter é"></section><section></section>
                """,
            url: URL(string: "https://example.org/start#letter%20%C3%A9")!
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        let target = try #require(page.document.descendants.first { $0["id"] != nil })
        let id = ObjectIdentifier(target)
        let viewport = CGSize(width: 380, height: 110)
        #expect(page.layout(viewport: viewport).frames[id]?.minY == 0)
        #expect(page.layout(viewport: viewport, scroll: 0).frames[id]?.minY == 137)
        #expect(page.scrollOffset(forFragment: "missing", viewport: viewport) == 0)
        #expect(page.scrollOffset(forFragment: "#letter%20%C3%A9", viewport: viewport) == 137)
        #expect(page.scrollOffset(forFragment: "letter é", viewport: CGSize(width: 380, height: 400)) == 11)
    }

    @Test func embeddedStylesRejectUnknownTypesAndCorruptBase64() async throws {
        let page = Page(
            html: """
                <link rel="stylesheet" href="data:application/json,h1%7Bcolor:red%7D">
                <link rel="stylesheet" href="data:text/css;base64,!!!!">
                <link rel="stylesheet" href="data:text/css;base64,Ym9keXt9">
                """,
            url: origin
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.styles == "body{}\n")
        #expect(page.diagnostics == [.resourceLoadFailure])
    }

    private var pixel: Data {
        get throws {
            try #require(
                Data(
                    base64Encoded:
                        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVQIHWP4z8DwHwAFgAI/ScLq9wAAAABJRU5ErkJggg=="
                )
            )
        }
    }

    @Test func navigationReportsDocumentMilestonesAndSelectsTheLastUsableIcon() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try pixel.write(to: root.appending(path: "mark.png"))
        let url = root.appending(path: "index.html")
        try """
        <link rel="icon" href="data:image/gif;base64,R0lGODlhAgABAIAAAAAAAP///ywAAAAAAgABAAACAkwKADs=">
        <link rel="icon" href="./mark.png">
        <link rel="icon" href="data:image/png,invalid">
        """.write(to: url, atomically: true, encoding: .utf8)
        let stages = Mutex<[Page.LoadProgress]>([])
        let page = try await Page.load(url) { stage in stages.withLock { $0.append(stage) } }
        #expect(stages.withLock { $0 } == [.requesting, .parsed, .stylesLoaded, .domReady, .complete])
        #expect(page.icon?.width == 1)
        #expect(page.diagnostics.isEmpty)

        try await page.prepare(session: BrowserSession(), policyHeaders: ["img-src data:"])
        #expect(page.icon?.width == 2)
        try await page.prepare(session: BrowserSession(), policyHeaders: ["default-src 'none'"])
        #expect(page.icon == nil)
    }

    @Test func stylesheetAndDocumentResolveTheSameRelativeURLIndependently() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let styles = root.appending(path: "styles")
        try FileManager.default.createDirectory(at: styles, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let wide = try #require(Data(base64Encoded: "R0lGODlhAgABAIAAAAAAAP///ywAAAAAAgABAAACAkwKADs="))
        try wide.write(to: root.appending(path: "icon).png"))
        try pixel.write(to: styles.appending(path: "icon).png"))
        let font = Data([0, 1, 2, 3])
        try font.write(to: styles.appending(path: "face font.woff2"))
        try """
        div { height: 8px; background: url("icon).png"); font-family: 'Test Data' }
        @font-face { font-family: 'Test Data'; src: url('face font.woff2') }
        """.write(to: styles.appending(path: "style.css"), atomically: true, encoding: .utf8)
        let page = Page(
            html: """
                <link rel="stylesheet" href="styles/style.css">
                <img src="icon).png"><img src="./icon).png"><div>text</div>
                """,
            url: root.appending(path: "index.html")
        )
        try await page.prepare(session: BrowserSession())
        let result = page.layout(viewport: CGSize(width: 200, height: 100))
        let image = try #require(page.document.descendants.first { $0.tag == "img" })
        #expect(result.frames[ObjectIdentifier(image)]?.width == 2)
        let original = try #require(page.images["icon).png"])
        #expect(page.images["./icon).png"]?.bitmap === original.bitmap)
        #expect(
            result.displayList.commands.contains { command in
                if case .tile(let tile, _, _, _) = command { return tile.width == 1 }
                return false
            }
        )
        #expect(page.fonts["Test Data"] == [font])
        #expect(page.diagnostics.isEmpty)
    }

    private func imageContext(width: Int, height: Int) throws -> CGContext {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let format = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        return try #require(
            CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: space,
                bitmapInfo: format
            )
        )
    }

    private func pngURL(_ bitmap: CGContext) throws -> String {
        let data = NSMutableData()
        let destination = try #require(
            CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil)
        )
        CGImageDestinationAddImage(destination, try #require(bitmap.makeImage()), nil)
        try #require(CGImageDestinationFinalize(destination))
        return "data:image/png;base64,\(data.base64EncodedString())"
    }

    @Test(arguments: [
        ("large 2x", "", 24, 1, false),
        ("large 2x", "", 24, 2, true),
        ("small 6w, large 12w", "(min-width: 36px) calc(8px - 2px), 50vw", 40, 1, false),
        ("small 6w, large 12w", "(min-width: 36px) 6px, 25vw", 24, 2, true),
        ("small 6w, large 12w", "50%, invalid", 6, 2, true),
        ("large 0w, large 1x 2x", "", 24, 2, false),
    ])
    func responsiveImageSelection(
        candidates: String,
        sizes: String,
        width: Int,
        scale: Double,
        usesLarge: Bool
    ) async throws {
        let small = try pngURL(imageContext(width: 6, height: 4))
        let large = try pngURL(imageContext(width: 12, height: 8))
        let sources = candidates.replacingOccurrences(of: "small", with: small)
            .replacingOccurrences(of: "large", with: large)
        let page = Page(
            html: """
                <style>body { margin:0 } img { display:block }</style>
                <img src="\(small)" srcset="\(sources)" sizes="\(sizes)">
                """,
            url: origin
        )
        let viewport = CGSize(width: width, height: 20)
        try await page.prepare(
            session: BrowserSession(),
            scripting: false,
            viewport: .init(size: viewport, scale: scale, scrollbarStyle: .overlay)
        )
        #expect(Array(page.images.keys) == [usesLarge ? large : small])
        let image = try #require(page.document.descendants.first { $0.tag == "img" })
        let result = page.layout(viewport: viewport, scale: scale)
        #expect(result.frames[ObjectIdentifier(image)]?.size == CGSize(width: 6, height: 4))
    }

    @Test(arguments: [false, true])
    func onlyAutoSizesUsesTheMeasuredContentBox(auto: Bool) async throws {
        let small = try pngURL(imageContext(width: 40, height: 20))
        let large = try pngURL(imageContext(width: 60, height: 30))
        let page = Page(
            html: """
                <style>body { margin: 0 } img { padding: 5px; box-sizing: border-box }</style>
                <img loading="lazy" width="50" \(auto ? "sizes=auto" : "") srcset="\(small) 40w, \(large) 60w">
                """,
            url: origin
        )
        defer { page.close() }
        try await page.prepare(
            session: BrowserSession(),
            scripting: false,
            viewport: .init(size: CGSize(width: 50, height: 40))
        )
        // The default source size is 100vw even when the content box is narrower.
        #expect(Array(page.images.keys) == [auto ? small : large])
    }

    @Test(arguments: ["default", "blocked", "Width", "Sec-CH-Width"])
    func imageWidthHintsVarySharedRequestsOnlyAfterOptIn(mode: String) async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ImageWidthProtocol.self]
        let network = NetworkLog()
        network.isRecording = true
        let viewport = LayoutViewport(size: CGSize(width: 101, height: 80), scale: 1.5)
        let page = try await Page.load(
            origin.appendingPathComponent(mode),
            session: BrowserSession(configuration: configuration),
            viewport: viewport,
            networkLog: network,
            waitingFor: .windowLoad()
        )
        let enabled = mode == "Width" || mode == "Sec-CH-Width"
        let widths = enabled ? [17, 17, 153, 1, 2, 2, 31, 17] : Array(repeating: 2, count: 8)
        #expect(page.title == widths.map(String.init).joined(separator: ","))
        let result = page.layout(viewport: viewport.size, scale: viewport.scale)
        let images = page.document.descendants.filter { $0.tag == "img" }
        #expect(images.compactMap { result.frames[ObjectIdentifier($0)]?.width } == widths.map(CGFloat.init))
        #expect(network.snapshot.filter { $0.kind == .image }.count == (enabled ? 5 : 1))
    }

    @Test func pictureAndAutoSizesUseTheSelectedSourceAndRenderedWidth() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ImageWidthProtocol.self]
        let viewport = LayoutViewport(size: CGSize(width: 320, height: 160), scale: 1.5)
        let page = try await Page.load(
            origin.appendingPathComponent("responsive"),
            session: BrowserSession(configuration: configuration),
            viewport: viewport,
            waitingFor: .windowLoad()
        )
        // The image's natural width echoes ceil(source size × scale) + 1.
        #expect(page.title == "76,61,34,22,13,19,25,28,2")
        let result = page.layout(viewport: viewport.size, scale: viewport.scale)
        let images = page.document.descendants.filter { $0.tag == "img" }
        // Padding adds four pixels to the frame without increasing the hint.
        #expect(images.prefix(3).compactMap { result.frames[ObjectIdentifier($0)]?.width } == [54, 40, 22])
        #expect(result.frames[ObjectIdentifier(images[2])]?.height == 16)
    }

    @Test func changingRenderedOrPictureSizeReselectsTheImageVariant() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ImageWidthProtocol.self]
        let session = BrowserSession(configuration: configuration)
        let page = Page(
            html: """
                <meta http-equiv="Delegate-CH" content="Sec-CH-Width">
                <picture><source srcset="/tile"><img sizes=auto width=30></picture>
                <script>
                  const img = document.querySelector("img");
                  if (img.loading === "eager") img.loading = "LAZY";
                  img.onload = () => {
                    if (img.loading === "lazy") document.title += img.naturalWidth + ",";
                    if (img.naturalWidth === 31) img.style.width = "20px";
                    else if (img.naturalWidth === 21) document.querySelector("source").setAttribute("sizes", "12px");
                  };
                </script>
                """,
            url: origin
        )
        try await page.prepare(session: session, viewport: .init(size: CGSize(width: 100, height: 100)))
        try await drainImports(on: page, session: session)
        #expect(page.title == "31,21,13,")
    }

    @Test(arguments: [false, true])
    func responsiveImagesTrackViewportAndScaleWithoutInput(scripting: Bool) async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ImageWidthProtocol.self]
        let session = BrowserSession(configuration: configuration)
        let network = NetworkLog()
        network.isRecording = true
        let page = Page(
            html: """
                <meta http-equiv="Delegate-CH" content="Sec-CH-Width">
                <picture>
                  <source media="(min-width: 200px)" srcset="/wide/tile" sizes="20vw">
                  <img src="/small/tile" sizes="10vw">
                </picture>
                <script>
                  const image = document.querySelector("img");
                  image.onload = () => document.title += new URL(image.currentSrc).pathname + image.naturalWidth;
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        let narrow = CGSize(width: 100, height: 80)
        let wide = CGSize(width: 250, height: 80)
        try await page.prepare(
            session: session,
            scripting: scripting,
            viewport: .init(size: narrow),
            networkLog: network
        )
        try await drainImports(on: page, session: session)
        let image = try #require(page.document.descendants.first { $0.tag == "img" })
        func width(_ size: CGSize, scale: Double = 1) -> CGFloat? {
            page.layout(viewport: size, scale: scale).frames[ObjectIdentifier(image)]?.width
        }
        #expect(width(narrow) == 11)
        #expect(width(wide) == 11)
        try await drainImports(on: page, session: session)
        #expect(width(wide) == 51)
        _ = page.viewportDidResize(to: wide, scale: 2)
        try await drainImports(on: page, session: session)
        #expect(width(wide, scale: 2) == 101)
        _ = page.viewportDidResize(to: .init(width: wide.width, height: 90), scale: 2)
        try await drainImports(on: page, session: session)
        #expect(network.snapshot.filter { $0.kind == .image }.count == 3)
        if scripting { #expect(page.title == "/small/tile11/wide/tile51/wide/tile101") }
    }

    @Test func responsiveImagesKeepVisiblePixelsWhenAReplacementFails() async throws {
        let session = BrowserSession()
        let bitmap = try pngURL(imageContext(width: 20, height: 10))
        let page = Page(
            html: """
                <picture>
                  <source media="(prefers-color-scheme: dark)" srcset="data:image/png,invalid">
                  <img srcset="\(bitmap) 20w" sizes="50vw">
                </picture>
                <script>
                  const image = document.querySelector("img");
                  image.onload = () => document.title += image.naturalWidth + ",";
                  image.onerror = () => document.title += "error";
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        let size = CGSize(width: 120, height: 100)
        try await page.prepare(session: session, viewport: .init(size: CGSize(width: 80, height: 100)))
        try await drainImports(on: page, session: session)
        // A new density at the same URL reuses the decoded bitmap.
        _ = page.viewportDidResize(to: size)
        try await drainImports(on: page, session: session)
        #expect(page.title == "40,60,")
        _ = page.viewportDidResize(
            to: size,
            preferences: .init(dark: true, reducedMotion: false, reducedTransparency: false)
        )
        try await drainImports(on: page, session: session)
        let image = try #require(page.document.descendants.first { $0.tag == "img" })
        #expect(page.layout(viewport: size).frames[ObjectIdentifier(image)]?.width == 60)
        #expect(page.diagnostics.contains(.resourceLoadFailure))
        #expect(page.title == "40,60,")
    }

    @Test func lightDarkFollowsLaterSchemeChanges() async throws {
        let page = Page(
            html: """
                <style>section{color-scheme:light dark}p{height:10px;background:light-dark(#ff0000,#0000ff)}</style>
                <section><p></p></section>
                """,
            url: origin
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        let section = try #require(page.document.descendants.first { $0.tag == "section" })
        let size = CGSize(width: 100, height: 100)
        func isDark() -> Bool {
            let fills = page.layout(viewport: size).displayList.commands.compactMap { command -> Color? in
                if case .fill(_, let color, _) = command { color } else { nil }
            }
            #expect(fills.contains(Color(0, 0, 1, 1)) != fills.contains(Color(1, 0, 0, 1)))
            return fills.contains(Color(0, 0, 1, 1))
        }
        #expect(!isDark())
        section.attributes["style"] = "color-scheme: dark"
        #expect(isDark())
        section.attributes["style"] = ""
        #expect(!isDark())
        _ = page.viewportDidResize(
            to: size,
            preferences: .init(dark: true, reducedMotion: false, reducedTransparency: false)
        )
        #expect(isDark())
    }

    @Test func smallImagesLeaveRoomForLaterScriptLoads() async throws {
        let strips = try (1...72).map { try pngURL(imageContext(width: 1, height: $0)) }
        let later = try pngURL(imageContext(width: 2, height: 3))
        let page = Page(
            html: """
                <title></title>\(strips.map { "<img src='\($0)'>" }.joined())
                <script>
                  window.onload = () => {
                    const image = new Image();
                    image.onload = () => { document.title = image.naturalWidth + " by " + image.naturalHeight };
                    image.src = "\(later)";
                  };
                </script>
                """,
            url: origin
        )
        let session = BrowserSession()
        try await page.prepare(session: session)
        try await drainImports(on: page, session: session)
        #expect(strips.allSatisfy { page.images[$0] != nil })
        #expect(page.title == "2 by 3")
        page.close()
        #expect(page.images.isEmpty)
    }

    @Test func detachedImageFactorySharesTheElementPrototypeAndLoadsBeforeWindow() async throws {
        let source = try pngURL(imageContext(width: 8, height: 6))
        let page = Page(
            html: """
                <title></title><body><script>
                  const image = new window.Image(11.8, 7);
                  if (Image.prototype === HTMLImageElement.prototype &&
                      image.constructor === HTMLImageElement && image instanceof Image &&
                      image.ownerDocument === document && image.parentNode === null &&
                      image.width === 11 && image.getAttribute("height") === "7" &&
                      image.complete && image.currentSrc === "" && image.naturalWidth === 0)
                    document.title = "ready";
                  image.onload = () => {
                    if (image.complete && image.currentSrc === image.src &&
                        image.naturalWidth === 8 && image.naturalHeight === 6)
                      document.title += " loaded";
                    document.body.append(image);
                  };
                  image.src = "\(source)";
                  if (!image.complete) document.title += " pending";
                  window.onload = () => { document.title += " window" };
                </script>
                """,
            url: origin
        )
        let session = BrowserSession()
        try await page.prepare(session: session)
        try await drainImports(on: page, session: session)
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "ready pending loaded window")
    }

    @Test(arguments: [false, true])
    func detachedImagesReportDecodeAndPolicyFailures(blocked: Bool) async throws {
        let source = blocked ? try pngURL(imageContext(width: 4, height: 3)) : "data:image/png,broken"
        let page = Page(
            html: """
                <title></title><script>
                  const image = document.createElement("img");
                  image.onerror = () => {
                    if (image.complete && image.currentSrc === image.src && !image.naturalHeight)
                      document.title += "error";
                  };
                  image.onload = () => { document.title += "load" };
                  image.setAttribute("src", "\(source)");
                </script>
                """,
            url: origin
        )
        let session = BrowserSession()
        try await page.prepare(session: session, policyHeaders: blocked ? ["img-src 'none'"] : [])
        try await drainImports(on: page, session: session)
        #expect(page.title == "error")
    }

    @Test func reassigningTheSameImageSourceReusesTheBitmapAndQueuesAnotherLoad() async throws {
        let source = try pngURL(imageContext(width: 5, height: 3))
        let network = NetworkLog()
        network.isRecording = true
        let page = Page(
            html: """
                <title></title><img src="\(source)"><script>
                  const image = document.querySelector("img");
                  image.onload = () => {
                    document.title += image.naturalWidth;
                    if (document.title === "5") {
                      image.remove();
                      image.src = image.src;
                    } else {
                      image.removeAttribute("src");
                      if (image.complete && !image.currentSrc && !image.naturalWidth)
                        document.title += " cleared";
                    }
                  };
                </script>
                """,
            url: origin
        )
        let session = BrowserSession()
        try await page.prepare(session: session, networkLog: network)
        try await drainImports(on: page, session: session)
        #expect(page.title == "55 cleared")
        #expect(network.snapshot.filter { $0.kind == .image }.count == 1)
    }

    @Test(arguments: [false, true])
    func insertedImagesUseTheCurrentSourceAndShareTheFetch(replaceBeforeDelivery: Bool) async throws {
        let small = try pngURL(imageContext(width: 4, height: 2))
        let large = try pngURL(imageContext(width: 12, height: 8))
        let change = replaceBeforeDelivery ? "second.src = '\(small)';" : ""
        let session = BrowserSession()
        let network = NetworkLog()
        network.isRecording = true
        let page = Page(
            html: """
                <title></title><style>img { display:block }</style>
                <body><script>
                  window.onload = () => {
                    const first = document.createElement("img");
                    first.src = "\(small)";
                    first.srcset = "\(large) 2x";
                    first.onload = () => {
                      if (first.currentSrc === "\(large)" && first.naturalWidth === 6)
                        document.title += 'A';
                      \(change)
                    };
                    const second = new Image();
                    second.setAttribute("src", "\(small)");
                    second.onload = () => {
                      document.title += 'B';
                      document.body.append(second);
                    };
                    document.body.append(first);
                    second.src = "\(large)";
                  };
                </script>
                """,
            url: origin
        )
        let viewport = CGSize(width: 80, height: 40)
        try await page.prepare(
            session: session,
            viewport: .init(size: viewport, scale: 2),
            networkLog: network
        )
        try await drainImports(on: page, session: session)
        let layout = page.layout(viewport: viewport, scale: 2)
        let sizes = page.document.descendants.filter { $0.tag == "img" }
            .map { layout.frames[ObjectIdentifier($0)]?.size }
        let secondSize = replaceBeforeDelivery ? CGSize(width: 4, height: 2) : CGSize(width: 12, height: 8)
        #expect(sizes == [CGSize(width: 6, height: 4), secondSize])
        #expect(page.title == "AB")
        #expect(network.snapshot.filter { $0.kind == .image }.count == (replaceBeforeDelivery ? 2 : 1))
    }

    @Test(arguments: [
        "img { display:block; width:7px; height:5px }",
        "img { display:inline }",
        // The automatic minimum changes when an image becomes replaced.
        "body { display:flex; width:9px } img { display:block; width:7px; height:5px }",
    ])
    func loadedImagesRepaintTheRetainedTree(css: String) async throws {
        let source = try pngURL(imageContext(width: 12, height: 8))
        let session = BrowserSession()
        let page = Page(
            html: """
                <style>\(css)</style>
                <body><img><img><script>
                  const list = document.querySelectorAll('img'), a = list[0], b = list[1];
                  a.srcset = "\(source) 2x";
                  b.src = "\(source)";
                  a.onload = () => document.title = [a.width, b.width].join();
                </script>
                """,
            url: origin
        )
        let viewport = CGSize(width: 80, height: 48)
        try await page.prepare(session: session, viewport: .init(size: viewport))
        let layout = page.makeLayout(viewport: viewport)
        _ = layout.paint(scroll: 0)
        var retained: LayoutEngine? = layout
        var painted: LayoutResult?
        try await drainImports(on: page, session: session) { update in
            if update.applyLayout(to: &retained) {
                painted = retained?.paint(scroll: 0)
            }
        }
        #expect(retained === layout)
        let result = try #require(painted)
        let bitmap = try #require(page.images[source]?.bitmap)
        let drawn = result.displayList.commands.compactMap { command -> CGSize? in
            guard case .image(let image, let rect, _) = command, image === bitmap else { return nil }
            return rect.size
        }
        let expected =
            css.contains("display:inline")
            ? [CGSize(width: 6, height: 4), CGSize(width: 12, height: 8)]
            : Array(repeating: CGSize(width: 7, height: 5), count: 2)
        #expect(drawn == expected)
        #expect(page.title == expected.map { String(Int($0.width)) }.joined(separator: ","))
    }

    @Test(arguments: [(16_385, 5), (5, 16_385), (16_385, 1)])
    func replacedElementsAndBackgroundsUseOriginalImageDimensions(width: Int, height: Int) async throws {
        let bitmap = try imageContext(width: width, height: height)
        bitmap.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        bitmap.fill(CGRect(x: 0, y: height - 1, width: 1, height: 1))
        bitmap.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
        bitmap.fill(CGRect(x: width - 1, y: 0, width: 1, height: 1))
        let source = try pngURL(bitmap)
        let page = Page(
            html: """
                <img src="\(source)" style="display:block">
                <div style="height:10px;background-image:url(\(source))"></div>
                """,
            url: origin
        )
        try await page.prepare(session: BrowserSession())
        let layout = page.layout(viewport: CGSize(width: width + 64, height: height + 64))
        let image = try #require(page.document.descendants.first { $0.tag == "img" })
        let natural = CGSize(width: bitmap.width, height: bitmap.height)
        let decoded = try #require(page.images[source])
        #expect(decoded.naturalSize == natural)
        let mipWidth = max(1, width / 2)
        let mipHeight = max(1, height / 2)
        #expect(decoded.bitmap.width == mipWidth)
        #expect(decoded.bitmap.height == mipHeight)

        let mip = try imageContext(width: mipWidth, height: mipHeight)
        mip.interpolationQuality = .none
        mip.draw(decoded.bitmap, in: CGRect(x: 0, y: 0, width: mipWidth, height: mipHeight))
        let bytes = try #require(mip.data).assumingMemoryBound(to: UInt8.self)
        let expected: UInt8 = height == 1 ? 63 : 15
        let first = UnsafeBufferPointer(start: bytes, count: 4)
        let last = UnsafeBufferPointer(
            start: bytes.advanced(by: (mipHeight - 1) * mip.bytesPerRow + (mipWidth - 1) * 4),
            count: 4
        )
        #expect(Array(first) == [expected, 0, 0, expected])
        #expect(Array(last) == [0, 0, expected, expected])
        #expect(layout.frames[ObjectIdentifier(image)]?.size == natural)
        #expect(
            layout.displayList.commands.contains {
                if case .tile(_, _, let pattern, _) = $0 { return pattern.size == natural }
                return false
            }
        )
    }

    @Test(arguments: [false, true])
    func coverPreservesAnOddSourceBoundaryWhenDecodingALargeImage(vertical: Bool) async throws {
        let width = vertical ? 20 : 3510
        let height = vertical ? 3510 : 20
        let bitmap = try imageContext(width: width, height: height)
        // Cover at 1:5 fits the long axis to 702 CSS pixels. The snapped
        // origin is -347, so only source columns (or rows) 1735..<1770 are visible.
        bitmap.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        bitmap.fill(
            vertical
                ? CGRect(x: 0, y: height - 1770, width: 20, height: 35)
                : CGRect(x: 1735, y: 0, width: 35, height: 20)
        )
        let source = try pngURL(bitmap)
        let size = vertical ? "width:4px;height:7px" : "width:7px;height:4px"
        let page = Page(
            html: "<img src='\(source)' style='display:block;object-fit:cover;\(size)'>",
            url: origin
        )
        try await page.prepare(session: BrowserSession())
        let layout = page.layout(viewport: CGSize(width: 30, height: 30))
        let crop = try #require(
            layout.displayList.commands.compactMap { command -> CGImage? in
                guard case .image(let image, _, .cropped(let rect)) = command else { return nil }
                return image.cropping(to: rect)
            }.first
        )
        bitmap.clear(CGRect(x: 0, y: 0, width: width, height: height))
        bitmap.draw(crop, in: CGRect(x: 0, y: height - crop.height, width: crop.width, height: crop.height))
        let firstPixel = try #require(bitmap.data).assumingMemoryBound(to: UInt8.self)
        #expect(firstPixel[3] == 255)
    }

    @Test func standaloneSVGImagesAndVariableMasksUseTheirOwnViewports() async throws {
        let vector = """
            <svg xmlns="http://www.w3.org/2000/svg" width="12" height="6">
              <rect width="6" height="6" fill="blue"/>
            </svg>
            """
        let source = "data:image/svg+xml;base64," + Data(vector.utf8).base64EncodedString()
        let mask =
            "data:image/svg+xml,%3Csvg viewBox='0,0,4,3'%3E%3Cpath fill='%2300f' d='M0 0H4V3H0Z'/%3E%3C/svg%3E"
        let page = Page(
            html: """
                <style>div { --shape: url("\(mask)"); mask: var(--shape) no-repeat; background:red; height:9px }</style>
                <img src="\(source)"><div></div>
                """,
            url: origin
        )
        try await page.prepare(session: BrowserSession())
        let result = page.layout(viewport: CGSize(width: 80, height: 60))
        let image = try #require(page.document.descendants.first { $0.tag == "img" })
        #expect(result.frames[ObjectIdentifier(image)]?.size == CGSize(width: 12, height: 6))
        let layer = try #require(
            result.displayList.commands.compactMap { command -> GroupMask? in
                guard case .group(_, let effects, _) = command else { return nil }
                return effects.mask
            }.first
        )
        // A viewBox supplies the aspect ratio. Auto sizing fits the 9px height.
        #expect(layer.bounds.size == CGSize(width: 12, height: 9))
        let context = try imageContext(width: 1, height: 1)
        guard case .image(let coverage, _, _)? = layer.commands.first else {
            Issue.record("The mask paints its image once")
            return
        }
        context.draw(coverage, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let pixel = try #require(context.data).assumingMemoryBound(to: UInt8.self)
        #expect(pixel[2] == 255 && pixel[3] == 255)
        #expect(page.diagnostics.isEmpty)
    }

    @Test func binaryDataImagesReplaceFallbackContentAndPreserveTheStyleAttribute() async throws {
        let encoded = try pixel.map { String(format: "%%%02X", $0) }.joined()
        let source = "data:image/png,\(encoded)"
        let inline = "height:6px;background-image:url(\(source))"
        let page = Page(
            html: """
                <style>
                @font-face { font-family: Missing; src: url(data:font/ttf,invalid) }
                a { font-family: Missing }
                object, video { display:block; width:8px; height:8px }
                </style>
                <object type="application/unknown" data="unsupported.bin">
                  <object data="\(source)"><a href="/fallback">Fallback</a></object>
                </object>
                <video poster="\(source)"></video>
                <div style="\(inline)"></div>
                """,
            url: origin
        )
        let viewport = CGSize(width: 200, height: 100)
        try await page.prepare(session: BrowserSession(), viewport: .init(size: viewport))
        let result = page.layout(viewport: viewport)
        #expect(page.diagnostics.isEmpty)
        #expect(page.fonts.isEmpty)
        #expect(result.links.isEmpty)
        for tag in ["object", "video", "div"] {
            let node = try #require(page.document.descendants.last { $0.tag == tag })
            let frame = try #require(result.frames[ObjectIdentifier(node)])
            #expect(
                result.displayList.commands.contains { command in
                    switch command {
                    case .image(_, let rect, _), .tile(_, let rect, _, _): return rect.origin == frame.origin
                    default: return false
                    }
                }
            )
        }
        #expect(page.document.descendants.first { $0.tag == "div" }?["style"] == inline)
    }

    @Test func resourceBoundaries() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(
            at: dir.appending(path: "site"),
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: "site/index.html")
        try "body{color:red}".write(to: dir.appending(path: "private.css"), atomically: true, encoding: .utf8)
        try "body{color:blue}".write(
            to: dir.appending(path: "site/public.css"),
            atomically: true,
            encoding: .utf8
        )
        try FileManager.default.createSymbolicLink(
            at: dir.appending(path: "site/alias.css"),
            withDestinationURL: dir.appending(path: "private.css")
        )
        let html = ["public.css", "alias.css", "../private.css", "https://example.org/global.css"].map {
            "<link rel='stylesheet' href='\($0)'>"
        }.joined()
        try html.write(to: file, atomically: true, encoding: .utf8)
        let page = try await Page.load(file)
        #expect(page.styles == "body{color:blue}\n")
        #expect(page.diagnostics == [.resourceLoadFailure])
    }

    @Test func linkHitTestingAfterScrolling() async throws {
        let page = Page(html: "<div style='height:300px'></div><a href='/path'>Click</a>", url: origin)
        try await page.prepare(session: BrowserSession())
        let size = CGSize(width: 300, height: 200)
        let first = try #require(page.layout(viewport: size).links.first)
        let second = try #require(page.layout(viewport: size, scroll: 190).links.first)
        #expect(first.href == "/path")
        #expect(first.rect.minY - second.rect.minY == 190)
    }

    @Test func inlineFramesPaintIsolatedSrcdocAtTheirContentViewport() async throws {
        let page = Page(
            html: """
                <style>body { margin:0 } div { background:#ff0000 }</style>
                <div style="width:10px;height:10px"></div>
                <iframe src="https://ignored.example/frame" srcdoc="<style>body{margin:0}div{width:50vw;height:100vh;background:#0000ff}</style><div></div>"></iframe>
                """,
            url: origin
        )
        try await page.prepare(session: BrowserSession())
        let result = page.layout(viewport: CGSize(width: 200, height: 100))
        let fills = result.displayList.commands.compactMap { command -> (CGRect, Color)? in
            guard case .fill(let rect, let color, _) = command else { return nil }
            return (rect, color)
        }

        #expect(page.inlineFrameCount == 1)
        #expect(page.diagnostics.isEmpty)
        // The frame keeps its default width of 300 in the narrower viewport, which clips it.
        #expect(
            fills.contains {
                $0.0 == CGRect(x: 2, y: 12, width: 150, height: 150) && $0.1 == Color(0, 0, 1, 1)
            }
        )
        #expect(
            fills.contains { $0.0 == CGRect(x: 0, y: 0, width: 10, height: 10) && $0.1 == Color(1, 0, 0, 1) }
        )
        #expect(
            result.displayList.commands.contains {
                if case .clip(let rect, _) = $0 { return rect == CGRect(x: 2, y: 12, width: 198, height: 88) }
                return false
            }
        )
        let scrolled = page.layout(viewport: CGSize(width: 200, height: 100), scroll: 20)
        #expect(
            scrolled.displayList.commands.contains {
                if case .fill(let rect, let color, _) = $0 {
                    return rect == CGRect(x: 2, y: -8, width: 150, height: 150) && color == Color(0, 0, 1, 1)
                }
                return false
            }
        )
        #expect(
            scrolled.displayList.commands.contains {
                if case .clip(let rect, _) = $0 { return rect == CGRect(x: 2, y: 0, width: 198, height: 100) }
                return false
            }
        )
    }

    @Test func inlineFramesResizeNestAndReleaseReplacedDocuments() async throws {
        let nested = """
            <style>body{margin:0}div{width:100%;height:20px;background:#0000ff}</style>
            <div></div><a href=/nested tabindex=1>Nested</a>
            """
        let child = """
            <style>body{margin:0}section{width:50vw;height:10px;background:#ff0000}iframe{display:block;width:40px;height:20px;border:0}</style>
            <section></section><a href=/child tabindex=-1>Child</a><iframe srcdoc='\(nested)'></iframe>
            """
        let page = Page(
            html: """
                <style>body{margin:0}iframe{display:block;width:50%;height:50px;border:0}</style>
                <a href=/before tabindex=2>Before</a><iframe srcdoc="\(child)"></iframe><a href=/after>After</a>
                """,
            url: origin
        )
        try await page.prepare(session: BrowserSession())
        let iframe = try #require(page.document.descendants.first { $0.tag == "iframe" })
        func fill(_ color: Color, in result: LayoutResult) -> CGRect? {
            result.displayList.commands.compactMap { command -> CGRect? in
                guard case .fill(let rect, let candidate, _) = command, candidate == color else {
                    return nil
                }
                return rect
            }.last
        }

        let narrow = page.layout(viewport: CGSize(width: 200, height: 100))
        let wide = page.layout(viewport: CGSize(width: 300, height: 100))
        #expect(fill(Color(1, 0, 0, 1), in: narrow)?.size == CGSize(width: 50, height: 10))
        #expect(fill(Color(1, 0, 0, 1), in: wide)?.size == CGSize(width: 75, height: 10))
        #expect(fill(Color(0, 0, 1, 1), in: wide)?.size == CGSize(width: 40, height: 20))

        let rootID = ObjectIdentifier(page.document)
        let documents = page.documentViewports(in: wide)
        let childID = try #require(documents.first?.documentID)
        let nestedID = try #require(documents.dropFirst().first?.documentID)
        let focus = page.compositedFocusTargets(in: wide)
        #expect(focus.programmatic.map(\.href) == ["/before", "/child", "/nested", "/after"])
        #expect(focus.focus.map(\.href) == ["/before", "/nested", "/after"])
        #expect(
            focus.programmatic.map { focus.documentOwners[$0.id] } == [rootID, childID, nestedID, rootID]
        )

        iframe.attributes["srcdoc"] =
            "<style>body{margin:0}div{width:100%;height:20px;background:#00ff00}</style><div></div><a href=/replacement>Replacement</a>"
        let replaced = page.layout(viewport: CGSize(width: 200, height: 100))
        #expect(fill(Color(0, 1, 0, 1), in: replaced) != nil)
        let replacementID = try #require(page.documentViewports(in: replaced).first?.documentID)
        let replacedFocus = page.compositedFocusTargets(in: replaced)
        #expect(replacedFocus.programmatic.map(\.href) == ["/before", "/replacement", "/after"])
        #expect(replacedFocus.focus.map(\.href) == ["/before", "/replacement", "/after"])
        #expect(
            replacedFocus.documentOwners
                == Dictionary(
                    uniqueKeysWithValues: zip(
                        replacedFocus.programmatic.map(\.id),
                        [rootID, replacementID, rootID]
                    )
                )
        )
        #expect(iframe.parent?.remove(iframe) == true)
        let removed = page.layout(viewport: CGSize(width: 200, height: 100))
        let remaining = page.compositedFocusTargets(in: removed)
        #expect(remaining.programmatic.map(\.href) == ["/before", "/after"])
        #expect(Set(remaining.documentOwners.values) == [rootID])
        #expect(remaining.documentOwners.count == 2)
        #expect(page.inlineFrameCount == 0)
    }

    @Test func inlineFramesKeepTabIndicesLocalToEachDocument() throws {
        let page = Page(
            html: """
                <button tabindex=3>After</button>
                <iframe tabindex=2 srcdoc="<button tabindex=0>Last</button><button tabindex=4>First</button>"></iframe>
                <button tabindex=1>Before</button>
                """,
            url: origin
        )
        let frame = try #require(page.document.descendants.first { $0.tag == "iframe" })
        let viewport = CGSize(width: 400, height: 300)
        let included = page.compositedFocusTargets(in: page.layout(viewport: viewport))
        #expect(included.focus.map(\.tabIndex) == [1, 4, 0, 3])
        #expect(included.programmatic.map(\.tabIndex) == [3, 0, 4, 1])

        frame.attributes["tabindex"] = "-1"
        let skipped = page.compositedFocusTargets(in: page.layout(viewport: viewport))
        #expect(skipped.focus.map(\.tabIndex) == [1, 3])
        #expect(skipped.programmatic == included.programmatic)
        #expect(skipped.documentOwners == included.documentOwners)

        frame.attributes["tabindex"] = "2"
        for attribute in ["inert", "hidden"] {
            frame.attributes[attribute] = ""
            let excluded = page.compositedFocusTargets(in: page.layout(viewport: viewport))
            #expect(excluded.focus.map(\.tabIndex) == [1, 3])
            #expect(excluded.programmatic.map(\.tabIndex) == [3, 1])
            frame.attributes[attribute] = nil
        }
        let restored = page.compositedFocusTargets(in: page.layout(viewport: viewport))
        #expect(restored.focus == included.focus)
    }

    @Test func inlineFramesRetainAllSiblingDocuments() {
        let html = String(repeating: "<iframe srcdoc=''></iframe>", count: 33)
        let page = Page(
            html: "<style>body{margin:0}iframe{display:block;width:1px;height:1px;border:0}</style>\(html)",
            url: origin
        )

        let result = page.layout(viewport: CGSize(width: 80, height: 80))

        #expect(page.inlineFrameCount == 33)
        #expect(page.compositedFocusTargets(in: result).focus.isEmpty)
    }

    @Test func inlineFrameRoutesInputScrollAndSequentialFocusWithoutRetainingRemovedDocuments() async throws {
        let page = Page(
            html: """
                <style>body{margin:0}iframe{display:block;width:80px;height:12px;border:0}</style>
                <a href="/before">Before</a>
                <iframe srcdoc='<style>body{margin:0}div{height:30px}a{display:block;height:12px}</style><a href="/inside" target="_top">Inside</a><div></div><a href="/after-scroll">After</a>'></iframe>
                <a href="/after">After</a>
                """,
            url: origin
        )
        try await page.prepare(session: BrowserSession())
        let viewport = CGSize(width: 120, height: 80)
        let first = page.layout(viewport: viewport)
        let focus = page.compositedFocusTargets(in: first).focus
        #expect(focus.count == 4)
        #expect(focus.map(\.href) == ["/before", "/inside", "/after-scroll", "/after"])

        let inside = try #require(page.inputRegions(in: first).last { $0.nodeID != nil && $0.rect.minY < 20 })
        var mouse = MouseEventDetails()
        mouse.clientX = inside.rect.midX
        mouse.clientY = inside.rect.midY
        let down = DocumentInput(
            documentID: inside.documentID,
            action: .pointer(.down, target: inside.nodeID, focus: inside.focusID, mouse: inside.mouse(mouse))
        )
        let up = DocumentInput(
            documentID: inside.documentID,
            action: .pointer(.up, target: inside.nodeID, focus: inside.focusID, mouse: inside.mouse(mouse))
        )
        _ = try await page.runDueTask(session: BrowserSession(), input: down)
        #expect(try await page.runDueTask(session: BrowserSession(), input: up)?.link?.href == "/inside")

        let child = try #require(page.documentViewports(in: first).first)
        let wheel = CGVector(dx: 10, dy: 30)
        #expect(
            page.scroll(in: child.documentID, at: inside.nodeID, by: wheel, layout: nil)
                == CGVector(dx: 10, dy: 0)
        )
        let scrolled = page.layout(viewport: viewport)
        #expect(
            page.inputRegions(in: scrolled).contains {
                $0.nodeID != nil
                    && $0.rect.intersects(try! #require(page.documentViewports(in: scrolled).first).rect)
            }
        )

        let iframe = try #require(page.document.descendants.first { $0.tag == "iframe" })
        #expect(iframe.parent?.remove(iframe) == true)
        _ = page.layout(viewport: viewport)
        #expect(try await page.runDueTask(session: BrowserSession(), input: up) == nil)
    }

    @Test func exifImageOrientationAppliesByDefaultAndHonorsNone() async throws {
        func syntheticTIFF(orientation: Int) throws -> String {
            // 4x2 RGBA image: top-left pixel (0, 0) is red; rest is blue.
            var pixels = [UInt8](repeating: 0, count: 4 * 2 * 4)
            for y in 0..<2 {
                for x in 0..<4 {
                    let i = (y * 4 + x) * 4
                    pixels[i] = (x == 0 && y == 0) ? 255 : 0
                    pixels[i + 2] = (x == 0 && y == 0) ? 0 : 255
                    pixels[i + 3] = 255
                }
            }
            let colorSpace = CGColorSpaceCreateDeviceRGB()
            let bitmap = try #require(
                pixels.withUnsafeMutableBytes { buffer in
                    CGContext(
                        data: buffer.baseAddress,
                        width: 4,
                        height: 2,
                        bitsPerComponent: 8,
                        bytesPerRow: 16,
                        space: colorSpace,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                    )?.makeImage()
                }
            )
            let data = NSMutableData()
            let destination = try #require(
                CGImageDestinationCreateWithData(data, "public.tiff" as CFString, 1, nil)
            )
            CGImageDestinationAddImage(
                destination,
                bitmap,
                [kCGImagePropertyOrientation: orientation] as CFDictionary
            )
            try #require(CGImageDestinationFinalize(destination))
            return "data:image/tiff;base64," + (data as Data).base64EncodedString()
        }

        func pixelRGB(_ image: CGImage, x: Int, y: Int) throws -> (UInt8, UInt8, UInt8) {
            var pixel = [UInt8](repeating: 0, count: 4)
            let context = try #require(
                pixel.withUnsafeMutableBytes { buffer in
                    CGContext(
                        data: buffer.baseAddress,
                        width: 1,
                        height: 1,
                        bitsPerComponent: 8,
                        bytesPerRow: 4,
                        space: CGColorSpaceCreateDeviceRGB(),
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                    )
                }
            )
            context.interpolationQuality = .none
            context.draw(
                image,
                in: CGRect(x: -x, y: -(image.height - 1 - y), width: image.width, height: image.height)
            )
            return (pixel[0], pixel[1], pixel[2])
        }

        let rotatedURL = try syntheticTIFF(orientation: 6)  // 90 deg CW: 4x2 -> 2x4, red moves to (1, 0)
        let flippedURL = try syntheticTIFF(orientation: 2)  // flip X: 4x2 -> 4x2, red moves to (3, 0)

        let page = Page(
            html: """
                <style>
                  body { margin: 0; }
                  img { display: block; }
                  #raw { image-orientation: none; }
                  #bg-default { width: 20px; height: 20px; background: url("\(rotatedURL)") no-repeat; }
                  #bg-raw { width: 20px; height: 20px; image-orientation: none; background: url("\(rotatedURL)") no-repeat; }
                </style>
                <img id="rot" src="\(rotatedURL)">
                <img id="raw" src="\(rotatedURL)">
                <img id="flip" src="\(flippedURL)">
                <div id="bg-default"></div>
                <div id="bg-raw"></div>
                <script>
                  window.report = () => {
                    const rot = document.getElementById("rot");
                    const raw = document.getElementById("raw");
                    const flip = document.getElementById("flip");
                    return [
                      CSS.supports("image-orientation", "from-image"),
                      CSS.supports("image-orientation", "none"),
                      CSS.supports("image-orientation", "90deg"),
                      rot.naturalWidth + "x" + rot.naturalHeight,
                      rot.getBoundingClientRect().width + "x" + rot.getBoundingClientRect().height,
                      raw.getBoundingClientRect().width + "x" + raw.getBoundingClientRect().height,
                      flip.naturalWidth + "x" + flip.naturalHeight
                    ].join("|");
                  };
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        let session = BrowserSession()
        try await page.prepare(session: session, viewport: .init(size: CGSize(width: 200, height: 200)))
        let report = try await page.automationEvaluate(
            expression: "report()",
            awaitPromise: false,
            returnByValue: true,
            session: session,
            timeout: .seconds(5)
        )
        #expect(report.result.value == .string("true|true|false|2x4|2x4|4x2|4x2"))

        let displayList = page.layout(viewport: CGSize(width: 200, height: 200)).displayList
        let images = displayList.commands.compactMap { command -> (CGImage, CGRect)? in
            if case .image(let bitmap, let rect, _) = command { return (bitmap, rect) }
            return nil
        }
        // Order: rot (2x4), raw (4x2), flip (4x2), bg-default (2x4), bg-raw (4x2)
        try #require(images.count == 5)
        #expect(images[0].1.size == CGSize(width: 2, height: 4))
        #expect(images[1].1.size == CGSize(width: 4, height: 2))
        #expect(images[2].1.size == CGSize(width: 4, height: 2))
        #expect(images[3].1.size == CGSize(width: 2, height: 4))
        #expect(images[4].1.size == CGSize(width: 4, height: 2))
        #expect(try pixelRGB(images[0].0, x: 1, y: 0).0 > 200)  // rotated red at top-right
        #expect(try pixelRGB(images[1].0, x: 0, y: 0).0 > 200)  // raw red stays at top-left
        #expect(try pixelRGB(images[2].0, x: 3, y: 0).0 > 200)  // flipped red at top-right
        #expect(page.diagnostics.isEmpty)
    }

    @Test func cssRegisterPropertyValidatesDefinitionsAndUpdatesComputedStyles() async throws {
        let page = Page(
            html: """
                <style>
                  @property --accent { syntax: "<color>"; inherits: true; initial-value: rgb(1, 2, 3); }
                  #parent { --accent: rgb(10, 20, 30); --len: 12px; --uni: raw-value; }
                  #bad { --len: not-a-length; }
                </style>
                <div id="parent"><div id="child"></div></div>
                <div id="bad"></div>
                <script>
                  function errorName(fn) {
                    try { fn(); return "ok"; } catch (e) { return e.name; }
                  }
                  const parent = document.getElementById("parent");
                  const child = document.getElementById("child");
                  const bad = document.getElementById("bad");

                  // Read before registration to confirm style invalidation after registration.
                  const beforeAccent = getComputedStyle(child).getPropertyValue("--accent");

                  CSS.registerProperty({
                    name: "--accent",
                    syntax: "<color>",
                    inherits: false,
                    initialValue: "rgb(4, 5, 6)"
                  });
                  CSS.registerProperty({
                    name: "--len",
                    syntax: "<length>",
                    inherits: true,
                    initialValue: "20px"
                  });
                  CSS.registerProperty({
                    name: "--uni",
                    inherits: false
                  });
                  CSS.registerProperty({
                    name: "--uni-init",
                    syntax: "*",
                    inherits: true,
                    initialValue: "10px solid"
                  });

                  window.report = () => [
                    beforeAccent,
                    getComputedStyle(parent).getPropertyValue("--accent"),
                    getComputedStyle(child).getPropertyValue("--accent"),
                    getComputedStyle(child).getPropertyValue("--len"),
                    getComputedStyle(bad).getPropertyValue("--len"),
                    getComputedStyle(parent).getPropertyValue("--uni"),
                    getComputedStyle(child).getPropertyValue("--uni"),
                    getComputedStyle(child).getPropertyValue("--uni-init"),
                  ].join("|");

                  window.errors = [
                    errorName(() => CSS.registerProperty()),
                    errorName(() => CSS.registerProperty(null)),
                    errorName(() => CSS.registerProperty({ inherits: false })),
                    errorName(() => CSS.registerProperty({ name: "--a" })),
                    errorName(() => CSS.registerProperty({ name: "--", inherits: false })),
                    errorName(() => CSS.registerProperty({ name: "color", inherits: false })),
                    errorName(() => CSS.registerProperty({ name: "--bad name", inherits: false })),
                    errorName(() => CSS.registerProperty({ name: "--accent", syntax: "<color>", inherits: true, initialValue: "red" })),
                    errorName(() => CSS.registerProperty({ name: "--s1", syntax: "<nope>", inherits: false, initialValue: "1px" })),
                    errorName(() => CSS.registerProperty({ name: "--s2", syntax: "", inherits: false, initialValue: "1px" })),
                    errorName(() => CSS.registerProperty({ name: "--t1", syntax: "<length>", inherits: false })),
                    errorName(() => CSS.registerProperty({ name: "--t2", syntax: "<length>", inherits: false, initialValue: "2em" })),
                    errorName(() => CSS.registerProperty({ name: "--t3", syntax: "<length>", inherits: false, initialValue: "var(--x)" })),
                    errorName(() => CSS.registerProperty({ name: "--t4", syntax: "<length>", inherits: false, initialValue: "initial" })),
                    errorName(() => CSS.registerProperty({ name: "--u1", syntax: "*", inherits: false, initialValue: "a (b" })),
                    errorName(() => CSS.registerProperty({ name: "--u2", syntax: "*", inherits: false, initialValue: '"unclosed' })),
                  ].join(",");
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        let session = BrowserSession()
        try await page.prepare(session: session, viewport: .init(size: CGSize(width: 400, height: 300)))
        let report = try await page.automationEvaluate(
            expression: "report()",
            awaitPromise: false,
            returnByValue: true,
            session: session,
            timeout: .seconds(5)
        )
        #expect(
            report.result.value
                == .string("rgb(10, 20, 30)|rgb(10, 20, 30)|rgb(4, 5, 6)|12px|20px|raw-value||10px solid")
        )
        // Registrations persist across viewport resize.
        _ = page.layout(viewport: CGSize(width: 800, height: 600))
        let afterResize = try await page.automationEvaluate(
            expression: "report()",
            awaitPromise: false,
            returnByValue: true,
            session: session,
            timeout: .seconds(5)
        )
        #expect(afterResize.result.value == report.result.value)

        let errors = try await page.automationEvaluate(
            expression: "errors",
            awaitPromise: false,
            returnByValue: true,
            session: session,
            timeout: .seconds(5)
        )
        #expect(
            errors.result.value
                == .string(
                    "TypeError,TypeError,TypeError,TypeError,"
                        + "SyntaxError,SyntaxError,SyntaxError,"
                        + "InvalidModificationError,"
                        + "SyntaxError,SyntaxError,SyntaxError,SyntaxError,SyntaxError,SyntaxError,SyntaxError,SyntaxError"
                )
        )
        #expect(page.diagnostics.isEmpty)
    }

    @Test func registeredCustomPropertiesComputeLengthsAnglesAndColorsInGetComputedStyle() async throws {
        let page = Page(
            html: """
                <style>
                  @property --step { syntax: "<length>"; inherits: true; initial-value: 0px; }
                  @property --root-step { syntax: "<length>"; inherits: true; initial-value: 0px; }
                  @property --rot { syntax: "<angle>"; inherits: true; initial-value: 0deg; }
                  @property --tint { syntax: "<color>"; inherits: true; initial-value: black; }
                  html { font-size: 20px; }
                  #parent { font-size: 10px; color: rgb(0, 128, 255); --step: 2em; --root-step: 2rem; --rot: 0.25turn; --tint: currentColor; }
                  #child { font-size: 30px; color: rgb(255, 0, 0); }
                </style>
                <div id="parent"><div id="child"></div></div>
                """,
            url: URL(string: "https://example.test/")!
        )
        let session = BrowserSession()
        try await page.prepare(session: session, viewport: .init(size: CGSize(width: 400, height: 300)))
        let result = try await page.automationEvaluate(
            expression: """
                (() => {
                  const cs = getComputedStyle(document.getElementById("child"));
                  return [
                    cs.getPropertyValue("--step"),
                    cs.getPropertyValue("--root-step"),
                    cs.getPropertyValue("--rot"),
                    cs.getPropertyValue("--tint"),
                  ].join("|");
                })()
                """,
            awaitPromise: false,
            returnByValue: true,
            session: session,
            timeout: .seconds(5)
        )
        #expect(result.result.value == .string("20px|40px|90deg|rgb(0, 128, 255)"))
        #expect(page.diagnostics.isEmpty)
    }
}

private final class ImageWidthProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        var headers = ["Content-Type": "text/html"]
        var status = 200
        let body: String
        if url.lastPathComponent == "tile" {
            headers = ["Content-Type": "image/svg+xml", "Vary": "Sec-CH-Width, Width"]
            let hint =
                request.value(forHTTPHeaderField: "Sec-CH-Width")
                ?? request.value(forHTTPHeaderField: "Width")
            let width = hint.flatMap(Int.init) ?? 1
            body = "<svg xmlns='http://www.w3.org/2000/svg' width='\(width + 1)' height='2'></svg>"
        } else if url.lastPathComponent == "redirect" {
            status = 302
            headers["Location"] =
                url.host == "example.org" ? "https://other.test/tile" : "https://example.org/tile"
            body = ""
        } else if url.lastPathComponent == "responsive" {
            headers["Accept-CH"] = "Sec-CH-Width"
            body = """
                <style>div { width:100px } div img { width:50%; padding:2px }</style>
                <div><img loading=lazy sizes=auto width=300 srcset="/tile 50w"></div>
                <picture>
                  <source srcset="/fail" media="(max-width: 200px)">
                  <source srcset="/fail" type="image/unsupported">
                  <source srcset="/fail -1w">
                  <source srcset="/tile 40w" sizes=auto type="image/svg+xml" width=22>
                  <img loading=lazy sizes="auto, 7px" width=100 style="width:40px" src="/fail">
                </picture>
                <picture><source srcset="/tile" width=22 height=16><img loading=lazy sizes=auto width=90></picture>
                <picture><source srcset="/tile" sizes=14px><img sizes=6px></picture>
                <picture><source srcset="/tile"><img sizes=8px></picture>
                <img sizes="auto, 12px" src="/tile">
                <img loading=lazy sizes="auto, 16px" style="display:none" src="/tile">
                <img sizes=18px src="https://other.test/redirect">
                <img sizes=20px src="/redirect">
                <script>
                  window.onload = () => {
                    document.title = Array.from(document.querySelectorAll("img"), i => i.naturalWidth).join();
                  };
                </script>
                """
        } else {
            switch url.lastPathComponent {
            case "blocked":
                headers["Accept-CH"] = "Sec-CH-Width, Width"
                headers["Permissions-Policy"] = "ch-width=()"
            case "Width", "Sec-CH-Width": headers["Accept-CH"] = url.lastPathComponent
            default: break
            }
            body = """
                <style>img { display:block } body { width:200px; background:url(/tile) }</style>
                <img src="/tile" sizes="10vw">
                <img srcset="/tile 1x" sizes="(min-width: 100px) calc(8px + 2.25px), 4px">
                <img src="/tile" sizes="100vw"><img src="/tile" sizes="0px">
                <img src="/tile"><img src="/tile" sizes="50%, (min-width: 200px) 1px">
                <script>
                  for (const size of ["20px", "10vw"]) {
                    const image = new Image();
                    image.sizes = size;
                    image.src = "/tile";
                    document.body.append(image);
                  }
                  window.onload = () => {
                    document.title = Array.from(document.querySelectorAll("img"), i => i.naturalWidth).join();
                  };
                </script>
                """
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
