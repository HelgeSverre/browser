import Foundation

enum WebIDLPlacement: String, Codable {
    case object, global, prototype, `static`, instance
}

struct WebIDLRow: Codable, Hashable {
    let interface: String
    let property: String
    let placement: WebIDLPlacement
    let kind: String
    let exposure: String
    let gates: [String]
    let spec: String
    let href: String
}

struct WebIDLCatalog {
    let specCount: Int
    let definitions: [String: String]
    let definitionKinds: [String: String]
    let globals: [String: String]
    // Keep the prototype chain as edges. Inherited properties are checked at their owner.
    private(set) var parents: [String: String] = [:]
    private(set) var nonObjects: [String: Int] = [:]
    private(set) var legacyNoInterfaceObject: Set<String> = []
    private(set) var rows: [WebIDLRow] = []
    private(set) var unresolved: [String] = []

    static func load(from directory: URL) throws -> Self {
        struct Index: Decodable {
            struct Entry: Decodable {
                let shortname: String
                let idlparsed: String?
            }
            let results: [Entry]
        }

        let decoder = JSONDecoder()
        let index = try decoder.decode(
            Index.self,
            from: Data(contentsOf: directory.appending(path: "index.json"))
        )
        var sources = [String: WebIDLDocument]()
        for entry in index.results {
            guard let path = entry.idlparsed else { continue }
            let data = try Data(contentsOf: directory.appending(path: path))
            sources[entry.shortname] = try decoder.decode(WebIDLDocument.self, from: data)
        }
        return Self(sources: sources)
    }

    private struct Declaration {
        let name: String
        let spec: String
        let url: String
        let definition: WebIDLDocument.Definition
    }

    init(sources: [String: WebIDLDocument]) {
        var originals = [String: Declaration]()
        var partials = [String: [Declaration]]()
        var mixins = [String: [String]]()
        for (spec, source) in sources.sorted(by: { $0.key < $1.key }) {
            for (name, definition) in source.idlparsed.idlNames {
                if originals[name] != nil { unresolved.append("\(spec): duplicate definition of \(name)") }
                originals[name] = Declaration(
                    name: name,
                    spec: spec,
                    url: source.spec.url,
                    definition: definition
                )
            }
            for (name, extensions) in source.idlparsed.idlExtendedNames {
                for definition in extensions {
                    if let mixin = definition.includes {
                        mixins[name, default: []].append(mixin)
                    } else {
                        partials[name, default: []].append(
                            Declaration(name: name, spec: spec, url: source.spec.url, definition: definition)
                        )
                    }
                }
            }
        }

        specCount = sources.count
        definitions = originals.mapValues(\.spec)
        definitionKinds = originals.mapValues(\.definition.type)
        // A [Global] interface can share names with other globals, as in
        // [Global=(Worker,DedicatedWorker)]. Prefer its own [Exposed] identifier.
        var aliases = [String: Set<String>]()
        var concrete = [String: String]()
        for (name, original) in originals {
            let attrs = original.definition.extAttrs
            guard let names = attrs["Global"] else { continue }
            let label = attrs["Exposed"]?.first(where: names.contains) ?? names.last ?? name
            concrete[label] = name
            for alias in names + [label, "*"] { aliases[alias, default: []].insert(label) }
        }
        globals = concrete

        let included = Set(mixins.values.joined())
        for missing in Set(partials.keys).union(mixins.keys).union(included).subtracting(originals.keys) {
            unresolved.append("Missing definition for \(missing)")
        }
        for (name, original) in originals.sorted(by: { $0.key < $1.key }) {
            let definition = original.definition
            let callback = definition.type == "callback interface"
            let hasConstants = definition.members?.contains { $0.type == "const" } == true
            guard
                definition.type == "interface" || definition.type == "namespace" || (callback && hasConstants)
            else {
                nonObjects[definition.type, default: 0] += 1
                if definition.type == "interface mixin", !included.contains(name) {
                    unresolved.append("\(original.spec): \(name) has no includes statement")
                }
                continue
            }
            if let parent = definition.inheritance {
                parents[name] = parent
                if originals[parent] == nil { unresolved.append("\(name) inherits from missing \(parent)") }
            }
            var bodies = [original] + partials[name, default: []]
            for mixin in mixins[name, default: []] {
                guard let base = originals[mixin] else { continue }
                bodies.append(base)
                bodies += partials[mixin, default: []]
            }
            resolve(original, bodies: bodies, aliases: aliases, originals: originals)
        }
        unresolved = Set(unresolved).sorted()
    }

