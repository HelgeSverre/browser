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
}
