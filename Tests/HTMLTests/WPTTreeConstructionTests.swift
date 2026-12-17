import DOM
import Foundation
import HTML
import Testing

@Suite("Pinned WPT tree-construction pilot")
struct WPTTreeConstructionTests {
    @Test("implemented corpus cases match the upstream tree")
    func implementedCases() throws {
        let pilot = try loadPilot()
        let fixtures = try loadFixtures(named: Set(pilot.map(\.fixture)))

        for entry in pilot where entry.status == .implemented {
            let cases = try #require(fixtures[entry.fixture])
            for index in entry.indices {
                let testCase = try #require(cases[safe: index])
                let actual = serialize(
                    HTMLParser.parse(testCase.source, scriptingEnabled: testCase.scriptingEnabled)
                )
                #expect(actual == testCase.expected, "\(entry.fixture) case \(index)")
            }
        }
    }

    @Test("known unsupported corpus cases remain visible")
    func knownUnsupportedCases() throws {
        let pilot = try loadPilot()
        let fixtures = try loadFixtures(named: Set(pilot.map(\.fixture)))

        for entry in pilot where entry.status == .knownUnsupported {
            let cases = try #require(fixtures[entry.fixture])
            for index in entry.indices {
                let testCase = try #require(cases[safe: index])
                let actual = serialize(
                    HTMLParser.parse(testCase.source, scriptingEnabled: testCase.scriptingEnabled)
                )
                #expect(actual != testCase.expected, "\(entry.fixture) case \(index): \(entry.reason)")
            }
        }
    }
}

private struct PilotEntry: Decodable {
    let fixture: String
    let indices: [Int]
    let status: Status
    let reason: String

    enum Status: String, Decodable {
        case implemented
        case knownUnsupported
    }
}

private struct TreeCase {
    let source: String
    let expected: [String]
    let scriptingEnabled: Bool
}

private func loadPilot() throws -> [PilotEntry] {
    let data = try Data(contentsOf: specificationURL(named: "pilot.json"))
    return try JSONDecoder().decode([PilotEntry].self, from: data)
}

private func loadFixtures(named names: Set<String>) throws -> [String: [TreeCase]] {
    try Dictionary(
        uniqueKeysWithValues: names.map { name in
            let contents = try String(contentsOf: specificationURL(named: name), encoding: .utf8)
            return (name, parseCases(contents))
        }
    )
}

private func specificationURL(named fileName: String) -> URL {
    let sourceDirectory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    return
        sourceDirectory
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appending(path: "agent/specs/html/wpt")
        .appending(path: fileName)
}

private func parseCases(_ contents: String) -> [TreeCase] {
    let lines = contents.components(separatedBy: "\n")
    var result: [TreeCase] = []
    var index = 0

    while index < lines.count {
        guard lines[index] == "#data" else {
            index += 1
            continue
        }
        index += 1
        var source: [String] = []
        while index < lines.count, lines[index] != "#errors" {
            source.append(lines[index])
            index += 1
        }
        var scriptingEnabled = true
        while index < lines.count, lines[index] != "#document" {
            if lines[index] == "#script-off" { scriptingEnabled = false }
            if lines[index] == "#script-on" { scriptingEnabled = true }
            index += 1
        }
        guard index < lines.count else { break }
        index += 1

        var expected: [String] = []
        while index < lines.count, !lines[index].isEmpty, lines[index] != "#data" {
            if lines[index].hasPrefix("| ") {
                let line = String(lines[index].dropFirst(2))
                expected.append(line)
            } else if !expected.isEmpty {
                // WPT's tree format carries literal newlines in text/comment
                // data as continuation lines without another `| ` prefix.
                expected[expected.count - 1] += "\n" + lines[index]
            }
            index += 1
        }
        result.append(
            TreeCase(
                source: source.joined(separator: "\n"),
                expected: expected,
                scriptingEnabled: scriptingEnabled
            )
        )
    }
    return result
}

private func serialize(_ document: Node) -> [String] {
    var result: [String] = []
    for child in document.children {
        serialize(child, indent: "", into: &result)
    }
    return result
}

private func serialize(_ node: Node, indent: String, into result: inout [String]) {
    switch node.tag {
    case "#doctype":
        result.append("\(indent)<!DOCTYPE \(node.data)>")
    case "#text":
        result.append("\(indent)\"\(node.data)\"")
    case "#comment":
        result.append("\(indent)<!-- \(node.data) -->")
    default:
        result.append("\(indent)<\(wptName(for: node))>")
        for key in node.attributes.keys.sorted() {
            result.append("\(indent)  \(key)=\"\(node.attributes[key] ?? "")\"")
        }
        for child in node.children {
            serialize(child, indent: indent + "  ", into: &result)
        }
    }
}

private func wptName(for node: Node) -> String {
    switch node.namespace {
    case .html:
        return node.tag
    case .svg:
        let localName = node.tag == "foreignobject" ? "foreignObject" : node.tag
        return "svg \(localName)"
    case .mathML:
        return "math \(node.tag)"
    case .other(let uri):
        return (uri.map { $0 + " " } ?? "") + node.qualifiedName
    }
}

extension Array {
    fileprivate subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
