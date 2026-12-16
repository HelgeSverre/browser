import Foundation
import JavaScriptTesting
import Testing

@Suite("JavaScript runtime")
struct JavaScriptRuntimeTests {
    private static let root = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "Runtime")

    @Test("Language behavior", arguments: try JavaScriptTestRunner.files(in: [root]))
    func script(_ file: URL) throws {
        let cases = try JavaScriptTestRunner.run(String(contentsOf: file, encoding: .utf8))
        for result in cases {
            if let failure = result.failure {
                Issue.record("\(file.lastPathComponent) / \(result.name) — \(failure)")
            }
        }
    }

    @Test("Registration errors and empty scripts cannot pass")
    func invalidScripts() {
        for source in ["", "const =", "throw new Error('setup')", "test('same', () => {}); test('same', () => {})"] {
            #expect(throws: (any Error).self) { try JavaScriptTestRunner.run(source) }
        }
    }

    @Test("Failures keep their test name, including asynchronous failures")
    func diagnostics() throws {
        let results = try JavaScriptTestRunner.run("""
            describe("checks", () => {
                test("signed zero", () => expect(-0).toBe(0));
                test("wrong type", () => expect(() => { throw new Error() }).toThrow(TypeError));
                test("unsettled", () => new Promise(() => {}));
                test("late", () => Promise.resolve(1).then(n => expect(n).toBe(2)));
                test("empty", () => {});
                test("continued", () => expect(NaN).toBe(NaN));
            });
            """)
        #expect(results.filter { $0.failure != nil }.map(\.name) == [
            "checks / signed zero", "checks / wrong type", "checks / unsettled",
            "checks / late", "checks / empty",
        ])
        #expect(results.last?.name == "checks / continued")
        #expect(results.first?.failure?.contains("-0") == true)
    }
}
