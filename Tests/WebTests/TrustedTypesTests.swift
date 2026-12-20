import Foundation
import Networking
import Testing

@testable import Web

@Suite struct TrustedTypesTests {
    let origin = URL(string: "https://example.org/")!

    private func makeSession() -> BrowserSession {
        BrowserSession(configuration: .ephemeral)
    }

    private func runPage(_ html: String, url: URL? = nil, drain: Bool = false) async throws -> String {
        let session = makeSession()
        let page = Page(html: html, url: url ?? origin)
        defer { page.close() }
        try await page.prepare(session: session)
        if drain {
            _ = try await drainImports(on: page, session: session)
        }
        return page.title
    }

    @Test func windowExposureConstructorsBrandChecksAndPredicates() async throws {
        let title = try await runPage(
            """
            <script>
              const failures = [];
              function expectTypeError(label, fn) {
                try { fn(); failures.push(label + ":no-throw"); }
                catch (e) { if (e.name !== "TypeError") failures.push(label + ":" + e.name); }
              }
              function check(label, ok) {
                if (!ok) failures.push(label);
              }

              check("globals",
                typeof trustedTypes === "object" &&
                trustedTypes instanceof TrustedTypePolicyFactory &&
                typeof TrustedTypePolicyFactory === "function" &&
                typeof TrustedTypePolicy === "function" &&
                typeof TrustedHTML === "function" &&
                typeof TrustedScript === "function" &&
                typeof TrustedScriptURL === "function"
              );

              // Illegal constructors.
              for (const [name, Ctor] of [
                ["Factory", TrustedTypePolicyFactory],
                ["Policy", TrustedTypePolicy],
                ["HTML", TrustedHTML],
                ["Script", TrustedScript],
                ["ScriptURL", TrustedScriptURL],
              ]) {
                expectTypeError("new-" + name, () => new Ctor());
                expectTypeError("call-" + name, () => Ctor());
              }

              // [SameObject] empty singletons and defaultPolicy initially null.
              check("emptyHTML-same", trustedTypes.emptyHTML === trustedTypes.emptyHTML);
              check("emptyScript-same", trustedTypes.emptyScript === trustedTypes.emptyScript);
              check("emptyHTML-value",
                trustedTypes.isHTML(trustedTypes.emptyHTML) &&
                String(trustedTypes.emptyHTML) === "" &&
                trustedTypes.emptyHTML.toJSON() === ""
              );
              check("emptyScript-value",
                trustedTypes.isScript(trustedTypes.emptyScript) &&
                String(trustedTypes.emptyScript) === "" &&
                trustedTypes.emptyScript.toJSON() === ""
              );
              check("defaultPolicy-null", trustedTypes.defaultPolicy === null);

              // Policy creation and extra/missing args.
              expectTypeError("createPolicy-no-args", () => trustedTypes.createPolicy());
              expectTypeError("createPolicy-bad-opts", () => trustedTypes.createPolicy("bad", 42));
              expectTypeError("createPolicy-bad-cb", () => trustedTypes.createPolicy("bad", { createHTML: "nope" }));

              const nullCbPolicy = trustedTypes.createPolicy("nullcb", {
                createHTML: null,
                createScript: undefined,
              });
              expectTypeError("nullcb-html", () => nullCbPolicy.createHTML("<b>x</b>"));
              expectTypeError("nullcb-script", () => nullCbPolicy.createScript("1"));

              const p = trustedTypes.createPolicy("demo", {
                createHTML: (s, tag) => tag ? `<${tag}>${s}</${tag}>` : (s === "NULL" ? null : s === "UNDEF" ? undefined : s),
                createScript: (s) => s,
                createScriptURL: (s) => s,
              });
              check("policy-instance", p instanceof TrustedTypePolicy && p.name === "demo");

              const h = p.createHTML("hello", "em");
              const s = p.createScript("1 + 2");
              const u = p.createScriptURL("https://example.org/a.js");

              check("html-serialization",
                h instanceof TrustedHTML &&
                String(h) === "<em>hello</em>" &&
                h.toString() === "<em>hello</em>" &&
                h.toJSON() === "<em>hello</em>" &&
                JSON.stringify({ h }) === '{"h":"<em>hello</em>"}' &&
                Object.prototype.toString.call(h) === "[object TrustedHTML]"
              );
              check("script-serialization",
                s instanceof TrustedScript &&
                String(s) === "1 + 2" &&
                s.toJSON() === "1 + 2" &&
                Object.prototype.toString.call(s) === "[object TrustedScript]"
              );
              check("url-serialization",
                u instanceof TrustedScriptURL &&
                String(u) === "https://example.org/a.js" &&
                u.toJSON() === "https://example.org/a.js" &&
                Object.prototype.toString.call(u) === "[object TrustedScriptURL]"
              );

              // Policy callback returning null/undefined yields empty string.
              check("null-to-empty", p.createHTML("NULL").toString() === "");
              check("undef-to-empty", p.createHTML("UNDEF").toString() === "");

              // Missing required input argument.
              expectTypeError("createHTML-no-arg", () => p.createHTML());
              expectTypeError("createScript-no-arg", () => p.createScript());
              expectTypeError("createScriptURL-no-arg", () => p.createScriptURL());

              // Predicates reject wrong types and spoofed objects.
              const spoofHTML = Object.create(TrustedHTML.prototype);
              const plain = { toString: () => "x", toJSON: () => "x" };
              check("isHTML",
                trustedTypes.isHTML(h) === true &&
                trustedTypes.isHTML(s) === false &&
                trustedTypes.isHTML(u) === false &&
                trustedTypes.isHTML(spoofHTML) === false &&
                trustedTypes.isHTML(plain) === false &&
                trustedTypes.isHTML("<b>x</b>") === false &&
                trustedTypes.isHTML(null) === false
              );
              check("isScript",
                trustedTypes.isScript(s) === true &&
                trustedTypes.isScript(h) === false &&
                trustedTypes.isScript(u) === false &&
                trustedTypes.isScript(plain) === false
              );
              check("isScriptURL",
                trustedTypes.isScriptURL(u) === true &&
                trustedTypes.isScriptURL(h) === false &&
                trustedTypes.isScriptURL(s) === false &&
                trustedTypes.isScriptURL(plain) === false
              );

              // Receiver brand checks.
              expectTypeError("brand-factory-emptyHTML", () =>
                Object.getOwnPropertyDescriptor(TrustedTypePolicyFactory.prototype, "emptyHTML").get.call({})
              );
              expectTypeError("brand-factory-createPolicy", () =>
                TrustedTypePolicyFactory.prototype.createPolicy.call({}, "x")
              );
              expectTypeError("brand-factory-isHTML", () =>
                TrustedTypePolicyFactory.prototype.isHTML.call({}, h)
              );
              expectTypeError("brand-policy-name", () =>
                Object.getOwnPropertyDescriptor(TrustedTypePolicy.prototype, "name").get.call({})
              );
              expectTypeError("brand-policy-createHTML", () =>
                TrustedTypePolicy.prototype.createHTML.call({}, "x")
              );
              expectTypeError("brand-html-toString", () =>
                TrustedHTML.prototype.toString.call(s)
              );
              expectTypeError("brand-html-toJSON", () =>
                TrustedHTML.prototype.toJSON.call(spoofHTML)
              );
              expectTypeError("brand-script-toString", () =>
                TrustedScript.prototype.toString.call(u)
              );
              expectTypeError("brand-url-toString", () =>
                TrustedScriptURL.prototype.toString.call(h)
              );

              // "default" policy uniqueness.
              const def = trustedTypes.createPolicy("default", { createHTML: (x) => x });
              check("defaultPolicy-set", trustedTypes.defaultPolicy === def);
              expectTypeError("duplicate-default", () => trustedTypes.createPolicy("default", {}));

              // getAttributeType / getPropertyType.
              check("attr-types",
                trustedTypes.getAttributeType("iframe", "srcdoc") === "TrustedHTML" &&
                trustedTypes.getAttributeType("IFRAME", "SRCDOC") === "TrustedHTML" &&
                trustedTypes.getAttributeType("script", "src") === "TrustedScriptURL" &&
                trustedTypes.getAttributeType("div", "onclick") === "TrustedScript" &&
                trustedTypes.getAttributeType("div", "onfoo") === null &&
                trustedTypes.getAttributeType("div", "id") === null &&
                trustedTypes.getAttributeType("script", "href", "http://www.w3.org/2000/svg") === "TrustedScriptURL" &&
                trustedTypes.getAttributeType("script", "href", "http://www.w3.org/2000/svg", "http://www.w3.org/1999/xlink") === "TrustedScriptURL" &&
                trustedTypes.getAttributeType("a", "href") === null
              );
              check("prop-types",
                trustedTypes.getPropertyType("div", "innerHTML") === "TrustedHTML" &&
                trustedTypes.getPropertyType("div", "outerHTML") === "TrustedHTML" &&
                trustedTypes.getPropertyType("iframe", "srcdoc") === "TrustedHTML" &&
                trustedTypes.getPropertyType("script", "src") === "TrustedScriptURL" &&
                trustedTypes.getPropertyType("script", "text") === "TrustedScript" &&
                trustedTypes.getPropertyType("script", "textContent") === "TrustedScript" &&
                trustedTypes.getPropertyType("script", "innerText") === "TrustedScript" &&
                trustedTypes.getPropertyType("div", "textContent") === null &&
                trustedTypes.getPropertyType("div", "onclick") === null
              );

              document.title = failures.length === 0 ? "ok" : failures.join(",");
            </script>
            """
        )
        #expect(title == "ok")
    }

