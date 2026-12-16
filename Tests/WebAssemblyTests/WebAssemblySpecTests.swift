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

    @Test("official Core binary declarations report framing coverage")
    func coreBinaryFraming() throws {
        let declarations = try loadSources().flatMap { try WASTParser.forms(in: $0.value) }
        let cases = try declarations.compactMap(FramingCase.init(declaration:))
        let coverage = Coverage(cases)

        for testCase in cases {
            guard let expectation = testCase.expectation else { continue }
            try verify(expectation, bytes: testCase.bytes, name: testCase.name)
        }

        #expect(coverage.supported > 0, Comment(rawValue: coverage.description))
        #expect(coverage.skipped > 0, Comment(rawValue: coverage.description))
        #expect(
            coverage.total == coverage.supported + coverage.skipped,
            Comment(rawValue: coverage.description)
        )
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

    private func loadSources() throws -> [String: String] {
        try ["binary.wast", "binary-leb128.wast"].reduce(into: [:]) { sources, name in
            sources[name] = try String(contentsOf: Self.root.appending(path: name), encoding: .utf8)
        }
    }

    private func verify(_ expectation: FramingExpectation, bytes: [UInt8], name: String) throws {
        switch expectation {
        case .accepts:
            _ = try WebAssemblyModule(bytes: bytes)
        case .rejects(let expected):
            do {
                _ = try WebAssemblyModule(bytes: bytes)
            } catch let actual as WebAssemblyBinaryError {
                guard actual == expected else {
                    throw CorpusFailure.unexpectedError(name, expected, actual)
                }
                return
            }
            throw CorpusFailure.unexpectedSuccess(name)
        }
    }

    private enum FramingExpectation {
        case accepts
        case rejects(WebAssemblyBinaryError)
    }

    private enum SkipReason: String {
        case payloadGrammar
        case validation
        case instantiation
        case execution
        case otherAssertion
    }

    private struct FramingCase {
        let name: String
        let bytes: [UInt8]
        let expectation: FramingExpectation?
        let skipReason: SkipReason?

        init?(declaration: WASTExpression) throws {
            if declaration.head == "module", declaration.isBinaryModule {
                name = "module binary"
                bytes = try declaration.binaryBytes()
                expectation = .accepts
                skipReason = nil
                return
            }

            guard declaration.head.hasPrefix("assert_"),
                let module = try declaration.nestedForms().first(where: { $0.isBinaryModule })
            else {
                return nil
            }

            name = declaration.head
            bytes = try module.binaryBytes()
            guard declaration.head == "assert_malformed" else {
                expectation = nil
                skipReason =
                    switch declaration.head {
                    case "assert_invalid": .validation
                    case "assert_unlinkable": .instantiation
                    case "assert_trap", "assert_exhaustion": .execution
                    default: .otherAssertion
                    }
                return
            }

            if let expected = try Self.framingError(message: declaration.lastStringLiteral(), bytes: bytes) {
                expectation = .rejects(expected)
                skipReason = nil
            } else {
                expectation = nil
                skipReason = .payloadGrammar
            }
        }

        private static func framingError(message: String?, bytes: [UInt8]) -> WebAssemblyBinaryError? {
            switch message {
            case "magic header not detected" where bytes.count >= 8:
                return .invalidMagic
            case "unknown binary version" where bytes.count >= 8:
                return .unsupportedVersion(Array(bytes[4..<8]))
            case "malformed section id" where bytes.count > 8:
                return .unknownSectionID(bytes[8])
            case "integer representation too long":
                return firstSectionLengthError(in: bytes) == .unsignedLEB32TooLong
                    ? .unsignedLEB32TooLong : nil
            case "integer too large":
                return firstSectionLengthError(in: bytes) == .unsignedLEB32Overflow
                    ? .unsignedLEB32Overflow : nil
            default:
                return nil
            }
        }

        private static func firstSectionLengthError(in bytes: [UInt8]) -> WebAssemblyBinaryError? {
            guard bytes.count > 9,
                Array(bytes.prefix(8)) == [0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00],
                WebAssemblySectionID(rawValue: bytes[8]) != nil
            else {
                return nil
            }

            for index in 0..<5 where 9 + index < bytes.count {
                let byte = bytes[9 + index]
                if index == 4, byte & 0x7f > 0x0f {
                    return .unsignedLEB32Overflow
                }
                if byte & 0x80 == 0 {
                    return nil
                }
                if index == 4 {
                    return .unsignedLEB32TooLong
                }
            }
            return nil
        }
    }

    private struct Coverage: CustomStringConvertible {
        let total: Int
        let supported: Int
        let skipped: Int
        let skippedByReason: [SkipReason: Int]

        init(_ cases: [FramingCase]) {
            total = cases.count
            supported = cases.count(where: { $0.expectation != nil })
            skipped = total - supported
            skippedByReason = Dictionary(grouping: cases.compactMap(\.skipReason), by: \.self)
                .mapValues(\.count)
        }

        var description: String {
            let reasons =
                skippedByReason
                .sorted { $0.key.rawValue < $1.key.rawValue }
                .map { "\($0.key.rawValue)=\($0.value)" }
                .joined(separator: ", ")
            return
                "supported \(supported), skipped \(skipped) [\(reasons)] of \(total) parsed binary declarations"
        }
    }

    private enum CorpusFailure: Error, CustomStringConvertible {
        case unexpectedError(String, WebAssemblyBinaryError, WebAssemblyBinaryError)
        case unexpectedSuccess(String)

        var description: String {
            switch self {
            case .unexpectedError(let name, let expected, let actual):
                "\(name): expected \(expected), got \(actual)"
            case .unexpectedSuccess(let name): "\(name) unexpectedly decoded"
            }
        }
    }
}

