import Testing

@testable import JavaScript

@Suite("Tokens and parsing")
struct ParserTests {
    private func evaluate(_ source: String) throws -> String {
        try JSContext().evaluate(source).description
    }

    private func position(ofErrorIn source: String) throws -> String {
        do {
            try JSContext().checkSyntax(source, sourceName: "test")
            return "none"
        } catch let diagnostic as JSSyntaxDiagnostic {
            return "\(diagnostic.line):\(diagnostic.column)"
        }
    }

    @Test(
        "a slash starts a regular expression only where an operand can start",
        arguments: [
            ("let a = 8, g = 2; a / 2 / g", "2"),
            ("let a = 8, g = 2; (a) / 2 / g", "2"),
            ("let a = [8], g = 2; a[0] / 2 / g", "2"),
            ("let a = 8, g = 2; a++ / 2 / g", "2"),
            ("function f() { return /=[/]}/g.source } f()", "=[/]}"),
            ("let a = 1; if (a) /b/.test('b')", "true"),
            ("let a = 9; a /= 3; `${a / 3}${/}/.source}`", "1}"),
            ("[1, 2].map(x => x / 2 / 1).join()", "0.5,1"),
            ("let f = function () {} / 2; typeof f", "number"),
        ]
    )
    func slashes(_ source: String, _ result: String) throws {
        #expect(try evaluate(source) == result)
    }

    @Test("a word with an escape is a name, and never a keyword or a contextual word")
    func escapedWords() throws {
        #expect(try evaluate(#"var \u0061b = 1; ({ v\u0061r: ab }).var + ab"#) == "2")
        #expect(try evaluate(#"class A { static st\u0061tic() { return 3 } } A.static()"#) == "3")
        for source in [
            #"v\u0061r a = 1"#, #"({ g\u0065t a() {} })"#, #"\u0061sync function f() {}"#,
            #"for (var a o\u0066 []);"#, #"function f() { new.t\u0061rget }"#, #"var \u{69}f"#,
        ] {
            #expect(throws: (any Error).self, "\(source)") { try JSContext().checkSyntax(source) }
        }
    }

    @Test(
        "decimal literals round correctly",
        arguments: [
            "0", "0.1", "1.", ".5", "5e-324", "1.7976931348623157e308", "9007199254740993",
            "0.30000000000000004",
            "123456789012345678", "1e22", "1e23", "8.41e21", "3.14159e-7", "1E+3", "2.5e-22", "6.02214076e23",
        ]
    )
    func decimals(_ literal: String) throws {
        let value = try #require(Double(literal.hasSuffix(".") ? literal + "0" : literal))
        guard case .number(value) = try JSContext().evaluate(literal) else {
            Issue.record("\(literal) has another value")
            return
        }
    }

    @Test(
        "the position of an error counts UTF-16 units in a line",
        arguments: [
            ("'é😀' @", "1:7"),
            ("/* é\n😀 */ @", "2:7"),
            ("'\(String(repeating: "é", count: 300))'; ab @", "1:308"),
            ("a\r\n\u{2028}é @", "3:3"),
        ]
    )
    func positions(_ source: String, _ position: String) throws {
        #expect(try self.position(ofErrorIn: source) == position)
    }

    @Test("scopes keep equal names of nested blocks and functions apart")
    func scopes() throws {
        let source = """
            var x = 1;
            { let x = 2; { let x = 3; function f() { let x = 4; { var y = x; } return y } } x += f() }
            try { throw 5 } catch (e) { var e = 6; { let e = 7 } }
            [x, typeof f, e].join()
            """
        #expect(try evaluate(source) == "1,function,")
        for source in [
            "let a; { var a }", "{ let a; { var a } }", "function f(a) { let a }",
            "try {} catch ([a]) { var a }",
            "{ function a() {} var a }", "'use strict'; { function a() {} function a() {} }", "let a; let a",
            "switch (1) { case 1: let a; default: let a }", "for (let a;;) { var a }", "(a, a) => 1",
        ] {
            #expect(throws: (any Error).self, "\(source)") { try JSContext().checkSyntax(source) }
        }
    }

    @Test("only direct eval calls see local scope and arguments")
    func directAndIndirectEval() throws {
        let source = """
            var x = "global";
            function check() {
                let x = "local";
                const alias = eval;
                const directParen = (eval)("x");
                const directNestedParen = ((eval))("x");
                const directArgs = eval("arguments[0]");
                const indirectAlias = alias("x");
                const indirectSeq = (0, eval)("x");
                const indirectOpt = eval?.("x");
                const indirectCall = eval.call(null, "x");
                return [
                    directParen, directNestedParen, directArgs,
                    indirectAlias, indirectSeq, indirectOpt, indirectCall,
                ].join(",");
            }
            check("arg0")
            """
        #expect(try evaluate(source) == "local,local,arg0,global,global,global,global")
    }