    private mutating func resolve(
        _ original: Declaration,
        bodies: [Declaration],
        aliases: [String: Set<String>],
        originals: [String: Declaration]
    ) {
        let definition = original.definition
        let attrs = definition.extAttrs
        let interface = (attrs["LegacyNamespace"]?.first).map { "\($0).\(original.name)" } ?? original.name
        let named = attrs["LegacyNoInterfaceObject"] == nil
        let members = bodies.flatMap { $0.definition.members ?? [] }
        if !named {
            legacyNoInterfaceObject.insert(interface)
            if members.isEmpty {
                unresolved.append("\(original.spec): \(interface) instance-only, no named members")
            }
        }
        let objectKind = members.contains { $0.type == "constructor" } ? "constructor" : definition.type
        let operations = Set(
            members.filter { $0.type == "operation" && $0.special != "static" }.compactMap(\.name)
        )

        func expand(_ names: [String]) -> Set<String> {
            var result = Set<String>()
            for key in names {
                if let scopes = aliases[key] {
                    result.formUnion(scopes)
                } else {
                    unresolved.append("\(interface): unknown exposure \(key)")
                }
            }
            return result
        }

        let exposures = expand(attrs["Exposed"] ?? [])
        if exposures.isEmpty { unresolved.append("\(original.spec): no global for \(interface)") }
        for exposure in exposures.sorted() {
            // One property per location, even for overloaded methods and explicit
            // methods overriding those supplied by maplike and setlike declarations.
            var seen = [WebIDLPlacement: Set<String>]()
            func emit(
                _ property: String,
                _ placement: WebIDLPlacement,
                _ kind: String,
                _ source: Declaration,
                _ gates: Set<String>,
                _ href: String? = nil
            ) {
                guard seen[placement, default: []].insert(property).inserted else { return }
                rows.append(
                    WebIDLRow(
                        interface: interface,
                        property: property,
                        placement: placement,
                        kind: kind,
                        exposure: exposure,
                        gates: gates.sorted(),
                        spec: source.spec,
                        href: href ?? source.definition.href ?? source.url
                    )
                )
            }

            if named { emit(interface, .object, objectKind, original, attrs.gates) }
            for alias in ["LegacyFactoryFunction", "LegacyWindowAlias"] {
                if alias == "LegacyWindowAlias", exposure != "Window" { continue }
                for property in attrs[alias] ?? [] { emit(property, .global, alias, original, attrs.gates) }
            }
            for body in bodies {
                // A partial mixin inherits conditions from both its original mixin
                // and the interface on which the mixin is installed.
                let base = originals[body.name]?.definition.extAttrs
                let partial = body.definition.extAttrs
                let gates = attrs.gates.union(base?.gates ?? []).union(partial.gates)
                let scope = partial["Exposed"] ?? base?["Exposed"]
                for member in body.definition.members ?? [] {
                    if let limits = member.extAttrs["Exposed"] ?? scope,
                        !expand(limits).contains(exposure)
                    {
                        continue
                    }
                    let conditions = gates.union(member.extAttrs.gates)
                    if let special = member.special, ["getter", "setter", "deleter"].contains(special),
                        member.name?.isEmpty != false
                    {
                        let key = member.arguments?.first?.idlType.scalar ?? "unknown"
                        unresolved.append("\(body.spec): \(interface) dynamic \(key) \(special)")
                    }
                    for (property, placement, kind) in member.properties(
                        on: definition,
                        overrides: operations
                    ) {
                        emit(property, placement, kind, body, conditions, member.href)
                    }
                }
            }
        }
    }
}

extension WebIDLDocument.Member {
    // https://webidl.spec.whatwg.org/#es-interface-prototype-object
    fileprivate func properties(on host: WebIDLDocument.Definition, overrides: Set<String>)
        -> [(String, WebIDLPlacement, String)]
    {
        var result: [(String, WebIDLPlacement, String)] = []
        if type == "const", let name {
            if host.extAttrs["LegacyNoInterfaceObject"] == nil { result.append((name, .static, type)) }
            if host.type == "interface" { result.append((name, .prototype, type)) }
            return result
        }
        // Callback methods are supplied by the caller. An IDL constructor is
        // reflected by the interface object itself.
        guard host.type != "callback interface", type != "constructor" else { return [] }

        let regular: WebIDLPlacement = host.extAttrs["Global"] == nil ? .prototype : .global
        let placement: WebIDLPlacement
        if host.type == "namespace" || special == "static" {
            placement = .static
        } else if extAttrs["LegacyUnforgeable"] != nil && regular != .global {
            placement = .instance
        } else {
            placement = regular
        }
        if extAttrs["Unscopable"] != nil {
            result.append(("Symbol.unscopables", .prototype, "Unscopable"))
        }
        if special == "stringifier" { result.append(("toString", placement, "stringifier")) }
        if let name, !name.isEmpty { result.append((name, placement, type)) }
        if special == "getter", arguments?.first?.idlType.scalar == "unsigned long" {
            result.append(("Symbol.iterator", regular, "iterable"))
        }
        for property in generatedProperties where !overrides.contains(property) {
            result.append((property, regular, type))
        }
        return result
    }

    // https://webidl.spec.whatwg.org/#es-iterable
    private var generatedProperties: [String] {
        let iteration = ["Symbol.iterator", "entries", "keys", "values", "forEach"]
        switch type {
        case "iterable": return iteration
        case "async_iterable":
            return ["Symbol.asyncIterator", "values"] + (idlType?.count == 2 ? ["entries", "keys"] : [])
        case "maplike":
            return iteration + ["size", "get", "has"] + (readonly == true ? [] : ["set", "delete", "clear"])
        case "setlike":
            return iteration + ["size", "has"] + (readonly == true ? [] : ["add", "delete", "clear"])
        default: return []
        }
    }
}
