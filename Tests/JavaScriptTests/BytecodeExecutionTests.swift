import Testing

@testable import JavaScript

@Suite("Bytecode execution")
struct BytecodeExecutionTests {
    private func function(_ source: String, in context: JSContext) throws -> JSObject {
        guard case .object(let function) = try context.evaluate("(\(source))") else {
            throw JSError.type("not a function")
        }
        return function
    }

    private func code(of function: JSObject) -> JSCode? {
        function.scriptFunction?.node.takeUnretainedValue().compiled
    }

    @Test(
        "Functions with expressions, branches and loops run as bytecode",
        arguments: [
            // The left operand keeps the value it had before the right one ran.
            ("let x = a; x = x + (x = b); return x * 10 + x;", "55"),
            ("return a++ + a + (b -= a) + b--;", "5"),
            ("a = a++; b = -b % 5; return a + b;", "-1"),
            (
                "let r = ''; for (let i = 0; i < 4; i++) { if (i == 1) continue; r += i > 2 ? 'x' : i; } return r;",
                "02x"
            ),
            (
                "let n = 0; o: for (;;) { do { if (++n > 5) break o; if (n % 2) continue o; } while (n < 9); } return n;",
                "6"
            ),
            (
                "return (a && b) + ':' + (0 || b) + ':' + (null ?? a) + ':' + !(a > b || b != 3);",
                "3:3:2:true"
            ),
            ("return (0 || a && null || b) + (null ?? (0 || b)) + (a || (a = 9)) + (a = 0 || a || b);", "10"),
            ("let c = 1; c = c && (c = 0, b) && a; return c + ':' + (c && 0 || b);", "2:3"),
            (
                "let r = ''; if (!(a > 9 || !(b && a) || b < 1) && !!b) r += 1; if (a && !b || !a || a > 1 && b) r += 2; if (!!!a) r += 3; return r;",
                "12"
            ),
            (
                "return (a < 0 ? 1 : a < 1 ? 2 : a < 3 ? 'x' : 4) + !!!b + - -a + ~~2.5 + typeof typeof a;",
                "xfalse22string"
            ),
            ("let c, d; c = d = a = b = 7; return c + d + a + b;", "28"),
            ("let c; const d = 1; c = d = a = 5;", "TypeError"),
            ("a &&= b; b ||= 9; let c = null; c ??= a = 7; return a + ',' + b + ',' + c;", "7,3,7"),
            (
                "return (a << 33) + (-1 >>> 28) + (-9 >> 1) + (2 ** 5 ^ 3) + (~a | 4) + (4294967297.5 & 3);",
                "47"
            ),
            (
                "return typeof a + typeof (a < b) + typeof void 0 + typeof -'2' + delete 1;",
                "numberbooleanundefinednumbertrue"
            ),
            (
                "let n = 0 / 0, r = ''; if (n < 1) r += 1; if (!(n < 1)) r += 2; if (n >= n) r += 3; if (n !== n) r += 4; if (1 > n) r += 5; return r;",
                "24"
            ),
            ("return 1 / ((a - a) * -1 % 5);", "-Infinity"),
            ("const c = 10n; let d = c; d++; return c * 2n + d-- - d + -c;", "11"),
            ("{ let a = 5; b += a; } return b * a;", "16"),
            ("var a, c; let d; return a + '' + c + d;", "2undefinedundefined"),
            ("return typeof this + (this === b);", "objectfalse"),
            ("c = a; let c;", "ReferenceError"),
            ("const c = a; c += b;", "TypeError"),
            ("throw a + b;", "5"),
            ("1 in a;", "TypeError"),
        ]
    )
    func results(body: String, expected: String) throws {
        let context = JSContext()
        let function = try function("function (a, b) { \(body) }", in: context)
        let report = try self.function(
            "f => { try { return String(f(2, 3)); } catch (e) { return e instanceof Error ? e.name : String(e); } }",
            in: context
        )
        #expect(
            try context.interpreter.invoke(report, this: .undefined, [.object(function)]).description
                == expected
        )
        if JSBytecodeCompiler.isEnabled {
            #expect(code(of: function) is JSBytecode)
        }
    }

    @Test("Functions with other syntax still run", arguments: ["[a][0]", "(() => a)()", "globalThis && a"])
    func fallback(expression: String) throws {
        let context = JSContext()
        let function = try function("function (a) { let b = 1; return b && \(expression); }", in: context)
        #expect(try context.interpreter.invoke(function, this: .undefined, [.number(4)]).description == "4")
        #expect(code(of: function) is JSCompiledFunction)
    }

    @Test("Traces name the statement in functions of both kinds")
    func traces() throws {
        let context = JSContext()
        context.enableSourceTracking()
        let trace = try context.evaluate(
            """
            const thrower = { valueOf() { return new Error('e').stack; } };
            function plain(value) {
              let sum = 0;
              for (let i = 0; i < 2; i++) {
                if (i)
                  sum = value + sum;
              }
              return sum;
            }
            function caller() {
              return plain(thrower);
            }
            caller()
            """,
            sourceName: "trace.js"
        ).description
        let lines = trace.split(separator: "\n").dropFirst().map(String.init)
        try #require(lines.count >= 3)
        #expect(lines[0].contains("valueOf") && lines[0].contains("trace.js:1:"))
        #expect(lines[1].contains("plain") && lines[1].contains("trace.js:6:"))
        #expect(lines[2].contains("caller") && lines[2].contains("trace.js:11:"))
    }

    @Test("A loop without an end stops at the step limit")
    func limit() throws {
        let context = JSContext(limits: .init(maximumSteps: 500))
        #expect(throws: JSError.budgetExceeded("maximumSteps reached")) {
            try context.evaluate("(function () { for (;;) ; })()")
        }
    }

    @Test("The error of the step limit does not have the frames of an error that a script caught")
    func limitAfterCaughtError() throws {
        let context = JSContext(limits: .init(maximumSteps: 1000))
        context.enableSourceTracking()
        #expect(throws: JSError.budgetExceeded("maximumSteps reached")) {
            try context.evaluate(
                """
                function quiet() { try { throw new Error('old'); } catch {} }
                const value = { valueOf() { quiet(); return 0; } };
                function spin(value) { let sum = +value; for (;;) sum = sum + 1; }
                spin(value);
                """
            )
        }
        #expect(context.takeExceptionDetails()?.frames.compactMap(\.functionName) == ["spin"])
    }

    @Test("Registers release what a call stored in them")
    func references() throws {
        let context = JSContext()
        let function = try function(
            "function (a, b) { let c = a; a = 1; b = c; c = b; return c === b; }",
            in: context
        )
        weak var weakObject: JSObject?
        do {
            let object = JSObject()
            weakObject = object
            #expect(
                try context.interpreter.invoke(function, this: .undefined, [.object(object)]).description
                    == "true"
            )
        }
        #expect(weakObject == nil)
    }

    @Test("Numbers and Booleans have the parts in memory that the interpreter loop reads and writes")
    func layout() throws {
        #expect(MemoryLayout<JSValueWords>.size == MemoryLayout<JSValue>.size)
        func words(_ value: JSValue) -> JSValueWords {
            withUnsafeBytes(of: value) { $0.loadUnaligned(as: JSValueWords.self) }
        }
        for number in [0, -0.0, 1.5, -.infinity, .nan] {
            #expect(words(.number(number)).payload.bitPattern == number.bitPattern)
            #expect(words(.number(number)).tag == JSValueWords.numberTag)
        }
        #expect(words(.boolean(true)).payload.bitPattern & 0xFF == 1)
        #expect(words(.boolean(false)).payload.bitPattern & 0xFF == 0)
        #expect(words(.boolean(true)).tag == JSValueWords.booleanTag)
        for value: JSValue in [.undefined, .null, .string("a"), .object(JSObject())] {
            #expect(words(value).tag >= JSValueWords.otherTags)
        }
        for value: JSValue in [.undefined, .null, .number(2), .boolean(true)] {
            #expect(words(value).isPlain)
        }
        for value: JSValue in [
            .string("a"), .string("a longer text that has its own storage"), .object(JSObject()),
            .symbol(JSSymbol(nil)), .bigInt(try JSBigInt(1)),
        ] {
            #expect(!words(value).isPlain)
        }
    }
}
