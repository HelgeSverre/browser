import Foundation
import Testing

@testable import WebAPIInventory

struct WebIDLCatalogTests {
    private let window = #"{"name":"Exposed","rhs":{"type":"identifier","value":"Window"}}"#
    private let all = #"{"name":"Exposed","rhs":{"type":"*"}}"#

    private func catalog(_ definitions: String, extensions: String = "") throws -> WebIDLCatalog {
        func worker(_ label: String) -> String {
            """
            "\(label)Global":{"type":"interface","extAttrs":[
              {"name":"Global","rhs":{"type":"identifier-list","value":[{"value":"Worker"},{"value":"\(label)"}]}},
              {"name":"Exposed","rhs":{"type":"identifier","value":"\(label)"}}]}
            """
        }
        func document(_ names: String, _ partials: String) throws -> WebIDLDocument {
            let json = """
                {"spec":{"url":"https://example.org/"},"idlparsed":{
                  "idlNames":{\(names)},"idlExtendedNames":{\(partials)}}}
                """
            return try JSONDecoder().decode(WebIDLDocument.self, from: Data(json.utf8))
        }
        let base = """
            "Window":{"type":"interface","extAttrs":[{"name":"Global"},\(window)]},
            \(worker("DedicatedWorker")), \(worker("SharedWorker")), \(definitions)
            """
        return try WebIDLCatalog(sources: ["base": document(base, ""), "extra": document("", extensions)])
    }

    @Test func mixinPartialsRetainTheirScopeAndSource() throws {
        let result = try catalog(
            """
            "Parent":{"type":"interface","extAttrs":[\(all)],"members":[
              {"type":"attribute","name":"value","extAttrs":[]}]},
            "Child":{"type":"interface","inheritance":"Parent","extAttrs":[\(window)]},
            "Tools":{"type":"interface mixin","extAttrs":[{"name":"SecureContext"},
              {"name":"Exposed","rhs":{"type":"identifier","value":"Worker"}}]}
            """,
            extensions: """
                "Parent":[{"type":"includes","includes":"Tools","extAttrs":[]}],
                "Tools":[{"type":"interface mixin","extAttrs":[],"members":[
                  {"type":"operation","name":"run","href":"https://example.org/#run",
                   "extAttrs":[{"name":"CrossOriginIsolated"}]}]}],
                "Window":[{"type":"interface","extAttrs":[],"members":[
                  {"type":"attribute","name":"state","extAttrs":[]}]}]
                """
        )
        let methods = result.rows.filter { $0.property == "run" }
        #expect(methods.map(\.exposure) == ["DedicatedWorker", "SharedWorker"])
        #expect(methods.allSatisfy { $0.interface == "Parent" && $0.placement == .prototype })
        #expect(methods.allSatisfy { $0.gates == ["CrossOriginIsolated", "SecureContext"] })
        #expect(methods.allSatisfy { $0.spec == "extra" && $0.href == "https://example.org/#run" })
        #expect(result.parents["Child"] == "Parent")
        #expect(!result.rows.contains { $0.interface == "Child" && $0.property == "value" })
        #expect(result.rows.contains { $0.placement == .global && $0.property == "state" })
    }

    @Test func aliasesConstantsAndInstancePropertiesUseTheirActualOwners() throws {
        let result = try catalog(
            """
            "Item":{"type":"interface","extAttrs":[\(all),
              {"name":"LegacyWindowAlias","rhs":{"type":"identifier","value":"OldItem"}}],
              "members":[{"type":"const","name":"MAX","extAttrs":[]},
                         {"type":"attribute","special":"stringifier","name":"text",
                          "extAttrs":[{"name":"LegacyUnforgeable"}]}]},
            "Filter":{"type":"callback interface","extAttrs":[\(window)],"members":[
              {"type":"const","name":"YES","extAttrs":[]},{"type":"operation","name":"accept","extAttrs":[]}]},
            "Settings":{"type":"dictionary","extAttrs":[]},
            "Hidden":{"type":"interface","extAttrs":[\(window),{"name":"LegacyNoInterfaceObject"}]}
            """
        )
        #expect(result.rows.filter { $0.property == "OldItem" }.map(\.exposure) == ["Window"])
        let rows = result.rows.filter { $0.exposure == "Window" }
        #expect(Set(rows.filter { $0.property == "MAX" }.map(\.placement)) == [.static, .prototype])
        #expect(Set(rows.filter { $0.placement == .instance }.map(\.property)) == ["text", "toString"])
        #expect(rows.filter { $0.interface == "Filter" }.map(\.property) == ["Filter", "YES"])
        #expect(result.nonObjects["dictionary"] == 1)
        #expect(!rows.contains { $0.interface == "Hidden" })
        #expect(result.legacyNoInterfaceObject == ["Hidden"])
        #expect(result.unresolved.contains { $0.contains("Hidden") })
    }

    @Test func namespacedInterfacesAndPartialNamespacesKeepTheirDistinctPaths() throws {
        let result = try catalog(
            """
            "MathTools":{"type":"namespace","extAttrs":[\(all)]},
            "Point":{"type":"interface","extAttrs":[\(window),
              {"name":"LegacyNamespace","rhs":{"type":"identifier","value":"MathTools"}}],
              "members":[{"type":"constructor","extAttrs":[]},
                         {"type":"operation","name":"copy","special":"static","extAttrs":[]}]}
            """,
            extensions: """
                "MathTools":[{"type":"namespace","extAttrs":[\(window)],"members":[
                  {"type":"operation","name":"translate","extAttrs":[]}]}]
                """
        )
        let point = result.rows.filter { $0.interface == "MathTools.Point" }
        #expect(point.contains { $0.placement == .object && $0.kind == "constructor" })
        #expect(point.contains { $0.placement == .static && $0.property == "copy" })
        let methods = result.rows.filter { $0.property == "translate" }
        #expect(methods.map(\.exposure) == ["Window"])
        #expect(methods.first?.placement == .static)
    }

    @Test func generatesCollectionMethodsWithoutDuplicatingExplicitOperations() throws {
        let result = try catalog(
            """
            "Items":{"type":"interface","extAttrs":[\(window)],"members":[
              {"type":"maplike","readonly":true,"extAttrs":[]},
              {"type":"operation","name":"get","extAttrs":[]},
              {"type":"operation","name":"get","extAttrs":[]}]},
            "Stream":{"type":"interface","extAttrs":[\(window)],"members":[
              {"type":"async_iterable","idlType":[{}],"extAttrs":[]}]},
            "List":{"type":"interface","extAttrs":[\(window)],"members":[
              {"type":"operation","special":"getter","name":"item","extAttrs":[],
               "arguments":[{"idlType":{"idlType":"unsigned long"}}]}]}
            """
        )
        let members = result.rows.filter { $0.placement == .prototype }
        #expect(members.filter { $0.property == "get" }.map(\.kind) == ["operation"])
        #expect(!members.contains { $0.property == "set" })
        #expect(
            Set(members.filter { $0.interface == "Stream" }.map(\.property)) == [
                "Symbol.asyncIterator", "values",
            ]
        )
        #expect(
            Set(members.filter { $0.property == "Symbol.iterator" }.map(\.interface)) == ["Items", "List"]
        )
    }
}
