import Foundation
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
            ("const a = `${1 + }`;", "1:11"),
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

    private final class Session {
        var lines: [String] = []
        var output = ""
        var errors = ""

        func run(_ arguments: String...) -> Int32 {
            Shell(
                interactive: false,
                nextLine: { self.lines.isEmpty ? nil : self.lines.removeFirst() },
                write: { self.output += $0 },
                diagnose: { self.errors += $0 }
            ).run(arguments)
        }
    }
}
