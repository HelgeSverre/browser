import Foundation

/// This measures names and placement. Calling a constructor or method to infer
/// its behavior would require arguments, permissions and a separate test.
struct Exposure: Encodable {
    enum Status: String, Codable, CaseIterable {
        case observed, missing, partial, wrongKind, unverified, gated, unexpected, unprobed
    }

    let idl: WebIDLRow
    let https: Status
    let http: Status

    static func measure(_ catalog: WebIDLCatalog, in realms: [RealmSnapshot]) -> [Exposure] {
        let samples = Dictionary(grouping: realms, by: \.exposure)
        let declarations = Dictionary(grouping: catalog.rows, by: \.exposure)
        var rows = [Exposure]()
        for scope in catalog.globals.keys.sorted() {
            let expected = declarations[scope, default: []]
            let secure = samples[scope]?.first(where: \.secure)
            let insecure = samples[scope]?.first { !$0.secure }
            for entry in expected {
                let legacy = catalog.legacyNoInterfaceObject.contains(entry.interface)
                rows.append(
                    Exposure(
                        idl: entry,
                        https: secure?.measure(entry, legacy: legacy) ?? .unprobed,
                        http: insecure?.measure(entry, legacy: legacy) ?? .unprobed
                    )
                )
            }
            // Negative exposure checks are separate from positive IDL declarations.
            // Global members can be spelt the same on unrelated global interfaces.
            if let secure, let insecure {
                var expectedNames = Set(expected.map(\.key))
                var chain = Set<String>()
                var owner = catalog.globals[scope]
                while let current = owner, chain.insert(current).inserted {
                    owner = catalog.parents[current]
                }
                for entry in expected where chain.contains(entry.interface) {
                    if entry.placement == .prototype || entry.placement == .instance {
                        expectedNames.insert(.global(entry.property))
                    }
                }
                let interfaces = Set(expected.map(\.interface))
                for other in catalog.rows where other.namesAGlobal || interfaces.contains(other.interface) {
                    guard expectedNames.insert(other.key).inserted else { continue }
                    let https = secure.hasUnexpectedProperty(other)
                    let http = insecure.hasUnexpectedProperty(other)
                    guard https || http else { continue }
                    let row = WebIDLRow(
                        interface: other.interface,
                        property: other.property,
                        placement: other.placement,
                        kind: other.kind,
                        exposure: scope,
                        gates: ["OtherGlobal"],
                        spec: other.spec,
                        href: other.href
                    )
                    rows.append(
                        Exposure(
                            idl: row,
                            https: https ? .unexpected : .gated,
                            http: http ? .unexpected : .gated
                        )
                    )
                }
            }
        }
        return rows
    }
}

extension RealmSnapshot {
    var exposure: String { worker ? "DedicatedWorker" : "Window" }

    fileprivate func hasUnexpectedProperty(_ row: WebIDLRow) -> Bool {
        switch row.placement {
        case .object, .global: global[row.property] != nil
        case .prototype: prototypes[row.interface]?[row.property]?.own == true
        case .static: statics[row.interface]?[row.property]?.own == true
        case .instance: instances[row.interface]?[row.property]?.own == true
        }
    }

    func measure(_ row: WebIDLRow, legacy: Bool = false) -> Exposure.Status {
        let owner = row.interface
        let name = row.property
        let sample = instances[owner]
        let found: RealmProperty?
        switch row.placement {
        case .object, .global: found = global[name]
        case .static: found = statics[owner]?[name]
        case .prototype: found = prototypes[owner]?[name]
        case .instance: found = sample?[name]
        }
        let alternative = row.placement == .prototype ? sample?[name] : nil
        // The isolated probes never opt in to cross-origin isolation.
        if row.gates.contains("CrossOriginIsolated") || (!secure && row.gates.contains("SecureContext")) {
            return found == nil && alternative == nil ? .gated : .unexpected
        }
        guard let property = found ?? alternative else {
            switch row.placement {
            case .instance where sample == nil: return .unverified
            case .prototype where legacy && sample == nil: return .unverified
            case .static, .prototype:
                if global[owner]?.accessor == true { return .unverified }
            default: break
            }
            return .missing
        }

        if row.expectsFunction {
            if property.accessor { return .unverified }
            guard property.callable else { return .wrongKind }
        } else if row.kind == "namespace" {
            if property.accessor { return .unverified }
            guard property.kind == "object" else { return .wrongKind }
        }
        if found == nil || !property.own { return .partial }
        if row.kind == "attribute", !property.accessor { return .partial }
        if row.placement == .instance || row.placement == .prototype {
            if sampleMismatches[owner] != nil { return .partial }
            if row.placement == .instance && !legacy && prototypes[owner] == nil { return .partial }
        }
        return .observed
    }
}

extension WebIDLRow {
    fileprivate enum Key: Hashable {
        case global(String)
        case member(String, WebIDLPlacement, String)
    }

    fileprivate var namesAGlobal: Bool { placement == .object || placement == .global }

    fileprivate var key: Key {
        namesAGlobal ? .global(property) : .member(interface, placement, property)
    }

    fileprivate var expectsFunction: Bool {
        switch kind {
        // Web IDL §3.11.1 gives a callback interface with constants a built-in function object.
        case "operation", "constructor", "interface", "callback interface", "stringifier",
            "LegacyFactoryFunction",
            "LegacyWindowAlias", "iterable", "async_iterable":
            true
        case "maplike", "setlike": property != "size"
        default: false
        }
    }
}
