import Foundation
import Graphics
import Networking
import Synchronization
import Testing

@testable import Web

@Suite("Linked stylesheet CSSOM", .serialized)
struct LinkedStyleSheetTests {
    @Test("Deferred edits and removals precede style reads and diagnostics", arguments: [false, true])
    func deferredStyleChanges(readDuringScript: Bool) async throws {
        let page = try await prepareLinks(
            """
            <link id=removed rel=stylesheet href="/warning.css">
            <style>p { inline-unknown: 1 }</style>
            <link id=edited rel=stylesheet href="/direct.css">
            <link rel=stylesheet href="/warning.css">
            <p>sample</p>
            <script type=module>
              document.getElementById('removed').remove();
              document.getElementById('edited').sheet.insertRule('p { height: 23px }');
              const read = () => getComputedStyle(document.querySelector('p')).height;
              console.log('edited');
              document.title = \(readDuringScript ? "read()" : "'pending'");
              window.addEventListener('load', () => { document.title += '|' + read(); });
            </script>
            """
        )
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == (readDuringScript ? "23px|23px" : "pending|23px"))
        let entries = page.console.snapshot
        #expect(
            entries.map(\.text) == [
                "edited", "Unsupported CSS property: inline-unknown",
                "Unsupported CSS property: linked-unknown",
            ]
        )
        #expect(
            entries.last?.position
                == .init(
                    address: "https://origin.example.test/warning.css",
                    line: 1,
                    column: 5
                )
        )
    }

    @Test func linkedStyleSheetTimingFollowsTheFetch() async throws {
        let page = try await prepareLinks(
            """
            <style>p { color: red }</style>
            <link rel=stylesheet href="/same-redirect.css">
            <link rel=stylesheet href="/same-redirect.css">
            <script>
              const resources = () => performance.getEntriesByType("resource");
              const early = resources();
              window.onload = () => {
                const loaded = resources();
                const sheet = document.createElement("link");
                sheet.rel = "stylesheet";
                sheet.href = "https://other.example.test/opaque.css";
                sheet.onload = () => {
                  const entries = resources(), [first, last] = entries;
                  document.title = [early.length, loaded.length, entries.length,
                    first === early[0] && first === loaded[0], first?.initiatorType,
                    first?.name === document.querySelector("link").href, first?.responseStatus,
                    first?.decodedBodySize > 0, first?.startTime <= first?.responseEnd,
                    first?.renderBlockingStatus, last?.initiatorType, last?.name === sheet.href,
                    last?.responseStatus, last?.decodedBodySize, last?.renderBlockingStatus].join("|");
                };
                document.head.appendChild(sheet);
              };
            </script>
            """
        )
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "1|1|2|true|link|true|200|true|true|blocking|link|true|0|0|non-blocking")
    }

    @Test("Stylesheet requests prefer CSS through redirects")
    func stylesheetRequestsPreferCSS() async throws {
        _ = try await prepareLinks(
            """
            <link rel=stylesheet href="/direct.css">
            <link rel=stylesheet href="/same-redirect.css">
            <link rel=stylesheet crossorigin href="https://other.example.test/opaque.css">
            """
        )

        let accepts = LinkedSheetProtocol.accepts.withLock { $0 }
        #expect(accepts["origin.example.test/direct.css"] == "text/css,*/*;q=0.1")
        #expect(accepts["origin.example.test/same-redirect.css"] == "text/css,*/*;q=0.1")
        #expect(accepts["origin.example.test/same-final.css"] == "text/css,*/*;q=0.1")
        #expect(accepts["other.example.test/opaque.css"] == "text/css,*/*;q=0.1")
    }

    @Test func lateRealmSeesNonMatchingStyleSheetTiming() async throws {
        let page = try await prepareLinks(
            "<link rel=stylesheet href='/direct.css' media=print>",
            beforeDelivery: """
                const entry = performance.getEntriesByType("resource")[0];
                document.title = entry?.initiatorType + "/" + entry?.renderBlockingStatus;
                """
        )
        #expect(page.title == "link/non-blocking")
    }

    @Test func insertedStylesApplyBeforeLoadAndInDocumentOrder() async throws {
        let page = try await prepareLinks(
            """
            <base href="/folder/">
            <link rel=modulepreload href="ignored.js">
            <style>p { color: green }</style><p>sample</p>
            <script>
              const preload = document.querySelector("link");
              const link = document.createElement("link");
              link.rel = "stylesheet";
              link.href = "../direct.css";
              document.head.insertBefore(link, document.querySelector("style"));
              document.title = [preload.rel, preload.href, link.getAttribute("href")].join("|");
              link.addEventListener("load", () => {
                const p = document.querySelector("p");
                document.title += "|" + (link.sheet === document.styleSheets[0]) + "|" + getComputedStyle(p).color;
                Promise.resolve().then(() => document.title += "|settled");
              });
              window.addEventListener("load", () => document.title += "|window");
            </script>
            """
        )
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title
                == "modulepreload|https://origin.example.test/folder/ignored.js|../direct.css|true|rgb(0, 128, 0)|settled|window"
        )
        #expect(LinkedSheetProtocol.requests.withLock { $0 } == ["origin.example.test/direct.css"])
    }

    @Test func stylesheetChangesOnlyNotifyCurrentLinks() async throws {
        let page = try await prepareLinks(
            """
            <p>sample</p><script>
              const removed = document.createElement("link");
              removed.setAttribute("rel", "stylesheet");
              removed.setAttribute("href", "discard.css");
              document.head.append(removed);
              removed.remove();
              const link = document.createElement("link");
              document.head.appendChild(link);
              link.setAttribute("rel", "stylesheet");
              link.setAttribute("href", "obsolete.css");
              link.setAttribute("href", "missing.css");
              document.title = "start";
              link.onerror = () => {
                document.title += "|error:" + (link.sheet === null);
                link.href = "direct.css";
              };
              link.onload = () => {
                const p = document.querySelector("p");
                document.title += "|load:" + getComputedStyle(p).color;
                link.rel = "modulepreload";
                document.title += "|" + (link.sheet === null);
              };
            </script>
            """
        )
        #expect(page.title == "start|error:true|load:rgb(255, 0, 0)|true")
        #expect(
            LinkedSheetProtocol.requests.withLock { $0 } == [
                "origin.example.test/missing.css", "origin.example.test/direct.css",
            ]
        )
    }

    @Test func replacingAnOutstandingSheetDiscardsItsCompletion() async throws {
        let page = try await prepareLinks(
            """
            <p>sample</p><script>
              const link = document.createElement("link");
              link.rel = "stylesheet";
              link.href = "direct.css";
              link.onload = () => document.title += "|" + link.sheet.href;
              link.onerror = () => document.title += "|error";
              document.title = "start";
              document.head.append(link);
            </script>
            """,
            beforeDelivery: """
                  document.querySelector("link").href = "same-redirect.css";
                """
        )
        #expect(page.title == "start|https://origin.example.test/same-final.css")
        #expect(page.diagnostics.isEmpty)
    }

    @Test func stylePolicyRejectsLinksCreatedAfterWindowLoad() async throws {
        let page = try await prepareLinks(
            """
            <meta http-equiv="Content-Security-Policy" content="style-src 'none'">
            <script>
              window.onload = () => {
                document.title = "ready";
                const link = document.createElement("link");
                link.rel = "stylesheet";
                link.href = "direct.css";
                link.onerror = () => document.title += "|denied";
                document.head.append(link);
              };
            </script>
            """
        )
        #expect(page.title == "ready|denied")
        #expect(LinkedSheetProtocol.requests.withLock { $0.isEmpty })
    }

    @Test("Parser-inserted links honor the policy, credentials mode and integrity of their element")
    func parserInsertedLinksApplyRequestPolicy() async throws {
        let denied = try await prepareLinks(
            """
            <link rel=stylesheet href="/direct.css">
            <meta name=referrer content=no-referrer>
            <meta http-equiv="Content-Security-Policy" content="style-src https://other.example.test">
            <link rel=stylesheet href="/same-final.css">
            <link rel=stylesheet href="https://other.example.test/opaque.css">
            """
        )
        #expect(denied.diagnostics == [.resourceLoadFailure])
        #expect(
            LinkedSheetProtocol.requests.withLock { Set($0) } == [
                "origin.example.test/direct.css", "other.example.test/opaque.css",
            ]
        )
        #expect(LinkedSheetProtocol.referrers.withLock { $0["other.example.test/opaque.css"] } == nil)

        let checked = try await prepareLinks(
            """
            <link rel=stylesheet integrity="sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=" href="/direct.css">
            <link rel=stylesheet crossorigin href="https://other.example.test/plain.css">
            <link rel=stylesheet crossorigin href="https://other.example.test/opaque.css">
            <script>
              document.title = [document.styleSheets.length, document.styleSheets[0].cssRules.length].join("|");
            </script>
            """,
            routes: ["other.example.test/plain.css": .init("p { color: red }")]
        )
        #expect(checked.diagnostics == [.resourceLoadFailure])
        #expect(checked.title == "1|1")
    }

    @Test("A matching nonce authorizes a link, but not the sheets it imports")
    func nonceAuthorizesLinks() async throws {
        let page = try await prepareLinks(
            """
            <meta http-equiv="Content-Security-Policy"
                  content="style-src 'nonce-token' https://other.example.test">
            <link rel=stylesheet nonce=token href="/entry.css">
            <link rel=stylesheet nonce=mismatch href="/direct.css">
            <p>sample</p>
            <script>
              const link = document.createElement("link");
              link.rel = "stylesheet";
              link.nonce = "token";
              link.href = "/same-final.css";
              link.onload = () => {
                const style = getComputedStyle(document.querySelector("p"));
                document.title = [style.color, style.width, style.height].join("|");
                link.nonce = "changed";
              };
              document.head.append(link);
            </script>
            """,
            routes: [
                "origin.example.test/entry.css": .init(
                    "@import '/direct.css'; @import 'https://other.example.test/part.css'; p { width: 7px }"
                ),
                "other.example.test/part.css": .init("p { height: 19px }"),
            ]
        )
        #expect(page.title == "rgb(128, 0, 128)|7px|19px")
        #expect(page.diagnostics == [.resourceLoadFailure])
        #expect(
            LinkedSheetProtocol.requests.withLock { $0 } == [
                "origin.example.test/entry.css", "other.example.test/part.css",
                "origin.example.test/same-final.css",
            ]
        )
    }

    @Test(
        "Credentialless documents load cross-origin and sandboxed sheets without cookies",
        arguments: [(false, false), (true, false), (true, true)] as [(Bool, Bool)]
    )
    func credentiallessSheets(credentialless: Bool, sandboxed: Bool) async throws {
        let session = BrowserSession(
            configuration: {
                let config = URLSessionConfiguration.ephemeral
                config.protocolClasses = [LinkedSheetProtocol.self]
                return config
            }()
        )
        let page = try await prepareLinks(
            """
            <link rel=stylesheet href="/direct.css">
            <link rel=stylesheet href="/cross-return.css">
            <style>@import "https://other.example.test/opaque.css";</style>
            """,
            sandboxed: sandboxed,
            embedderPolicy: credentialless ? "credentialless" : nil,
            cookie: "sent=1; Domain=example.test",
            routes: [
                "origin.example.test/direct.css": .init(
                    "p { color: red }",
                    headers: ["Set-Cookie": "stored=1; Path=/stored-check"]
                )
            ],
            session: session
        )
        #expect(page.diagnostics.isEmpty)
        let cookies = LinkedSheetProtocol.cookies.withLock { $0 }
        #expect(LinkedSheetProtocol.requests.withLock { $0.count } == 5)
        let sendsOwnHost = !(credentialless && sandboxed)
        for path in ["origin.example.test/direct.css", "origin.example.test/cross-return.css"] {
            #expect(cookies[path] == (sendsOwnHost ? "sent=1" : nil))
        }
        let stored = await session.documentCookie(
            for: URL(string: "https://origin.example.test/stored-check")!
        )
        #expect(stored.contains("stored=1") == sendsOwnHost)
        // A redirect through another origin also taints the return to the first.
        for path in [
            "other.example.test/redirect-hop.css", "origin.example.test/returned.css",
            "other.example.test/opaque.css",
        ] {
            #expect(cookies[path] == (credentialless ? nil : "sent=1"))
        }
    }

    @Test("User information in the document URL does not block its own sheets")
    func documentUserInformation() async throws {
        let page = try await prepareLinks(
            """
            <link rel=stylesheet href="entry.css">
            <link rel=stylesheet href="https://user:secret@other.example.test/opaque.css">
            """,
            url: "https://user:secret@origin.example.test/document",
            routes: ["origin.example.test/entry.css": .init("@import 'direct.css';")]
        )
        #expect(page.diagnostics == [.resourceLoadFailure])
        #expect(
            LinkedSheetProtocol.requests.withLock { $0 } == [
                "origin.example.test/entry.css", "origin.example.test/direct.css",
            ]
        )
    }

    @Test("A sandboxed document sends an opaque origin for crossorigin links")
    func sandboxedLinksUseCORS() async throws {
        let page = try await prepareLinks(
            """
            <link rel=stylesheet crossorigin href="https://other.example.test/shared.css">
            <link rel=stylesheet crossorigin href="https://other.example.test/opaque.css">
            <link rel=stylesheet href="/direct.css">
            <p>sample</p>
            <script>
              const readable = [...document.styleSheets].map(sheet => {
                try { return sheet.cssRules.length; } catch (error) { return error.name; }
              });
              document.title = [getComputedStyle(document.querySelector("p")).height, ...readable].join("|");
            </script>
            """,
            sandboxed: true,
            routes: [
                "other.example.test/shared.css": .init(
                    "p { height: 19px }",
                    headers: ["Access-Control-Allow-Origin": "*"]
                )
            ]
        )
        #expect(page.title == "19px|1|SecurityError")
        #expect(page.diagnostics == [.resourceLoadFailure])
        let origins = LinkedSheetProtocol.origins.withLock { $0 }
        #expect(origins["other.example.test/shared.css"] == "null")
        #expect(origins["origin.example.test/direct.css"] == nil)
    }

    @Test("Repeated imports share requests and keep the last position of each sheet")
    func repeatedImportsShareWork() async throws {
        let depth = 30
        var routes: [String: LinkedSheetProtocol.Route] = [:]
        for level in 0..<depth {
            let next = "@import 'level-\(level + 1).css';"
            routes["origin.example.test/level-\(level).css"] = .init(
                "\(next) \(next) p { width: \(level + 1)px; --level-\(level): 1 }"
            )
        }
        routes["origin.example.test/level-\(depth).css"] = .init("p { width: 90px; height: 19px }")
        let page = try await prepareLinks(
            "<link rel=stylesheet href='/level-0.css'><p>sample</p>",
            routes: routes,
            beforeDelivery: """
                const style = getComputedStyle(document.querySelector("p"));
                document.title = [style.width, style.height].join("|");
                """
        )
        #expect(page.title == "1px|19px")
        #expect(page.diagnostics.isEmpty)
        #expect(LinkedSheetProtocol.requests.withLock { $0.count } == depth + 1)

        // A sheet imported by multiple distinct parents is also downloaded once.
        let shared = try await prepareLinks(
            """
            <link rel=stylesheet href='/a.css'>
            <link rel=stylesheet href='/b.css'>
            <p>sample</p>
            """,
            routes: [
                "origin.example.test/a.css": .init("@import 'shared.css'; p { width: 12px }"),
                "origin.example.test/b.css": .init("@import 'shared.css'; p { color: green }"),
                "origin.example.test/shared.css": .init("p { height: 22px; color: red }"),
            ],
            beforeDelivery: """
                const style = getComputedStyle(document.querySelector("p"));
                document.title = [style.width, style.height, style.color].join("|");
                """
        )
        #expect(shared.title == "12px|22px|rgb(0, 128, 0)")
        #expect(shared.diagnostics.isEmpty)
        let sharedRequests = LinkedSheetProtocol.requests.withLock { $0 }
        #expect(sharedRequests.count { $0 == "origin.example.test/shared.css" } == 1)
    }

    @Test("Imports negotiate CSS, resolve against the final URL and survive failed siblings")
    func importsLoadThroughTheStyleSheetPolicy() async throws {
        let page = try await prepareLinks(
            """
            <link rel=stylesheet href="/entry.css"><p>sample</p>
            <script>
              const sheet = document.styleSheets[0], style = getComputedStyle(document.querySelector("p"));
              const read = () => [sheet.cssRules.length, style.color, style.width, style.height].join("|");
              document.title = read();
              sheet.insertRule("p { height: 17px }", 4);
              document.title += "/" + read();
            </script>
            """,
            routes: [
                "origin.example.test/entry.css": .init(status: 302, headers: ["Location": "/theme/main.css"]),
                "origin.example.test/theme/main.css": .init(
                    """
                    @import "part.css"; @import url(module.css); @import "missing.css";
                    p { color: red }
                    """
                ),
                "origin.example.test/theme/part.css": .init(
                    "@import '../shared/deep.css'; p { color: blue; width: 21px }",
                    negotiated: true
                ),
                "origin.example.test/theme/module.css": .init(
                    "p { height: 90px }",
                    headers: ["Content-Type": "text/javascript"]
                ),
                "origin.example.test/shared/deep.css": .init("p { width: 5px; height: 13px }"),
            ]
        )
        #expect(page.diagnostics == [.resourceLoadFailure])
        #expect(page.title == "4|rgb(255, 0, 0)|21px|13px/5|rgb(255, 0, 0)|21px|17px")
        let accepts = LinkedSheetProtocol.accepts.withLock { $0 }
        let referrers = LinkedSheetProtocol.referrers.withLock { $0 }
        for (path, referrer) in [
            ("theme/part.css", "theme/main.css"), ("theme/module.css", "theme/main.css"),
            ("shared/deep.css", "theme/part.css"),
        ] {
            #expect(accepts["origin.example.test/" + path] == "text/css,*/*;q=0.1")
            #expect(referrers["origin.example.test/" + path] == "https://origin.example.test/" + referrer)
        }
    }

    @Test("Inline imports use the document base, end at cycles and skip unsupported conditions")
    func inlineImportsTerminate() async throws {
        let page = try await prepareLinks(
            """
            <base href="/folder/">
            <style>
              @import "first.css" layer(low); @import "second.css" screen;
              @import "unused.css" supports(unknown-property: 1);
              p { color: green }
              @import "late.css";
            </style>
            <p>sample</p>
            <script>
              const style = getComputedStyle(document.querySelector("p"));
              const imports = performance.getEntriesByType("resource").map(entry => entry.initiatorType);
              document.title = [style.color, style.width, style.height, new Set(imports).size, imports[0]].join("|");
            </script>
            """,
            routes: [
                "origin.example.test/folder/first.css": .init(
                    "@import 'first.css#again'; @import 'second.css'; p { width: 11px; height: 12px }"
                ),
                "origin.example.test/folder/second.css": .init(
                    "@import 'redirect.css'; p { width: 31px; color: red }"
                ),
                "origin.example.test/folder/redirect.css": .init(
                    status: 302,
                    headers: ["Location": "second.css"]
                ),
            ]
        )
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "rgb(0, 128, 0)|31px|12px|1|css")
        #expect(
            LinkedSheetProtocol.requests.withLock { Set($0) } == [
                "origin.example.test/folder/first.css", "origin.example.test/folder/second.css",
                "origin.example.test/folder/redirect.css",
            ]
        )
    }

    private static let importRoutes: [String: LinkedSheetProtocol.Route] = [
        "origin.example.test/theme/main.css": .init(
            """
            @layer low, high;
            @import url(part.css) layer(high) supports( display:block ) SCREEN;
            @import "part.css" layer;
            @import "missing.css"; @import "main.css";
            @import "/part.css" supports(unknown-property: 1);
            @import "https://other.example.test/opaque.css" print;
            p { width: 7px }
            """
        ),
        "origin.example.test/theme/part.css": .init("@import '/deep.css'; p { height: 11px }"),
        "origin.example.test/deep.css": .init("p { height: 12px; color: red }"),
        "other.example.test/opaque.css": .init("p { height: 90px }"),
    ]

    @Test("Import rules expose their parts and the sheets they loaded")
    func importRules() async throws {
        let page = try await prepareLinks(
            """
            <link rel=stylesheet href="/theme/main.css">
            <script>
              const sheet = document.styleSheets[0];
              const rules = [...sheet.cssRules];
              const imports = rules.filter(rule => rule instanceof CSSImportRule);
              const attempt = action => { try { return action(); } catch (error) { return error.name; } };
              const [part, again, missing, circular, unsupported, opaque] = imports;
              const nested = part.styleSheet;
              const lines = [
                ...rules.map(rule => rule.type + " " + rule.cssText),
                JSON.stringify(imports.map(rule => [rule.href, rule.layerName, rule.supportsText])),
                part.media.mediaText + part.media.length,
                [missing, circular, unsupported].every(rule => rule.styleSheet === null),
                nested === part.styleSheet && nested !== again.styleSheet && nested instanceof CSSStyleSheet,
                nested.ownerRule === part && nested.parentStyleSheet === sheet && nested.ownerNode === null,
                part.parentStyleSheet === sheet && part.parentRule === null && sheet.ownerRule === null,
                nested.href + " " + nested.cssRules[0].styleSheet.cssRules[0].cssText,
                attempt(() => opaque.styleSheet.cssRules) + " " + attempt(() => opaque.styleSheet.insertRule("a {}")),
                opaque.styleSheet.href + " " + document.styleSheets.length,
              ];
              document.title = lines.join("~");
            </script>
            """,
            routes: Self.importRoutes
        )
        let expected = """
            0 @layer low, high;
            3 @import url("part.css") layer(high) supports(display:block) screen;
            3 @import url("part.css") layer;
            3 @import url("missing.css");
            3 @import url("main.css");
            3 @import url("/part.css") supports(unknown-property: 1);
            3 @import url("https://other.example.test/opaque.css") print;
            1 p { width: 7px; }
            [["part.css","high","display:block"],["part.css","",null],["missing.css",null,null],\
            ["main.css",null,null],["/part.css",null,"unknown-property: 1"],\
            ["https://other.example.test/opaque.css",null,null]]
            screen1
            true
            true
            true
            true
            https://origin.example.test/theme/part.css p { height: 12px; color: red; }
            SecurityError SecurityError
            https://other.example.test/opaque.css 1
            """
        #expect(page.title.split(separator: "~") == expected.split(separator: "\n"))
    }

    @Test("Changes to import rules and imported sheets reach the cascade")
    func importRuleChanges() async throws {
        let page = try await prepareLinks(
            """
            <style>@import "/deep.css"; @import "/theme/part.css" layer(a); b { width: 1px }</style>
            <p>sample</p>
            <script>
              const sheet = document.styleSheets[0];
              const style = getComputedStyle(document.querySelector("p"));
              const attempt = action => { try { return action(); } catch (error) { return error.name; } };
              const steps = [];
              const record = value => steps.push([value, style.height, style.color].join(" "));
              record("loaded");
              const [deep, part] = sheet.cssRules;
              deep.media.mediaText = "print";
              record("media");
              // The same sheet is also imported by the first rule, which keeps its own copy.
              const nested = part.styleSheet.cssRules[0].styleSheet;
              nested.cssRules[0].style.color = "blue";
              record("nested style");
              deep.media = "";
              record(deep.cssText);
              sheet.deleteRule(0);
              record(deep.parentStyleSheet + " " + deep.styleSheet.ownerRule);
              deep.styleSheet.insertRule("p { height: 99px }", 1);
              record("removed sheet");
              part.styleSheet.deleteRule(1);
              record("nested rule");
              record(attempt(() => sheet.insertRule("p {}", 0)));
              record(attempt(() => sheet.insertRule("@import 'x.css'", 2)));
              record(attempt(() => sheet.insertRule("@import 'x.css'; p {}", 0)));
              record(attempt(() => sheet.insertRule("@import 'x.css' layer(b)", 1)));
              record(attempt(() => sheet.insertRule("@layer c;", 1)) + attempt(() => sheet.insertRule("@layer c;", 0)));
              record([...sheet.cssRules].map(rule => rule.type) + " " + sheet.cssRules[2].styleSheet);
              sheet.insertRule("@media all { p { color: green } }", 4);
              record(attempt(() => sheet.cssRules[4].insertRule("@import 'x.css';", 0)));
              const constructed = new CSSStyleSheet();
              constructed.replaceSync("@import 'x.css'; p {}");
              record(constructed.cssRules.length + attempt(() => constructed.insertRule("@import 'x.css';", 0)));
              document.title = steps.join("~");
            </script>
            """,
            routes: Self.importRoutes
        )
        let (red, blue, green) = ("rgb(255, 0, 0)", "rgb(0, 0, 255)", "rgb(0, 128, 0)")
        let expected = [
            "loaded 12px \(red)",
            "media 11px \(red)",
            "nested style 11px \(blue)",
            "@import url(\"/deep.css\"); 12px \(red)",
            "null null 11px \(blue)",
            "removed sheet 11px \(blue)",
            "nested rule 12px \(blue)",
            "HierarchyRequestError 12px \(blue)",
            "HierarchyRequestError 12px \(blue)",
            "SyntaxError 12px \(blue)",
            "1 12px \(blue)",
            "HierarchyRequestError0 12px \(blue)",
            "0,3,3,1 null 12px \(blue)",
            "HierarchyRequestError 12px \(green)",
            "1SyntaxError 12px \(green)",
        ]
        #expect(page.title.split(separator: "~").map(String.init) == expected)
    }

    @Test("Content security policy checks imports where their owner was parsed")
    func policyBlocksImports() async throws {
        let page = try await prepareLinks(
            """
            <meta http-equiv="Content-Security-Policy" content="style-src https://other.example.test">
            <style>
              @import "/direct.css"; @import "https://other.example.test/nested.css";
              p { width: 7px }
            </style>
            <p>sample</p>
            """,
            routes: [
                "other.example.test/nested.css": .init(
                    "@import 'https://origin.example.test/direct.css'; p { height: 19px }"
                )
            ],
            beforeDelivery: """
                const style = getComputedStyle(document.querySelector("p"));
                document.title = [style.color, style.width, style.height].join("|");
                """
        )
        #expect(page.title == "rgb(0, 0, 0)|7px|19px")
        #expect(page.diagnostics == [.resourceLoadFailure])
        #expect(LinkedSheetProtocol.requests.withLock { $0 } == ["other.example.test/nested.css"])
    }

    @Test("The media of an owner applies to its imports")
    func ownerMediaIncludesImports() async throws {
        let page = try await prepareLinks(
            """
            <style>p { height: 10px }</style>
            <link rel=stylesheet href="/wide.css" media="(min-width: 400px)">
            <p id=target>sample</p>
            """,
            routes: [
                "origin.example.test/wide.css": .init(
                    "@import 'tall.css' (max-width: 600px); p { width: 9px }"
                ),
                "origin.example.test/tall.css": .init("p { height: 40px }"),
            ]
        )
        let target = try #require(page.document.descendants.first { $0["id"] == "target" })
        for (width, height) in [(300, 10), (500, 40), (700, 10)] as [(CGFloat, CGFloat)] {
            let layout = page.layout(viewport: CGSize(width: width, height: 100))
            #expect(layout.frames[ObjectIdentifier(target)]?.height == height)
        }
        #expect(page.diagnostics.isEmpty)
    }

    @Test("Identical shadow styles keep the imports loaded for each base URL")
    func equalSourcesKeepSeparateImports() async throws {
        let shadow =
            "<template shadowrootmode=open><style>@import 'tone.css';</style><p>sample</p></template>"
        let page = try await prepareLinks(
            """
            <div>\(shadow)</div><base href="/folder/"><div>\(shadow)</div>
            <script>
              document.title = [...document.querySelectorAll("div")]
                .map(host => getComputedStyle(host.shadowRoot.querySelector("p")).height).join("|");
            </script>
            """,
            routes: [
                "origin.example.test/tone.css": .init("p { height: 14px }"),
                "origin.example.test/folder/tone.css": .init("p { height: 28px }"),
            ]
        )
        #expect(page.title == "14px|28px")
    }

    @Test("A stalled import neither hides its parent nor outlives the request timeout")
    func stalledImportLeavesTheParentSheet() async throws {
        let page = try await prepareLinks(
            "<link rel=stylesheet href='/parent.css'><p>sample</p>",
            routes: [
                "origin.example.test/parent.css": .init("@import 'stalled.css'; p { height: 23px }"),
                "origin.example.test/stalled.css": .init(stalled: true),
            ],
            requestTimeout: 0.2,
            beforeDelivery: "document.title = getComputedStyle(document.querySelector('p')).height"
        )
        #expect(page.title == "23px")
        #expect(page.diagnostics == [.resourceLoadFailure])
    }

    private func prepareLinks(
        _ html: String,
        url: String = "https://origin.example.test/document",
        sandboxed: Bool = false,
        embedderPolicy: String? = nil,
        cookie: String? = nil,
        routes: [String: LinkedSheetProtocol.Route] = [:],
        requestTimeout: TimeInterval? = nil,
        beforeDelivery: String? = nil,
        session existingSession: BrowserSession? = nil
    ) async throws -> Page {
        LinkedSheetProtocol.reset()
        LinkedSheetProtocol.routes.withLock { $0 = routes }
        let session: BrowserSession
        if let existingSession {
            session = existingSession
        } else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [LinkedSheetProtocol.self]
            if let requestTimeout { configuration.timeoutIntervalForRequest = requestTimeout }
            session = BrowserSession(configuration: configuration)
        }
        let url = URL(string: url)!
        if let cookie { await session.setDocumentCookie(cookie, for: url) }
        let page = Page(
            html: html,
            url: url,
            scripting: true,
            navigationContext: .sameSite,
            inlineFrameContext: .init(ancestorURLs: [], sandboxedOrigin: sandboxed)
        )
        try await page.prepare(session: session, embedderPolicy: embedderPolicy)
        if let beforeDelivery {
            _ = try await page.evaluateConsole(beforeDelivery, in: page.console, session: session)
        }
        try await drainImports(on: page, session: session)
        #expect(!page.isLoadPending)
        return page
    }

    @Test("Loaded links classify redirect chains by origin")
    func linkedSheetsPreserveOriginBoundaries() async throws {
        LinkedSheetProtocol.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LinkedSheetProtocol.self]
        let page = Page(
            html: """
                <link id=direct rel=stylesheet href="/direct.css">
                <style id=inline>p { color: green }</style>
                <link id=same-redirect rel=stylesheet href="/same-redirect.css">
                <link id=cross-return rel=stylesheet href="/cross-return.css">
                <link id=opaque rel=stylesheet href="https://other.example.test/opaque.css">
                <link id=missing rel=stylesheet href="/missing.css">
                <p id=target>sample</p>
                <script>
                  const direct = document.getElementById('direct').sheet;
                  const inline = document.getElementById('inline').sheet;
                  const sameRedirect = document.getElementById('same-redirect').sheet;
                  const crossReturn = document.getElementById('cross-return').sheet;
                  const opaque = document.getElementById('opaque').sheet;
                  const missing = document.getElementById('missing').sheet;
                  const sheets = document.styleSheets;
                  const errors = [];
                  for (const sheet of [crossReturn, opaque]) {
                    try { sheet.cssRules; } catch (error) {
                      errors.push(error instanceof DOMException, error.name, error.code);
                    }
                  }
                  try { crossReturn.insertRule('p { width: 71px }'); } catch (error) {
                    errors.push(error instanceof DOMException, error.name, error.code);
                  }
                  direct.insertRule('p { height: 31px }');
                  document.title = [sheets.length, sheets[0] === direct, sheets[1] === inline,
                    sheets[2] === sameRedirect, sheets[3] === crossReturn, sheets[4] === opaque,
                    direct.ownerNode.id, direct.href, sameRedirect.href, crossReturn.href, opaque.href,
                    missing === null, direct.cssRules.length, sameRedirect.cssRules.length,
                    getComputedStyle(document.getElementById('target')).color,
                    getComputedStyle(document.getElementById('target')).height, errors.join(',')].join('|');
                </script>
                """,
            url: URL(string: "https://origin.example.test/document")!
        )

        try await page.prepare(session: BrowserSession(configuration: configuration))

        #expect(page.diagnostics == [.resourceLoadFailure])
        let requests = LinkedSheetProtocol.requests.withLock { $0 }
        #expect(requests.count == 8)
        #expect(
            Set(requests) == [
                "origin.example.test/direct.css", "origin.example.test/same-redirect.css",
                "origin.example.test/same-final.css", "origin.example.test/cross-return.css",
                "other.example.test/redirect-hop.css", "origin.example.test/returned.css",
                "other.example.test/opaque.css", "origin.example.test/missing.css",
            ]
        )
        #expect(
            page.title
                == "5|true|true|true|true|true|direct|https://origin.example.test/direct.css|"
                + "https://origin.example.test/same-final.css|https://origin.example.test/returned.css|"
                + "https://other.example.test/opaque.css|true|2|1|"
                + "rgb(0, 0, 255)|31px|true,SecurityError,18,true,SecurityError,18,true,SecurityError,18"
        )
        let target = try #require(page.document.descendants.first { $0["id"] == "target" })
        #expect(
            page.layout(viewport: CGSize(width: 240, height: 120)).frames[ObjectIdentifier(target)]?.height
                == 31
        )
    }

    @Test("Script-inserted links load imports before load and report nested failures")
    func scriptInsertedLinkLoadsImportsBeforeLoad() async throws {
        let page = try await prepareLinks(
            """
            <p>sample</p>
            <script>
              const link = document.createElement("link");
              link.rel = "stylesheet";
              link.href = "/entry.css";
              link.onerror = () => { document.title = "error"; };
              link.onload = () => {
                const style = getComputedStyle(document.querySelector("p"));
                const nested = link.sheet.cssRules[0].styleSheet;
                const initiators = performance.getEntriesByType("resource").map(entry => entry.initiatorType);
                document.title = [
                  style.color, style.width, style.height,
                  nested !== null && nested.cssRules.length === 2 && nested.cssRules[0].styleSheet === null,
                  initiators.includes("link"), initiators.includes("css"),
                ].join("|");
              };
              document.head.appendChild(link);
            </script>
            """,
            routes: [
                "origin.example.test/entry.css": .init(
                    """
                    @import "part.css"; @import "missing.css"; @import "module.css";
                    p { color: red }
                    """
                ),
                "origin.example.test/part.css": .init(
                    "@import 'part.css'; p { width: 21px; height: 13px }",
                    negotiated: true
                ),
                "origin.example.test/module.css": .init(
                    "p { height: 90px }",
                    headers: ["Content-Type": "text/javascript"]
                ),
            ]
        )
        #expect(page.title == "rgb(255, 0, 0)|21px|13px|true|true|true")
        #expect(page.diagnostics == [.resourceLoadFailure])
        #expect(
            LinkedSheetProtocol.accepts.withLock { $0["origin.example.test/part.css"] }
                == "text/css,*/*;q=0.1"
        )
        #expect(
            LinkedSheetProtocol.referrers.withLock { $0["origin.example.test/part.css"] }
                == "https://origin.example.test/entry.css"
        )
    }

    @Test(
        "Dynamic and written style elements load, replace and cancel imports while constructed sheets ignore them"
    )
    func dynamicStyleElementsManageImports() async throws {
        let written = try await prepareLinks(
            """
            <p>sample</p>
            <script>
              document.write("<style>@import '/written.css'; p { width: 8px }</style>");
              window.addEventListener("load", () => {
                const style = getComputedStyle(document.querySelector("p"));
                document.title = [style.color, style.width].join("|");
              });
            </script>
            """,
            routes: [
                "origin.example.test/written.css": .init("p { color: green }")
            ]
        )
        #expect(written.diagnostics.isEmpty)
        #expect(written.title == "rgb(0, 128, 0)|8px")

        let replaced = try await prepareLinks(
            """
            <p>sample</p>
            <script>
              const s = document.createElement("style");
              s.textContent = "@import '/slow.css'; p { width: 3px }";
              document.head.appendChild(s);
              const removed = document.createElement("style");
              removed.textContent = "@import '/removed.css';";
              document.head.appendChild(removed);
              setTimeout(() => {
                removed.remove();
                s.textContent = "@import '/fast.css'; p { width: 15px }";
              }, 20);
              (async () => {
                const constructed = new CSSStyleSheet();
                constructed.replaceSync("@import '/ignored.css'; p { height: 7px }");
                await constructed.replace("@import '/ignored.css'; p { height: 9px }");
                document.adoptedStyleSheets = [constructed];
              })();
              window.addEventListener("load", () => {
                const cs = getComputedStyle(document.querySelector("p"));
                document.title = [cs.color, cs.width, cs.height].join("|");
              });
            </script>
            """,
            routes: [
                "origin.example.test/slow.css": .init(stalled: true),
                "origin.example.test/removed.css": .init(stalled: true),
                "origin.example.test/fast.css": .init("p { color: blue }"),
            ]
        )
        #expect(replaced.title == "rgb(0, 0, 255)|15px|9px")
        #expect(replaced.diagnostics.isEmpty)
        let requests = LinkedSheetProtocol.requests.withLock { $0 }
        #expect(requests.contains("origin.example.test/fast.css"))
        #expect(!requests.contains("origin.example.test/ignored.css"))

        // Dynamic style element imports enforce CSP from the document policy.
        let blocked = try await prepareLinks(
            """
            <meta http-equiv="Content-Security-Policy" content="style-src https://other.example.test">
            <p>sample</p>
            <script>
              const s = document.createElement("style");
              s.textContent = "@import '/direct.css'; @import 'https://other.example.test/nested.css';";
              document.head.appendChild(s);
              window.addEventListener("load", () => {
                document.title = getComputedStyle(document.querySelector("p")).height;
              });
            </script>
            """,
            routes: [
                "other.example.test/nested.css": .init(
                    "@import 'https://origin.example.test/direct.css'; p { height: 19px }"
                )
            ]
        )
        #expect(blocked.title == "19px")
        #expect(blocked.diagnostics == [.resourceLoadFailure])
        #expect(LinkedSheetProtocol.requests.withLock { $0 } == ["other.example.test/nested.css"])
    }

    @Test func optInAppliesOnlyToLaterLinksAndRespectsDocumentOrigin() async throws {
        let log = NetworkLog()
        log.isRecording = true
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LinkedSheetProtocol.self]
        let session = BrowserSession(configuration: configuration)
        let page = Page(
            html: """
                <head>
                <link rel=stylesheet href="/direct.css">
                <meta http-equiv=accept-ch content="Sec-CH-UA-Arch">
                <link rel=stylesheet href="/same-redirect.css">
                <base href="https://other.example.test/">
                <link rel=stylesheet href="opaque.css">
                </head>
                """,
            url: URL(string: "https://origin.example.test/document")!
        )
        defer { page.close() }
        try await page.prepare(session: session, networkLog: log)
        let requests = log.snapshot.filter { $0.kind == .styleSheet }
        #expect(requests.count == 4)
        for request in requests {
            let optedIn =
                request.address.hasSuffix("/same-redirect.css")
                || request.address.hasSuffix("/same-final.css")
            #expect((request.requestHeaders["sec-ch-ua-arch"] != nil) == optedIn)
            #expect(request.requestHeaders["sec-ch-ua"] != nil)
        }
    }
}

