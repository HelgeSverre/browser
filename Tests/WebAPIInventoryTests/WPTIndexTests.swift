import Foundation
import Testing

@testable import WebAPIInventory

struct WPTIndexTests {
    @Test func evidenceChecksEveryPathInSourceAndTestLists() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let table = "agent/qa/web-api-evidence.tsv"
        let files = [
            "Sources/A.swift", "Sources/B.swift", "Tests/A.swift", "agent/specs/wpt/tests/case.html",
        ]
        for path in files + [table] {
            let url = root.appending(path: path)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try Data().write(to: url)
        }
        func load(_ last: String) throws -> [BehavioralEvidence] {
            let row =
                "Feature\tspec\thttps://example.test/\tSources/A.swift; Sources/B.swift\tTests/A.swift; \(last)\tBehavior\t-"
            try Data(row.utf8).write(to: root.appending(path: table))
            return try BehavioralEvidence.load(from: root, specs: ["spec"])
        }
        let evidence = try #require(load(files[3]).first)
        #expect(evidence.paths == files)
        #expect(evidence.source == "Sources/A.swift; Sources/B.swift")
        #expect(evidence.test == "Tests/A.swift; agent/specs/wpt/tests/case.html")
        for invalid in ["Tests/missing.swift", "Tests/../Sources/A.swift", table, "Tests/", "-"] {
            #expect(throws: InventoryError.self) { try load(invalid) }
        }
    }

    @Test func separatesDeclaredDirectoriesFromDirectIDLTargetsAndRunnerURLs() throws {
        let webref = """
            {"results":[
              {"shortname":"foo-1","series":{"shortname":"foo"},"idl":"idl/foo.idl",
               "tests":{"repository":"\(WPTIndex.repository)","testPaths":["group","group/sub","gone"]}},
              {"shortname":"bar","series":{"shortname":"bar"},"idl":"idl/bar.idl",
               "tests":{"repository":"https://example.org/tests","testPaths":["group"]}},
              {"shortname":"unknown","series":{"shortname":"unknown"},"idl":"idl/unknown.idl"}
            ]}
            """
        let snapshot = """
            revision\t\(WPTIndex.revision)
            directory\tgroup
            directory\tgroup/sub
            interface\tinterfaces/foo.idl
            interface\tinterfaces/bar.idl
            harness\tgroup/sub/idlharness.html\tbar
            harness\tgroup-extra/idlharness.window.js\tbar\tfoo
            harness\tother/idlharness.any.js\tmissing
            unresolved\tother/idlharness.html
            """
        let manifest = """
            {"version":9,"url_base":"/","items":{
              "testharness":{
                "group":{"sub":{"task.any.js":["blob",
                  ["group/sub/task.any.worker.html",{}],["group/sub/task.any.html",{}],
                  ["group/sub/task.any.sharedworker.html",{}],["group/sub/task.any.serviceworker.html",{}],
                  [null,{"jsshell":true}]],
                  "win.window.js":["blob",["group/sub/win.window.html",{}]]}},
                "group-extra":{"other.html":["blob",[null,{}]]}
              },
              "support":{"group":{"ref.html":["blob",[]]}},
              "reftest":{"group":{"check.html":["blob",[null,[["/group/ref.html","=="]],{}]]}}
            }}
            """
        let index = try WPTIndex(
            webref: Data(webref.utf8),
            tree: Data(snapshot.utf8),
            manifest: Data(manifest.utf8)
        )
        let foo = try #require(index.bySpec["foo-1"])
        #expect(foo.interfacePath == "interfaces/foo.idl")
        #expect(foo.paths == ["group", "group/sub"])
        #expect(foo.missingPaths == ["gone"])
        #expect(foo.harnessPaths == ["group/sub/idlharness.html"])
        #expect(foo.directHarnessPaths == ["group-extra/idlharness.window.js"])
        #expect(
            foo.selected == [
                "/group/check.html", "/group/sub/task.any.html", "/group/sub/task.any.worker.html",
                "/group/sub/win.window.html",
            ]
        )
        #expect(index.selected == ["/group-extra/other.html"] + foo.selected)
        #expect(WPTIndex.link("/group/sub/task.any.worker.html").hasSuffix("/group/sub/task.any.js"))
        #expect(WPTIndex.link("/group/sub/win.window.html").hasSuffix("/group/sub/win.window.js"))
        let bar = try #require(index.bySpec["bar"])
        #expect(bar.paths.isEmpty && bar.selected.isEmpty)
        #expect(bar.directHarnessPaths == ["group-extra/idlharness.window.js", "group/sub/idlharness.html"])
        let unknown = try #require(index.bySpec["unknown"])
        #expect(unknown.interfacePath == nil && unknown.directHarnessPaths.isEmpty)
        #expect(index.unresolvedHarnessPaths == ["other/idlharness.any.js", "other/idlharness.html"])
    }
}