    @Test func evalUsesTrustedScriptDataAndPreservesCallerScope() async throws {
        let title = try await runPage(
            """
            <script>
              const policy = trustedTypes.createPolicy("example", {
                createScript: value => value, createHTML: value => value
              });
              globalThis.sampleNumber = 3;
              const program = policy.createScript("sampleNumber * 2");
              const ordinary = { toString() { throw new Error("unexpected conversion"); } };
              const html = policy.createHTML("1 + 1");
              function direct() {
                const sampleNumber = 8;
                return eval(program);
              }
              document.title = [
                direct(), (0, eval)(program), eval(ordinary) === ordinary,
                eval(html) === html, eval(trustedTypes.emptyScript) === undefined
              ].join("/");
            </script>
            """
        )
        #expect(title == "16/6/true/true/true")
    }

    @Test func evalRecognizesTrustedScriptAcrossSameOriginFrames() async throws {
        let title = try await runPage(
            """
            <iframe></iframe><script>
              const child = document.querySelector('iframe').contentWindow;
              const options = { createScript: text => text };
              const outer = trustedTypes.createPolicy('outer', options).createScript('globalThis.mark *= 3');
              const inner = child.trustedTypes.createPolicy('inner', options).createScript('globalThis.mark *= 3');
              globalThis.mark = 4;
              child.mark = 7;
              const proxy = new Proxy(outer, {});
              document.title = [
                child.trustedTypes.isScript(outer), trustedTypes.isScript(inner),
                child.eval(outer), eval(inner), child.mark, mark, child.eval(proxy) === proxy
              ].join('/');
            </script>
            """
        )
        #expect(title == "true/true/21/12/21/12/true")
    }

