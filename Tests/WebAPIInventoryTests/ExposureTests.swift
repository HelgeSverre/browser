import Foundation
import Testing

@testable import WebAPIInventory

struct ExposureTests {
    private func realm(secure: Bool, worker: Bool = false) -> RealmSnapshot {
        let function = RealmProperty(own: true, kind: "function")
        let attribute = RealmProperty(own: true, kind: "accessor")
        return RealmSnapshot(
            worker: worker,
            secure: secure,
            global: [
                "Container": function, "iterate": function, "extra": function,
                "Tools": RealmProperty(own: true, kind: "object"),
            ],
            statics: [:],
            prototypes: ["Container": ["close": attribute, "iterate": function, "check": attribute]],
            instances: ["Container": ["read": function, "check": attribute]],
            sampleErrors: [:],
            sampleMismatches: [:]
        )
    }

    @Test func methodShapeAndReceiverEvidenceRemainSeparateFromSecurityGates() {
        let secure = realm(secure: true)
        let insecure = realm(secure: false)
        func property(
            _ name: String,
            placement: WebIDLPlacement = .prototype,
            kind: String = "operation",
            gates: [String] = []
        ) -> WebIDLRow {
            WebIDLRow(
                interface: "Container",
                property: name,
                placement: placement,
                kind: kind,
                exposure: "Window",
                gates: gates,
                spec: "container",
                href: "https://example.test/"
            )
        }
        #expect(
            secure.measure(property("Container", placement: .object, kind: "callback interface")) == .observed
        )
        #expect(
            secure.measure(property("Tools", placement: .object, kind: "callback interface")) == .wrongKind
        )
        #expect(secure.measure(property("Tools", placement: .object, kind: "namespace")) == .observed)
        #expect(secure.measure(property("Container", placement: .object, kind: "namespace")) == .wrongKind)
        #expect(secure.measure(property("iterate")) == .observed)
        #expect(secure.measure(property("read")) == .partial)
        #expect(secure.measure(property("read", placement: .instance)) == .observed)
        #expect(secure.measure(property("close")) == .unverified)
        #expect(secure.measure(property("check", kind: "attribute")) == .observed)
        #expect(secure.measure(property("iterate", kind: "attribute")) == .partial)
        #expect(secure.measure(property("absent", gates: ["SecureContext"])) == .missing)
        #expect(insecure.measure(property("absent", gates: ["SecureContext"])) == .gated)
        #expect(insecure.measure(property("iterate", gates: ["SecureContext"])) == .unexpected)
    }

    @Test func workerGlobalInheritsAncestorMembersWithoutAcceptingWindowOnlyGlobals() throws {
        let metadata = #"""
            {"spec":{"url":"https://example.test/"},"idlparsed":{"idlNames":{
              "Main":{"type":"interface","extAttrs":[
                {"name":"Exposed","rhs":{"type":"identifier","value":"Window"}},
                {"name":"Global","rhs":{"type":"identifier","value":"Window"}}
              ],"members":[{"name":"iterate","type":"operation","extAttrs":[]},{"name":"extra","type":"operation","extAttrs":[]}]},
              "Container":{"type":"interface","extAttrs":[
                {"name":"Exposed","rhs":{"type":"identifier","value":"Worker"}}
              ],"members":[{"name":"iterate","type":"operation","extAttrs":[]}]},
              "Child":{"type":"interface","inheritance":"Container","extAttrs":[
                {"name":"Exposed","rhs":{"type":"identifier","value":"DedicatedWorker"}},
                {"name":"Global","rhs":{"type":"identifier-list","value":[{"value":"Worker"},{"value":"DedicatedWorker"}]}}
              ]}},"idlExtendedNames":{}}}
            """#
        let data = try JSONDecoder().decode(WebIDLDocument.self, from: Data(metadata.utf8))
        let catalog = WebIDLCatalog(sources: ["test": data])
        let rows = Exposure.measure(
            catalog,
            in: [realm(secure: true, worker: true), realm(secure: false, worker: true)]
        )
        #expect(rows.filter { $0.https == .unexpected }.map(\.idl.property) == ["extra"])
        #expect(rows.first { $0.idl.exposure == "Window" }?.https == .unprobed)
    }
}
