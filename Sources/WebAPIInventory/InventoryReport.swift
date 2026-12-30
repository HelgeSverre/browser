import Foundation

/// A source audit names the actual behavior a test exercises. A WPT directory
/// match alone makes no claim about what passed or even ran.
struct BehavioralEvidence: Encodable {
    let feature: String
    let spec: String
    let href: String
    let source: String
    let test: String
    let behavior: String
    let gap: String
    let paths: [String]

    static func load(from root: URL, specs: Set<String>) throws -> [Self] {
        let path = root.appending(path: "agent/qa/web-api-evidence.tsv")
        let lines = try String(contentsOf: path, encoding: .utf8).split(whereSeparator: \.isNewline)
        var seen = Set<String>()
        return try lines.enumerated().map { index, line in
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard fields.count == 7, !fields.contains(""), seen.insert(fields[0]).inserted,
                specs.contains(fields[1]), URL(string: fields[2])?.scheme == "https"
            else { throw InventoryError.badEvidence(index + 1) }
            // Preserve the original fields for JSON readers and link each cited file separately.
            let paths = fields[3...4].filter { $0 != "-" }.flatMap { $0.components(separatedBy: "; ") }
            guard
                paths.allSatisfy({ file in
                    guard
                        file.hasPrefix("Sources/") || file.hasPrefix("Tests/")
                            || file.hasPrefix("agent/specs/wpt/tests/"),
                        !file.contains("..")
                    else { return false }
                    var directory: ObjCBool = false
                    return FileManager.default.fileExists(
                        atPath: root.appending(path: file).path,
                        isDirectory: &directory
                    )
                        && !directory.boolValue
                })
            else { throw InventoryError.badEvidence(index + 1) }
            return Self(
                feature: fields[0],
                spec: fields[1],
                href: fields[2],
                source: fields[3],
                test: fields[4],
                behavior: fields[5],
                gap: fields[6],
                paths: paths
            )
        }
    }
}

struct InventoryReport: Encodable {
    struct Diagnostics: Encodable {
        let scope: String
        let secure: Bool
        let sampled: [String]
        let sampleErrors: [String: String]
        let unbranded: [String]
        let sampleMismatches: [String: String]
        let inheritanceMismatches: [String: [String]]
        let unmatchedGlobals: [String]

        init(realm: RealmSnapshot, catalog: WebIDLCatalog) {
            scope = realm.exposure
            secure = realm.secure
            sampled = realm.instances.keys.sorted()
            sampleErrors = realm.sampleErrors
            sampleMismatches = realm.sampleMismatches
            unbranded = sampled.filter { realm.prototypes[$0] == nil }
            inheritanceMismatches = realm.prototypeParents.filter { name, actual in
                guard let expected = catalog.parents[name] else { return false }
                return !actual.contains(expected)
            }
            // Keep JS intrinsics, legacy names and other non-Webref observations
            // available for inspection without treating them as forbidden APIs.
            let known = Set(
                catalog.rows.compactMap { row in
                    row.placement == .object || row.placement == .global ? row.property : nil
                }
            )
            unmatchedGlobals = realm.global.keys.filter { !known.contains($0) }.sorted()
        }
    }

    let revision: String
    let repository: URL
    let families: [String: [String]]
    let webref = WebrefPin.revision
    let wpt = WPTIndex.revision
    let globals: [String: String]
    let parents: [String: String]
    let definitions: [String: String]
    let definitionKinds: [String: String]
    let nonObjects: [String: Int]
    let legacyNoInterfaceObject: [String]
    let specs: [String: WPTCoverage]
    let selectedTests: [String]
    let unmappedTests: [String]
    let unresolved: [String]
    let evidence: [BehavioralEvidence]
    let probes: [Diagnostics]
    let rows: [Exposure]

    init(root: URL, directory: URL, revision: String, configuration: InventoryConfiguration) async throws {
        let catalog = try WebIDLCatalog.load(from: directory)
        let tests = root.appending(path: "agent/specs/wpt")
        let index = try WPTIndex(
            webref: Data(contentsOf: directory.appending(path: "index.json")),
            tree: Data(contentsOf: tests.appending(path: "api-index.tsv")),
            manifest: Data(contentsOf: tests.appending(path: "MANIFEST.json"))
        )
        try configuration.validate(specs: Set(index.bySpec.keys))
        repository = configuration.repository
        families = configuration.families
        let names = Set(catalog.rows.map(\.interface)).sorted()
        var realms = [RealmSnapshot]()
        for worker in [false, true] {
            for secure in [true, false] {
                let realm = try await RealmProbe.capture(interfaces: names, worker: worker, secure: secure)
                guard catalog.globals[realm.exposure] != nil else {
                    throw InventoryError.unknownGlobal(realm.exposure)
                }
                realms.append(realm)
            }
        }

        self.revision = revision
        globals = catalog.globals
        parents = catalog.parents
        definitions = catalog.definitions
        definitionKinds = catalog.definitionKinds
        nonObjects = catalog.nonObjects
        legacyNoInterfaceObject = catalog.legacyNoInterfaceObject.sorted()
        specs = index.bySpec
        selectedTests = index.selected
        let mapped = Set(index.bySpec.values.flatMap(\.selected))
        unmappedTests = index.selected.filter { !mapped.contains($0) }
        unresolved =
            catalog.unresolved + index.unresolvedHarnessPaths.map { "WPT harness target unresolved in \($0)" }
        evidence = try BehavioralEvidence.load(from: root, specs: Set(index.bySpec.keys))
        probes = realms.map { Diagnostics(realm: $0, catalog: catalog) }
        rows = Exposure.measure(catalog, in: realms)
    }

    func write(to directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(self)
        try data.write(to: directory.appending(path: "inventory.json"), options: .atomic)
        let page = directory.appending(path: "index.html")
        try InventoryHTML.render(json: data).write(to: page, atomically: true, encoding: .utf8)
        print("\(specs.count) specifications, \(definitions.count) definitions, \(globals.count) globals")
        for probe in probes {
            let scope = rows.filter { $0.idl.exposure == probe.scope }
            let counts = Dictionary(grouping: scope) { probe.secure ? $0.https : $0.http }
            let values = Exposure.Status.allCases.compactMap { key in
                counts[key].map { "\($0.count) \(key.rawValue)" }
            }
            print("\(probe.scope) \(probe.secure ? "HTTPS" : "HTTP")   " + values.joined(separator: ", "))
        }
        print(
            "Property exposure only. \(evidence.count) separate behavior notes. \(unresolved.count) unresolved cases."
        )
        print(page.path)
    }
}

enum InventoryError: LocalizedError {
    case badEvidence(Int)
    case badGrouping([String])
    case unknownGlobal(String)

    var errorDescription: String? {
        switch self {
        case .badGrouping(let names):
            "Map each specification once in agent/qa/web-api.json. Check \(names.joined(separator: ", "))."
        case .badEvidence(let row):
            "Check the spec, paths and fields on row \(row) of agent/qa/web-api-evidence.tsv."
        case .unknownGlobal(let name): "No IDL exposure for measured global \(name)."
        }
    }
}
