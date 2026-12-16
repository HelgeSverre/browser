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

    @Test("Check parses without execution and distinguishes program errors from bad flags")
    func errors() {
        let shell = Session()
        #expect(shell.run("-c", "-e", "throw new Error('not executed')") == 0)
        #expect(shell.run("-c", "-e", "const =") == 1)
        #expect(shell.run("-p", "missing") == 1)
        #expect(shell.run("-e", "print(1)", "-p", "2") == 2)
        #expect(shell.output.isEmpty)
        #expect(shell.errors.contains("SyntaxError"))
        #expect(shell.errors.contains("ReferenceError"))
        #expect(shell.errors.contains("Usage"))
    }

    @Test("Interactive input waits for a complete program and recovers after an exception")
    func repl() {
        let shell = Session()
        shell.lines = ["let n = 2", "function double(x) {", "return x * 2", "}", "missing", "double(n)", ".exit", "9"]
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
                interactive: false, nextLine: { self.lines.isEmpty ? nil : self.lines.removeFirst() },
                write: { self.output += $0 }, diagnose: { self.errors += $0 }
            ).run(arguments)
        }
    }
}
