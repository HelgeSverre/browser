import Accelerate
import Darwin
import Foundation
import Testing

@Suite("Engine and behavior tests are independent of reference pages")
struct SourceIndependenceTests {
    @Test(arguments: ["Sources", "Tests"])
    func noSiteIdentifiersOrFixturePaths(in directory: String) async throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let sourceRoot = root.appending(path: directory)
        let list = try String(
            contentsOf: root.appending(path: "agent").appending(path: "fixtures/site-markers.txt"),
            encoding: .utf8
        )
        let markers = list.split(whereSeparator: \.isNewline).map { $0.lowercased() }
        try #require(!markers.isEmpty)
        let files = try regularFiles(
            in: sourceRoot,
            // The conformance runner verifies and compares its upstream inputs directly.
            skippingTopLevelDirectory: directory == "Tests" ? "AcidTests" : nil
        )
        try #require(files.contains { $0.relativePath.hasSuffix(".swift") })

        let matcher = SiteMarkerMatcher(markers: markers, except: Self.ownLists)
        let workers = min(Self.workerCount, max(files.count, 1))
        var violations: [(path: String, markers: [String])] = []
        try await withThrowingTaskGroup(of: [(String, [String])].self) { group in
            for worker in 0..<workers {
                group.addTask {
                    var scratch: [UInt8] = []
                    var local: [(String, [String])] = []
                    for index in stride(from: worker, to: files.count, by: workers) {
                        let file = files[index]
                        let data = try Data(contentsOf: file.url)
                        let matched = matcher.matches(
                            path: file.relativePath,
                            contents: data,
                            scratch: &scratch
                        )
                        if !matched.isEmpty {
                            local.append((file.relativePath, matched))
                        }
                    }
                    return local
                }
            }
            for try await batch in group {
                violations.append(contentsOf: batch)
            }
        }
        for (path, matched) in violations.sorted(by: { $0.path < $1.path }) {
            for marker in matched {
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

    @Test func markerMatcherHandlesUnicodeBinaryAndPathInputs() {
        var scratch: [UInt8] = []

        // Unicode case-folding: Kelvin sign (U+212A) lowercases to ASCII 'k'.
        let kelvinMatcher = SiteMarkerMatcher(markers: ["kelvin.invalid"])
        #expect(
            kelvinMatcher.matches(
                path: "neutral.swift",
                contents: Data("https://\u{212A}elvin.invalid".utf8),
                scratch: &scratch
            ) == ["kelvin.invalid"]
        )

        // Non-ASCII markers use exact Unicode lowercasing.
        let nonASCIIMatcher = SiteMarkerMatcher(markers: ["øya.invalid"])
        #expect(nonASCIIMatcher.matches(in: "https://ØYA.INVALID") == ["øya.invalid"])
        #expect(nonASCIIMatcher.matches(in: "https://neutral.invalid").isEmpty)

        // Binary files containing NUL bytes and marker matches in relative paths.
        let binaryMatcher = SiteMarkerMatcher(markers: ["example.invalid", "marker-file"])
        var payload = Data([0x00, 0x01, 0x00])
        payload.append(contentsOf: "ExAmPlE.iNvAlId".utf8)
        #expect(
            binaryMatcher.matches(path: "dir/neutral.bin", contents: payload, scratch: &scratch)
                == ["example.invalid"]
        )
        #expect(
            binaryMatcher.matches(
                path: "dir/Marker-File.swift",
                contents: Data("clean".utf8),
                scratch: &scratch
            )
                == ["marker-file"]
        )
    }

    @Test func shellModulesStayOutOfTheEngine() async throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let sources = root.appending(path: "Sources")
        let targets = try FileManager.default.contentsOfDirectory(atPath: sources.path)
            .filter { !$0.hasPrefix(".") }
        let package = Set(targets)

        let entries: [(directory: String, file: SourceFile)] = try ["Sources", "Tests"].flatMap {
            directory in
            try regularFiles(in: root.appending(path: directory), onlySwift: true)
                .map { (directory, $0) }
        }

        let workers = min(Self.workerCount, max(entries.count, 1))
        var violations: [(directory: String, path: String, modules: [String])] = []
        try await withThrowingTaskGroup(of: [(String, String, [String])].self) { group in
            for worker in 0..<workers {
                group.addTask {
                    var local: [(String, String, [String])] = []
                    for index in stride(from: worker, to: entries.count, by: workers) {
                        let (directory, file) = entries[index]
                        let data = try Data(contentsOf: file.url)
                        let fileImports = data.withUnsafeBytes { Self.imports(in: $0) }
                        let firstSegment =
                            file.relativePath.split(separator: "/", maxSplits: 1).first.map(String.init) ?? ""
                        let owner = directory + "/" + firstSegment
                        let rejected = ImportRules.violations(
                            in: owner,
                            imports: fileImports,
                            package: package
                        )
                        if !rejected.isEmpty {
                            local.append((directory, file.relativePath, rejected))
                        }
                    }
                    return local
                }
            }
            for try await batch in group {
                violations.append(contentsOf: batch)
            }
        }
        for (directory, path, modules) in violations.sorted(by: {
            ($0.directory, $0.path) < ($1.directory, $1.path)
        }) {
            for module in modules {
                Issue.record("\(directory)/\(path) must not import \(module).")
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
        let source =
            "import Foundation\r\n"
            + "@testable import Browser\n"
            + "public import struct Graphics.Color\n"
            + "// import Profile import Workspace\n"
            + "let text = \"import Workspace\"\n"
            + "private import enum Layout.Box"
        #expect(imports(in: source) == ["Foundation", "Browser", "Graphics", "Layout"])
    }

    private func imports(in source: String) -> [String] {
        var copy = source
        return copy.withUTF8 { utf8 in
            Self.imports(in: UnsafeRawBufferPointer(utf8))
        }
    }

    private static let importNeedle: [UInt8] = Array("import ".utf8)

    private static func imports(in bytes: UnsafeRawBufferPointer) -> [String] {
        guard let base = bytes.baseAddress, bytes.count >= importNeedle.count else { return [] }
        let count = bytes.count
        let bytePtr = base.assumingMemoryBound(to: UInt8.self)
        var result: [String] = []
        importNeedle.withUnsafeBytes { needleRaw in
            let needleBase = needleRaw.baseAddress!
            let needleCount = needleRaw.count
            var offset = 0
            while offset + needleCount <= count {
                guard let found = memmem(base + offset, count - offset, needleBase, needleCount)
                else { break }
                let matchPos = base.distance(to: found)
                var lineStart = matchPos
                while lineStart > 0 && bytePtr[lineStart - 1] != 0x0A {
                    lineStart -= 1
                }
                let searchEndStart = matchPos + needleCount
                let lineEnd: Int
                if let nl = memchr(base + searchEndStart, Int32(0x0A), count - searchEndStart) {
                    lineEnd = base.distance(to: nl)
                } else {
                    lineEnd = count
                }
                let slice = UnsafeBufferPointer(start: bytePtr + lineStart, count: lineEnd - lineStart)
                let chunk = String(decoding: slice, as: UTF8.self)
                for line in chunk.split(whereSeparator: \.isNewline) {
                    if let module = parseImport(from: line) {
                        result.append(module)
                    }
                }
                offset = lineEnd < count ? lineEnd + 1 : count
            }
        }
        return result
    }

    private static func parseImport(from line: Substring) -> String? {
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

    @Test func onlyTheAddressOfOurOwnFilterListsIsExempt() {
        let markers = ["owner-name"]
        let own = "https://lists.example/owner-name/lists/"
        #expect(matches(in: own + "one.txt", markers: markers, except: own).isEmpty)
        #expect(matches(in: own + "owner-name.txt", markers: markers, except: own) == markers)
        #expect(matches(in: "https://lists.example/owner-name/", markers: markers, except: own) == markers)
        // Stripping the exempt prefix must not hide a marker formed across the gap.
        #expect(matches(in: "owner-" + own + "name", markers: markers, except: own) == markers)
    }

    /// The lists that this project maintains live in a repository of their own. Its owner is also a marker.
    private static let ownLists = "https://raw.githubusercontent.com/helgesverre/browser-filter-lists/"

    private static var workerCount: Int {
        min(max(ProcessInfo.processInfo.activeProcessorCount, 1), 8)
    }

    private func matches(in text: String, markers: [String], except own: String = "") -> [String] {
        SiteMarkerMatcher(markers: markers, except: own).matches(in: text)
    }

    private struct SourceFile: Sendable {
        let relativePath: String
        let url: URL
    }

    private func regularFiles(
        in directory: URL,
        skippingTopLevelDirectory excludedDirectory: String? = nil,
        onlySwift: Bool = false
    ) throws -> [SourceFile] {
        let base = directory.resolvingSymlinksInPath()
        let basePath = base.path(percentEncoded: false)
        let prefix = basePath.hasSuffix("/") ? basePath : basePath + "/"
        guard
            let enumerator = FileManager.default.enumerator(
                at: base,
                includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey]
            )
        else {
            return []
        }
        var files: [SourceFile] = []
        for case let url as URL in enumerator {
            let fullPath = url.path(percentEncoded: false)
            guard fullPath.hasPrefix(prefix) else { continue }
            let relativePath = String(fullPath.dropFirst(prefix.count))
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey])
            if let excludedDirectory, relativePath == excludedDirectory, values.isDirectory == true {
                enumerator.skipDescendants()
                continue
            }
            if let excludedDirectory, relativePath.hasPrefix(excludedDirectory + "/") {
                continue
            }
            guard values.isRegularFile == true else { continue }
            if onlySwift, !relativePath.hasSuffix(".swift") { continue }
            files.append(SourceFile(relativePath: relativePath, url: url))
        }
        return files
    }
}

