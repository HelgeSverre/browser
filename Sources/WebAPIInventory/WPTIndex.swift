import Foundation

/// Evidence for a specification or series. No member or pass status follows from these paths.
struct WPTCoverage: Codable, Sendable {
    let paths: [String]
    let missingPaths: [String]
    let interfacePath: String?
    /// Harness sources under the Webref test directories, including unrelated or nested specs.
    let harnessPaths: [String]
    /// Harness sources explicitly naming this interface file in idl_test's first argument.
    let directHarnessPaths: [String]
    /// URLs in the checked-in runner selection under the Webref test directories.
    let selected: [String]
}

struct WPTIndex {
    static let revision = "67800dc28b488f37022d30fcc34dec51121f2398"
    static let repository = "https://github.com/web-platform-tests/wpt"

    let bySpec: [String: WPTCoverage]
    let selected: [String]
    let unresolvedHarnessPaths: [String]

    static func link(_ path: String) -> String {
        var source = path.hasPrefix("/") ? String(path.dropFirst()) : path
        for suffix in [".any.worker.html", ".any.html"] where source.hasSuffix(suffix) {
            source = String(source.dropLast(suffix.count)) + ".any.js"
        }
        if source.hasSuffix(".window.html") {
            source = String(source.dropLast(".window.html".count)) + ".window.js"
        }
        let kind =
            ["js", "html", "htm", "idl", "xht"].contains((source as NSString).pathExtension) ? "blob" : "tree"
        return "\(repository)/\(kind)/\(revision)/\(source)"
    }

    struct Webref: Decodable {
        struct Spec: Decodable {
            struct Series: Decodable { let shortname: String }
            struct Tests: Decodable {
                let repository: String
                let testPaths: [String]
            }
            let shortname: String
            let series: Series
            let tests: Tests?
            let idl: String?

            var directories: [String] {
                guard let tests, tests.repository == WPTIndex.repository else { return [] }
                return tests.testPaths.sorted()
            }
        }
        let results: [Spec]
    }

    enum InvalidInput: Error {
        case snapshot(String)
        case manifest(String)
    }

    init(webref: Data, tree: Data, manifest: Data) throws {
        let specs = try JSONDecoder().decode(Webref.self, from: webref).results
        let rows = String(decoding: tree, as: UTF8.self).split(separator: "\n")
        guard rows.first == "revision\t\(Self.revision)" else { throw InvalidInput.snapshot("WPT revision") }
        var directories = Set<String>()
        var interfaces = Set<String>()
        var harnesses = [String: [String]]()
        for row in rows.dropFirst() {
            let fields = row.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard fields.count >= 2, !fields.contains("") else { throw InvalidInput.snapshot(String(row)) }
            switch fields[0] {
            case "directory" where fields.count == 2: directories.insert(fields[1])
            case "interface" where fields.count == 2: interfaces.insert(fields[1])
            case "harness" where fields.count > 2: harnesses[fields[1]] = Array(fields.dropFirst(2))
            case "unresolved" where fields.count == 2: harnesses[fields[1]] = []
            default: throw InvalidInput.snapshot(String(row))
            }
        }

        let urls = try Self.selection(manifest)
        selected = urls
        var direct = [String: [String]]()
        var unresolved = [String]()
        for (file, targets) in harnesses.sorted(by: { $0.key < $1.key }) {
            if targets.isEmpty || targets.contains(where: { !interfaces.contains("interfaces/\($0).idl") }) {
                unresolved.append(file)
            }
            for target in targets { direct[target, default: []].append(file) }
        }
        unresolvedHarnessPaths = unresolved
        var coverage = [String: WPTCoverage]()
        for spec in specs where spec.idl != nil {
            let paths = spec.directories.filter(directories.contains)
            let name = [spec.shortname, spec.series.shortname].first {
                interfaces.contains("interfaces/\($0).idl")
            }
            coverage[spec.shortname] = WPTCoverage(
                paths: paths,
                missingPaths: spec.directories.filter { !directories.contains($0) },
                interfacePath: name.map { "interfaces/\($0).idl" },
                harnessPaths: harnesses.keys.filter { file in paths.contains { file.hasPrefix($0 + "/") } }
                    .sorted(),
                directHarnessPaths: name.flatMap { direct[$0] } ?? [],
                selected: urls.filter { url in paths.contains { url.hasPrefix("/" + $0 + "/") } }
            )
        }
        bySpec = coverage
    }

    /// Follow Tests/WebPlatformTests/Manifest.swift and AnyScript.swift. A .any.js source
    /// can contribute both window and dedicated worker URLs, but no shell or other workers.
    private static func selection(_ data: Data) throws -> [String] {
        guard let manifest = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            manifest["version"] as? Int == 9, manifest["url_base"] as? String == "/",
            let items = manifest["items"] as? [String: Any]
        else { throw InvalidInput.manifest("Expected WPT v9 manifest with root URL base") }
        var urls = [String]()
        func visit(_ node: Any, at path: String) throws {
            if let children = node as? [String: Any] {
                for (key, child) in children {
                    try visit(child, at: path + "/" + key)
                }
                return
            }
            guard let entry = node as? [Any], entry.first is String,
                let variants = Array(entry.dropFirst()) as? [[Any]], !variants.isEmpty
            else { throw InvalidInput.manifest(path) }
            if path.hasSuffix(".window.js") {
                let expected = String(path.dropLast(3)) + ".html"
                guard variants.count == 1, let name = variants[0].first as? String, "/" + name == expected
                else {
                    throw InvalidInput.manifest(path)
                }
                urls.append(expected)
                return
            }
            guard path.hasSuffix(".any.js") else {
                guard variants.count == 1, variants[0].first is NSNull else {
                    throw InvalidInput.manifest(path)
                }
                urls.append(path)
                return
            }
            let stem = String(path.dropLast(3))
            for variant in variants {
                if variant.first is NSNull { continue }
                guard let name = variant.first as? String else { throw InvalidInput.manifest(path) }
                switch "/" + name {
                case stem + ".html", stem + ".worker.html": urls.append("/" + name)
                case stem + ".sharedworker.html", stem + ".serviceworker.html": continue
                default: throw InvalidInput.manifest(name)
                }
            }
        }
        for (kind, root) in items where kind != "support" {
            guard kind == "testharness" || kind == "reftest" else { throw InvalidInput.manifest(kind) }
            try visit(root, at: "")
        }
        guard !urls.isEmpty, Set(urls).count == urls.count else {
            throw InvalidInput.manifest("Empty or duplicate test selection")
        }
        return urls.sorted()
    }
}
