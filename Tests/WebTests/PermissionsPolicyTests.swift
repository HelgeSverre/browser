import Foundation
import Networking
import Testing

@testable import Web

struct PermissionsPolicyTests {
    private let url = URL(string: "https://page.test/start")!

    @Test func documentExposesOnlySupportedFeaturesAndReturnsFreshAllowlists() async throws {
        let page = Page(
            html: """
                <meta http-equiv="delegate-ch" content="Sec-CH-UA-Model https://media.test">
                <script>
                  const p = document.permissionsPolicy, feature = "ch-ua-model";
                  const first = p.getAllowlistForFeature(feature);
                  first.length = 0;
                  const supported = p.features();
                  const bad = [() => p.allowsFeature(), () => p.getAllowlistForFeature(Symbol()),
                    () => p.features.call({}), () => new PermissionsPolicy()];
                  if (p instanceof PermissionsPolicy && document.permissionsPolicy === p &&
                      document.featurePolicy === p && supported.includes(feature) &&
                      new Set(supported).size === supported.length && !supported.includes("sec-ch-ua") &&
                      !p.allowsFeature("unknown") && !p.allowsFeature("CH-UA") &&
                      !p.allowsFeature("ch-ua", "invalid") && !p.allowsFeature("ch-ua", "data:,x") &&
                      p.getAllowlistForFeature("unknown").length === 0 &&
                      bad.every(f => { try { f(); } catch(e) { return e instanceof TypeError; } })) {
                    document.title = [p.getAllowlistForFeature("ch-ua"), p.getAllowlistForFeature("ch-dpr"),
                      p.getAllowlistForFeature(feature), p.allowsFeature(feature, "https://media.test"),
                      p.allowsFeature("ch-dpr", "https://media.test")].join("|");
                  }
                </script>
                """,
            url: url
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.title == "*|https://page.test|https://page.test,https://media.test|true|false")
    }

    @Test func detachedFrameReadsLiveDeclaredOriginAndCannotRestoreInheritedDenials() async throws {
        let page = Page(
            html: """
                <script>
                  const frame = document.createElement("iframe"), p = frame.permissionsPolicy;
                  const hint = "ch-ua-arch";
                  const states = [p.getAllowlistForFeature(hint)];
                  frame.src = URL.createObjectURL(new Blob());
                  states.push(p.allowsFeature(hint));
                  URL.revokeObjectURL(frame.src);
                  frame.src = "https://cdn.test/content";
                  states.push(p.allowsFeature(hint));
                  const restricted = !p.allowsFeature("fullscreen") && !p.allowsFeature("autoplay");
                  frame.setAttribute("allowfullscreen", "");
                  const legacy = p.allowsFeature("fullscreen");
                  frame.allow = "fullscreen 'none'; autoplay";
                  const delegated = !p.allowsFeature("fullscreen") && p.allowsFeature("autoplay");
                  frame.allow = hint;
                  states.push(p.getAllowlistForFeature(hint));
                  frame.src = "https://elsewhere.invalid/";
                  states.push(p.allowedFeatures().includes(hint));
                  function opaquePolicy() {
                    return !p.allowsFeature(hint) && p.allowsFeature("ch-ua-high-entropy-values")
                      && !p.allowsFeature("ch-ua");
                  }
                  frame.src = "data:,sample";
                  const dataAllowed = opaquePolicy();
                  frame.srcdoc = "";
                  states.push(p.getAllowlistForFeature(hint));
                  frame.sandbox = "allow-popups ALLOW-SAME-ORIGIN";
                  states.push(p.allowsFeature(hint));
                  frame.sandbox = "allow-scripts";
                  const doc = document.permissionsPolicy;
                  if (restricted && legacy && delegated && dataAllowed && opaquePolicy() &&
                      p === frame.permissionsPolicy && p === frame.featurePolicy && p !== doc &&
                      doc.getAllowlistForFeature(hint).join() === "https://page.test,https://*.test" &&
                      doc.allowsFeature("ch-width", "https://cdn.test") &&
                      !doc.getAllowlistForFeature("ch-width").length &&
                      !doc.allowedFeatures().includes("ch-ua") && !doc.allowsFeature("ch-ua") &&
                      !doc.getAllowlistForFeature("ch-ua").length) document.title = states.join("|");
                </script>
                """,
            url: url
        )
        defer { page.close() }
        let parent = ClientHintPolicy(url: url, permissionsPolicy: ["ch-ua=()"])
        let response = Response(
            data: Data(),
            url: url,
            status: 200,
            mimeType: "text/html",
            headers: [
                "Permissions-Policy": [
                    #"ch-ua=*, ch-ua-arch=(self "https://*.test"), ch-width=("https://cdn.test")"#
                ]
            ]
        )
        try await page.prepare(
            response: response,
            hintContainer: parent.container(allow: nil, src: url),
            session: BrowserSession(),
            viewport: nil,
            screen: nil,
            network: DocumentNetwork(navigation: nil),
            timeOrigin: .now
        )
        #expect(page.title == "https://page.test|true|false|https://cdn.test|false|https://page.test|true")
    }

    @Test(arguments: [
        ("*", "string"), ("'src'", "string"), ("'none'", "undefined"), ("https://page.test", "undefined"),
    ])
    func sandboxedFramesCheckTheOpaqueOriginForHighEntropyValues(allow: String, expected: String) async throws
    {
        let session = BrowserSession()
        let page = Page(
            html: """
                <script>onmessage = event => document.title = event.origin + '/' + event.data</script>
                <iframe sandbox="allow-scripts" allow="ch-ua-high-entropy-values \(allow)" srcdoc="<script>
                  navigator.userAgentData.getHighEntropyValues(['architecture']).then(value =>
                    parent.postMessage(typeof value.architecture, '*'));
                </script>"></iframe>
                """,
            url: url
        )
        defer { page.close() }
        try await page.prepare(session: session)
        try await drainImports(on: page, session: session)
        #expect(page.title == "null/\(expected)")
    }
}