/// Fast UTF-8 marker pre-filter backed by ASCII case-folding (`vImage`) and `memmem`.
/// Any candidate hit, exempt-prefix hit, or Unicode fold edge case (`İ`, `K`) falls back to exact
/// Swift `String` matching so detection semantics stay identical.
private struct SiteMarkerMatcher: Sendable {
    let markers: [String]
    let own: String
    private let asciiNeedles: [[UInt8]]
    private let canFastFilter: Bool
    private let patternsHaveNoNewline: Bool

    private static let asciiLowercaseTable: [UInt8] = (0..<256).map { (byte: Int) -> UInt8 in
        (byte >= 65 && byte <= 90) ? UInt8(byte + 32) : UInt8(byte)
    }

    // The only non-ASCII Unicode scalars whose `String.lowercased()` contains an ASCII byte:
    // U+0130 (İ -> "i\u{0307}") and U+212A (K -> "k").
    private static let nonASCIIFoldNeedles: [[UInt8]] = [
        [0xC4, 0xB0],
        [0xE2, 0x84, 0xAA],
    ]

    init(markers: [String], except own: String = "") {
        self.markers = markers
        self.own = own
        let allASCII =
            markers.allSatisfy { $0.utf8.allSatisfy { $0 < 0x80 } }
            && own.utf8.allSatisfy { $0 < 0x80 }
        self.canFastFilter = allASCII
        self.patternsHaveNoNewline =
            !own.contains("\n") && markers.allSatisfy { !$0.contains("\n") }
        if allASCII {
            var needles: [[UInt8]] = []
            needles.reserveCapacity(markers.count + 3)
            for marker in markers where !marker.isEmpty {
                needles.append(Array(marker.utf8))
            }
            if !own.isEmpty {
                needles.append(Array(own.lowercased().utf8))
            }
            needles.append(contentsOf: Self.nonASCIIFoldNeedles)
            self.asciiNeedles = needles
        } else {
            self.asciiNeedles = []
        }
    }