    @Test("reused parser scopes and dynamic code cache preserve semantics across calls and contexts")
    func dynamicCodeCacheAndScopeReuse() throws {
        let context = JSContext()
        // A failing parse must not leave open declarations in the reused scope tables.
        #expect(throws: (any Error).self) { try context.evaluate("let a = @;") }
        #expect(try context.evaluate("let a = 1; a").description == "1")

        let result = try context.evaluate(
            """
            const fn1 = new Function("a", "b", "return a + b");
            const fn2 = new Function("a", "b", "return a + b");
            const fn3 = new Function("a,b", "return a + b");
            class Sub extends Function {}
            const sub = new Sub("a", "return a * 2");
            let boundaryThrew = false;
            try { new Function("a", "b,return a + b"); } catch (e) { boundaryThrew = e instanceof SyntaxError; }

            const makeTagged = () => new Function("return (x => x)`a`")();
            const t1 = makeTagged();
            const t2 = makeTagged();
            const evalTag = () => eval("(x => x)`b`");
            const e1 = evalTag();
            const e2 = evalTag();

            // Repeated indirect eval still validates global declaration conflicts.
            const indirect = eval;
            indirect("var g1 = 10");
            const g1Val = indirect("g1 + 5");
            let conflictThrew = false;
            try { indirect("let c1 = 1; c1"); } catch {}
            context_conflict: {
                indirect("var c2 = 1");
                try {
                    (function () { let c2 = 2; eval("var c2 = 3"); })();
                } catch (e) {
                    conflictThrew = e instanceof SyntaxError;
                }
            }

            // Exercise FIFO eviction past the cache entry bound.
            let sum = 0;
            for (let i = 0; i < 300; i++) {
                sum += new Function("x", "return x + " + i)(1);
                sum += indirect("var ev = " + i + "; ev");
            }

            // Private names in direct eval stay scoped to enclosing classes.
            class Box {
                #secret = 42;
                has(o) { return eval("#secret in o"); }
            }
            const box = new Box();
            let privateOutsideThrew = false;
            try { eval("#secret in {}"); } catch (e) { privateOutsideThrew = e instanceof SyntaxError; }

            [
                fn1 !== fn2,
                fn1(2, 3) === 5 && fn2(4, 5) === 9 && fn3(6, 7) === 13,
                fn1.length === 2 && fn1.name === "anonymous",
                sub instanceof Sub && sub(4) === 8,
                boundaryThrew,
                t1 !== t2 && e1 !== e2,
                g1Val === 15,
                conflictThrew,
                sum === 2 * (300 * 299 / 2) + 300,
                box.has(box) === true && box.has({}) === false,
                privateOutsideThrew,
            ].join(",")
            """
        ).description
        #expect(result == Array(repeating: "true", count: 11).joined(separator: ","))

        // Contexts do not share cached entries.
        let other = JSContext()
        #expect(try other.evaluate(#"new Function("a", "b", "return a + b")(10, 20)"#).description == "30")
        #expect(try other.evaluate(#"eval("1 + 2")"#).description == "3")
    }

    @Test("JSNameTable interns short, boundary, long, non-ASCII, and known names across growth thresholds")
    func nameTableGrowthAndBoundaries() {
        let table = JSNameTable()
        let ifName = table.intern("if")
        let letName = table.intern("let")
        let protoName = table.intern("__proto__")
        #expect(ifName.isKeyword)
        #expect(letName == .let)
        #expect(protoName == .__proto__)
        #expect(table.intern("if").number == ifName.number)
        #expect(table.string(ifName).description == "if")
        #expect(table.packed(ifName) != nil)

        var names: [(String, JSName)] = []
        let boundarySamples = [
            "a",
            "eightChr",
            "nineChars",
            "exactSixteenByte",
            "seventeenByteName",
            "twentyFourByteIdentifier",
            "thirtyOneByteIdentifierNameHere",
            "caféIdentifier",
            "longNonAsciiIdentifierName_é😀_end",
            String(repeating: "λ", count: 32_768),
            String(repeating: "λ", count: 32_768) + "x",
        ]
        for sample in boundarySamples {
            let id = table.intern(sample)
            names.append((sample, id))
            #expect(table.intern(sample).number == id.number)
        }
        // Grow well past the linear-scan threshold (8), initial slots (64), and multiple 4x rehashes.
        for index in 0..<600 {
            let text = index % 3 == 0 ? "long_identifier_prefix_\(index)_suffix" : "n\(index)"
            let id = table.intern(text)
            names.append((text, id))
        }
        // Request string() out of order (highest index first) to cover bulk nil padding.
        for (text, id) in names.reversed() {
            #expect(table.intern(text).number == id.number)
            #expect(table[id] == text)
            #expect(table.string(id).description == text)
        }
        #expect(table.packed(table.intern("exactSixteenByte")) != nil)
        #expect(table.packed(table.intern("seventeenByteName")) == nil)
        #expect(table.packed(table.intern("caféIdentifier")) == nil)
    }

    @Test("JSLocalNameTable interns packed and long names across rehash thresholds")
    func localNameTableGrowthAndLongNames() {
        var local = JSLocalNameTable()
        #expect(local.intern("arguments") == JSLocalNameTable.argumentsID)
        #expect(local.string(of: JSLocalNameTable.argumentsID).description == "arguments")
        #expect(local.packed(of: JSLocalNameTable.argumentsID) != nil)

        var entries: [(String, JSNameID)] = []
        let table = JSNameTable()
        for index in 0..<250 {
            let text: String
            switch index % 4 {
            case 0: text = "k\(index)"
            case 1: text = "exact_len_\(String(format: "%06d", index))"
            case 2: text = "very_long_local_identifier_\(index)_extra"
            default: text = "unicode_é_\(index)"
            }
            let id = local.intern(text)
            entries.append((text, id))
            #expect(local.intern(text) == id)
            #expect(local.intern(table.intern(text), from: table) == id)
        }
        #expect(local.count == 1 + entries.count)
        for (text, id) in entries {
            #expect(local.lookup(text) == id)
            #expect(local.string(of: id).description == text)
            let isShortASCII = text.utf8.count <= 16 && text.utf8.allSatisfy { $0 < 0x80 }
            #expect((local.packed(of: id) != nil) == isShortASCII)
        }
        #expect(local.lookup("never_interned_short") == nil)
        #expect(local.lookup("never_interned_long_identifier_name") == nil)
    }
}
