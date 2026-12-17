import JavaScript
import Testing
import WebAssemblyBindings

struct ExecutionBudgetTests {
    @Test("Reentering Wasm through a script import shares fuel until the outer call unwinds")
    func reentrantCalls() throws {
        let context = JSContext()
        let host = WebAssemblyHost(context: context, fuel: 16) { _, _, _ in }
        defer { withExtendedLifetime(host) {} }
        // Export f(n) = e.g(n), with g supplied by the script.
        try context.evaluate(
            """
            const m = new WebAssembly.Module(new Uint8Array([
                0, 97, 115, 109, 1, 0, 0, 0,
                1, 6, 1, 96, 1, 127, 1, 127,
                2, 7, 1, 1, 101, 1, 103, 0, 0,
                3, 2, 1, 0, 7, 5, 1, 1, 102, 0, 1,
                10, 8, 1, 6, 0, 32, 0, 16, 0, 11
            ]));
            function g(n) {
                if (n === 0) return 42;
                return new WebAssembly.Instance(m, {e: {g}}).exports.f(n - 1);
            }
            const f = new WebAssembly.Instance(m, {e: {g}}).exports.f;
            """
        )
        #expect(try context.evaluate("f(1) === 42").isTruthy)
        do {
            try context.evaluate("f(10)")
            Issue.record("Script callbacks replenished the guest's fuel")
        } catch JSError.budgetExceeded {}
        #expect(try context.evaluate("f(1) === 42").isTruthy)
    }
}
