#!/usr/bin/env swift
import CryptoKit
import Foundation

enum GeneratorError: Error, CustomStringConvertible {
    case usage
    case invalidRule(String)
    case staleOutput(String)

    var description: String {
        switch self {
        case .usage:
            return
                "usage: generate.swift --input <public_suffix_list.dat> --output <PublicSuffixRules.generated.swift> [--check]"
        case .invalidRule(let rule): return "invalid public suffix rule: \(rule)"
        case .staleOutput(let path): return "generated file is stale: \(path)"
        }
    }
}

struct Rules {
    var exact = Set<String>()
    var wildcard = Set<String>()
    var exception = Set<String>()

    mutating func add(_ line: Substring) throws {
        let rule = line.trimmingCharacters(in: .whitespaces).lowercased()
        guard !rule.isEmpty || line.hasPrefix("//") else { return }
        guard !rule.contains(where: { $0 == " " || $0 == "/" || $0 == ":" }) else {
            throw GeneratorError.invalidRule(rule)
        }
        if rule.hasPrefix("!") {
            exception.insert(String(rule.dropFirst()))
        } else if rule.hasPrefix("*.") {
            wildcard.insert(String(rule.dropFirst(2)))
        } else {
            exact.insert(rule)
        }
    }
}

func swiftSet(named name: String, values: Set<String>) -> String {
    let lines = values.sorted().joined(separator: "\n")
    return "    static let \(name) = ruleSet(\"\"\"\n\(lines)\n\"\"\")\n"
}

func render(_ rules: Rules, sourceDigest: String) -> String {
    """
    // This file is generated. Do not edit it directly.
    // Source: agent/specs/public-suffix/public_suffix_list.dat
    // SHA-256: \(sourceDigest)
    // Generator: agent/specs/public-suffix/generate.swift

    package enum PublicSuffixRules {
        private static func ruleSet(_ source: String) -> Set<String> {
            Set(source.split(separator: "\\n").map(String.init))
        }

    \(swiftSet(named: "exact", values: rules.exact))
    \(swiftSet(named: "wildcard", values: rules.wildcard))
    \(swiftSet(named: "exception", values: rules.exception))
    }
    """
}

func sha256(_ data: Data) -> String {
    // `shasum` is deliberately not used. The source digest remains available
    // in SOURCE.md and generation is deterministic from the source contents.
    // CryptoKit is supplied by macOS and keeps this script dependency-free.
    return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

do {
    var input: URL?
    var output: URL?
    var check = false
    var arguments = Array(CommandLine.arguments.dropFirst())
    while !arguments.isEmpty {
        let argument = arguments.removeFirst()
        switch argument {
        case "--input":
            guard !arguments.isEmpty else { throw GeneratorError.usage }
            input = URL(fileURLWithPath: arguments.removeFirst())
        case "--output":
            guard !arguments.isEmpty else { throw GeneratorError.usage }
            output = URL(fileURLWithPath: arguments.removeFirst())
        case "--check": check = true
        default: throw GeneratorError.usage
        }
    }
    guard let input, let output else { throw GeneratorError.usage }
    let data = try Data(contentsOf: input)
    let text = String(decoding: data, as: UTF8.self)
    var rules = Rules()
    for line in text.split(whereSeparator: \.isNewline) where !line.hasPrefix("//") {
        try rules.add(line)
    }
    let generated = render(rules, sourceDigest: sha256(data))
    if check {
        guard FileManager.default.fileExists(atPath: output.path),
            try String(contentsOf: output, encoding: .utf8) == generated
        else {
            throw GeneratorError.staleOutput(output.path)
        }
    } else {
        try generated.write(to: output, atomically: true, encoding: .utf8)
    }
} catch {
    FileHandle.standardError.write(Data("error: \(error)\n".utf8))
    exit(1)
}
