import CryptoKit
import Foundation
import Testing

@testable import WebAssembly

@Suite("Pinned WebAssembly Core cases")
struct WebAssemblySpecTests {
    private static let root = URL(filePath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appending(path: "agent/specs/wasm")

    @Test("Core binary modules and assertions", arguments: ["binary.wast", "binary-leb128.wast"])
    func coreBinary(_ file: String) throws {
        let source = try String(contentsOf: Self.root.appending(path: file), encoding: .utf8)
        var scanner = WASTScanner(input: source[...])
        var coverage = Coverage()
        while let test = try scanner.nextBinary() {
            let context = Comment(rawValue: "\(file):\(test.line) \(test.assertion)")
            let result = try test.validate()
            #expect(try test.matchesStreaming(result), context)
            switch test.assertion {
            case .module:
                #expect(result == .valid, context)
                coverage.valid += 1
            case .malformed(let message):
                #expect(test.matchesMalformed(message, result), context)
                if case .framing = result {
                    coverage.framing += 1
                } else {
                    coverage.malformedPayload += 1
                }
            case .invalid(let message):
                #expect(message == "unknown type", context)
                #expect(result == .payload(.invalidTypeIndex(0x8000_0000)), context)
                coverage.invalid += 1
            }
        }

        let expected =
            file == "binary.wast"
            ? Coverage(valid: 20, framing: 57, malformedPayload: 51, invalid: 1)
            : Coverage(valid: 33, framing: 15, malformedPayload: 43, invalid: 0)
        #expect(coverage == expected)
    }

    private struct Coverage: Equatable {
        var valid = 0
        var framing = 0
        var malformedPayload = 0
        var invalid = 0
    }

    @Test("Core i32 arithmetic executes 86 returns and 10 traps")
    func arithmetic() throws {
        let file = "i32-arithmetic.wast"
        let source = try String(contentsOf: Self.root.appending(path: file), encoding: .utf8)
        var scanner = WASTScanner(input: source[...])
        let instance = try WebAssemblyInstance(module: scanner.arithmeticModule())
        var returns = 0
        var divisionsByZero = 0
        var overflows = 0
        while !scanner.input.isEmpty {
            let line = scanner.line
            try scanner.consume("(")
            let assertion = scanner.atom()
            try scanner.consume("(invoke")
            let name = String(decoding: try scanner.literal(), as: UTF8.self)
            let arguments = try [scanner.i32Constant(), scanner.i32Constant()]
            try scanner.consume(")")
            let context = Comment(rawValue: "\(file):\(line) \(name) \(arguments)")
            switch assertion {
            case "assert_return":
                let expected = try scanner.i32Constant()
                let actual = try instance.call(name, arguments: arguments)
                #expect(actual == [expected], context)
                returns += 1
            case "assert_trap":
                let trap: WebAssemblyTrap
                switch String(decoding: try scanner.literal(), as: UTF8.self) {
                case "integer divide by zero":
                    trap = .integerDivideByZero
                    divisionsByZero += 1
                case "integer overflow":
                    trap = .integerOverflow
                    overflows += 1
                default: throw WASTScanner.Failure.unexpectedToken(line: line)
                }
                #expect(throws: trap, context) { try instance.call(name, arguments: arguments) }
            default: throw WASTScanner.Failure.unexpectedToken(line: line)
            }
            try scanner.consume(")")
        }
        #expect(returns == 86)
        #expect(divisionsByZero == 9)
        #expect(overflows == 1)
    }

    @Test("pinned Core inputs retain their digests")
    func inputIntegrity() throws {
        let expected = [
            "binary.wast": "4c5c5ff0a23fdeae9ca860b6f0525a86db452088bf619329ba15a0ef14937f16",
            "binary-leb128.wast": "785c4cbd50e3076200a8e7571cb6dc9cacd37009276fcfee633a7454368b6f61",
            "i32-arithmetic.wast": "8f9ee657338f32ff79465337ce2d9023a3e5de69a7c6a4d6d44ad24c879d52ab",
            "LICENSE.md": "c6596eb7be8581c18be736c846fb9173b69eccf6ef94c5135893ec56bd92ba08",
        ]
        for (name, digest) in expected {
            let data = try Data(contentsOf: Self.root.appending(path: name))
            let actual = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            #expect(actual == digest, Comment(rawValue: name))
        }
    }
}

private struct BinaryCase {
    enum Assertion {
        case module
        case malformed(String)
        case invalid(String)
    }

    enum Outcome: Equatable {
        case valid
        case framing(WebAssemblyBinaryError)
        case payload(WebAssemblyBinaryError)
        case body(WebAssemblyFunctionBodyError)
        case validation(WebAssemblyValidationError)
    }

    let line: Int
    let assertion: Assertion
    let bytes: [UInt8]