private final class LinkedSheetProtocol: URLProtocol, @unchecked Sendable {
    static let requests = Mutex<[String]>([])
    static let accepts = Mutex<[String: String]>([:])
    static let referrers = Mutex<[String: String]>([:])
    static let cookies = Mutex<[String: String]>([:])
    static let origins = Mutex<[String: String]>([:])
    /// Responses for one test, consulted before the shared ones.
    static let routes = Mutex<[String: Route]>([:])

    struct Route {
        let status: Int
        let headers: [String: String]
        let body: String
        /// Serves a script unless the request prefers CSS.
        let negotiated: Bool
        let stalled: Bool

        init(
            _ body: String = "",
            status: Int = 200,
            headers: [String: String] = [:],
            negotiated: Bool = false,
            stalled: Bool = false
        ) {
            self.status = status
            self.headers = headers
            self.body = body
            self.negotiated = negotiated
            self.stalled = stalled
        }
    }

    static func reset() {
        routes.withLock { $0.removeAll() }
        referrers.withLock { $0.removeAll() }
        cookies.withLock { $0.removeAll() }
        origins.withLock { $0.removeAll() }
        requests.withLock { $0.removeAll() }
        accepts.withLock { $0.removeAll() }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url else { return }
        let path = (url.host ?? "") + url.path
        Self.requests.withLock { $0.append(path) }
        if let accept = request.value(forHTTPHeaderField: "Accept") {
            Self.accepts.withLock { $0[path] = accept }
        }
        if let referrer = request.value(forHTTPHeaderField: "Referer") {
            Self.referrers.withLock { $0[path] = referrer }
        }
        if let cookie = request.value(forHTTPHeaderField: "Cookie") {
            Self.cookies.withLock { $0[path] = cookie }
        }
        if let origin = request.value(forHTTPHeaderField: "Origin") {
            Self.origins.withLock { $0[path] = origin }
        }
        let route = Self.routes.withLock { $0[path] }
        if route?.stalled == true { return }
        let response: HTTPURLResponse
        let data: Data
        switch (url.host, url.path) {
        case _ where route != nil:
            let prefersCSS = request.value(forHTTPHeaderField: "Accept")?.hasPrefix("text/css") == true
            let script = route!.negotiated && !prefersCSS ? ["Content-Type": "text/javascript"] : [:]
            response = httpResponse(
                url,
                status: route!.status,
                headers: route!.headers.merging(script) { $1 }
            )
            data = Data(route!.body.utf8)
        case ("origin.example.test", "/warning.css"):
            response = httpResponse(url, status: 200)
            data = Data("p { linked-unknown: 1 }".utf8)
        case ("origin.example.test", "/direct.css"):
            response = httpResponse(url, status: 200)
            data = Data("p { color: red }".utf8)
        case ("origin.example.test", "/same-redirect.css"):
            response = httpResponse(
                url,
                status: 302,
                headers: ["Location": "/same-final.css", "Content-Type": "text/plain"]
            )
            data = Data()
        case ("origin.example.test", "/same-final.css"):
            response = httpResponse(url, status: 200)
            data = Data("p { color: purple }".utf8)
        case ("origin.example.test", "/cross-return.css"):
            response = httpResponse(
                url,
                status: 302,
                headers: ["Location": "https://other.example.test/redirect-hop.css"]
            )
            data = Data()
        case ("other.example.test", "/redirect-hop.css"):
            response = httpResponse(
                url,
                status: 302,
                headers: ["Location": "https://origin.example.test/returned.css"]
            )
            data = Data()
        case ("origin.example.test", "/returned.css"):
            response = httpResponse(url, status: 200)
            data = Data("p { color: orange }".utf8)
        case ("other.example.test", "/opaque.css"):
            response = httpResponse(
                url,
                status: 200,
                headers: ["Access-Control-Allow-Origin": "https://origin.example.test"]
            )
            data = Data("p { color: blue }".utf8)
        default:
            response = httpResponse(url, status: 404)
            data = Data()
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    private func httpResponse(_ url: URL, status: Int, headers: [String: String] = [:]) -> HTTPURLResponse {
        HTTPURLResponse(
            url: url,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: headers.merging(["Content-Type": "text/css"]) { current, _ in current }
        )!
    }
}
