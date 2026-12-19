import Foundation
import Testing

@testable import WebAPIInventory

struct WPTIndexTests {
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