    func matches(in text: String) -> [String] {
        if canFastFilter {
            var copy = text
            let hit = copy.withUTF8 { utf8 in
                var scratch: [UInt8] = []
                return mightMatch(UnsafeRawBufferPointer(utf8), scratch: &scratch)
            }
            if !hit { return [] }
        }
        return exactMatches(in: text)
    }

    func matches(path: String, contents: Data, scratch: inout [UInt8]) -> [String] {
        if canFastFilter, patternsHaveNoNewline {
            var pathCopy = path
            let pathHit = pathCopy.withUTF8 { utf8 in
                mightMatch(UnsafeRawBufferPointer(utf8), scratch: &scratch)
            }
            let contentHit =
                pathHit
                || contents.withUnsafeBytes { raw in
                    mightMatch(raw, scratch: &scratch)
                }
            if !contentHit { return [] }
        }
        let source = String(decoding: contents, as: UTF8.self)
        return exactMatches(in: path + "\n" + source)
    }

    private func exactMatches(in text: String) -> [String] {
        let normalized = text.lowercased().replacingOccurrences(of: own, with: "")
        return markers.filter { normalized.contains($0) }
    }

    private func mightMatch(_ bytes: UnsafeRawBufferPointer, scratch: inout [UInt8]) -> Bool {
        guard let base = bytes.baseAddress, bytes.count > 0 else { return false }
        let count = bytes.count
        if scratch.count < count {
            scratch = [UInt8](unsafeUninitializedCapacity: count) { _, initializedCount in
                initializedCount = count
            }
        }
        return scratch.withUnsafeMutableBytes { dstRaw in
            guard let dstBase = dstRaw.baseAddress else { return false }
            var src = vImage_Buffer(
                data: UnsafeMutableRawPointer(mutating: base),
                height: 1,
                width: vImagePixelCount(count),
                rowBytes: count
            )
            var dst = vImage_Buffer(
                data: dstBase,
                height: 1,
                width: vImagePixelCount(count),
                rowBytes: count
            )
            Self.asciiLowercaseTable.withUnsafeBufferPointer { table in
                _ = vImageTableLookUp_Planar8(
                    &src,
                    &dst,
                    table.baseAddress!,
                    vImage_Flags(kvImageNoFlags)
                )
            }
            for needle in asciiNeedles {
                let found = needle.withUnsafeBytes { nb in
                    memmem(dstBase, count, nb.baseAddress!, nb.count) != nil
                }
                if found { return true }
            }
            return false
        }
    }
}

/// The shell (window chrome, interface kit, tab and profile models) may use the engine, never the reverse.
enum ImportRules {
    static let shell: Set<String> = ["Interface", "Workspace", "Profile"]

    /// Returns the imports of a file under `owner` (such as "Sources/Layout") that its layer may not use.
    static func violations(in owner: String, imports: [String], targets: [String]) -> [String] {
        violations(in: owner, imports: imports, package: Set(targets))
    }

    static func violations(in owner: String, imports: [String], package: Set<String>) -> [String] {
        imports.filter { module in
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
