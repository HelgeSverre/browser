import CryptoKit
import Foundation
import Testing

@testable import WebAssembly

@Suite("Pinned WebAssembly Core binary cases")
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
        while let test = try scanner.next() {
            let context = Comment(rawValue: "\(file):\(test.line) \(test.assertion)")
            let result = try test.validate()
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
                // The sole invalid module requires indexed heap types. Check s33 decoding
                // without counting an unsupported proposal as an "unknown type" diagnosis.
                #expect(message == "unknown type", context)
                let type = WebAssemblyValueType.reference(
                    .init(isNullable: true, heapType: .indexed(0x8000_0000))
                )
                #expect(result == .validation(.unsupportedType(type)), context)
                coverage.unsupported += 1
            }
        }

        let expected =
            file == "binary.wast"
            ? Coverage(valid: 20, framing: 57, malformedPayload: 51, unsupported: 1)
            : Coverage(valid: 33, framing: 15, malformedPayload: 43, unsupported: 0)
        #expect(coverage == expected)
    }

    private struct Coverage: Equatable {
        var valid = 0
        var framing = 0
        var malformedPayload = 0
        var unsupported = 0
    }

    @Test("pinned Core inputs retain their upstream digests")
    func inputIntegrity() throws {
        let expected = [
            "binary.wast": "4c5c5ff0a23fdeae9ca860b6f0525a86db452088bf619329ba15a0ef14937f16",
            "binary-leb128.wast": "785c4cbd50e3076200a8e7571cb6dc9cacd37009276fcfee633a7454368b6f61",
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

    func validate() throws -> Outcome {
        // Locals are run-length encoded. Allow these two tiny modules to reach
        // the Core u32 overflow check before the implementation's resource cap.
        var limits = WebAssemblyDecodingLimits.default
        if case .malformed("too many locals") = assertion {
            limits = .init(maximumVectorLength: Int(UInt32.max) + 2)
        }
        let module: WebAssemblyModule
        do {
            module = try WebAssemblyModule(bytes: bytes, limits: limits)
        } catch let error as WebAssemblyBinaryError {
            return .framing(error)
        }
        do {
            _ = try module.validate()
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

/// The pins contain only binary modules, optionally wrapped in an assertion.
/// Reject new script forms, including nonbinary modules, instead of skipping them.
private struct WASTScanner {
    var input: Substring
    var line = 1

    enum Failure: Error {
        case unexpectedToken(line: Int)
        case invalidLiteral(line: Int)
    }

    mutating func next() throws -> BinaryCase? {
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

    private mutating func consume(_ character: Character) throws {
        guard input.first == character else { throw Failure.unexpectedToken(line: line) }
        input.removeFirst()
        skipTrivia()
    }

    private mutating func atom() -> Substring {
        let token = input.prefix { !$0.isWhitespace && $0 != "(" && $0 != ")" && $0 != "\"" }
        input = input[token.endIndex...]
        skipTrivia()
        return token
    }

    private mutating func literal() throws -> [UInt8] {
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
