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

typealias Frames = [String: CGRect]

extension CGRect {
    fileprivate init?(bounds: [Double]) {
        guard bounds.count == 4, bounds.allSatisfy(\.isFinite), bounds[2] >= 0, bounds[3] >= 0 else {
            return nil
        }
        self.init(x: bounds[0], y: bounds[1], width: bounds[2], height: bounds[3])
    }

    fileprivate var bounds: [Double] { [minX, minY, width, height] }

    fileprivate func largestEdgeShift(from other: CGRect) -> Double {
        max(abs(minX - other.minX), abs(minY - other.minY), abs(maxX - other.maxX), abs(maxY - other.maxY))
    }
}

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
    guard let classIndex = snapshot.strings.firstIndex(of: "class") else {
        throw AtlasError("Missing Chrome probes")
    }
    var result: Frames = [:]
    guard doc.layout.nodeIndex.count == doc.layout.bounds.count else {
        throw AtlasError("Incomplete Chrome layout")
    }
    for (index, bounds) in zip(doc.layout.nodeIndex, doc.layout.bounds) {
        guard doc.nodes.attributes.indices.contains(index) else { throw AtlasError("Invalid Chrome node") }
        let attributes = doc.nodes.attributes[index]
        guard attributes.count.isMultiple(of: 2) else { throw AtlasError("Invalid Chrome attributes") }
        for i in stride(from: 0, to: attributes.count, by: 2) where attributes[i] == classIndex {
            guard snapshot.strings.indices.contains(attributes[i + 1]) else {
                throw AtlasError("Invalid Chrome probe index")
            }
            let key = snapshot.strings[attributes[i + 1]]
            guard let frame = CGRect(bounds: bounds), result.updateValue(frame, forKey: key) == nil else {
                throw AtlasError("Invalid or duplicate Chrome probe \(key)")
            }
        }
    }
    return result
}

func browserFrames(_ trace: String) throws -> Frames {
    var result: Frames = [:]
    for match in trace.matches(of: /\s(p\d+_\d+_\w+) \(([^)]+)\)/) {
        let values = match.2.components(separatedBy: ", ")
        guard values.count == 4, let frame = CGRect(bounds: values.compactMap(Double.init)),
            result.updateValue(frame, forKey: String(match.1)) == nil
        else {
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
        guard let reference = chrome[key] else { throw AtlasError("Missing \(key) in Chrome") }
        guard let actual = browser[key] else { throw AtlasError("Missing \(key) in Browser") }
        let delta = actual.largestEdgeShift(from: reference)
        guard delta >= 1.0 / 64 else { return nil }
        return Shift(node: key, chrome: reference.bounds, browser: actual.bounds, delta: delta)
    }.sorted { $0.delta > $1.delta }
}
