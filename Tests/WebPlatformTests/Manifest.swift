import CryptoKit
import Foundation

/// The focused WPT checkout is indexed by upstream's `wpt manifest`.
struct Manifest: Decodable, Sendable {
    static let root: URL = {
        if let directory = ProcessInfo.processInfo.environment["BROWSER_WPT_ROOT"] {
            return URL(fileURLWithPath: directory, isDirectory: true)
        }
        return URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "agent/specs/wpt")
    }()
    static let loaded = Result {
        try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: root.appending(path: "MANIFEST.json")))
    }

    struct Test: Sendable, CustomStringConvertible {
        let path: String
        let reference: String?
        var description: String { path }
    }

    let files: [String: Data]
    let tests: [Test]

    private enum Kind: String, Decodable { case support, testharness, reftest }
    private enum Key: String, CodingKey {
        case items, version
        case urlBase = "url_base"
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        guard try container.decode(Int.self, forKey: .version) == 9,
            try container.decode(String.self, forKey: .urlBase) == "/"
        else { throw InvalidManifest("Unsupported manifest version or URL base") }
        let items = try container.decode([String: Tree].self, forKey: .items)
        var files: [String: Data] = [:]
        var tests: [Test] = []
        for (name, tree) in items {
            guard let kind = Kind(rawValue: name) else { throw InvalidManifest(name) }
            for (path, entry) in tree.entries {
                let data = try Data(contentsOf: Self.root.appending(path: "tests" + path))
                // WPT records Git blob IDs, including the Git object header.
                let blob = Data("blob \(data.count)\0".utf8) + data
                let id = Insecure.SHA1.hash(data: blob).map { String(format: "%02x", $0) }.joined()
                guard entry.hash == id, files.updateValue(data, forKey: path) == nil else {
                    throw InvalidManifest("Duplicate path or modified WPT input \(path)")
                }
                if kind == .support { continue }
                if let script = entry.script {
                    guard kind == .testharness else { throw InvalidManifest(path) }
                    if let worker = script.worker,
                        files.updateValue(worker.data, forKey: worker.path) != nil
                    {
                        throw InvalidManifest("Duplicate worker script \(worker.path)")
                    }
                    for (url, page) in script.pages {
                        guard files.updateValue(page, forKey: url) == nil else {
                            throw InvalidManifest("Duplicate variant \(url)")
                        }
                        tests.append(Test(path: url, reference: nil))
                    }
                    continue
                }
                guard (kind == .reftest) == (entry.reference != nil) else { throw InvalidManifest(path) }
                tests.append(Test(path: path, reference: entry.reference))
            }
        }
        guard !tests.isEmpty else { throw InvalidManifest("Empty test selection") }
        for reference in tests.compactMap(\.reference) where files[reference] == nil {
            throw InvalidManifest("Missing WPT reference \(reference)")
        }
        self.files = files
        if let filter = ProcessInfo.processInfo.environment["BROWSER_WPT_FILTER"] {
            tests = tests.filter { $0.path.contains(filter) }
            guard !tests.isEmpty else { throw InvalidManifest("No WPT paths contain \(filter)") }
        }
        self.tests = tests.sorted { $0.path < $1.path }
    }

    struct InvalidManifest: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    private struct Tree: Decodable {
        struct Entry {
            let hash: String
            let reference: String?
            var script: AnyScript?
        }
        var entries: [String: Entry] = [:]

        init(from decoder: any Decoder) throws {
            if var file = try? decoder.unkeyedContainer() {
                let path = decoder.codingPath.map(\.stringValue).dropFirst(2).map { "/" + $0 }.joined()
                let hash = try file.decode(String.self)
                if path.hasSuffix(".any.js") || path.hasSuffix(".window.js") {
                    let script = try AnyScript(source: path, variants: &file)
                    entries[path] = Entry(hash: hash, reference: nil, script: script)
                    return
                }
                var item = try file.nestedUnkeyedContainer()
                guard file.isAtEnd else { throw InvalidManifest("Multiple variants for \(path)") }
                var reference: String?
                if !item.isAtEnd {
                    guard try item.decodeNil() else { throw InvalidManifest("Variant URL for \(path)") }
                    if let links = try? item.decode([[String]].self) {
                        guard links.count == 1, links[0].count == 2, links[0][1] == "==" else {
                            throw InvalidManifest("Unsupported reference relation for \(path)")
                        }
                        reference = links[0][0]
                    }
                    guard try item.decode([String: String].self).isEmpty, item.isAtEnd else {
                        throw InvalidManifest("Unsupported test metadata for \(path)")
                    }
                }
                entries[path] = Entry(hash: hash, reference: reference)
            } else {
                let children = try [String: Tree](from: decoder)
                for (key, child) in children {
                    guard key != ".", key != "..", !key.contains("/") else { throw InvalidManifest(key) }
                    entries.merge(child.entries) { entry, _ in entry }
                }
            }
        }
    }
}
