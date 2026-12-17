import Foundation

struct AtlasError: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

struct Page {
    let title: String
    let html: String
    let labels: [String]
    let probes: [[String]]
    let usesAhem: Bool

    // The fixture format reserves class names for matching source nodes across the two traces.
    init(_ source: String, css: String) throws {
        let link = #"<link rel="stylesheet" href="../common.css">"#
        guard let heading = source.firstMatch(of: /<title>([^<]+)<\/title>/), source.contains(link),
            !source.contains("class="), !source.contains("<script")
        else { throw AtlasError("Expected a static page with title, common.css and no classes") }
        title = String(heading.1)
        usesAhem = source.contains("Ahem")
        labels = source.matches(of: /<section title="([^"]+)"/).map { String($0.1) }
        var groups: [[String]] = []
        var markup = ""
        var start = source.startIndex
        for match in source.matches(of: /<(section|div|b|img|input|label|span)\b/) {
            let tag = String(match.1)
            if tag == "section" { groups.append([]) }
            guard !groups.isEmpty else { continue }
            let key = "p\(groups.count)_\(groups.last!.count)_\(tag)"
            groups[groups.count - 1].append(key)
            markup += source[start..<match.range.upperBound] + " class=\"\(key)\""
            start = match.range.upperBound
        }
        guard !groups.isEmpty, groups.count == labels.count, groups.allSatisfy({ $0.count > 1 }) else {
            throw AtlasError("Each strip needs a title and a probe")
        }
        probes = groups
        markup += source[start...]
        html = markup.replacingOccurrences(of: link, with: "<style>\(css)</style>")
    }
}

typealias Frames = [String: [Double]]

private struct Capture: Decodable {
    struct Snapshot: Decodable {
        struct Document: Decodable {
            struct Layout: Decodable {
                let nodeIndex: [Int]
                let bounds: [[Double]]
            }
            struct Nodes: Decodable { let attributes: [[Int]] }
            let layout: Layout
            let nodes: Nodes
        }
        let documents: [Document]
        let strings: [String]
    }
    let snapshot: Snapshot
}

func chromeFrames(_ file: URL) throws -> Frames {
    let snapshot = try JSONDecoder().decode(Capture.self, from: Data(contentsOf: file)).snapshot
    guard let doc = snapshot.documents.first else { throw AtlasError("Missing Chrome document") }
    var result: Frames = [:]
    for (index, bounds) in zip(doc.layout.nodeIndex, doc.layout.bounds) {
        let attributes = doc.nodes.attributes[index]
        for i in stride(from: 0, to: attributes.count, by: 2) where snapshot.strings[attributes[i]] == "class"
        {
            let key = snapshot.strings[attributes[i + 1]]
            guard result.updateValue(bounds, forKey: key) == nil else {
                throw AtlasError("Duplicate Chrome probe \(key)")
            }
        }
    }
    return result
}

func browserFrames(_ trace: String) throws -> Frames {
    var result: Frames = [:]
    for match in trace.matches(of: /\s(p\d+_\d+_\w+) \(([^)]+)\)/) {
        let values = match.2.components(separatedBy: ", ").compactMap(Double.init)
        guard values.count == 4, result.updateValue(values, forKey: String(match.1)) == nil else {
            throw AtlasError("Invalid Browser probe \(match.1)")
        }
    }
    return result
}

struct Shift: Codable, Equatable {
    let node: String
    let chrome, browser: [Double]
    let delta: Double
}

func shifts(_ keys: [String], _ chrome: Frames, _ browser: Frames) throws -> [Shift] {
    try keys.compactMap { key in
        guard let a = chrome[key], let b = browser[key], a.count == 4 else {
            throw AtlasError("Missing \(key) in \(chrome[key] == nil ? "Chrome" : "Browser")")
        }
        func edges(_ rect: [Double]) -> [Double] {
            [rect[0], rect[1], rect[0] + rect[2], rect[1] + rect[3]]
        }
        let delta = zip(edges(a), edges(b)).map { abs($0 - $1) }.max()!
        return delta >= 1.0 / 64 ? Shift(node: key, chrome: a, browser: b, delta: delta) : nil
    }.sorted { $0.delta > $1.delta }
}
