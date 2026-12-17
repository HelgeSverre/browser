import Foundation
import Testing

@testable import JavaScript

/// TEST262_PARSE_ROOT=/path/to/test262/test swift test --filter Test262ParserTests
/// TEST262_FILTER selects a path substring. TEST262_PARSE_SCOPE=standard selects the standard
/// suites and omits proposal-tagged cases using the matching checkout's features.txt.
/// The default checks every entry, without includes, linking or runtime exclusions.
struct Test262ParserTests {
    private func proposalFeatures(in directory: URL) throws -> Set<String> {
        let url = directory.deletingLastPathComponent().appending(path: "features.txt")
        let lines = try String(contentsOf: url, encoding: .utf8).split(whereSeparator: \.isNewline)
        let start = try #require(lines.firstIndex(of: "## Proposed language features"))
        let end = try #require(lines.firstIndex(of: "## Standard language features"))
        try #require(start < end)
        let proposals = Set(
            lines[start..<end].compactMap { line in
                line.prefix { $0 != "#" }.split(whereSeparator: \.isWhitespace).first.map(String.init)
            }
        )
        try #require(!proposals.isEmpty)
        return proposals
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["TEST262_PARSE_ROOT"] != nil))
    func parseEntries() async throws {
        let environment = ProcessInfo.processInfo.environment
        let root = try #require(environment["TEST262_PARSE_ROOT"])
        try #require(!root.isEmpty)
        let directory = URL(filePath: root).resolvingSymlinksInPath()
        let scope = environment["TEST262_PARSE_SCOPE"] ?? "all"
        try #require(scope == "all" || scope == "standard")
        let proposals = scope == "standard" ? try proposalFeatures(in: directory) : []
        let filter = environment["TEST262_FILTER"] ?? ""
        let paths = try Test262Corpus.testPaths(in: directory).filter {
            filter.isEmpty || $0.contains(filter)
        }
        try #require(!paths.isEmpty)

        // Match the document executor's stack. Swift Testing can schedule a test
        // on a small worker stack that hits the parser's native stack guard early.
        let result: (total: Int, failed: Int) = try await withCheckedThrowingContinuation { continuation in
            let thread = Thread {
                continuation.resume(
                    with: Result {
                        try Self.parse(paths, in: directory, scope: scope, proposals: proposals)
                    }
                )
            }
            thread.stackSize = 8 * 1024 * 1024
            thread.start()
        }
        try #require(result.total > 0)
        #expect(result.failed == 0)
    }

    private static func parse(
        _ paths: [String],
        in directory: URL,
        scope: String,
        proposals: Set<String>
    ) throws -> (total: Int, failed: Int) {
        let context = JSContext(limits: Test262Runner.limits)
        defer { context.invalidate() }

        var totals: [String: Int] = [:]
        var failures: [String: Int] = [:]
        var featureFailures: [String: Int] = [:]
        var omitted = 0
        print("path\tmode\texpected\tcategory\tfeatures\tdetail")
        for path in paths {
            if scope == "standard", path.hasPrefix("staging/") {
                omitted += 1
                continue
            }
            let data = try Data(contentsOf: directory.appending(path: path))
            let source = String(decoding: data, as: UTF8.self)
            let metadata = Test262Metadata(source: source)
            if !proposals.isDisjoint(with: metadata.features) {
                omitted += 1
                continue
            }
            let expected = metadata.negative?.phase == "parse" ? "reject" : "accept"
            for mode in Test262Runner.modes(for: metadata) {
                let name = metadata.flags.contains("module") ? "module" : mode.rawValue
                let group = "\(name) \(expected)"
                totals[group, default: 0] += 1
                let result = Test262Runner.parse(
                    source: source,
                    metadata: metadata,
                    mode: mode,
                    interpreter: context.interpreter
                )
                guard case .finished(.fail(let category, let detail)) = result else { continue }
                failures[group, default: 0] += 1
                let features = metadata.features.isEmpty ? ["(untagged)"] : metadata.features
                for feature in Set(features) { featureFailures[feature, default: 0] += 1 }
                let message = detail.split(whereSeparator: { $0.isNewline || $0 == "\t" }).joined(
                    separator: " "
                )
                print(
                    [path, name, expected, category, features.joined(separator: ","), message].joined(
                        separator: "\t"
                    )
                )
            }
        }

        for group in totals.keys.sorted() {
            print(
                "\(group): \(failures[group, default: 0]) failures in \(totals[group, default: 0]) scenarios"
            )
        }
        for (feature, count) in featureFailures.sorted(by: { (-$0.value, $0.key) < (-$1.value, $1.key) }) {
            print("feature \(feature): \(count) failures")
        }
        let failed = failures.values.reduce(0, +)
        if omitted != 0 { print("Excluded \(omitted) proposal or staging files from the standard scope") }
        print(
            "Test262 parse: \(paths.count - omitted) files, \(totals.values.reduce(0, +)) scenarios, \(failed) failures"
        )
        return (totals.values.reduce(0, +), failed)
    }
}
