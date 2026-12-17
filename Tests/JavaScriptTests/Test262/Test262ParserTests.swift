import Foundation
import Testing

@testable import JavaScript

/// TEST262_PARSE_ROOT=/path/to/test262/test swift test --filter Test262ParserTests
/// Set TEST262_FILTER to a path substring for a smaller run. No includes, module linking,
/// feature skips or runtime expectations apply to this inventory.
struct Test262ParserTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["TEST262_PARSE_ROOT"] != nil))
    func parseEntries() throws {
        let environment = ProcessInfo.processInfo.environment
        let root = try #require(environment["TEST262_PARSE_ROOT"])
        try #require(!root.isEmpty)
        let directory = URL(filePath: root).resolvingSymlinksInPath()
        let filter = environment["TEST262_FILTER"] ?? ""
        let paths = try Test262Corpus.testPaths(in: directory).filter {
            filter.isEmpty || $0.contains(filter)
        }
        try #require(!paths.isEmpty)

        let context = JSContext(limits: Test262Runner.limits)
        defer { context.invalidate() }

        var totals: [String: Int] = [:]
        var failures: [String: Int] = [:]
        var featureFailures: [String: Int] = [:]
        print("path\tmode\texpected\tcategory\tfeatures\tdetail")
        for path in paths {
            let data = try Data(contentsOf: directory.appending(path: path))
            let source = String(decoding: data, as: UTF8.self)
            let metadata = Test262Metadata(source: source)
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
        print(
            "Test262 parse: \(paths.count) files, \(totals.values.reduce(0, +)) scenarios, \(failed) failures"
        )
        #expect(failed == 0)
    }
}
