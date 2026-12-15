import Foundation
import Testing

@testable import JavaScript

@Suite("Pinned Test262 conformance slice")
struct Test262ConformanceTests {
  private static let sources = [
    "expressions/addition/S11.6.1_A2.4_T1.js",
    "expressions/addition/S11.6.1_A4_T1.js",
    "expressions/addition/S11.6.1_A4_T2.js",
    "expressions/equals/S11.9.1_A2.4_T1.js",
    "expressions/multiplication/S11.5.1_A2.4_T1.js",
    "expressions/multiplication/S11.5.1_A4_T1.1.js",
    "expressions/strict-equals/S11.9.4_A2.4_T1.js",
    "expressions/strict-equals/S11.9.4_A4.1_T1.js",
    "expressions/typeof/boolean.js",
    "expressions/typeof/undefined.js",
    "expressions/unary-plus/11.4.6-2-1.js",
    "literals/numeric/binary.js",
    "literals/numeric/octal.js",
    "literals/string/line-continuation-double.js",
    "literals/string/line-continuation-single.js",
    "statements/if/S12.5_A1.1_T1.js",
    "statements/while/S12.6.2_A4_T1.js",
  ]

  @Test("runs unchanged upstream source", arguments: sources)
  func selectedUpstreamSourcePasses(_ relativePath: String) throws {
    let root = URL(filePath: #filePath)
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .deletingLastPathComponent()
    let url = root.appending(
      path: "agent/specs/ecma/test262/selected/test/language/\(relativePath)")
    let source = try String(contentsOf: url, encoding: .utf8)
    let context = JSContext()
    installAssertHarness(in: context)
    _ = try context.evaluate(source)
  }

  @Test("assert.sameValue matches Test262 NaN and signed-zero semantics")
  func assertionHarnessUsesSameValue() throws {
    let context = JSContext()
    installAssertHarness(in: context)
    _ = try context.evaluate("assert.sameValue(NaN, NaN); assert.sameValue(+0, 0)")
    #expect(throws: JSError.self) { try context.evaluate("assert.sameValue(-0, +0)") }
  }

  private func installAssertHarness(in context: JSContext) {
    let assert = JSObject()
    assert.defineHostFunction("sameValue") { arguments in
      guard arguments.count >= 2 else { throw JSError.host("assert.sameValue requires two values") }
      guard sameValue(arguments[0], arguments[1]) else {
        let message = arguments.count > 2 ? arguments[2].description : "values differ"
        throw JSError.host("Test262 assertion failed: \(message)")
      }
      return .undefined
    }
    context.setGlobal("assert", value: .object(assert))
  }

  private func sameValue(_ left: JSValue, _ right: JSValue) -> Bool {
    switch (left, right) {
    case (.undefined, .undefined), (.null, .null): return true
    case (.boolean(let a), .boolean(let b)): return a == b
    case (.string(let a), .string(let b)): return a == b
    case (.number(let a), .number(let b)):
      if a.isNaN && b.isNaN { return true }
      if a == 0 && b == 0 { return a.sign == b.sign }
      return a == b
    case (.object(let a), .object(let b)): return a === b
    default: return false
    }
  }
}
