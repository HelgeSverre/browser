import Testing

@testable import JavaScript

@Suite("ECMAScript source validation and embedding semantics")
struct LanguageSemanticsTests {
    @Test("Tagged templates normalize raw line endings and cook escapes independently per segment")
    func templateLineEndings() throws {
        let source = """
            const parts = (s => s)`a\\\r\nb${0}x\\u{110000}\ry`;
            parts[0] === 'ab' && parts.raw[0] === 'a\\\\\\nb' &&
                parts[1] === undefined && parts.raw[1] === 'x\\\\u{110000}\\ny'
            """
        #expect(try JSContext().evaluate(source).isTruthy)
    }

    @Test("regular expression search preserves sticky positions, Unicode and overridden flags")
    func searchAndFlagOverrides() throws {
        let source = """
            const re = /k./iu, sticky = /b/y;
            const match = re.exec("😀K!");
            const first = sticky.exec("ab");
            sticky.lastIndex = 1;
            const second = sticky.exec("ab");
            const patterns = [0, 1].map(() => /a/g);
            patterns[0].exec("a");
            patterns[0].note = 1;
            const keys = Object.getOwnPropertyNames(patterns[0]).join("/");
            patterns[1].compile("(?<tail>z+)$", "id");
            const renamed = patterns[1].exec("xxZz");
            const original = patterns[0].exec("ba");
            const offsets = renamed.indices.groups.tail.join("-");
            const before = re.flags;
            Object.defineProperty(RegExp.prototype, "global", { get() { return this === re; } });
            const after = re.flags;
            Object.defineProperty(re, "unicode", { value: false });
            [match.index, match[0], first === null, second.index, before, after, re.flags,
             original.index, patterns[1].lastIndex, keys, renamed.groups.tail, offsets].join();
            """
        #expect(
            try JSContext().evaluate(source).description == "2,K!,true,1,iu,giu,gi,1,0,lastIndex/note,Zz,2-4"
        )
    }

    @Test func literalMatchObservesPrototypeChanges() throws {
        let source = """
            function find() { return "tall".match(/(a)l/d); }
            const first = find();
            first[0] = "changed";
            const second = find();
            const result = [second[0], second.indices[1].join("-")];
            let receiver;
            const original = RegExp.prototype.exec;
            RegExp.prototype.exec = function(text) {
                result.push(this === receiver, text);
                receiver = this;
                return null;
            };
            find();
            find();
            RegExp.prototype.exec = original;
            Object.defineProperty(RegExp.prototype, "global", { get() { result.push("flag"); return false; } });
            result.push(find().length);
            RegExp.prototype[Symbol.match] = function(text) { return text + this.source; };
            result.push(find());
            String.prototype.match = function() { return "replaced"; };
            result.push(find());
            result.join();
            """
        #expect(
            try JSContext().evaluate(source).description
                == "al,1-2,false,tall,false,tall,flag,2,tall(a)l,replaced"
        )
    }

    @Test(
        "regular expression matching backtracks, resets captures and ends loops that consume nothing",
        arguments: [
            (#"/(z)((a+)?(b+)?(c))*/.exec("zaacbbbcac")"#, #"["zaacbbbcac","z","ac","a",null,"c"]"#),
            (#"/^(?:a|ab)(?:c|bcd)(d*)$/.exec("abcd")"#, #"["abcd",""]"#),
            (
                #"[/a*ab/.exec("aaab")[0], /[ab]*?c$/.test("abab"), /^(?:a|[b-d]|é)+?c$/i.exec("ABÉdC")[0]]"#,
                #"["aaab",false,"ABÉdC"]"#
            ),
            (#"/(?=(a+))a*b\1/.exec("baaabac")"#, #"["aba","a"]"#),
            (#"/(?<=(\d+)(\d+))$/.exec("1053")"#, #"["","1","053"]"#),
            (#"/(?:a?){3}(?:){99999999999}b?/.exec("aab")"#, #"["aab"]"#),
            (#"/(?:(a)|b)*/.exec("ab")"#, #"["ab",null]"#),
            (
                #"[/[^\P{L}\p{Lu}]/iv.test("k"), /[\p{L}--\q{a|b}]+/v.exec("abcd")[0], /\u{212a}/iu.test("k")]"#,
                #"[false,"cd",true]"#
            ),
        ]
    )
    func regularExpressionMatching(source: String, expected: String) throws {
        #expect(try JSContext().evaluate("JSON.stringify(\(source))").description == expected)
    }

    @Test("a Unicode search starts at the character that lastIndex lies in")
    func searchInsideOfCharacter() throws {
        let source = """
            const [unicode, units] = ["gu", "g"].map(flags => new RegExp(".", flags));
            unicode.lastIndex = units.lastIndex = 2;
            [unicode, units].map(re => [re.exec("a😀").index, re.lastIndex].join("-")).join();
            """
        #expect(try JSContext().evaluate(source).description == "1-3,2-3")
    }

    @Test("a replacer may search and change its pattern")
    func replacerUsesPattern() throws {
        let source = """
            const re = /[é-ü]/g;
            const replaced = "aéböcü".replace(re, (match, index, text) => {
                const inner = "xéyöz".replace(/[éö]/g, c => c.toUpperCase());
                re.compile("nothing", "g");
                re.lastIndex = 7;
                return inner[1] + index + text.length;
            });
            const joined = ["\\ud83d", "\\ude00"].join("");
            [replaced, re.lastIndex, joined === "😀"].join();
            """
        #expect(try JSContext().evaluate(source).description == "aÉ16bÉ36cÉ56,7,true")
    }

    @Test("built-in pattern methods observe species and replaced iterator steps")
    func patternMethodOverrides() throws {
        let source = """
            const log = [];
            const run = () => ["a1b".split(/\\d/).join("-"), [..."a1".matchAll(/./g)].join("-")];
            log.push(...run());
            const iterator = Object.getPrototypeOf("".matchAll(/a/g));
            const next = iterator.next;
            iterator.next = function() { log.push("next"); return next.call(this); };
            run();
            iterator.next = next;
            Object.defineProperty(RegExp, Symbol.species, { get() { log.push("species"); return undefined; } });
            log.push(...run());
            log.join();
            """
        #expect(
            try JSContext().evaluate(source).description
                == "a-b,a-1,next,next,next,species,species,a-b,a-1"
        )
        let largeLastIndex = """
            const r = /a/g; r.lastIndex = 5000000000;
            const it = r[Symbol.matchAll]("a");
            let seen = -1;
            const saved = RegExp.prototype.exec;
            RegExp.prototype.exec = function () { seen = this.lastIndex; return null; };
            try { it.next(); } finally { RegExp.prototype.exec = saved; }
            seen === 5000000000;
            """
        #expect(try JSContext().evaluate(largeLastIndex).description == "true")
    }

    @Test("results keep their elements while others are dropped")
    func resultsAreIndependent() throws {
        let source = """
            function find(text) { return /(.)(.)?/.exec(text); }
            const kept = [];
            for (const text of ["ab", "cd", "e", "fg"]) { find("xy"); kept.push(find(text)); find(text).push(1, 2, 3); }
            kept[0][1] = kept[3];
            kept.pop();
            JSON.stringify(kept);
            """
        #expect(
            try JSContext().evaluate(source).description
                == #"[["ab",["fg","f","g"],"b"],["cd","c","d"],["e","e",null]]"#
        )
    }

    @Test(
        "constructors returning objects still observe this, new.target and prototype access",
        arguments: [false, true]
    )
    func constructorReplacementObjects(trackingSource: Bool) throws {
        let source = """
            let events = "";
            function Box(n) { return { read() { return n; } }; }
            function Receiver() { return { read: () => this, target: new.target }; }
            const other = new Proxy(function() {}, {
              get(obj, key) { events += key; return obj[key]; }
            });
            const a = new Box(3), b = Reflect.construct(Box, [7], other);
            const c = new Receiver();
            const make = x => new (function(y, z) { return [() => x + y + z]; })(++x, ++x);
            const left = make(1), right = make(4);
            const named = new (function Named() { return { self: Named }; })();
            [a.read(), b.read(), events, c.read() instanceof Receiver, c.target === Receiver,
             left[0](), right[0](), named.self.name].join();
            """
        let context = JSContext()
        if trackingSource { context.enableSourceTracking() }
        #expect(
            try context.evaluate(source, sourceName: "main.js").description
                == "3,7,prototype,true,true,8,17,Named"
        )
    }

    @Test("update conversion can reenter the same lexical binding")
    func reentrantUpdateConversion() throws {
        for source in [
            "let x = { valueOf() { x = 5; return 1; } }; let previous = x++; String(previous) + ',' + x",
            "let é = { valueOf() { é = 5; return 1; } }; let previous = é++; String(previous) + ',' + é",
        ] {
            #expect(try JSContext().evaluate(source).description == "1,2")
        }
        let throwing = """
            let x = { valueOf() { x = 5; throw Error('stop'); } };
            try { x++; } catch (_) {}
            x
            """
        #expect(try JSContext().evaluate(throwing).description == "5")
    }

    @Test("uncaught JavaScript errors are translated at the embedding boundary")
    func uncaughtErrors() throws {
        #expect(throws: JSError.syntax("unexpected character '@' at source offset 1")) {
            try JSContext().evaluate(" @")
        }
        #expect(throws: JSError.syntax("expected identifier")) {
            try JSContext().evaluate("eval('const =')", sourceName: "outer.js")
        }
        #expect(throws: JSError.type("boom")) { try JSContext().evaluate("throw new TypeError('boom')") }
        #expect(throws: JSError.host("uncaught JavaScript throw: 5")) { try JSContext().evaluate("throw 5") }
    }

    @Test(
        "Reject invalid scripts during parsing",
        arguments: [
            "'use strict'; 010", "'use strict'; with ({}) {}", "'use strict'; var eval;",
            "'use strict'; delete x;", "function f(a, a) { 'use strict'; }", "'use strict'; var public;",
            "break;", "var a = 1 var b = 2", "if (true) let x = 1;", "while (false) let [a] = [];",
            "for await (x of []) {}", "function sync() { for await (let x of []) {} }",
            "async () => { for await (var x in {}) {} }", "async () => { for await (;;) {} }",
            "async () => { for await (let x = 2 of []) {} }", "async () => { for aw\\u0061it (x of []) {} }",
            "if (true) label: function f() {}", "with ({}) function f() {}", "while (false) function f() {}",
            "'use strict'; label: function f() {}", "f() &&= 1;", "f() ??= 1;",
            #"let é, \u00e9;"#, #"let e\u0301, e\u{301};"#, #"é: { break e\u0301; }"#,
            #"class C { #é; read() { return this.#e\u0301; } }"#,
            "let twice; let twice;", "({ a = 1 })", "function f(a = 1) { 'use strict'; }",
            "[x = {y = 1}] = values;", "({x = {__proto__: a, __proto__: b}} = values);",
            "for ({[{k = 1}]: x} of values) {}", "[{x = 1}.y] = values;",
            "[([x])] = values;", "[(x = y)] = values;", "({k: ([x] = y)} = values);",
            "for ([...({x})] in values) {}", "[[...x,]] = values;", "({k: {...x,}} = values);",
            "function f() { super.x; }", "class A { constructor() {} constructor() {} }",
            "/(/", "/a**/", "/\\1/u", "/[b-a]/", "/(?<n>a)(?<n>b)/", "/a/gg", "/{1}/u",
            "`${/[abc/}`", "`${/x/.test('x')`",
            "class A { m() { return this.#missing; } }", "class A { #x; #x; }",
            "class A { #x; m() { delete this.#x; } }", "class A { x = arguments; }",
            "class A { x = {arguments}; }", "class A { static { void {arguments}; } }",
            "class A extends B { constructor() { new super(); } }",
            "08_1", "'use strict'; 09.2_3",
            "class A { static { return; } }", "class A { constructor; }", "var object = {}; object.#x;",
            "async function invalid(await) {}", "async await => await await", "async (await) => await 1",
            "if (true) async function value() {}", "if (false) ; else async function value() {}",
            "label: async function value() {}",
            "{ async function value() {} async function value() {} }",
            "{ async function value() {} function value() {} }",
            "{ function value() {} async function value() {} }",
            "switch (0) { case 0: async function value() {} default: function value() {} }",
            "({ async value: 1 })", "({ async method(await) {} })", "class A { async method(await) {} }",
            "({ async method(value = await) {} })", "class A { async method(value = await) {} }",
            "({ async method() { await:; } })", "class A { async method() { await:; } }",
            "class A { async constructor() {} }",
            "-2 ** 2", "+2 ** 2", "~2 ** 2", "!2 ** 2", "void 2 ** 2",
        ]
    )
    func earlyErrors(_ source: String) throws {
        do {
            try JSContext().checkSyntax(source)
            Issue.record("Accepted invalid source: \(source)")
        } catch JSError.syntax {}
    }

    @Test("bindings compare decoded identifiers without Unicode normalization")
    func identifierIdentity() throws {
        for source in [
            #"let é = 7, e\u0301 = 2; \u00e9 - é"#,
            #"var Å = 7, A\u030a = 2; Å - globalThis.Å"#,
            #"((K, K) => K - \u212a)(7, 2)"#,
            #"let { é, ...rest } = { é: 7, e\u0301: 2 }; é - rest.é"#,
            #"function f(é, e\u0301) { é = 7; return arguments[0] - é; } f(1, 2)"#,
            #"try { throw [7, 2]; } catch ([é, e\u0301]) { é - é; }"#,
            #"class C { #é = 7; #e\u0301 = 2; read() { return this.#é - this.#é; } } new C().read()"#,
            #"let x = 5; é: { e\u0301: { break é; } x = 0; } x;"#,
            #"let veryLongAsciiBindingNameA = 7, veryLongAsciiBindingNameB = 2; veryLongAsciiBindingNameA - veryLongAsciiBindingNameB"#,
            #"let longNonAsciiIdentifier_é = 7, longNonAsciiIdentifier_e\u0301 = 2; longNonAsciiIdentifier_\u00e9 - longNonAsciiIdentifier_é"#,
        ] {
            #expect(try JSContext().evaluate(source).description == "5", "\(source)")
        }
    }

    @Test("Contextual grammar preserves valid expressions around declarations and calls")
    func contextualExpressions() throws {
        let context = JSContext()
        try context.checkSyntax(
            "class C extends B { constructor() { new super.X(); new (super())(); } x = {arguments: 1} }"
        )
        let source = #"var let = []; l\u0065t[0] = 08.1_2; for (l\u0065t.x of [09e1_0]) {} let.x + let[0]"#
        #expect(try context.evaluate(source).description == "90000000008.12")
    }

    @Test("standalone modules are strict, isolate bindings, and expose host metadata")
    func standaloneModules() throws {
        let context = JSContext()
        let metadata = JSObject()
        metadata["url"] = .string("memory:entry")
        context.setGlobal("shared", value: .number(2))

        #expect(
            try context.evaluateModule(
                "var shared = 3; const nested = () => import.meta.url; this === undefined && nested()",
                sourceName: "entry.js",
                importMeta: metadata
            ).description == "memory:entry"
        )
        #expect(try context.evaluate("shared").description == "2")
        #expect(try context.evaluate("typeof nested").description == "undefined")
        #expect(throws: (any Error).self) {
            try context.evaluateModule("010", sourceName: "module.js", importMeta: JSObject())
        }
    }

    @Test(
        "Invalid uses of await fail module syntax checks",
        arguments: [
            "let await;", "class await {}", "await: 1;", "const { await } = value;",
            "function read() { return await; }", "class Example { value = await 1; }",
            "await;", "await = 1;", "await value ** 2;", "aw\\u0061it value;",
            "await value; let await;",
            "for await (x in {}) {}", "for await (x of []) {} let await;",
        ]
    )
    func moduleAwaitEarlyErrors(_ source: String) throws {
        do {
            _ = try JSContext().parseModule(source, sourceName: "module.js", importMeta: JSObject())
            Issue.record("Accepted invalid module source: \(source)")
        } catch let diagnostic as JSSyntaxDiagnostic {
            #expect(!diagnostic.unsupported)
        }
    }

    @Test(
        "Top-level await expressions parse in modules",
        arguments: [
            "await value;", "await /sample/;", "(await 2) ** 3;", "export default `${await value}`;",
            "for await (const value of []) {}",
        ]
    )
    func moduleAwaitSyntax(_ source: String) throws {
        _ = try JSContext().parseModule(source, sourceName: "module.js", importMeta: JSObject())
    }

    @Test("Module await runs siblings immediately and resumes importers once in dependency order")
    func moduleAwaitOrder() throws {
        let context = JSContext()
        try context.evaluate("var log = '', release, gate = new Promise(r => release = r)")
        let sources = [
            "root": "import 'left'; import 'right'; log += 'z';",
            "left": "import x from 'shared'; log += x;",
            "right": "import 'shared'; import 'sibling'; log += 'r';",
            "sibling": "log += 's';",
            "shared": "log += 'a'; export default await gate;",
        ]
        let records = try sources.mapValues {
            try context.parseModule($0, sourceName: "module.js", importMeta: JSObject())
        }
        let graph = try context.makeModuleGraph(records: records) { _, name in name }
        try graph.evaluate("root")
        let pending = try context.makePromise()
        try graph.evaluate("shared", resolving: pending)
        context.setGlobal("result", value: pending.value)
        try context.evaluate("result.then(ns => log += ns.default)")
        #expect(try context.performMicrotaskCheckpoint().uncaughtErrors.isEmpty)
        #expect(try context.evaluate("log").description == "as")
        try context.evaluate("release('l')")
        #expect(try context.performMicrotaskCheckpoint().uncaughtErrors.isEmpty)
        #expect(try context.evaluate("log").description == "aslrzl")
    }

    @Test("An async cycle waits for its root and preserves the original rejection")
    func moduleAwaitRejection() throws {
        let context = JSContext()
        try context.evaluate("var reason = {}, log = ''")
        let sources = [
            "root": "import 'child'; log += 'r'; await Promise.reject(reason);",
            "child": "import 'root'; await 0; log += 'c';",
            "parent": "import 'child'; log += 'p';",
            "other": "import 'root'; log += 'o';",
        ]
        let records = try sources.mapValues {
            try context.parseModule($0, sourceName: "module.js", importMeta: JSObject())
        }
        let graph = try context.makeModuleGraph(records: records) { _, name in name }
        for entry in ["root", "parent", "child", "other"] {
            let pending = try context.makePromise()
            try graph.evaluate(entry, resolving: pending)
            context.setGlobal("result", value: pending.value)
            try context.evaluate("result.catch(e => { if (e === reason) log += '/\(entry)' })")
        }
        #expect(try context.performMicrotaskCheckpoint().uncaughtErrors.isEmpty)
        #expect(try context.evaluate("log").description == "cr/root/child/parent/other")
        #expect(throws: JSError.self) { try graph.evaluate("child") }
    }

    @Test("Standalone modules suspend in class definitions, templates and async loops")
    func moduleAwaitStatements() throws {
        let context = JSContext()
        try context.evaluate("var total = 0")
        try context.evaluateModule(
            """
            class C extends (await Object) { static [await 'step'] = 2 }
            const Item = class { [await 'value']() { return C.step; } };
            for await (let n of [1, Promise.resolve(3)]) {
                total += n * new Item().value();
            }
            globalThis.text = `total=${await total}`;
            """,
            sourceName: "module.js",
            importMeta: JSObject()
        )
        #expect(try context.evaluate("total").description == "0")
        #expect(try context.performMicrotaskCheckpoint().uncaughtErrors.isEmpty)
        #expect(try context.evaluate("text").description == "total=8")
    }

    @Test("Await expressions in async functions and await property names are supported in modules")
    func moduleAwaitContexts() throws {
        let context = JSContext()
        #expect(
            try context.evaluateModule(
                """
                const data = { await: 8 };
                async function read() { return await data.await; }
                async function match() { return `${await /"/.test('x')}`; }
                `${/"/.test('x')}:${data.await / 2 + data?.await / 2}`;
                """,
                sourceName: "module.js",
                importMeta: JSObject()
            ).description == "false:8"
        )
        #expect(try context.evaluate("var await = 8; await / 2").description == "4")
    }

    @Test("module-only and unresolved module syntax is rejected explicitly")
    func moduleSyntaxBoundaries() throws {
        #expect(throws: (any Error).self) {
            try JSContext().evaluateModule(
                "import value from 'dependency'",
                sourceName: "entry.js",
                importMeta: JSObject()
            )
        }
        #expect(throws: (any Error).self) {
            try JSContext().evaluateModule(
                "export const value = 1",
                sourceName: "entry.js",
                importMeta: JSObject()
            )
        }
        #expect(throws: (any Error).self) {
            try JSContext().evaluate("import.meta")
        }
    }

    @Test("module records expose raw static requests without resolving them")
    func parsedModuleRecords() throws {
        let context = JSContext()
        let record = try context.parseModule(
            "import value, * as space from 'later'; import 'later'; export { value as result }; export * from 'earlier';",
            sourceName: "entry.js",
            importMeta: JSObject()
        )
        #expect(record.requestedSpecifiers == ["later", "earlier"])
    }

    @Test("module graphs link live exports, reject missing names, and evaluate cycles once")
    func moduleGraphLinking() throws {
        let context = JSContext()
        func record(_ source: String) throws -> JSModuleRecord {
            try context.parseModule(source, sourceName: "module.js", importMeta: JSObject())
        }
        let shared = try record(
            "export let value = 1; export function raise() { value = 2; } export default value;"
        )
        let entry = try record("import initial, { value, raise } from 'shared'; raise(); initial + value")
        let graph = try context.makeModuleGraph(records: ["shared": shared, "entry": entry]) { _, request in
            request
        }
        #expect(try graph.evaluate("entry").description == "3")

        let source = try record("export async function* read() { yield await 7 }")
        let consumer = try record(
            "import { read } from 'source'; read().next().then(r => globalThis.received = r.value)"
        )
        let streams = try context.makeModuleGraph(records: ["source": source, "consumer": consumer]) {
            _,
            request in request
        }
        _ = try streams.evaluate("consumer")
        #expect(try context.performMicrotaskCheckpoint().uncaughtErrors.isEmpty)
        #expect(try context.evaluate("received").description == "7")

        let namespaceEntry = try record(
            "import * as values from 'shared'; values.raise(); values.default + '/' + values.value"
        )
        let namespaceGraph = try context.makeModuleGraph(records: ["shared": shared, "entry": namespaceEntry])
        { _, request in request }
        #expect(try namespaceGraph.evaluate("entry").description == "1/2")

        let relay = try record("export { value as relayed } from 'shared'; export * from 'shared';")
        let relayEntry = try record("import { relayed, value } from 'relay'; relayed + value")
        let relayGraph = try context.makeModuleGraph(
            records: ["shared": shared, "relay": relay, "entry": relayEntry]
        ) { _, request in request }
        #expect(try relayGraph.evaluate("entry").description == "4")

        let missing = try record("import { absent } from 'shared'; absent")
        let missingGraph = try context.makeModuleGraph(records: ["shared": shared, "missing": missing]) {
            _,
            request in request
        }
        #expect(throws: JSError.self) { try missingGraph.evaluate("missing") }

        context.setGlobal("count", value: .number(0))
        let first = try record("import { second } from 'second'; count = count + 1; export const first = 1;")
        let second = try record("import { first } from 'first'; count = count + 1; export const second = 2;")
        let cycle = try context.makeModuleGraph(records: ["first": first, "second": second]) { _, request in
            request
        }
        _ = try cycle.evaluate("first")
        _ = try cycle.evaluate("first")
        #expect(try context.evaluate("count").description == "2")
    }

    @Test("an import reads the present value of its module, which lives and dies with the importer")
    func importsAcrossCyclePasses() throws {
        let context = JSContext()
        weak var tracked: JSObject?
        do {
            let object = JSObject(prototype: nil)
            tracked = object
            context.setGlobal("payload", value: .object(object))
            let source = try context.parseModule(
                "export let count = 1, held = payload; export const add = () => { count++; }; payload = null;",
                sourceName: "source.js",
                importMeta: JSObject()
            )
            let entry = try context.parseModule(
                """
                import { count, count as again, held as aNameOfMoreThanSixteenBytes, add } from 'source';
                globalThis.read = () => { add(); return [count, again, typeof aNameOfMoreThanSixteenBytes]; };
                globalThis.assign = () => { count = 5; };
                """,
                sourceName: "entry.js",
                importMeta: JSObject()
            )
            let graph = try context.makeModuleGraph(records: ["source": source, "entry": entry]) { $1 }
            _ = try graph.evaluate("entry")
        }
        for count in 2...3 {
            context.collectCycles()
            #expect(try context.evaluate("read().join()").description == "\(count),\(count),object")
        }
        #expect(
            try context.evaluate("try { assign(); } catch (error) { error.name }").description == "TypeError"
        )
        #expect(tracked != nil)
        _ = try context.evaluate("read = assign = null")
        context.collectCycles()
        #expect(tracked == nil)
    }

    @Test(
        "default exports infer names before class static initialization",
        arguments: [
            ("class { static initialName = this.name; }", "default/default"),
            ("(class { static { this.initialName = this.name; } })", "default/default"),
            ("class Named { static initialName = this.name; }", "Named/Named"),
            ("(0, class { static initialName = this.name; })", "/"),
            ("function () {}", "default/undefined"),
        ]
    )
    func defaultExportNames(_ definition: String, _ expected: String) throws {
        let context = JSContext()
        let source = try context.parseModule(
            "export default \(definition);",
            sourceName: "source.js",
            importMeta: JSObject()
        )
        let entry = try context.parseModule(
            "import value from 'source'; value.name + '/' + value.initialName;",
            sourceName: "entry.js",
            importMeta: JSObject()
        )
        let graph = try context.makeModuleGraph(records: ["source": source, "entry": entry]) { _, request in
            request
        }
        let actual = try graph.evaluate("entry").description
        #expect(actual == expected)
    }

    @Test("Static requests use the specifier and decoded attributes for identity")
    func attributedRequests() throws {
        let context = JSContext()
        let record = try context.parseModule(
            #"""
            import "data"
              with { type: "json", "class": "a", };
            export * as items from "data" with { class: "a", "t\u0079pe": "json" };
            export { "value label" as answer } from "data" with { type: "other" };
            import "data" with {};
            import "data";
            """#,
            sourceName: "entry.js",
            importMeta: JSObject()
        )
        #expect(record.requestedSpecifiers == ["data", "data", "data"])
        #expect(
            record.requestedModules.map { $0.attributes.map(\.key) } == [["class", "type"], ["type"], []]
        )
        #expect(
            record.requestedModules.map { $0.attributes.map(\.value) } == [["a", "json"], ["other"], []]
        )
        let graph = try context.makeModuleGraph(records: ["entry": record]) { _, request in
            Issue.record("Resolved an unsupported module request")
            return request
        }
        #expect(throws: JSError.type("unsupported import attribute 'class'")) { try graph.link("entry") }
        let distinct = try context.parseModule(
            #"import "m" with { "\uD800": "x", "\uD801": "y", "\uFFFD": "z" }"#,
            sourceName: "distinct.js",
            importMeta: JSObject()
        )
        #expect(distinct.requestedModules.first?.attributes.count == 3)
    }

    @Test("Anonymous default functions are hoisted and declarations can precede another statement")
    func defaultDeclarationHoisting() throws {
        let context = JSContext()
        let source = try context.parseModule(
            "import read from 'self'; export const result = read(); export default function() { return 4; } let x;",
            sourceName: "self",
            importMeta: JSObject()
        )
        let entry = try context.parseModule(
            #"import { result } from 'self'; export default class {} result"#,
            sourceName: "entry",
            importMeta: JSObject()
        )
        let graph = try context.makeModuleGraph(records: ["entry": entry, "self": source]) { _, request in
            request
        }
        #expect(try graph.evaluate("entry").description == "4")
    }

    @Test("imports, re-exports and namespaces preserve distinct decoded names")
    func moduleIdentifierIdentity() throws {
        let context = JSContext()
        func record(_ source: String) throws -> JSModuleRecord {
            try context.parseModule(source, sourceName: "module.js", importMeta: JSObject())
        }
        let source = try record(#"export const é = 7, e\u0301 = 2;"#)
        let relay = try record(#"import { é, é } from 'source'; export { \u00e9, e\u0301 };"#)
        let entry = try record(
            #"""
            import { é, é } from 'relay';
            import * as ns from 'relay';
            [é, é, ns.é, ns.é, ...Object.keys(ns).map(k => ns[k])].join()
            """#
        )
        let records = ["source": source, "relay": relay, "entry": entry]
        let graph = try context.makeModuleGraph(records: records) { _, request in request }
        #expect(try graph.evaluate("entry").description == "7,2,7,2,2,7")

        let conflicting = [
            "source": source,
            "a": try record("export { é as value } from 'source'"),
            "b": try record(#"export { e\u0301 as value } from 'source'"#),
            "both": try record("export * from 'a'; export * from 'b'"),
            "entry": try record("import { value } from 'both'"),
        ]
        let ambiguous = try context.makeModuleGraph(records: conflicting) { _, request in request }
        #expect(throws: JSError.syntax("ambiguous module export 'value'")) { try ambiguous.evaluate("entry") }
    }

    @Test("Quoted export names allow well-formed Unicode including a literal replacement character")
    func quotedModuleNames() throws {
        let context = JSContext()
        let source = try context.parseModule(
            #"const a = 3; export { a as '\uD800\u{DC00}', a as '\uFFFD' };"#,
            sourceName: "source",
            importMeta: JSObject()
        )
        let entry = try context.parseModule(
            #"import { '\u{10000}' as a, '�' as b } from 'source'; a + b;"#,
            sourceName: "entry",
            importMeta: JSObject()
        )
        let graph = try context.makeModuleGraph(records: ["entry": entry, "source": source]) { _, request in
            request
        }
        #expect(try graph.evaluate("entry").description == "6")
    }

    @Test("module declarations reject malformed requests, bindings and default declarations")
    func malformedModuleDeclarations() throws {
        for source in [
            "import value * as space from 'dependency'",
            "import from 'dependency'",
            "function f() {} async function* f() {}",
            "var x; export default function x() {}",
            "export function f() {} { var f; }",
            "export default function() {}()",
            "export default async function*() {}()",
            "export default class {}.name",
            #"const é = 1; export { e\u0301 };"#,
            #"import { é } from 'm'; export { e\u0301 };"#,
            #"import { é, \u00e9 } from 'm';"#,
            "let x; export { 'x' as y };",
            "let x; export { x as 'y', x as y };",
            #"export { '\uDC00' as x } from 'm'"#,
            #"import { '\u{D800}' as x } from 'm'"#,
            #"export * as '\uD800' from 'm'"#,
            #"import 'm' with { 't\u0079pe': 'a', type: 'b' }"#,
            #"import 'm' with { '\u{D800}': 'a', '\uD800': 'b' }"#,
            "export * from 'm' with { x: 1 }",
            "import 'm' with { ['x']: 'y' }",
            #"import 'm' with { x: '\1' }"#,
            "import * as space 'dependency'",
            "import { default } from 'dependency'",
            "import { class } from 'dependency'",
        ] {
            #expect(throws: JSSyntaxDiagnostic.self, "\(source)") {
                try JSContext().parseModule(source, sourceName: "entry.js", importMeta: JSObject())
            }
        }
    }

    @Test("module graphs preflight indirect exports and retain evaluation failures")
    func moduleGraphPreflightAndFailures() throws {
        let context = JSContext()
        func record(_ source: String) throws -> JSModuleRecord {
            try context.parseModule(source, sourceName: "module.js", importMeta: JSObject())
        }

        let dependency = try record("export const present = 1")
        let indirect = try record("export { absent } from 'dependency'")
        let preflight = try context.makeModuleGraph(records: ["dependency": dependency, "entry": indirect]) {
            _,
            request in request
        }
        #expect(throws: (any Error).self) { try preflight.evaluate("entry") }

        let a = try record("import { x } from 'b'; export { x }")
        let b = try record("import { x } from 'a'; export { x }")
        let unresolved = try context.makeModuleGraph(records: ["a": a, "b": b]) { _, request in request }
        #expect(throws: JSError.self) { try unresolved.evaluate("a") }

        let failing = try record("throw new TypeError('failure')")
        let entry = try record("import 'failing'")
        let failures = try context.makeModuleGraph(records: ["failing": failing, "entry": entry]) {
            _,
            request in request
        }
        #expect(throws: (any Error).self) { try failures.evaluate("entry") }
        #expect(throws: (any Error).self) { try failures.evaluate("entry") }
    }

    @Test("module namespaces are canonical, readonly, and include resolved star exports")
    func moduleNamespaces() throws {
        let context = JSContext()
        func record(_ source: String) throws -> JSModuleRecord {
            try context.parseModule(source, sourceName: "module.js", importMeta: JSObject())
        }
        let source = try record(
            "export let value = 1; export { value as default }; export function raise() { value = 2 }"
        )
        let relay = try record(
            "export * as sourceValues from 'source'; export { value as alias } from 'source'; export * from 'source'"
        )
        let forwarded = try record("export * from 'source'; export { default } from 'source'")
        let identity = try record(
            """
            import * as first from 'relay';
            import * as second from 'relay';
            import * as explicit from 'forwarded';
            first.raise();
            first === second && first.value === 2 && first.alias === 2 && first.sourceValues.value === 2 &&
                first.sourceValues.default === 2 && !('default' in first) && explicit.default === 2
            """
        )
        let graph = try context.makeModuleGraph(records: [
            "source": source, "relay": relay, "forwarded": forwarded, "entry": identity,
        ]) {
            _,
            request in request
        }
        #expect(try graph.evaluate("entry").description == "true")

        let readonly = try record("import * as values from 'source'; values.value = 2")
        let readonlyGraph = try context.makeModuleGraph(records: ["source": source, "entry": readonly]) {
            _,
            request in request
        }
        #expect(throws: (any Error).self) { try readonlyGraph.evaluate("entry") }

        let left = try record("export * from 'right'; export const left = 1")
        let right = try record("export * from 'left'; export const right = 2")
        let cycleEntry = try record("import * as values from 'left'; values.left + values.right")
        let cycle = try context.makeModuleGraph(records: ["left": left, "right": right, "entry": cycleEntry])
        {
            _,
            request in request
        }
        #expect(try cycle.evaluate("entry").description == "3")

        let first = try record("export const repeated = 1")
        let second = try record("export const repeated = 2")
        let ambiguous = try record("export * from 'first'; export * from 'second'")
        let ambiguousEntry = try record("import { repeated } from 'ambiguous'; repeated")
        let ambiguousGraph = try context.makeModuleGraph(
            records: ["first": first, "second": second, "ambiguous": ambiguous, "entry": ambiguousEntry]
        ) { _, request in request }
        #expect(throws: (any Error).self) { try ambiguousGraph.evaluate("entry") }
    }

    @Test("Import options read own enumerable entries before validating their values")
    func dynamicImportOptions() throws {
        let context = JSContext()
        var requests: [String] = []
        context.setDynamicImportHandler { request in
            requests.append(request.specifier)
            return .string(request.specifier)
        }
        try context.evaluate(
            """
            let result, order = '';
            let attrs = {
                __proto__: {ignored: 0},
                get type() { order += 't'; delete this.removed; return 'json'; },
                removed: 0, [Symbol()]: 0
            };
            Object.defineProperty(attrs, 'hidden', {value: 0});
            const bad = [null, 0, {with: null}, {with: false}, {with: {type: 1}},
                         {with: {type: 'js'}}, {with: {unknown: 'json'}}];
            Promise.all([
                import('plain', {}), import('other', undefined), import('empty', {with: undefined}),
                import({toString() { order += 's'; return 'data'; }}, {get with() { order += 'w'; return attrs; }}),
                import('x', {with: {first: 0, get last() { throw 7; }}}).catch(e => e),
                ...bad.map(options => import('x', options).catch(e => e instanceof TypeError))
            ]).then(values => result = values.join());
            """
        )
        _ = try context.performMicrotaskCheckpoint()
        #expect(requests == ["plain", "other", "empty", "data"])
        #expect(try context.evaluate("order").description == "swt")
        #expect(
            try context.evaluate("result").description
                == "plain,other,empty,data,7,true,true,true,true,true,true,true"
        )
    }

    @Test("Dynamic imports return promises and report their active referrer")
    func dynamicImports() throws {
        let noHost = JSContext()
        try noHost.checkSyntax("import('entry', {},); new (import('entry')).constructor()")
        for source in ["new import('entry')", "new import('entry').member", "import('entry', {}, 0)"] {
            #expect(throws: (any Error).self) { try noHost.checkSyntax(source) }
        }
        #expect(
            try noHost.evaluate(
                "function later() { return import('deferred'); } 1",
                sourceName: "deferred.js"
            ).description == "1"
        )
        try noHost.evaluate(
            "var missing; import('absent').catch(error => missing = error instanceof TypeError)"
        )
        _ = try noHost.performMicrotaskCheckpoint()
        #expect(try noHost.evaluate("missing").description == "true")

        let context = JSContext()
        var requests: [JSDynamicImportRequest] = []
        context.setDynamicImportHandler { request in
            requests.append(request)
            return .string(request.specifier)
        }
        try context.evaluate(
            "var converted; import({ toString() { throw 7; } }).catch(reason => converted = reason)",
            sourceName: "script.js"
        )
        _ = try context.performMicrotaskCheckpoint()
        #expect(try context.evaluate("converted").description == "7")

        try context.evaluate(
            "var unsupported; import('with-options', {with: {other: ''}}).catch(error => unsupported = error instanceof TypeError)",
            sourceName: "script.js"
        )
        _ = try context.performMicrotaskCheckpoint()
        #expect(try context.evaluate("unsupported").description == "true")

        try context.evaluate(
            "var resolved; import('script-value').then(value => resolved = value)",
            sourceName: "script.js"
        )
        _ = try context.performMicrotaskCheckpoint()
        #expect(try context.evaluate("resolved").description == "script-value")

        try context.evaluate(
            """
            function retained(name, initial = import(name)) {
                return () => eval("import(name + '-later')");
            }
            """,
            sourceName: "first.js"
        )
        try context.evaluate("const deferred = retained('value')", sourceName: "later.js")
        try context.evaluate("deferred()", sourceName: "caller.js")
        #expect(requests.suffix(2).map(\.specifier) == ["value", "value-later"])

        try context.evaluate(
            "var asynchronous; async function load() { asynchronous = await import(await Promise.resolve('async-value')); } load()",
            sourceName: "async.js"
        )
        _ = try context.performMicrotaskCheckpoint()
        #expect(try context.evaluate("asynchronous").description == "async-value")

        _ = try context.evaluateModule(
            "import('module-value')",
            sourceName: "module.js",
            importMeta: JSObject()
        )
        #expect(
            requests.map(\.referrer) == [
                .script("script.js"),
                .script("first.js"),
                .script("first.js"),
                .script("async.js"),
                .module("module.js"),
            ]
        )

        // Scripts with one name keep their own host data, also around a nested script.
        context.setHostFunction("nest") { [weak context] _ in
            _ = try context?.evaluate("import('inner')", sourceName: "same.js", hostDefined: 2)
            return .undefined
        }
        try context.evaluate(
            """
            nest(); import('outer');
            var later = () => import('later');
            var evaluated = () => eval("import('evaluated')");
            """,
            sourceName: "same.js",
            hostDefined: 1
        )
        try context.evaluate("later(); evaluated()", sourceName: "same.js", hostDefined: 3)
        #expect(
            requests.suffix(4).map(\.referrer) == [
                .script("same.js", hostDefined: 2),
                .script("same.js", hostDefined: 1),
                .script("same.js", hostDefined: 1),
                .script("same.js", hostDefined: 1),
            ]
        )

        // ECMA-262 §9.4.1. Code from a string belongs to the running function, not to the last script.
        requests = []
        context.setHostFunction("reenter") { [weak context] _ in
            try context?.evaluate("0", sourceName: "same.js", hostDefined: 4) ?? .undefined
        }
        try context.evaluate(
            """
            var indirect = [
                () => (0, eval)("import('direct call')"),
                () => ["import('from a built-in')"].map(eval),
                () => { reenter(); (0, eval)("import('after a nested script')"); },
                () => { eval('0'); (0, eval)("import('from an evaluated function')"); },
                () => new class { field = (0, eval)("import('field')"); },
                () => { const steps = generator(); steps.next(); steps.next(); },
                () => (0, eval)("() => import('returned')")(),
                () => new Function("return import('constructed')")(),
                async () => { await 0; (0, eval)("import('resumed')"); },
                () => Promise.resolve("import('reaction')").then(eval),
                () => Promise.resolve({ then: eval.bind(null, "import('thenable')") }),
            ];
            function* generator() { yield; (0, eval)("import('generator')"); }
            """,
            sourceName: "same.js",
            hostDefined: 1
        )
        try context.evaluate(
            "for (const run of indirect) run(); import('caller')",
            sourceName: "same.js",
            hostDefined: 3
        )
        _ = try context.performMicrotaskCheckpoint()
        #expect(requests.count == 12)
        for request in requests {
            let owner = request.specifier == "caller" ? 3 : 1
            #expect(request.referrer == .script("same.js", hostDefined: owner), "\(request.specifier)")
        }

        // Without a script on the stack there is none to report. An event handler has none of its own.
        requests = []
        let evaluate = try context.callback(from: context.evaluate("eval", sourceName: "same.js"))
        try context.invoke(evaluate, arguments: [.string("import('host')")])
        let handler = try context.compileFunction(
            name: "handler",
            parameters: "",
            body: "import('handler')",
            objectEnvironments: []
        )
        try context.invoke(context.callback(from: handler))
        context.globalObject["handler"] = handler
        try context.evaluate("handler()", sourceName: "same.js", hostDefined: 3)
        #expect(
            requests.map(\.referrer) == [.script(nil), .script(nil), .script("same.js", hostDefined: 3)]
        )
    }

    @Test("Sloppy block functions retain the Annex B declaration extension")
    func sloppyBlockFunctionsRemainValid() throws {
        try JSContext().checkSyntax("{ function value() {} function value() {} }")
        try JSContext().checkSyntax("if (true) function value() {}")
        let result = try JSContext().evaluate(
            """
            function* values() {
                var item = 2;
                const read = () => item;
                {
                    yield [read(), typeof item];
                    function item() {}
                }
            }
            values().next().value.join()
            """
        )
        #expect(result.description == "2,function")
    }

    @Test func errorStackCapturesCreationAndUnwindingWithoutCallingGetters() throws {
        let context = JSContext()
        context.enableSourceTracking()
        let result = try context.evaluate(
            """
            function create() { return new TypeError("sample"); }
            function outer() { return create(); }
            function fail() { return null.value; }
            let reads = 0;
            Object.defineProperty(TypeError.prototype, "name", {get() { reads++; }});
            const error = outer();
            let caught;
            try { fail(); } catch (e) { caught = e.stack; }
            const stack = error.stack;
            const hidden = !Object.keys(error).includes("stack");
            error.stack = "custom";
            [stack?.includes("TypeError: sample"), stack?.includes("create (example.js:1:"),
             stack?.includes("outer (example.js:2:"), caught?.includes("fail (example.js:3:"),
             hidden, error.stack, reads].join();
            """,
            sourceName: "example.js"
        )
        #expect(result.description == "true,true,true,true,true,custom,0")

        let captured = try context.evaluate(
            """
            function Problem(text) {
                this.name = "Problem";
                this.message = text;
                Error.captureStackTrace(this, Problem);
            }
            function report() { return new Problem("low"); }
            const plain = {};
            Error.captureStackTrace(plain);
            const trace = report().stack;
            let rejected = false;
            try { Error.captureStackTrace(Object.freeze({})); } catch (e) { rejected = e instanceof TypeError; }
            [trace.startsWith("Problem: low\\n    at report (capture.js:6:"), plain.stack.startsWith("Error\\n"),
             Object.keys(plain).length, rejected].join();
            """,
            sourceName: "capture.js"
        )
        #expect(captured.description == "true,true,0,true")

        let muted = try context.evaluate(
            "function hiddenCall() { return Error('quiet').stack; } hiddenCall()",
            sourceName: "private.js",
            sourceStart: .init(address: "private.js", redactErrors: true)
        )
        #expect(muted.description == "Error: quiet")
    }

    @Test("a stack that is read late describes the creation of the error, and scripts can change it before")
    func errorStackReadLate() throws {
        let context = JSContext()
        context.enableSourceTracking()
        let result = try context.evaluate(
            """
            function create() { return new RangeError("first"); }
            const late = create(), replaced = create(), deleted = create(), frozen = Object.freeze(create());
            late.message = "second";
            replaced.stack = 1;
            const keys = Object.getOwnPropertyNames(late).join("+");
            const {writable, configurable} = Object.getOwnPropertyDescriptor(frozen, "stack");
            [late.stack.startsWith("RangeError: first\\n    at create (example.js:1:"), late.stack === late.stack,
             keys, replaced.stack, delete deleted.stack, "stack" in deleted, frozen.stack.includes("at create"),
             writable, configurable].join();
            """,
            sourceName: "example.js"
        )
        #expect(result.description == "true,true,message+stack,1,true,false,true,false,false")
    }

    @Test("a suspended finally reports the throw that rejected the async function")
    func asyncFinallyRejectionFrames() throws {
        let context = JSContext()
        context.enableSourceTracking()
        var sites: [String] = []
        context.promiseRejectionTracker = { [unowned context] event in
            guard case .rejected = event else { return }
            if let name = context.rejectionFrames.first?.functionName { sites.append(name) }
        }
        try context.evaluate(
            """
            function original() { throw 1; }
            function replacement() { throw 2; }
            async function run(replace) {
                try { original(); }
                finally { await 0; if (replace) await replacement(); }
            }
            run(false);
            run(true);
            """,
            sourceName: "task.js"
        )
        #expect(try context.performMicrotaskCheckpoint().uncaughtErrors == [])
        #expect(sites == ["original", "replacement"])
    }

    @Test("regular expression compilation and searching observe execution limits")
    func regularExpressionLimits() throws {
        #expect(throws: JSError.budgetExceeded("maximumSteps reached")) {
            try JSContext(limits: .init(maximumSteps: 64)).evaluate(
                "/z/.test('aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa')"
            )
        }
        #expect(throws: JSError.budgetExceeded("maximumSteps reached")) {
            try JSContext(limits: .init(maximumSteps: 10_000)).evaluate(
                "/^(?:(a+)+|c)$/.test('aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaab')"
            )
        }
        let limited = JSContext(limits: .init(maximumSourceLength: 32))
        limited.setGlobal("pattern", value: .string(String(repeating: "a", count: 64)))
        #expect(
            throws: JSError.budgetExceeded("regular expression source is larger than maximumSourceLength")
        ) {
            try limited.evaluate("new RegExp(pattern)")
        }
        let context = JSContext()
        let pattern = String(repeating: "(?:", count: 100) + "x" + String(repeating: ")", count: 100)
        context.setGlobal("pattern", value: .string(pattern))
        #expect(try context.evaluate("new RegExp(pattern).test('x')").description == "true")
        let captureLimited = JSContext(limits: .init(maximumTokens: 16))
        captureLimited.setGlobal("pattern", value: .string(String(repeating: "()", count: 17)))
        #expect(throws: JSError.budgetExceeded("regular expression has too many capture groups")) {
            try captureLimited.evaluate("new RegExp(pattern)")
        }
    }

    @Test("explicit execution budgets stop loops, array walks and recursion")
    func limits() throws {
        let limited = JSContext(limits: .init(maximumSteps: 500, maximumCallDepth: 8))
        #expect(throws: JSError.budgetExceeded("maximumSteps reached")) {
            try limited.evaluate("try { while (true) {} } catch (e) {} finally { 1; }")
        }
        #expect(throws: JSError.budgetExceeded("maximumSteps reached")) {
            try limited.evaluate("new Array(4294967295).join()")
        }
        #expect(throws: JSError.budgetExceeded("maximumSteps reached")) {
            try limited.evaluate("new Array(4294967295).fill(0)")
        }
        #expect(throws: JSError.budgetExceeded("maximumSteps reached")) {
            try limited.evaluate("const queue = new Array(300).fill(0); queue.shift(); queue.shift()")
        }
        #expect(
            try limited.evaluate(
                "function f(n) { return n ? f(n - 1) : 0; } try { f(20); } catch (e) { e instanceof RangeError; }"
            ).description == "true"
        )
        #expect(throws: JSError.self) { try JSContext().evaluate("'x'.repeat(2 ** 53)") }
        #expect(throws: JSError.self) { try JSContext().evaluate("'x'.padStart(2 ** 53)") }
    }

    @Test("host objects take part in prototype lookups")
    func hostObjects() throws {
        let context = JSContext()
        let host = JSObject()
        host["answer"] = .number(42)
        host.defineHostFunction("twice") { arguments in .number((Double(arguments[0].description) ?? 0) * 2) }
        context.setGlobal("host", value: .object(host))
        #expect(
            try context.evaluate("host.hasOwnProperty('answer') && typeof host.twice === 'function'")
                .description == "true"
        )
        #expect(try context.evaluate("host.twice.call(null, host.answer)").description == "84")
        #expect(try context.evaluate("host.added = [1, 2]; host.added").description == "[1,2]")
        #expect(host["added"] != nil)
    }

    @Test(
        "symbol property, toPrimitive, toStringTag, and class static element paths obey getters and proxies"
    )
    func symbolsAndClassDefinitions() throws {
        let context = JSContext()
        #expect(
            try context.evaluate(
                """
                const id = Symbol("id"), toStr = Object.prototype.toString;
                const proto = { [Symbol.toStringTag]: "Proto" };
                const obj = Object.create(proto);
                obj[id] = 4;
                Object.defineProperty(obj, Symbol.toStringTag, { get() { return "Box"; }, configurable: true });
                obj[Symbol.toPrimitive] = function (hint) { return hint === "number" ? 3 : "s"; };
                const t1 = toStr.call(obj);
                const t2 = toStr.call({ [Symbol.toStringTag]: "caf\\u00e9" });
                const t3 = toStr.call({ [Symbol.toStringTag]: "VeryLongTagNameExceedsInline" });
                const t4 = toStr.call({ [Symbol.toStringTag]: 99 });
                const t5 = toStr.call(proto);
                const t6 = toStr.call(obj);
                const p = new Proxy({ [id]: 7 }, {
                    get(t, k) {
                        if (k === Symbol.toStringTag) return "Proxied";
                        if (k === Symbol.toPrimitive) return () => 5;
                        return t[k];
                    }
                });
                const okSymbols = obj[id] === 4 && obj * 2 === 6 && 2 * obj === 6 && ("" + obj) === "s"
                    && t1 === "[object Box]" && t2 === "[object caf\\u00e9]"
                    && t3 === "[object VeryLongTagNameExceedsInline]" && t4 === "[object Object]"
                    && t5 === "[object Proto]" && t6 === "[object Box]"
                    && p[id] === 7 && p * 2 === 10 && toStr.call(p) === "[object Proxied]";
                delete obj[Symbol.toStringTag];
                const afterDelete = toStr.call(obj) === "[object Proto]";
                let order = [];
                const keyName = "dyn";
                const C = class Local {
                    static a = (order.push("a"), 1);
                    static { order.push("b:" + this.a + ":" + (this === Local)); this.a += 10; }
                    static [keyName] = (order.push("c"), 5);
                    static #p = (order.push("d"), 2);
                    #v = 3;
                    static get p() { return this.#p; }
                    get x() { return this.#v; }
                    set x(n) { this.#v = n; }
                    over() { return 1; }
                    get over() { return 2; }
                };
                const inst = new C();
                inst.x = 9;
                okSymbols && afterDelete && order.join(",") === "a,b:1:true,c,d"
                    && C.a === 11 && C.dyn === 5 && C.p === 2 && inst.x === 9 && inst.over === 2;
                """
            ).description == "true"
        )
    }

    @Test("Promise[Symbol.species] and object literal class expression name inference")
    func promiseSpeciesAndClassNameInference() throws {
        let context = JSContext()
        let result = try context.evaluate(
            """
            const desc = Object.getOwnPropertyDescriptor(Promise, Symbol.species);
            const getterOk = typeof desc.get === "function"
                && desc.get.name === "get [Symbol.species]"
                && desc.get.call(42) === 42
                && desc.enumerable === false
                && desc.configurable === true;

            let speciesCalls = 0;
            class Sub extends Promise {
                static get [Symbol.species]() {
                    speciesCalls += 1;
                    return Promise;
                }
            }
            const sub = Sub.resolve(1);
            const thenOut = sub.then(x => x + 1);
            const finallyOut = sub.finally(() => {});
            let customThenCalled = false;
            Promise.prototype.catch.call({ then(a, b) { customThenCalled = a === undefined && typeof b === "function"; return 7; } }, () => {});

            const anonSym = Symbol();
            const namedSym = Symbol("desc");
            const emptySym = Symbol("");
            const keepSym = Symbol("keep");
            const o = {
                xId: class x {},
                id: class {},
                [anonSym]: class {},
                [namedSym]: class {},
                [emptySym]: class {},
                withStatic: class { static name() {} },
                [keepSym]: class { static name() {} },
            };
            const nameDesc = Object.getOwnPropertyDescriptor(o[namedSym], "name");
            const namesOk = o.xId.name === "x"
                && o.id.name === "id"
                && o[anonSym].name === ""
                && o[namedSym].name === "[desc]"
                && o[emptySym].name === "[]"
                && nameDesc.writable === false
                && nameDesc.enumerable === false
                && nameDesc.configurable === true
                && typeof o.withStatic.name === "function"
                && typeof o[keepSym].name === "function";

            getterOk && speciesCalls === 3
                && !(thenOut instanceof Sub) && thenOut instanceof Promise
                && !(finallyOut instanceof Sub) && finallyOut instanceof Promise
                && customThenCalled && namesOk;
            """
        )
        #expect(result.description == "true")
    }

    @Test(
        "Async functions, await fusion, promise chains, and async generators preserve microtask and identity semantics"
    )
    func asyncAndPromiseFastPaths() throws {
        let context = JSContext()
        var trackedEvents: [String] = []
        context.promiseRejectionTracker = { event in
            switch event {
            case .rejected(_, let reason): trackedEvents.append("rej:\(reason.description)")
            case .handled: trackedEvents.append("handled")
            }
        }
        _ = try context.evaluate(
            """
            let report = {};

            // 1. In-place promise reuse must never alias a retained promise.
            async function bump(n) { return n + 10; }
            async function checkReuse() {
                let last;
                let kept = null;
                for (let i = 0; i < 20; i++) {
                    last = bump(i);
                    if (i === 5) kept = last;
                }
                report.reuse = (await kept) === 15 && (await last) === 29 && kept !== last;
            }

            // 2. Microtask FIFO ordering across fused await and queued reactions.
            async function leaf(v) { return v * 2; }
            async function checkOrder() {
                const log = [];
                const p = (async () => {
                    log.push("a1:" + await leaf(1));
                    Promise.resolve().then(() => log.push("micro"));
                    log.push("a2:" + await leaf(2));
                    log.push("a3:" + await 5);
                })();
                log.push("sync");
                await p;
                report.order = log.join(",");
            }

            // 3. Rejection tracking and catch across immediate await.
            async function maybeFail(i) {
                if (i & 1) throw "err" + i;
                return i;
            }
            async function checkErrors() {
                let sum = 0;
                const errs = [];
                for (let i = 0; i < 6; i++) {
                    try { sum += await maybeFail(i); }
                    catch (e) { errs.push(e); }
                }
                report.errors = sum === 6 && errs.join(",") === "err1,err3,err5";
            }

            // 4. Promise chains with mixed handlers, throws, retained links, reused callbacks, and thenables.
            async function checkChains() {
                let p = Promise.resolve(0);
                let retainedLink = null;
                const sharedAdd = x => x + 1;
                for (let i = 1; i <= 50; i++) {
                    if (i % 10 === 0) {
                        p = p.then(x => ({ then(resolve) { resolve(x + i); } }));
                    } else if (i % 7 === 0) {
                        p = p.then(null).then(function () { return arguments[0] + i; });
                    } else if (i === 1) {
                        p = p.then(sharedAdd);
                    } else {
                        p = p.then(x => x + i);
                    }
                    if (i === 25) retainedLink = p;
                }
                const chainVal = await p;
                const retainedVal = await retainedLink;
                const reusedCall = sharedAdd(41);
                // Subclass with custom Symbol.species and microtask ordering with already-resolved .then.
                class SubPromise extends Promise {}
                const subOut = SubPromise.resolve(10).then(x => x + 5);
                const subVal = await subOut;
                const combo = await Promise.all([
                    Promise.race([3, 4]),
                    Promise.allSettled([Promise.reject(1), 2]).then(r => r.map(e => e.status).join(":")),
                    Promise.any([Promise.reject(0), 8]),
                ]);
                report.chains = chainVal === 1275
                    && retainedVal === 325
                    && reusedCall === 42
                    && (subOut instanceof SubPromise)
                    && subVal === 15
                    && combo.join("|") === "3|rejected:fulfilled|8";
            }

            // 5. Async generator direct handoff vs retained next() promise + Object.prototype.then.
            async function* gen(n) {
                try {
                    for (let i = 0; i < n; i++) {
                        await null;
                        yield i * 3;
                    }
                } finally {
                    report.genClosed = true;
                }
            }
            async function checkGenerators() {
                let sum = 0;
                for await (const x of gen(10)) sum += x;
                const g2 = gen(5);
                const retained = g2.next();
                const firstStep = await retained;
                const secondStep = await g2.next();
                await g2.return(99);
                const afterDone = await g2.next();
                // Early break triggers generator finally.
                report.genClosed = false;
                let partial = 0;
                for await (const x of gen(10)) {
                    partial += x;
                    if (x === 6) break;
                }
                // Object.prototype.then invalidates non-thenable iterator-result cache.
                let protoThenSeen = 0;
                Object.defineProperty(Object.prototype, "then", {
                    configurable: true,
                    get() { protoThenSeen += 1; return undefined; }
                });
                let protoSum = 0;
                try {
                    for await (const x of gen(2)) protoSum += x;
                } finally {
                    delete Object.prototype.then;
                }
                report.gen = sum === 135
                    && firstStep.value === 0 && firstStep.done === false
                    && secondStep.value === 3 && secondStep.done === false
                    && afterDone.value === undefined && afterDone.done === true
                    && partial === 9 && report.genClosed === true
                    && protoSum === 3 && protoThenSeen > 0;
            }

            Promise.all([checkReuse(), checkOrder(), checkErrors(), checkChains(), checkGenerators()]);
            """
        )
        _ = try context.performMicrotaskCheckpoint()
        #expect(try context.evaluate("report.reuse").description == "true")
        #expect(try context.evaluate("report.order").description == "sync,a1:2,micro,a2:4,a3:5")
        #expect(try context.evaluate("report.errors").description == "true")
        #expect(try context.evaluate("report.chains").description == "true")
        #expect(try context.evaluate("report.gen").description == "true")
        #expect(trackedEvents.filter { $0 == "rej:err1" || $0 == "rej:err3" || $0 == "rej:err5" }.count == 3)
        #expect(trackedEvents.filter { $0 == "handled" }.count >= 3)

        // Bounded checkpoint must still honor maximumJobsPerCheckpoint.
        let bounded = JSContext(limits: .init(maximumJobsPerCheckpoint: 1))
        _ = try bounded.evaluate(
            """
            let steps = 0;
            (async () => { await 1; steps = 1; await 2; steps = 2; })();
            """
        )
        let c1 = try bounded.performMicrotaskCheckpoint()
        #expect(c1.jobsRun == 1 && c1.reachedJobLimit)
        #expect(try bounded.evaluate("steps").description == "1")
        let c2 = try bounded.performMicrotaskCheckpoint()
        #expect(c2.jobsRun == 1 && c2.pendingJobs == 0)
        #expect(try bounded.evaluate("steps").description == "2")
    }

    @Test(
        "Custom iterators, iterator helpers, array entries reuse, and generator yield* preserve spec semantics"
    )
    func iteratorHelperAndGeneratorFastPaths() throws {
        let context = JSContext()
        let result = try context.evaluate(
            """
            (() => {
                // 1. Custom iterators: getters & side effects on done/value/return + abrupt unwinding.
                const log = [];
                function makeCustom(limit) {
                    let i = 0;
                    return {
                        [Symbol.iterator]() { return this; },
                        next() {
                            const cur = i++;
                            return {
                                get done() { log.push("d" + cur); return cur >= limit; },
                                get value() { log.push("v" + cur); return cur * 10; },
                            };
                        },
                        return() {
                            log.push("close");
                            return { done: true };
                        },
                    };
                }
                let sum = 0;
                for (const x of makeCustom(4)) {
                    sum += x;
                    if (x === 10) break;
                }
                let spreadMax = Math.max(...makeCustom(3));
                let throwSeen = "";
                try {
                    for (const x of makeCustom(4)) {
                        if (x === 10) throw "boom";
                    }
                } catch (e) { throwSeen = e; }
                const customOK = sum === 10 && spreadMax === 20 && throwSeen === "boom"
                    && log.join(",") === "d0,v0,d1,v1,close,d0,v0,d1,v1,d2,v2,d3,d0,v0,d1,v1,close";

                // 2. Iterator helpers: pooled stages, throwing callback closes source, and prototype mutation invalidation.
                let helperSum = 0;
                for (let i = 0; i < 8; i++) {
                    helperSum += [1, 2, 3, 4, 5, 6].values()
                        .map(x => x * 2).filter(x => x > 4).drop(1).take(2)
                        .reduce((a, b) => a + b, 0);
                }
                let helperClosed = 0;
                let helperErr = "";
                const closeable = {
                    __proto__: Iterator.prototype,
                    i: 0,
                    next() { return this.i < 5 ? { value: this.i++, done: false } : { value: undefined, done: true }; },
                    return() { helperClosed += 1; return { done: true }; },
                };
                try {
                    closeable.map(x => { if (x === 2) throw "stop"; return x; }).reduce((a, b) => a + b, 0);
                } catch (e) { helperErr = e; }

                const arrayIterProto = Object.getPrototypeOf([].values());
                let arrayReturnCalled = 0;
                arrayIterProto.return = function () { arrayReturnCalled += 1; return { done: true }; };
                let withReturnSum = 0;
                try {
                    withReturnSum = [1, 2, 3, 4, 5].values().take(2).reduce((a, b) => a + b, 0);
                } finally {
                    delete arrayIterProto.return;
                }
                const helperOK = helperSum === 8 * 18 && helperClosed === 1 && helperErr === "stop"
                    && withReturnSum === 3 && arrayReturnCalled === 1;

                // 3. Array.prototype.entries() tuple reuse never aliases retained tuples.
                const retainedEntries = [];
                let entriesSum = 0;
                for (const entry of [10, 20, 30].entries()) {
                    entriesSum += entry[0] + entry[1];
                    if (entry[0] === 1) retainedEntries.push(entry);
                }
                const entriesOK = entriesSum === 63
                    && retainedEntries.length === 1
                    && retainedEntries[0][0] === 1 && retainedEntries[0][1] === 20;

                // 4. Generators & yield*: retained next() results never alias, and return()/throw() unwind cleanly.
                let finallyLog = [];
                function* inner(n) {
                    try {
                        for (let i = 0; i < n; i++) yield i;
                        return n * 10;
                    } finally {
                        finallyLog.push("inner");
                    }
                }
                function* outer(n) {
                    try {
                        const r = yield* inner(n);
                        yield r;
                    } finally {
                        finallyLog.push("outer");
                    }
                }
                const g1 = outer(3);
                const r0 = g1.next();
                const r1 = g1.next();
                const r2 = g1.next();
                const r3 = g1.next();
                const r4 = g1.next();
                const g2 = outer(5);
                g2.next();
                const ret = g2.return(99);
                const g3 = outer(5);
                g3.next();
                let genThrow = "";
                try { g3.throw("fail"); } catch (e) { genThrow = e; }
                const genOK = r0.value === 0 && r0.done === false
                    && r1.value === 1 && r1.done === false
                    && r2.value === 2 && r2.done === false
                    && r3.value === 30 && r3.done === false
                    && r4.value === undefined && r4.done === true
                    && r0 !== r1 && r1 !== r2
                    && ret.value === 99 && ret.done === true
                    && genThrow === "fail"
                    && finallyLog.join(",") === "inner,outer,inner,outer,inner,outer";

                return [customOK, helperOK, entriesOK, genOK].join(",");
            })()
            """
        )
        #expect(result.description == "true,true,true,true")
    }
}
