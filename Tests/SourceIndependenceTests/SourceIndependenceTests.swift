import Foundation
import Testing

@Suite("Engine and behavior tests are independent of reference pages")
struct SourceIndependenceTests {
    @Test(arguments: ["Sources", "Tests"])
    func noSiteIdentifiersOrFixturePaths(in directory: String) throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let sourceRoot = root.appending(path: directory)
        let list = try String(
            contentsOf: root.appending(path: "agent").appending(path: "fixtures/site-markers.txt"),
            encoding: .utf8
        )
        let markers = list.split(whereSeparator: \.isNewline).map { $0.lowercased() }
        try #require(!markers.isEmpty)
        let files = try FileManager.default.subpathsOfDirectory(atPath: sourceRoot.path)
        try #require(files.contains { $0.hasSuffix(".swift") })
        for path in files.sorted() {
            // The conformance runner verifies and compares its upstream inputs directly.
            if directory == "Tests", path.hasPrefix("AcidTests/") { continue }
            let url = sourceRoot.appending(path: path)
            guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
            let source = String(decoding: try Data(contentsOf: url), as: UTF8.self)
            for marker in matches(in: path + "\n" + source, markers: markers, except: Self.ownLists) {
                Issue.record(
                    "\(directory)/\(path) contains '\(marker)'. Reduce the case to neutral inputs."
                )
            }
        }
    }

    @Test func catchesCommentsAndSelectorsRegardlessOfCase() {
        let markers = ["example.invalid", ".unique-test-id"]
        #expect(matches(in: "/* www.Example.Invalid */", markers: markers) == ["example.invalid"])
        #expect(matches(in: #"let selector = ".UNIQUE-test-id""#, markers: markers) == [".unique-test-id"])
        #expect(matches(in: "node.matches(selector)", markers: markers).isEmpty)
    }

    @Test func shellModulesStayOutOfTheEngine() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let sources = root.appending(path: "Sources")
        let targets = try FileManager.default.contentsOfDirectory(atPath: sources.path)
            .filter { !$0.hasPrefix(".") }
        for directory in ["Sources", "Tests"] {
            let base = root.appending(path: directory)
            for path in try FileManager.default.subpathsOfDirectory(atPath: base.path).sorted()
            where path.hasSuffix(".swift") {
                let source = try String(contentsOf: base.appending(path: path), encoding: .utf8)
                let owner = directory + "/" + (path.split(separator: "/").first.map(String.init) ?? "")
                for module in ImportRules.violations(
                    in: owner,
                    imports: imports(in: source),
                    targets: targets
                ) {
                    Issue.record("\(directory)/\(path) must not import \(module).")
                }
            }
        }
    }

    @Test(arguments: [
        ("Sources/Layout", ["Interface"], ["Interface"]),
        ("Sources/Web", ["Foundation", "Profile", "SwiftUI"], ["Profile", "SwiftUI"]),
        ("Sources/Browser", ["AppKit", "Interface", "Workspace", "Profile", "Web"], []),
        ("Sources/Gallery", ["Interface", "Commands", "Workspace"], ["Workspace"]),
        ("Sources/Interface", ["AppKit", "QuartzCore", "Graphics"], ["Graphics"]),
        ("Sources/Workspace", ["Foundation", "AppKit"], ["AppKit"]),
        ("Sources/Profile", ["Foundation", "Platform", "Workspace", "Web"], ["Workspace", "Web"]),
        ("Tests/ProfileTests", ["Testing", "Profile"], []),
        ("Tests/WebTests", ["Testing", "Web", "Workspace"], ["Workspace"]),
        ("Tests/BrowserTests", ["Browser", "Interface", "Profile"], []),
    ])
    func importRulesKeepEachLayerInItsPlace(owner: String, imports: [String], rejected: [String]) {
        let targets = [
            "Browser", "Commands", "Gallery", "Graphics", "Interface", "Layout", "Platform", "Profile",
            "Web", "Workspace",
        ]
        #expect(ImportRules.violations(in: owner, imports: imports, targets: targets) == rejected)
    }

    @Test func importsAreReadFromEveryDeclarationForm() {
        let source = """
            import Foundation
            @testable import Browser
            public import struct Graphics.Color
            // import Profile
            let text = "import Workspace"
            """
        #expect(imports(in: source) == ["Foundation", "Browser", "Graphics"])
    }

    private func imports(in source: String) -> [String] {
        source.split(whereSeparator: \.isNewline).compactMap { line in
            var words = line.split(separator: " ")[...]
            while let first = words.first,
                first.hasPrefix("@") || ["public", "internal", "private"].contains(first)
            {
                words = words.dropFirst()
            }
            guard words.first == "import" else { return nil }
            words = words.dropFirst()
            if let kind = words.first,
                ["struct", "class", "enum", "protocol", "func", "typealias", "var", "let"].contains(kind)
            {
                words = words.dropFirst()
            }
            return words.first.map { String($0.split(separator: ".")[0]) }
        }
    }

    @Test func onlyTheAddressOfOurOwnFilterListsIsExempt() {
        let markers = ["owner-name"]
        let own = "https://lists.example/owner-name/lists/"
        #expect(matches(in: own + "one.txt", markers: markers, except: own).isEmpty)
        #expect(matches(in: own + "owner-name.txt", markers: markers, except: own) == markers)
        #expect(matches(in: "https://lists.example/owner-name/", markers: markers, except: own) == markers)
    }

    /// The lists that this project maintains live in a repository of their own. Its owner is also a marker.
    private static let ownLists = "https://raw.githubusercontent.com/helgesverre/browser-filter-lists/"

    private func matches(in text: String, markers: [String], except own: String = "") -> [String] {
        let normalized = text.lowercased().replacingOccurrences(of: own, with: "")
        return markers.filter { normalized.contains($0) }
    }
}

/// The shell (window chrome, interface kit, tab and profile models) may use the engine, never the reverse.
enum ImportRules {
    static let shell: Set<String> = ["Interface", "Workspace", "Profile"]

    /// Returns the imports of a file under `owner` (such as "Sources/Layout") that its layer may not use.
    static func violations(in owner: String, imports: [String], targets: [String]) -> [String] {
        let package = Set(targets)
        return imports.filter { module in
            switch owner {
            case "Sources/Browser", "Tests/BrowserTests": false
            case "Sources/Gallery": package.contains(module) && module != "Interface" && module != "Commands"
            case "Sources/Interface": package.contains(module)
            case "Sources/Workspace": package.contains(module) || module == "AppKit"
            case "Sources/Profile": (package.contains(module) && module != "Platform") || module == "AppKit"
            case "Tests/InterfaceTests": shell.contains(module) && module != "Interface"
            case "Tests/WorkspaceTests": shell.contains(module) && module != "Workspace"
            case "Tests/ProfileTests": shell.contains(module) && module != "Profile"
            default: shell.contains(module) || module == "SwiftUI"
            }
        }
    }
}
