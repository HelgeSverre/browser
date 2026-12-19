import Foundation
import JavaScript
import Networking
import Testing

@testable import Web

@Suite struct URLPatternTests {
    @Test func windowAndWorkerExposureAndBrandChecks() async throws {
        let session = BrowserSession()
        let page = Page(
            html: """
                <script>
                  const p = new URLPattern("https://example.test/items/:id");
                  const checks = [
                    typeof URLPattern === "function",
                    URLPattern.length === 0,
                    URLPattern.prototype.test.length === 0,
                    URLPattern.prototype.exec.length === 0,
                    Object.prototype.toString.call(p) === "[object URLPattern]",
                    p[Symbol.toStringTag] === "URLPattern",
                    p instanceof URLPattern
                  ];
                  let errors = 0;
                  const illegal = [
                    () => URLPattern("https://example.test/"),
                    () => URLPattern.prototype.test.call({}, "https://example.test/"),
                    () => URLPattern.prototype.exec.call(Object.create(URLPattern.prototype), "https://example.test/"),
                    () => Object.getOwnPropertyDescriptor(URLPattern.prototype, "pathname").get.call({}),
                    () => Object.getOwnPropertyDescriptor(URLPattern.prototype, "hasRegExpGroups").get.call({})
                  ];
                  for (const fn of illegal) {
                    try { fn(); } catch (e) { if (e instanceof TypeError) errors++; }
                  }
                  document.title = checks.every(Boolean) + "|" + errors;
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        try await page.prepare(session: session)
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "true|5")

        let workerResult = await DedicatedWorkerRuntime().run(
            """
            const p = new URLPattern({ pathname: "/books/:id" });
            [
              typeof URLPattern === "function",
              Object.prototype.toString.call(p) === "[object URLPattern]",
              p.test("https://example.test/books/42"),
              p.exec("https://example.test/books/42").pathname.groups.id
            ].join("|")
            """
        )
        #expect(workerResult == .value("true|true|true|42"))
    }

    @Test func constructorFormsBaseURLInheritanceAndPortNormalization() throws {
        let context = JSContext()
        defer { context.invalidate() }
        URLBindings.install(in: context)

        let output = try context.evaluate(
            """
            const empty = new URLPattern();
            const fromNull = new URLPattern(null);
            const fromStr = new URLPattern("https://EXAMPLE.test:443/books/:id");
            const nonDefaultPort = new URLPattern("https://example.test:8443/books");
            const wrongDefaultPort = new URLPattern("https://example.test:80/books");
            const rel = new URLPattern("/items/:id", "https://example.test:8080/old/path?a=1#h");
            const relPath = new URLPattern("details/:id", "https://example.test/section/index.html");
            const fromDict = new URLPattern({ pathname: "item/:id", baseURL: "https://example.test/api/v1/list" });
            const searchOnly = new URLPattern("?page=:p", "https://example.test/docs/guide");
            const hashOnly = new URLPattern("#:sec", "https://example.test/docs/guide?v=2");
            const emptyStr = new URLPattern("", "https://example.test/a/b?q=1#top");
            const ipv6 = new URLPattern("https://[::1]:8080/status");
            const fileURL = new URLPattern("file:///dir/file.txt");
            const opaque = new URLPattern("data\\\\:text/plain,:content");
            const creds = new URLPattern("https://user\\\\:pass@example.test/private");
            const userOnly = new URLPattern("https://user@example.test/private");

            JSON.stringify({
              empty: [empty.protocol, empty.username, empty.password, empty.hostname, empty.port, empty.pathname, empty.search, empty.hash],
              fromNull: [fromNull.protocol, fromNull.pathname],
              fromStr: [fromStr.protocol, fromStr.username, fromStr.password, fromStr.hostname, fromStr.port, fromStr.pathname, fromStr.search, fromStr.hash],
              ports: [nonDefaultPort.port, wrongDefaultPort.port],
              rel: [rel.protocol, rel.username, rel.password, rel.hostname, rel.port, rel.pathname, rel.search, rel.hash],
              relPath: relPath.pathname,
              fromDict: [fromDict.protocol, fromDict.hostname, fromDict.port, fromDict.pathname],
              searchOnly: [searchOnly.pathname, searchOnly.search, searchOnly.hash],
              hashOnly: [hashOnly.pathname, hashOnly.search, hashOnly.hash],
              emptyStr: [emptyStr.protocol, emptyStr.hostname, emptyStr.pathname, emptyStr.search, emptyStr.hash],
              ipv6: [ipv6.protocol, ipv6.hostname, ipv6.port, ipv6.pathname],
              fileURL: [fileURL.protocol, fileURL.hostname, fileURL.port, fileURL.pathname],
              opaque: [opaque.protocol, opaque.pathname],
              creds: [creds.username, creds.password, creds.hostname, creds.pathname],
              userOnly: [userOnly.username, userOnly.password, userOnly.hostname],
              dotResolved: new URLPattern({ pathname: "/a/./b/../c" }).pathname
            })
            """
        )

        guard let data = output.description.data(using: .utf8),
            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            Issue.record("Expected JSON output, got: \(output.description)")
            return
        }

        #expect(json["empty"] as? [String] == ["*", "*", "*", "*", "*", "*", "*", "*"])
        #expect(json["fromNull"] as? [String] == ["*", "*"])
        #expect(
            json["fromStr"] as? [String] == [
                "https", "*", "*", "example.test", "", "/books/:id", "*", "*",
            ]
        )
        #expect(json["ports"] as? [String] == ["8443", "80"])
        #expect(
            json["rel"] as? [String] == [
                "https", "*", "*", "example.test", "8080", "/items/:id", "*", "*",
            ]
        )
        #expect(json["relPath"] as? String == "/section/details/:id")
        #expect(json["fromDict"] as? [String] == ["https", "example.test", "", "/api/v1/item/:id"])
        #expect(json["searchOnly"] as? [String] == ["/docs/guide", "page=:p", "*"])
        #expect(json["hashOnly"] as? [String] == ["/docs/guide", "v=2", ":sec"])
        #expect(json["emptyStr"] as? [String] == ["https", "example.test", "/a/b", "q=1", "top"])
        #expect(json["ipv6"] as? [String] == ["https", "[::1]", "8080", "/status"])
        #expect(json["fileURL"] as? [String] == ["file", "", "", "/dir/file.txt"])
        #expect(json["opaque"] as? [String] == ["data", "text/plain,:content"])
        #expect(json["creds"] as? [String] == ["user", "pass", "example.test", "/private"])
        #expect(json["userOnly"] as? [String] == ["user", "", "example.test"])
        #expect(json["dotResolved"] as? String == "/a/c")
    }

    @Test func patternSyntaxGroupsModifiersWildcardsAndEscaping() throws {
        let context = JSContext()
        defer { context.invalidate() }
        URLBindings.install(in: context)

        let result = try context.evaluate(
            """
            const named = new URLPattern({ pathname: "/books/:category/:id" });
            const namedMatch = named.exec("https://example.test/books/fiction/99");

            const wild = new URLPattern({ pathname: "/files/*" });
            const wildMatch = wild.exec("https://example.test/files/a/b/c.txt");

            const hostWild = new URLPattern({ hostname: ":sub.example.test" });
            const hostMatch = hostWild.exec("https://api.example.test/x");

            const anonRegex = new URLPattern({ pathname: "/posts/(\\\\d+)" });
            const anonMatch = anonRegex.exec("https://example.test/posts/123");
            const anonFail = anonRegex.exec("https://example.test/posts/abc");

            const namedRegex = new URLPattern({ pathname: "/posts/:id(\\\\d+)" });
            const namedRegexMatch = namedRegex.exec("https://example.test/posts/456");

            const optSeg = new URLPattern({ pathname: "/books/:id?" });
            const optWith = optSeg.exec("https://example.test/books/7");
            const optWithout = optSeg.exec("https://example.test/books");

            const oneOrMore = new URLPattern({ pathname: "/path/:seg+" });
            const oneMatch = oneOrMore.exec("https://example.test/path/a/b/c");
            const oneFail = oneOrMore.exec("https://example.test/path");

            const zeroOrMore = new URLPattern({ pathname: "/opt/:seg*" });
            const zeroWith = zeroOrMore.exec("https://example.test/opt/x/y");
            const zeroWithout = zeroOrMore.exec("https://example.test/opt");

            const grouped = new URLPattern({ pathname: "{/books}?/:id" });
            const groupWith = grouped.exec("https://example.test/books/12");
            const groupWithout = grouped.exec("https://example.test/12");

            const escaped = new URLPattern({ pathname: "/literal\\\\:id\\\\?q" });
            const escPath = escaped.pathname === "/literal\\\\:id%3Fq";
            const escOk = escaped.test("https://example.test/literal:id%3Fq");
            const escNo = escaped.test("https://example.test/literal:id") === false && escaped.test("https://example.test/literal123%3Fq") === false;
            const wildSer = new URLPattern({ pathname: "/:id/*" }).pathname === "/:id/*" && new URLPattern({ pathname: "/:id(.*)" }).pathname === "/:id(.*)";

            const equivFull = new URLPattern({ pathname: "/a/(.*)" });
            const equivSeg = new URLPattern({ pathname: "/a/([^\\\\/]+?)" });

            [
              namedMatch.pathname.groups.category === "fiction" && namedMatch.pathname.groups.id === "99",
              wildMatch.pathname.groups["0"] === "a/b/c.txt",
              hostMatch.hostname.groups.sub === "api",
              hostWild.test("https://a.b.example.test/x") === false,
              anonMatch.pathname.groups["0"] === "123",
              anonFail === null,
              namedRegexMatch.pathname.groups.id === "456",
              optWith.pathname.groups.id === "7",
              optWithout !== null && optWithout.pathname.groups.id === undefined && ("id" in optWithout.pathname.groups),
              oneMatch.pathname.groups.seg === "a/b/c",
              oneFail === null,
              zeroWith.pathname.groups.seg === "x/y",
              zeroWithout !== null && zeroWithout.pathname.groups.seg === undefined,
              groupWith.pathname.groups.id === "12",
              groupWithout.pathname.groups.id === "12",
              escPath && escOk === true && escNo === true && wildSer,
              named.hasRegExpGroups === false,
              wild.hasRegExpGroups === false,
              anonRegex.hasRegExpGroups === true,
              namedRegex.hasRegExpGroups === true,
              equivFull.hasRegExpGroups === false,
              equivSeg.hasRegExpGroups === false
            ].every(Boolean)
            """
        )
        #expect(result.description == "true")
    }

    @Test func ignoreCaseAndExecResultShape() throws {
        let context = JSContext()
        defer { context.invalidate() }
        URLBindings.install(in: context)

        let result = try context.evaluate(
            """
            const sensitive = new URLPattern({ pathname: "/Users/:name" });
            const insensitive = new URLPattern({ pathname: "/Users/:name" }, { ignoreCase: true });
            const strInsensitive = new URLPattern("https://example.test/Docs/:page", { ignoreCase: true });
            const nullOpts = new URLPattern("https://example.test/Docs/:page", null);

            const matchStr = strInsensitive.exec("https://example.test/DOCS/Intro");
            const matchRel = new URLPattern("/items/:id", "https://example.test").exec("/items/55", "https://example.test");
            const matchDict = insensitive.exec({ pathname: "/USERS/Ada", hostname: "example.test" });

            const keys = ["inputs", "protocol", "username", "password", "hostname", "port", "pathname", "search", "hash"];
            const hasAllKeys = keys.every(k => k in matchStr);

            [
              sensitive.test("https://example.test/users/ada") === false,
              insensitive.test("https://example.test/users/ada") === true,
              insensitive.exec("https://example.test/users/ada").pathname.groups.name === "ada",
              strInsensitive.test("https://example.test/docs/intro") === true,
              nullOpts.test("https://example.test/docs/intro") === false,
              hasAllKeys,
              matchStr.inputs.length === 1 && matchStr.inputs[0] === "https://example.test/DOCS/Intro",
              matchStr.pathname.input === "/DOCS/Intro",
              matchStr.pathname.groups.page === "Intro",
              matchRel.inputs.length === 2 && matchRel.inputs[0] === "/items/55" && matchRel.inputs[1] === "https://example.test",
              matchRel.pathname.groups.id === "55",
              matchDict.inputs.length === 1 && matchDict.inputs[0].pathname === "/USERS/Ada" && matchDict.inputs[0].hostname === "example.test",
              matchDict.pathname.groups.name === "Ada",
              matchDict.search.input === "",
              insensitive.test("not a valid url") === false,
              insensitive.exec("/rel", "not a valid base") === null,
              insensitive.test({ pathname: "/users/ada", baseURL: "not a valid base" }) === false
            ].every(Boolean)
            """
        )
        #expect(result.description == "true")
    }

    @Test func invalidInputsAndDictionaryOverloadErrors() throws {
        let context = JSContext()
        defer { context.invalidate() }
        URLBindings.install(in: context)

        let result = try context.evaluate(
            """
            const cases = [
              () => new URLPattern({ pathname: "/a" }, "https://example.test"),
              () => new URLPattern({ pathname: "/a" }, "https://example.test", { ignoreCase: true }),
              () => new URLPattern("/a", undefined, { ignoreCase: true }),
              () => new URLPattern("/relative"),
              () => new URLPattern("/relative", "not-a-url"),
              () => new URLPattern({ pathname: "/:id/:id" }),
              () => new URLPattern({ pathname: "/([unclosed)/" }),
              () => new URLPattern({ pathname: "/(a(b))" }),
              () => new URLPattern({ pathname: "/(?:noncap)" }),
              () => new URLPattern({ pathname: "/()" }),
              () => new URLPattern({ pathname: "/(é)" }),
              () => new URLPattern({ pathname: "/trailing\\\\" }),
              () => new URLPattern({ pathname: "/:123" }),
              () => new URLPattern({ pathname: "/{unclosed" }),
              () => new URLPattern({ pathname: "/a" }, { ignoreCase: false }).test({ pathname: "/a" }, "https://example.test"),
              () => new URLPattern({ pathname: "/a" }).exec({ pathname: "/a" }, "https://example.test"),
              () => new URLPattern({ protocol: "123bad" })
            ];
            let typeErrors = 0;
            for (const fn of cases) {
              try {
                fn();
              } catch (e) {
                if (e instanceof TypeError) typeErrors++;
              }
            }
            typeErrors + "/" + cases.length
            """
        )
        #expect(result.description == "17/17")
    }

    @Test func dictionaryOrderIntrinsicSafetyAndCycleCollection() throws {
        let context = JSContext()
        defer { context.invalidate() }
        URLBindings.install(in: context)

        weak var tracked: AnyObject?
        context.setHostFunction("track") { args in
            if case .object(let object) = args.first { tracked = object }
            return .undefined
        }

        let result = try context.evaluate(
            """
            const order = [];
            const dict = {
              get username() { order.push("username"); return "u"; },
              get search() { order.push("search"); return "s"; },
              get protocol() { order.push("protocol"); return "https"; },
              get port() { order.push("port"); return ""; },
              get pathname() { order.push("pathname"); return "/p"; },
              get password() { order.push("password"); return "pw"; },
              get hostname() { order.push("hostname"); return "example.test"; },
              get hash() { order.push("hash"); return "h"; },
              get baseURL() { order.push("baseURL"); return undefined; }
            };
            new URLPattern(dict);

            const savedExec = URLPattern.prototype.exec;
            const savedTest = URLPattern.prototype.test;
            const savedCtor = URLPattern;
            globalThis.RegExp = function() { throw new Error("tampered"); };
            RegExp.prototype.exec = function() { throw new Error("tampered"); };
            const afterTamper = new savedCtor("https://example.test/t/:id");
            const tamperedOk = savedTest.call(afterTamper, "https://example.test/t/7")
              && savedExec.call(afterTamper, "https://example.test/t/7").pathname.groups.id === "7";

            (() => {
              const p = new savedCtor("https://example.test/gc/:id");
              p.self = p;
              track(p);
            })();
            globalThis.URLPattern = null;

            order.join(",") + "|" + tamperedOk
            """
        )
        context.collectCycles()
        #expect(tracked == nil)
        #expect(
            result.description
                == "baseURL,hash,hostname,password,pathname,port,protocol,search,username|true"
        )
    }
}
