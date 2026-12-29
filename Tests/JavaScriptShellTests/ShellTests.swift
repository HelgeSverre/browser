import Foundation
import LineEditor
import Testing

@testable import JavaScriptShell

@Suite("JavaScript shell")
struct ShellTests {
    @Test("Print and eval share the engine and forward literal arguments")
    func inlineSource() {
        let shell = Session()
        #expect(shell.run("-p", "6 * 7") == 0)
        #expect(shell.run("-e", "console.log(scriptArgs.join('|')); 20", "--", "--help", "O'Brien") == 0)
        #expect(shell.run("-e", "Promise.resolve('later').then(print); print('now')") == 0)
        #expect(shell.output == "42\n--help|O'Brien\nnow\nlater\n")
        #expect(shell.errors.isEmpty)
    }

    @Test("The clock counts fractions of a millisecond and never goes back")
    func clock() {
        let shell = Session()
        #expect(
            shell.run(
                "-p",
                """
                let last = performance.now(), ordered = last >= 0, fraction = false;
                for (let i = 0; i < 1000; i++) {
                    const now = performance.now();
                    ordered = ordered && now >= last;
                    fraction = fraction || now % 1 !== 0;
                    last = now;
                }
                [ordered, fraction, last > 0]
                """
            ) == 0
        )
        #expect(shell.output == "[true, true, true]\n")
        #expect(shell.errors.isEmpty)
    }

    @Test("Inspecting values handles cycles without running getters or traps")
    func inspect() {
        let shell = Session()
        #expect(
            shell.run(
                "-p",
                """
                const data = { values: [1, "two", -0], get hidden() { throw new Error("getter ran") } };
                data.self = data;
                data.wrapped = new Proxy({ item: 7 }, { ownKeys() { throw new Error("trap ran"); } });
                const pair = Proxy.revocable({}, {});
                pair.revoke();
                data.revoked = pair.proxy;
                data
                """
            ) == 0
        )
        #expect(shell.output.contains(#"[1, "two", -0]"#))
        #expect(shell.output.contains("[Getter]"))
        #expect(shell.output.contains("[Circular]"))
        #expect(shell.output.contains(#"Proxy { target: {"item": 7}"#))
        #expect(shell.output.contains("Proxy { <revoked> }"))
        #expect(shell.errors.isEmpty)
    }

    @Test("Check parses without execution and distinguishes program errors from bad flags")
    func errors() {
        let shell = Session()
        #expect(shell.run("-c", "-e", "throw new Error('not executed')") == 0)
        #expect(shell.run("-c", "-e", "// first\r\n'😀'; const =") == 1)
        #expect(shell.run("-p", "missing") == 1)
        #expect(shell.run("-e", "print(1)", "-p", "2") == 2)
        #expect(shell.output.isEmpty)
        #expect(shell.errors.contains("<eval>:2:13: SyntaxError:"))
        #expect(shell.errors.contains("ReferenceError"))
        #expect(shell.errors.contains("Usage"))
    }

    @Test(
        "Inline diagnostics locate invalid tokens, deferred errors, literals and end of input",
        arguments: [
            ("\u{2028}\u{2029}\r\n  @", "4:3"),
            ("let result =\n", "2:1"),
            ("({ x = 1 });\n", "1:6"),
            ("const a = /(/;", "1:11"),
            ("const a = `${1 + }`;", "1:18"),
            (#"const a = '\xqq';"#, "1:14"),
        ]
    )
    func inlineLocations(_ source: String, _ location: String) {
        let shell = Session()
        #expect(shell.run("-e", source) == 1)
        #expect(shell.errors.hasPrefix("<eval>:\(location): SyntaxError:"))
        #expect(!shell.errors.contains("source offset"))
    }

    @Test("Runtime exceptions do not inherit the outer source position")
    func runtimeErrors() {
        let shell = Session()
        #expect(shell.run("-e", "throw new SyntaxError('runtime')") == 1)
        #expect(shell.errors == "js: SyntaxError: runtime\n")
    }

    @Test("Scripts and test setup report a single file location")
    func fileLocations() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".js")
        defer { try? FileManager.default.removeItem(at: file) }
        try "// first\nconst n = ;".write(to: file, atomically: true, encoding: .utf8)
        let shell = Session()
        let location = "\(file.path):2:11: SyntaxError:"
        #expect(shell.run(file.path) == 1)
        #expect(shell.errors.hasPrefix(location))
        shell.errors = ""
        #expect(shell.run("--test", file.path) == 1)
        #expect(shell.errors.hasPrefix("FAIL \(location)"))
        #expect(shell.output == "0 passed, 1 failed\n")
    }

    @Test("Unhandled rejections surface only after the complete job queue drains")
    func rejections() {
        let shell = Session()
        #expect(shell.run("-e", "Promise.reject('lost').then(() => {})") == 1)
        #expect(shell.errors.contains("lost"))
        shell.errors = ""
        #expect(
            shell.run(
                "-e",
                """
                let p = Promise.reject(17);
                queueMicrotask(() => p.catch(print));
                """
            ) == 0
        )
        #expect(shell.errors.isEmpty)
        #expect(shell.output == "17\n")
    }

    @Test("Test selection reports mismatches and rejects an empty run")
    func testSelection() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".js")
        defer { try? FileManager.default.removeItem(at: file) }
        try """
        test("valid", () => expect(1).toBe(1));
        test("broken", () => expect(1).toBe(2));
        """.write(to: file, atomically: true, encoding: .utf8)
        let shell = Session()
        #expect(shell.run("--test", "--filter", "VALID", file.path) == 0)
        #expect(shell.output.contains("PASS valid"))
        #expect(shell.errors.isEmpty)
        #expect(shell.run("--test", file.path) == 1)
        #expect(shell.errors.contains("broken"))
        #expect(shell.run("--test", "--filter", "absent", file.path) == 1)
        #expect(shell.errors.contains("no tests matched"))
    }

    @Test("Interactive input waits for a complete program and recovers after an exception")
    func repl() {
        let shell = Session()
        shell.lines = [
            "let n = 2", "function double(x) {", "return x * 2", "}", "missing", "double(n)", ".exit", "9",
        ]
        #expect(shell.run("-i") == 0)
        #expect(shell.output == "4\n")
        #expect(shell.errors.contains("ReferenceError"))
        #expect(shell.lines == ["9"])
    }

    @Test("REPL binds _ and _error, respects user reassignment, and quotes top-level strings")
    func replAutoBindingsAndFormatting() {
        let shell = Session()
        shell.lines = [
            "6 * 7",
            "_ + 1",
            #""123""#,
            #"console.log("123")"#,
            "123",
            "missingIdentifier",
            "_error.includes('ReferenceError')",
            "_ = 99",
            "1 + 1",
            "_",
            ".exit",
        ]
        #expect(shell.run("-i") == 0)
        #expect(shell.output == "42\n43\n\"123\"\n123\n123\ntrue\n99\n2\n99\n")
        #expect(shell.errors.contains("ReferenceError"))
    }

    @Test("REPL Ctrl-C clears multiline input and exits on two consecutive interrupts")
    func replInterrupts() {
        let shell = Session()
        shell.inputs = [
            .line("function partial() {"),
            .interrupted,
            .line("1 + 2"),
            .interrupted,
            .interrupted,
            .line("999"),
        ]
        #expect(shell.run("-i") == 0)
        #expect(shell.output.contains("3\n"))
        #expect(shell.output.contains("Ctrl+C again"))
        #expect(!shell.output.contains("999"))
        #expect(shell.inputs == [.line("999")])
    }

    @Test("REPL dot-commands support .clear, .load, .save, numeric .5, and unknown commands")
    func replDotCommands() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let loadedFile = dir.appending(path: "helper.js")
        let savedFile = dir.appending(path: "saved.js")
        try "const loadedValue = 19; loadedValue + 1".write(to: loadedFile, atomically: true, encoding: .utf8)

        let shell = Session()
        shell.lines = [
            "let temp = 5",
            ".5",
            ".bogus",
            ".load \(loadedFile.path(percentEncoded: false))",
            "loadedValue",
            ".save \(savedFile.path(percentEncoded: false))",
            ".clear",
            "typeof temp",
            ".exit",
        ]
        #expect(shell.run("-i") == 0)
        #expect(shell.output.contains("0.5\n"))
        #expect(shell.output.contains("20\n"))
        #expect(shell.output.contains("19\n"))
        #expect(shell.output.contains("Session cleared.\n"))
        #expect(shell.output.contains("\"undefined\"\n"))
        #expect(shell.errors.contains("Unknown command: .bogus"))

        let saved = try String(contentsOf: savedFile, encoding: .utf8)
        #expect(saved.contains("let temp = 5"))
        #expect(saved.contains("loadedValue"))
        #expect(!saved.contains(".clear"))
    }

    @Test("Thrown scripts run queued jobs before the next prompt")
    func replDrainsJobsAfterThrows() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".js")
        defer { try? FileManager.default.removeItem(at: file) }
        try "queueMicrotask(() => value++); throw 'loaded'".write(to: file, atomically: true, encoding: .utf8)
        let shell = Session()
        shell.lines = [
            "let value = 0; queueMicrotask(() => value++); throw 'inline'",
            "value",
            ".load \(file.path(percentEncoded: false))",
            "value",
            ".exit",
        ]
        #expect(shell.run("-i") == 0)
        #expect(shell.output == "1\n2\n")
        #expect(shell.errors.contains("inline") && shell.errors.contains("loaded"))
    }

    @Test("REPL resolves history path from environment")
    func replHistoryPath() {
        #expect(REPL.defaultHistoryURL(environment: ["JS_HISTORY_FILE": ""]) == nil)
        #expect(
            REPL.defaultHistoryURL(environment: ["JS_HISTORY_FILE": "/tmp/custom_hist"])?.path(
                percentEncoded: false
            )
                == "/tmp/custom_hist"
        )
        #expect(
            REPL.defaultHistoryURL(environment: ["XDG_STATE_HOME": "/tmp/state"])?.path(percentEncoded: false)
                == "/tmp/state/browser-js/history"
        )
        #expect(
            REPL.defaultHistoryURL(environment: ["HOME": "/tmp/home"])?.path(percentEncoded: false)
                == "/tmp/home/.local/state/browser-js/history"
        )
    }

    @Test("CLI accepts --no-jit and --jit modes and rejects conflicts")
    func jitFlags() {
        let off = Session()
        #expect(off.run("--no-jit", "-p", "6 * 7") == 0)
        #expect(off.output == "42\n")

        let forced = Session()
        #expect(forced.run("--jit=force", "-p", "2 + 3") == 0)
        #expect(forced.output == "5\n")

        let auto = Session()
        #expect(auto.run("--jit", "auto", "-p", "1 + 1") == 0)
        #expect(auto.output == "2\n")

        let baseline = Session()
        #expect(baseline.run("--jit=baseline", "-p", "3 + 4") == 0)
        #expect(baseline.output == "7\n")

        let tier2 = Session()
        #expect(tier2.run("--jit=tier2", "-p", "4 + 5") == 0)
        #expect(tier2.output == "9\n")

        let conflict = Session()
        #expect(conflict.run("--no-jit", "--jit=auto", "-p", "1") == 2)

        let invalid = Session()
        #expect(invalid.run("--jit=turbo", "-p", "1") == 2)
    }

    private final class Session {
        var lines: [String] = []
        var inputs: [LineEditorResult]?
        var output = ""
        var errors = ""

        func run(_ arguments: String...) -> Int32 {
            if inputs != nil {
                return Shell(
                    interactive: false,
                    readPrompt: { _ in
                        guard var list = self.inputs, !list.isEmpty else { return .eof }
                        let first = list.removeFirst()
                        self.inputs = list
                        return first
                    },
                    write: { self.output += $0 },
                    diagnose: { self.errors += $0 }
                ).run(arguments)
            }
            return Shell(
                interactive: false,
                nextLine: { self.lines.isEmpty ? nil : self.lines.removeFirst() },
                write: { self.output += $0 },
                diagnose: { self.errors += $0 }
            ).run(arguments)
        }
    }
}