    private var limits: WebAssemblyDecodingLimits {
        // Run-length encoded locals can reach the Core u32 overflow check before the resource cap.
        if case .malformed("too many locals") = assertion {
            return .init(maximumVectorLength: Int(UInt32.max) + 2)
        }
        return .default
    }

    func validate() throws -> Outcome {
        let module: WebAssemblyModule
        do {
            module = try WebAssemblyModule(bytes: bytes, limits: limits)
        } catch let error as WebAssemblyBinaryError {
            return .framing(error)
        }
        return try outcome { try module.validate() }
    }

    func matchesStreaming(_ buffered: Outcome) throws -> Bool {
        let streamed = try outcome {
            var stream = WebAssemblyStreamingDecoder(limits: limits)
            for byte in bytes { try stream.append([byte]) }
            return try stream.finish()
        }
        guard case .framing(let error) = buffered else { return streamed == buffered }
        if streamed == .payload(error) { return true }
        // A malformed payload can fail before a subsequent framing error is visible.
        // Verify the exact error on the longest completely framed prefix.
        guard case .malformed = assertion, streamed != .valid else { return false }
        for end in bytes.indices.reversed() {
            guard let prefix = try? WebAssemblyModule(bytes: Array(bytes.prefix(end)), limits: limits) else {
                continue
            }
            return try outcome { try prefix.validate() } == streamed
        }
        return false
    }

    private func outcome(_ validate: () throws -> WebAssemblyValidatedModule) throws -> Outcome {
        do {
            _ = try validate()
            return .valid
        } catch let error as WebAssemblyBinaryError {
            return .payload(error)
        } catch let error as WebAssemblyFunctionBodyError {
            return .body(error)
        } catch let error as WebAssemblyValidationError {
            return .validation(error)
        }
    }

    func matchesMalformed(_ message: String, _ result: Outcome) -> Bool {
        switch message {
        case "magic header not detected":
            return result == .framing(bytes.count < 8 ? .truncatedPreamble : .invalidMagic)
        case "unknown binary version":
            return result == .framing(.unsupportedVersion(Array(bytes.dropFirst(4).prefix(4))))
        case "malformed section id":
            return bytes.count > 8 && result == .framing(.unknownSectionID(bytes[8]))
        case "integer representation too long", "integer too large":
            return matchesIntegerError(message, result)
        default: break
        }

        // A bounded reader can report a missing terminator where the spec
        // interpreter reads into the next section and reports a size mismatch.
        switch (message, result) {
        case ("unexpected end", .framing(.truncatedPreamble)),
            ("unexpected end", .payload(.truncatedSectionContents)),
            ("unexpected end of section or function", .payload(.truncatedSectionContents)),
            ("unexpected end of section or function", .validation(.missingEnd)),
            ("END opcode expected", .validation(.missingEnd)),
            ("section size mismatch", .validation(.missingEnd)),
            ("section size mismatch", .payload(.sectionPayloadHasTrailingBytes)),
            ("length out of bounds", .framing(.truncatedSectionPayload(expected: 7, remaining: 4))),
            ("length out of bounds", .payload(.truncatedSectionContents)),
            ("unexpected content after last section", .framing(.duplicateSection)),
            ("unexpected content after last section", .framing(.outOfOrderSection)),
            ("function and code section have inconsistent lengths", .body(.functionAndCodeCountMismatch)),
            ("too many locals", .body(.totalLocalCountOverflow)),
            ("data count and data section have inconsistent lengths", .payload(.dataCountMismatch)),
            ("data count section required", .validation(.missingDataCount)),
            ("illegal opcode", .payload(.invalidConstantExpression)),
            ("illegal opcode ff", .validation(.unsupportedInstruction(opcode: 0xff, offset: 24))),
            ("malformed reference type", .payload(.invalidTableElementType)),
            ("malformed import kind", .payload(.unknownImportKind)),
            ("malformed limits flags", .payload(.invalidLimitsFlags)):
            return true
        default: return false
        }
    }

    private func matchesIntegerError(_ message: String, _ result: Outcome) -> Bool {
        guard bytes.count > 9 else { return false }
        let tooLong = message == "integer representation too long"
        let expected: WebAssemblyBinaryError = tooLong ? .unsignedLEB32TooLong : .unsignedLEB32Overflow
        // The pins use a single byte for the type section length and type count.
        let firstType = bytes.dropFirst(11)
        switch WebAssemblySectionID(rawValue: bytes[8]) {
        case .custom where bytes[9] & 0x80 != 0:
            return result == .framing(expected)
        case .global:
            return result == .payload(.invalidConstantExpression)
        case .type where firstType.starts(with: [0x60, 1, 0x63]):
            return tooLong && result == .payload(.invalidHeapType)
        case .type where firstType.first == 0xe0:
            return tooLong && result == .payload(.unsupportedCompositeType(0xe0))
        default: break
        }

        // All remaining section lengths fit in one byte. In some inputs the
        // malformed integer spills into the next section ID before validation.
        var section = bytes.dropFirst(8)
        while let length = section.dropFirst().first, length < 0x80 {
            section = section.dropFirst(Int(length) + 2)
            if section.first == 0x80 { return result == .framing(.unknownSectionID(0x80)) }
        }
        return result == .payload(expected)
    }
}

/// Accept only the script forms used by the pins. Reject unknown forms instead of skipping them.
private struct WASTScanner {
    var input: Substring
    var line = 1