    @Test func evalChecksTrustedTypesAndScriptPolicyBeforeCompiling() async throws {
        let title = try await runPage(
            """
            <meta http-equiv="Content-Security-Policy"
                  content="script-src 'unsafe-inline' 'trusted-types-eval'; require-trusted-types-for 'script'">
            <script>
              const results = [];
              function run(code) {
                try { results.push(eval(code)); }
                catch (e) { results.push(e.name); }
              }
              const p = trustedTypes.createPolicy("source", { createScript: s => s });
              run(p.createScript("2 + 3"));
              run("2 + 3");
              trustedTypes.createPolicy("default", {
                createScript: (s, kind, sink) => sink === "eval" && kind === "TrustedScript" ? s.trim() : null
              });
              run("6 + 1");
              run(" 6 + 1 ");
              document.title = results.join("/");
            </script>
            <meta http-equiv="Content-Security-Policy"
                  content="default-src 'none'; script-src-elem 'unsafe-inline'">
            <script>
              run(p.createScript("9"));
              document.title = results.join("/");
            </script>
            """
        )
        #expect(title == "5/EvalError/7/EvalError/EvalError")
    }

    @Test func dedicatedWorkerExposureAndBrandChecks() async throws {
        let worker = DedicatedWorkerRuntime()
        defer { worker.terminate() }
        let result = await worker.run(
            """
            (() => {
              const failures = [];
              function expectTypeError(label, fn) {
                try { fn(); failures.push(label + ":no-throw"); }
                catch (e) { if (e.name !== "TypeError") failures.push(label + ":" + e.name); }
              }
              if (typeof trustedTypes !== "object" || !(trustedTypes instanceof TrustedTypePolicyFactory)) {
                failures.push("missing-factory");
              }
              expectTypeError("new-html", () => new TrustedHTML());
              expectTypeError("new-policy", () => new TrustedTypePolicy());
              expectTypeError("new-factory", () => new TrustedTypePolicyFactory());
              const p = trustedTypes.createPolicy("w", {
                createHTML: (x) => "<p>" + x + "</p>",
                createScript: (x) => x,
                createScriptURL: (x) => x,
              });
              if (eval(p.createScript("6 * 7")) !== 42) failures.push("eval");
              const h = p.createHTML("hi");
              if (!trustedTypes.isHTML(h) || String(h) !== "<p>hi</p>" || h.toJSON() !== "<p>hi</p>") {
                failures.push("html-bad");
              }
              if (trustedTypes.isHTML({}) || trustedTypes.emptyHTML !== trustedTypes.emptyHTML) {
                failures.push("predicate-or-singleton");
              }
              expectTypeError("brand", () => TrustedHTML.prototype.toString.call(p.createScript("1")));
              if (trustedTypes.getAttributeType("script", "src") !== "TrustedScriptURL") {
                failures.push("attr-type");
              }
              return failures.length === 0 ? "ok" : failures.join(",");
            })()
            """
        )
        #expect(result == .value("ok"))
    }

