import Testing
import WebAssembly

@Suite("WebAssembly execution")
struct WebAssemblyExecutionTests {
    @Test("a typed host function checks arguments before entry and results before return")
    func hostTypes() throws {
        var called = false
        let type = WebAssemblyFunctionType(parameters: [.i64], results: [.i32])
        let function = WebAssemblyFunction(type: type) { values in
            called = true
            return values
        }
        #expect(throws: WebAssemblyTrap.typeMismatch) { try function.call([.i32(4)]) }
        #expect(!called)
        #expect(throws: WebAssemblyTrap.typeMismatch) { try function.call([.i64(4)]) }
        #expect(called)
    }
}