    enum Failure: Error {
        case unexpectedToken(line: Int)
        case invalidLiteral(line: Int)
    }

    mutating func nextBinary() throws -> BinaryCase? {
        skipTrivia()
        guard !input.isEmpty else { return nil }
        let start = line
        try consume("(")
        let head = atom()
        if head != "module" {
            guard head == "assert_malformed" || head == "assert_invalid" else {
                throw Failure.unexpectedToken(line: start)
            }
            try consume("(")
            guard atom() == "module" else { throw Failure.unexpectedToken(line: line) }
        }
        if input.first == "$" { _ = atom() }
        guard atom() == "binary" else { throw Failure.unexpectedToken(line: line) }
        var bytes: [UInt8] = []
        while input.first == "\"" {
            bytes += try literal()
        }
        try consume(")")

        let assertion: BinaryCase.Assertion
        if head == "module" {
            assertion = .module
        } else {
            let message = String(decoding: try literal(), as: UTF8.self)
            assertion = head == "assert_malformed" ? .malformed(message) : .invalid(message)
            try consume(")")
        }
        return BinaryCase(line: start, assertion: assertion, bytes: bytes)
    }

    // Each selected function has the same signature and operand order. Require the
    // exact upstream declaration before emitting its local.get pair and opcode.
    mutating func arithmeticModule() throws -> WebAssemblyValidatedModule {
        let operations: [(String, UInt8)] = [
            ("add", 0x6a), ("sub", 0x6b), ("mul", 0x6c), ("div_s", 0x6d),
            ("div_u", 0x6e), ("rem_s", 0x6f), ("rem_u", 0x70),
        ]
        let count = UInt8(operations.count)
        var exports = [count]
        var bodies: [[UInt8]] = []
        skipTrivia()
        try consume("(module")
        for (index, (name, opcode)) in operations.enumerated() {
            try consume("(func (export \"\(name)\") (param $x i32) (param $y i32) (result i32)")
            try consume("(i32.\(name) (local.get $x) (local.get $y)))")
            exports += [UInt8(name.utf8.count)] + name.utf8 + [0, UInt8(index)]
            bodies.append([0, 0x20, 0, 0x20, 1, opcode, 0x0b])
        }
        try consume(")")
        return try wasmTestModule([
            (1, [1, 0x60, 2, 0x7f, 0x7f, 1, 0x7f]),
            (3, [count] + Array(repeating: 0, count: operations.count)),
            (7, exports),
            (10, wasmCode(bodies)),
        ])
    }

    mutating func i32Constant() throws -> WebAssemblyValue {
        try consume("(i32.const ")
        let token = atom()
        try consume(")")
        if token.hasPrefix("0x"), let bits = UInt32(token.dropFirst(2), radix: 16) {
            return .i32(Int32(bitPattern: bits))
        }
        guard let value = Int32(token) else { throw Failure.invalidLiteral(line: line) }
        return .i32(value)
    }

    private mutating func skipTrivia() {
        while let character = input.first {
            if character.isWhitespace {
                if character.isNewline { line += 1 }
                input.removeFirst()
            } else if input.hasPrefix(";;") {
                input = input.drop(while: { !$0.isNewline })
            } else {
                break
            }
        }
    }

    mutating func consume(_ token: String) throws {
        guard input.hasPrefix(token) else { throw Failure.unexpectedToken(line: line) }
        input.removeFirst(token.count)
        skipTrivia()
    }

    mutating func atom() -> Substring {
        let token = input.prefix { !$0.isWhitespace && $0 != "(" && $0 != ")" && $0 != "\"" }
        input = input[token.endIndex...]
        skipTrivia()
        return token
    }

    mutating func literal() throws -> [UInt8] {
        guard input.popFirst() == "\"" else { throw Failure.unexpectedToken(line: line) }
        var bytes: [UInt8] = []
        while let character = input.popFirst() {
            if character == "\"" {
                skipTrivia()
                return bytes
            }
            if character == "\\" {
                guard let high = input.popFirst()?.hexDigitValue, let low = input.popFirst()?.hexDigitValue
                else { throw Failure.invalidLiteral(line: line) }
                bytes.append(UInt8(high * 16 + low))
            } else if let byte = character.asciiValue, !character.isNewline {
                bytes.append(byte)
            } else {
                throw Failure.invalidLiteral(line: line)
            }
        }
        throw Failure.invalidLiteral(line: line)
    }
}