    @Test func cspTrustedTypesPolicyAllowlistWildcardNoneAndDuplicates() async throws {
        // Specific allowlist rejects disallowed names and duplicates, and reports CSP violations.
        let allowlistResult = try await runPage(
            """
            <meta http-equiv="Content-Security-Policy" content="trusted-types alpha beta">
            <script>
              const log = [];
              const obs = new ReportingObserver((reports) => {
                log.push("reports:" + reports.map(r => r.body.effectiveDirective + ":" + r.body.sample).join(","));
              }, { types: ["csp-violation"], buffered: true });
              obs.observe();

              const a = trustedTypes.createPolicy("alpha", { createHTML: (x) => x });
              log.push("alpha:" + (a.name === "alpha"));

              try {
                trustedTypes.createPolicy("gamma", {});
                log.push("gamma:allowed");
              } catch (e) {
                log.push("gamma:" + e.name);
              }

              try {
                trustedTypes.createPolicy("alpha", {});
                log.push("dup:allowed");
              } catch (e) {
                log.push("dup:" + e.name);
              }

              setTimeout(() => {
                document.title = log.join("|");
              }, 10);
            </script>
            """,
            drain: true
        )
        #expect(
            allowlistResult
                == "alpha:true|gamma:TypeError|dup:TypeError|reports:trusted-types:gamma,trusted-types:alpha"
        )

        // 'allow-duplicates' permits creating the same non-default policy name twice.
        let dupAllowed = try await runPage(
            """
            <meta http-equiv="Content-Security-Policy" content="trusted-types alpha 'allow-duplicates'">
            <script>
              const a1 = trustedTypes.createPolicy("alpha", {});
              const a2 = trustedTypes.createPolicy("alpha", {});
              document.title = (a1 !== a2 && a1.name === "alpha" && a2.name === "alpha") ? "ok" : "bad";
            </script>
            """
        )
        #expect(dupAllowed == "ok")

        // Wildcard allows any name once (unless 'allow-duplicates').
        let wildcard = try await runPage(
            """
            <meta http-equiv="Content-Security-Policy" content="trusted-types *">
            <script>
              trustedTypes.createPolicy("anything", {});
              let dup = "allowed";
              try { trustedTypes.createPolicy("anything", {}); }
              catch (e) { dup = e.name; }
              document.title = dup;
            </script>
            """
        )
        #expect(wildcard == "TypeError")