private struct WASTExpression {
    let raw: String
    let head: String

    var isBinaryModule: Bool {
        var scanner = WASTScanner(raw)
        guard scanner.nextAtom() == "module" else { return false }
        let next = scanner.nextAtom()
        return next == "binary" || (next?.hasPrefix("$") == true && scanner.nextAtom() == "binary")
    }

    func nestedForms() throws -> [WASTExpression] {
        try WASTParser.forms(in: String(raw.dropFirst()))
    }

    func lastStringLiteral() throws -> String? {
        var scanner = WASTScanner(raw)
        return try scanner.stringLiterals().last
    }

    func binaryBytes() throws -> [UInt8] {
        var scanner = WASTScanner(raw)
        return try scanner.stringLiterals().flatMap { literal in
            try WASTScanner.decodeBytes(in: literal)
        }
    }
}

private enum WASTParser {
    static func forms(in source: String) throws -> [WASTExpression] {
        let characters = Array(source)
        var scanner = WASTScanner(characters)
        var forms: [WASTExpression] = []

        while scanner.index < characters.count {
            scanner.skipTrivia()
            guard scanner.index < characters.count else { break }
            guard characters[scanner.index] == "(" else {
                if characters[scanner.index] == ")" {
                    scanner.index += 1
                } else {
                    scanner.skipToken()
                }
                continue
            }
            let start = scanner.index
            try scanner.skipForm()
            let raw = String(characters[start..<scanner.index])
            var headScanner = WASTScanner(raw)
            guard let head = headScanner.nextAtom() else { throw WASTFailure.malformedExpression }
            forms.append(.init(raw: raw, head: head))
        }
        return forms
    }
}

private struct WASTScanner {
    let characters: [Character]
    var index = 0

    init(_ source: String) {
        characters = Array(source)
    }

    init(_ characters: [Character]) {
        self.characters = characters
    }

    mutating func nextAtom() -> String? {
        skipTrivia()
        if index < characters.count, characters[index] == "(" { index += 1 }
        skipTrivia()
        guard index < characters.count, characters[index] != ")", characters[index] != "\"" else {
            return nil
        }
        let start = index
        skipToken()
        return String(characters[start..<index])
    }

    mutating func stringLiterals() throws -> [String] {
        var literals: [String] = []
        while index < characters.count {
            skipTrivia()
            guard index < characters.count else { break }
            if characters[index] == "\"" {
                literals.append(try readStringLiteral())
            } else {
                index += 1
            }
        }
        return literals
    }

    mutating func skipTrivia() {
        while index < characters.count {
            if characters[index].isWhitespace {
                index += 1
            } else if characters[index] == ";", index + 1 < characters.count, characters[index + 1] == ";" {
                index += 2
                while index < characters.count, characters[index] != "\n" { index += 1 }
            } else {
                return
            }
        }
    }

    mutating func skipToken() {
        while index < characters.count, !characters[index].isWhitespace, characters[index] != "(",
            characters[index] != ")"
        {
            index += 1
        }
    }

    mutating func skipForm() throws {
        var depth = 0
        repeat {
            guard index < characters.count else { throw WASTFailure.malformedExpression }
            if characters[index] == "\"" {
                _ = try readStringLiteral()
            } else if characters[index] == ";", index + 1 < characters.count, characters[index + 1] == ";" {
                skipTrivia()
            } else {
                if characters[index] == "(" { depth += 1 }
                if characters[index] == ")" { depth -= 1 }
                index += 1
            }
        } while depth > 0
    }

    mutating func readStringLiteral() throws -> String {
        guard index < characters.count, characters[index] == "\"" else {
            throw WASTFailure.malformedExpression
        }
        index += 1
        let start = index
        while index < characters.count, characters[index] != "\"" {
            if characters[index] == "\\" {
                guard index + 2 < characters.count else {
                    throw WASTFailure.invalidLiteral(String(characters[start..<index]))
                }
                index += 3
            } else {
                index += 1
            }
        }
        guard index < characters.count else { throw WASTFailure.malformedExpression }
        let literal = String(characters[start..<index])
        index += 1
        return literal
    }

    static func decodeBytes(in literal: String) throws -> [UInt8] {
        let characters = Array(literal)
        var bytes: [UInt8] = []
        var index = 0
        while index < characters.count {
            if characters[index] == "\\" {
                guard index + 2 < characters.count,
                    let high = characters[index + 1].hexDigitValue,
                    let low = characters[index + 2].hexDigitValue
                else {
                    throw WASTFailure.invalidLiteral(literal)
                }
                bytes.append(UInt8(high * 16 + low))
                index += 3
            } else {
                guard characters[index].isASCII, let byte = characters[index].asciiValue else {
                    throw WASTFailure.invalidLiteral(literal)
                }
                bytes.append(byte)
                index += 1
            }
        }
        return bytes
    }
}

private enum WASTFailure: Error {
    case invalidLiteral(String)
    case malformedExpression
}
