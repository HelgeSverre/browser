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

    @Test("official Core binary cases keep their bytes, source, and outcomes")
    func coreBinaryFraming() throws {
        let sources = try loadSources()
        for testCase in Self.cases {
            guard let source = sources[testCase.source],
                let range = source.range(of: testCase.sourceFragment)
            else {
                throw CorpusFailure.missingSource(testCase.name)
            }
            try verify(testCase, bytes: try moduleBytes(from: String(source[range])))
        }

        #expect(Self.cases.count == 7)
        #expect(Self.cases.filter(\.isSupported).count == 7)
        #expect(Self.cases.filter { !$0.isSupported }.isEmpty)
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

    private func verify(_ testCase: CoreCase, bytes: [UInt8]) throws {
        switch testCase.outcome {
        case .accepts(let sections):
            let module = try WebAssemblyModule(bytes: bytes)
            guard module.sections == sections else {
                throw CorpusFailure.unexpectedSections(testCase.name, module.sections)
            }
        case .rejects(let expected):
            do {
                _ = try WebAssemblyModule(bytes: bytes)
            } catch let actual as WebAssemblyBinaryError {
                guard actual == expected else {
                    throw CorpusFailure.unexpectedError(testCase.name, expected, actual)
                }
                return
            }
            throw CorpusFailure.unexpectedSuccess(testCase.name)
        }
    }

    /// The selected upstream expressions use only quoted byte strings. Decode
    /// those literals directly so the test executes the pinned input rather
    /// than a copy transcribed into Swift.
    private func moduleBytes(from expression: String) throws -> [UInt8] {
        let characters = Array(expression)
        var bytes: [UInt8] = []
        var index = 0
        var foundLiteral = false

        while index < characters.count {
            guard characters[index] == "\"" else {
                index += 1
                continue
            }
            foundLiteral = true
            index += 1
            while index < characters.count, characters[index] != "\"" {
                if characters[index] == "\\" {
                    guard index + 2 < characters.count,
                        let high = characters[index + 1].hexDigitValue,
                        let low = characters[index + 2].hexDigitValue
                    else {
                        throw CorpusFailure.invalidLiteral(expression)
                    }
                    bytes.append(UInt8(high * 16 + low))
                    index += 3
                } else {
                    guard characters[index].isASCII, let byte = characters[index].asciiValue else {
                        throw CorpusFailure.invalidLiteral(expression)
                    }
                    bytes.append(byte)
                    index += 1
                }
            }
            guard index < characters.count else { throw CorpusFailure.invalidLiteral(expression) }
            index += 1
        }

        guard foundLiteral else { throw CorpusFailure.invalidLiteral(expression) }
        return bytes
    }

    private struct CoreCase {
        enum Outcome {
            case accepts([WebAssemblySection])
            case rejects(WebAssemblyBinaryError)
        }

        let name: String
        let source: String
        let sourceFragment: String
        let outcome: Outcome
        let isSupported: Bool
    }

    private enum CorpusFailure: Error, CustomStringConvertible {
        case missingSource(String)
        case unexpectedSections(String, [WebAssemblySection])
        case unexpectedError(String, WebAssemblyBinaryError, WebAssemblyBinaryError)
        case unexpectedSuccess(String)
        case invalidLiteral(String)

        var description: String {
            switch self {
            case .missingSource(let name): "Missing pinned source for \(name)"
            case .unexpectedSections(let name, let sections): "\(name) produced \(sections)"
            case .unexpectedError(let name, let expected, let actual):
                "\(name): expected \(expected), got \(actual)"
            case .unexpectedSuccess(let name): "\(name) unexpectedly decoded"
            case .invalidLiteral(let expression): "Invalid binary string literal: \(expression)"
            }
        }
    }

    private static let cases: [CoreCase] = [
        .init(
            name: "empty module",
            source: "binary.wast",
            sourceFragment: #"(module binary "\00asm\01\00\00\00")"#,
            outcome: .accepts([]),
            isSupported: true
        ),
        .init(
            name: "non-minimal custom-section length",
            source: "binary-leb128.wast",
            sourceFragment: #"""
                (module binary
                  "\00asm" "\01\00\00\00"
                  "\00"                                ;; custom section
                  "\8a\00"                             ;; section size 10, encoded with 2 bytes
                  "\01"                                ;; name byte count
                  "1"                                  ;; name
                  "23456789"                           ;; sequence of bytes
                )
                """#,
            outcome: .accepts([.init(id: .custom, payloadRange: 11..<21)]),
            isSupported: true
        ),
        .init(
            name: "invalid magic",
            source: "binary.wast",
            sourceFragment:
                #"(module binary "\00ASM\01\00\00\00")"#,
            outcome: .rejects(.invalidMagic),
            isSupported: true
        ),
        .init(
            name: "unknown version",
            source: "binary.wast",
            sourceFragment:
                #"(module binary "\00asm\00\00\00\00")"#,
            outcome: .rejects(.unsupportedVersion([0, 0, 0, 0])),
            isSupported: true
        ),
        .init(
            name: "unknown section identifier",
            source: "binary.wast",
            sourceFragment:
                #"(module binary "\00asm" "\01\00\00\00" "\0e\01\00")"#,
            outcome: .rejects(.unknownSectionID(14)),
            isSupported: true
        ),
        .init(
            name: "overlong section-size integer",
            source: "binary-leb128.wast",
            sourceFragment: #"""
                (module binary
                    "\00asm" "\01\00\00\00"
                    "\00"                                ;; custom section
                    "\83\80\80\80\80\00"                 ;; section size 3 with one byte too many
                    "\01"                                ;; name byte count
                    "1"                                  ;; name
                    "2"                                  ;; sequence of bytes
                  )
                """#,
            outcome: .rejects(.unsignedLEB32TooLong),
            isSupported: true
        ),
        .init(
            name: "overflowing section-size integer",
            source: "binary-leb128.wast",
            sourceFragment: #"""
                (module binary
                    "\00asm" "\01\00\00\00"
                    "\00"                                ;; custom section
                    "\83\80\80\80\10"                    ;; section size 3 with unused bits set
                    "\01"                                ;; name byte count
                    "1"                                  ;; name
                    "2"                                  ;; sequence of bytes
                  )
                """#,
            outcome: .rejects(.unsignedLEB32Overflow),
            isSupported: true
        ),
    ]
}