        // 'none' forbids all policy creation.
        let none = try await runPage(
            """
            <meta http-equiv="Content-Security-Policy" content="trusted-types 'none'">
            <script>
              let res = "allowed";
              try { trustedTypes.createPolicy("one", {}); }
              catch (e) { res = e.name; }
              document.title = res;
            </script>
            """
        )
        #expect(none == "TypeError")
    }

    @Test func cspRequireTrustedTypesEnforcesDOMHTMLAndScriptSinks() async throws {
        let session = makeSession()
        let page = Page(
            html: """
                <meta http-equiv="Content-Security-Policy" content="require-trusted-types-for 'script'; trusted-types app">
                <div id="host"></div>
                <iframe id="frame"></iframe>
                <script>
                  const failures = [];
                  function expectBlocked(label, fn) {
                    try { fn(); failures.push(label + ":allowed"); }
                    catch (e) { if (e.name !== "TypeError") failures.push(label + ":" + e.name); }
                  }

                  const p = trustedTypes.createPolicy("app", {
                    createHTML: (s) => s,
                    createScript: (s) => s,
                    createScriptURL: (s) => s,
                  });

                  const host = document.getElementById("host");
                  const frame = document.getElementById("frame");
                  const scriptEl = document.createElement("script");
                  const wrongScript = p.createScript("1");

                  // Raw strings and mismatched trusted types are blocked.
                  expectBlocked("innerHTML", () => { host.innerHTML = "<b>x</b>"; });
                  expectBlocked("innerHTML-null", () => { host.innerHTML = null; });
                  expectBlocked("innerHTML-wrong-tt", () => { host.innerHTML = wrongScript; });
                  expectBlocked("outerHTML", () => { host.outerHTML = "<p>x</p>"; });
                  expectBlocked("insertAdjacentHTML", () => { host.insertAdjacentHTML("beforeend", "<i>x</i>"); });
                  expectBlocked("doc-write", () => { document.write("<span>x</span>"); });
                  expectBlocked("script-text", () => { scriptEl.text = "window.__x = 1"; });
                  expectBlocked("script-textContent", () => { scriptEl.textContent = "window.__x = 1"; });
                  expectBlocked("script-innerText", () => { scriptEl.innerText = "window.__x = 1"; });
                  expectBlocked("script-src", () => { scriptEl.src = "https://example.org/x.js"; });
                  expectBlocked("iframe-srcdoc-prop", () => { frame.srcdoc = "<p>hi</p>"; });
                  expectBlocked("iframe-srcdoc-attr", () => { frame.setAttribute("srcdoc", "<p>hi</p>"); });
                  expectBlocked("onclick-attr", () => { host.setAttribute("onclick", "void 0"); });
                  expectBlocked("domparser", () => { new DOMParser().parseFromString("<p>hi</p>", "text/html"); });
                  expectBlocked("element-setHTMLUnsafe", () => { host.setHTMLUnsafe("<em>x</em>"); });
                  expectBlocked("doc-parseHTMLUnsafe", () => { Document.parseHTMLUnsafe("<p>x</p>"); });
                  const shadow = host.attachShadow({ mode: "open" });
                  expectBlocked("shadow-innerHTML", () => { shadow.innerHTML = "<span>x</span>"; });
                  expectBlocked("shadow-setHTMLUnsafe", () => { shadow.setHTMLUnsafe("<span>x</span>"); });
                  const range = document.createRange();
                  range.selectNodeContents(host);
                  expectBlocked("range-ccf", () => { range.createContextualFragment("<b>x</b>"); });
                  const smuggledAttr = document.createAttribute("src");
                  smuggledAttr.value = "https://example.org/evil.js";
                  expectBlocked("setAttributeNode", () => { scriptEl.setAttributeNode(smuggledAttr); });
                  expectBlocked("setNamedItem", () => { scriptEl.attributes.setNamedItem(smuggledAttr); });
                  let nsErr = "";
                  try { scriptEl.setAttributeNS(null, "bad:src", "x"); } catch (e) { nsErr = e.name; }
                  if (nsErr !== "NamespaceError") failures.push("invalid-ns:" + nsErr);

                  // Non-sink textContent on ordinary elements still accepts raw strings.
                  host.textContent = "plain text";
                  if (host.textContent !== "plain text") failures.push("div-textContent");

                  // Matching Trusted Types succeed.
                  host.innerHTML = p.createHTML("<b>ok</b>");
                  host.insertAdjacentHTML("beforeend", p.createHTML("<i>!</i>"));
                  if (host.innerHTML !== "<b>ok</b><i>!</i>") failures.push("innerHTML-tt");

                  frame.setAttribute("srcdoc", p.createHTML("<p>f</p>"));
                  if (frame.getAttribute("srcdoc") !== "<p>f</p>") failures.push("srcdoc-tt");

                  scriptEl.text = p.createScript("1 + 1");
                  scriptEl.src = p.createScriptURL("https://example.org/ok.js");
                  const attachedSrc = scriptEl.getAttributeNode("src");
                  expectBlocked("attr-value", () => { attachedSrc.value = "https://example.org/evil2.js"; });
                  expectBlocked("attr-nodeValue", () => { attachedSrc.nodeValue = "https://example.org/evil3.js"; });
                  attachedSrc.value = p.createScriptURL("https://example.org/ok2.js");
                  if (scriptEl.getAttribute("src") !== "https://example.org/ok2.js") failures.push("attr-value-tt");
                  host.setAttribute("onclick", p.createScript("void 0"));
                  const parsed = new DOMParser().parseFromString(p.createHTML("<p>doc</p>"), "text/html");
                  if (parsed.body.textContent !== "doc") failures.push("domparser-tt");
                  host.setHTMLUnsafe(p.createHTML("<em>safe</em>"));
                  shadow.innerHTML = p.createHTML("<span>s</span>");
                  shadow.setHTMLUnsafe(p.createHTML("<span>s2</span>"));
                  const parsedUnsafe = Document.parseHTMLUnsafe(p.createHTML("<p>u</p>"));
                  if (parsedUnsafe.body.textContent !== "u") failures.push("parseHTMLUnsafe-tt");
                  const frag = range.createContextualFragment(p.createHTML("<b>f</b>"));
                  if (frag.textContent !== "f") failures.push("range-ccf-tt");

                  // Non-event attributes remain unrestricted.
                  host.setAttribute("data-safe", "value");

                  const obs = new ReportingObserver((reports) => {
                    const valid = reports.length > 0 && reports.every(r =>
                      r.type === "csp-violation" &&
                      r.body.effectiveDirective === "require-trusted-types-for" &&
                      r.body.blockedURL === "trusted-types-sink"
                    );
                    if (!valid) failures.push("reports-invalid:" + reports.length);
                    document.title = failures.length === 0 ? "ok" : failures.join(",");
                  }, { types: ["csp-violation"], buffered: true });
                  obs.observe();
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        try await page.prepare(session: session)
        _ = try await drainImports(on: page, session: session)
        #expect(page.title == "ok")
    }

    @Test func defaultPolicyFallbackArgumentsNullAndErrorReporting() async throws {
        let session = makeSession()
        let page = Page(
            html: """
                <meta http-equiv="Content-Security-Policy" content="require-trusted-types-for 'script'">
                <div id="host"></div>
                <script>
                  const calls = [];
                  const failures = [];

                  const custom = trustedTypes.createPolicy("custom", {
                    createHTML: (s) => "custom:" + s,
                  });

                  trustedTypes.createPolicy("default", {
                    createHTML: (input, type, sink) => {
                      calls.push(input + "|" + type + "|" + sink);
                      if (input === "REJECT") return null;
                      if (input === "THROW") throw new RangeError("boom");
                      return "def:" + input;
                    },
                  });

                  const host = document.getElementById("host");

                  // Raw string invokes default policy with (input, expectedType, sinkName).
                  host.innerHTML = "raw";
                  if (host.innerHTML !== "def:raw") failures.push("default-html:" + host.innerHTML);

                  // Matching Trusted Type bypasses default policy completely.
                  host.innerHTML = custom.createHTML("trusted");
                  if (host.innerHTML !== "custom:trusted") failures.push("bypass-value");
                  if (calls.length !== 1) failures.push("default-called-on-tt:" + calls.length);

                  // Default policy returning null rejects with TypeError.
                  try {
                    host.innerHTML = "REJECT";
                    failures.push("reject-allowed");
                  } catch (e) {
                    if (e.name !== "TypeError") failures.push("reject-name:" + e.name);
                  }

                  // Default policy throwing propagates error.
                  try {
                    host.innerHTML = "THROW";
                    failures.push("throw-allowed");
                  } catch (e) {
                    if (e.name !== "RangeError") failures.push("throw-name:" + e.name);
                  }

                  if (calls[0] !== "raw|TrustedHTML|Element innerHTML") {
                    failures.push("call-args:" + calls[0]);
                  }

                  const obs = new ReportingObserver((reports) => {
                    if (reports.length !== 2) failures.push("report-count:" + reports.length);
                    document.title = failures.length === 0 ? "ok" : failures.join(",");
                  }, { types: ["csp-violation"], buffered: true });
                  obs.observe();
                </script>
                """,
            url: origin
        )
        defer { page.close() }
        try await page.prepare(session: session)
        _ = try await drainImports(on: page, session: session)
        #expect(page.title == "ok")
    }
}
