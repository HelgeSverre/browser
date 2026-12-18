import CryptoKit
import Foundation

/// The pinned Test262 files under `agent/specs/ecma/test262` and the records kept beside them.
struct Test262Corpus {
    /// Give both corpus runners the document executor's stack space. System
    /// worker stacks vary by host and can hit the native guard on valid input.
    static func onDocumentStack<Value: Sendable>(
        _ run: @escaping @Sendable () throws -> Value
    ) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            let thread = Thread { continuation.resume(with: Swift.Result { try run() }) }
            thread.stackSize = 8 * 1024 * 1024
            thread.start()
        }
    }

    struct Scenario: Hashable, Sendable {
        /// Path below the `test` directory, such as `language/expressions/void/S11.4.2_A1.js`.
        var path: String
        var mode: Test262Mode
    }

    struct Result: Sendable {
        var scenario: Scenario
        var outcome: Test262Outcome
    }

    struct Tally: Equatable {
        var files = 0
        var passed = 0
        var skipped = 0
        var failed = 0
    }

    let root: URL
    var harnessDirectory: URL { root.appending(path: "harness") }
    var testDirectory: URL { root.appending(path: "selected/test") }
    var expectationsFile: URL { root.appending(path: "expectations.tsv") }
    var statusFile: URL { root.appending(path: "STATUS.md") }
    var checksumFile: URL { root.appending(path: "SHA256SUMS") }

    static let pinned = Test262Corpus(
        root: URL(filePath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "agent/specs/ecma/test262")
    )

    /// Test files in a stable order. Files named `_FIXTURE` are module dependencies, not tests.
    func testPaths() throws -> [String] {
        try Self.testPaths(in: testDirectory)
    }

    static func testPaths(in testDirectory: URL) throws -> [String] {
        try FileManager.default.subpathsOfDirectory(atPath: testDirectory.path)
            .filter { $0.hasSuffix(".js") && !$0.contains("_FIXTURE") }
            .sorted()
    }

    /// Module entries are selected by front matter; their imported files remain dependencies only.
    func moduleTestPaths() throws -> [String] {
        var modules: [String] = []
        for path in try testPaths() {
            let source = try String(contentsOf: testDirectory.appending(path: path), encoding: .utf8)
            if Test262Metadata(source: source).flags.contains("module") { modules.append(path) }
        }
        return modules
    }

    /// The language group of a test: its directory below `test`.
    static func group(of path: String) -> String {
        (path as NSString).deletingLastPathComponent
    }

    func run(_ path: String, using runner: Test262Runner) throws -> [Result] {
        let data = try Data(contentsOf: testDirectory.appending(path: path))
        let source = String(decoding: data, as: UTF8.self)
        let metadata = Test262Metadata(source: source)
        return Test262Runner.modes(for: metadata).map { mode in
            Result(
                scenario: Scenario(path: path, mode: mode),
                outcome: runner.run(source: source, metadata: metadata, mode: mode, path: path)
            )
        }
    }

    // MARK: Expected failures

    /// Scenarios that are known to fail, with the failure category recorded for each.
    func expectedFailures() throws -> [Scenario: String] {
        guard let text = try? String(contentsOf: expectationsFile, encoding: .utf8) else { return [:] }
        var result: [Scenario: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) where !line.hasPrefix("#") {
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard fields.count == 3, let mode = Test262Mode(rawValue: String(fields[1])) else {
                throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: expectationsFile.path])
            }
            result[Scenario(path: String(fields[0]), mode: mode)] = String(fields[2])
        }
        return result
    }

    static func expectations(for results: [Result]) -> String {
        var lines = [
            "# Test262 scenarios that fail in this engine: path, mode, failure category.",
            "# Generated. Regenerate with TEST262_RECORD=1 swift test --filter Test262ConformanceTests",
        ]
        for result in results {
            guard case .fail(let category, _) = result.outcome else { continue }
            lines.append("\(result.scenario.path)\t\(result.scenario.mode.rawValue)\t\(category)")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    // MARK: Status report

    static func tallies(for results: [Result]) -> [(group: String, tally: Tally)] {
        var tallies: [String: Tally] = [:]
        var files: [String: Set<String>] = [:]
        for result in results {
            let group = group(of: result.scenario.path)
            files[group, default: []].insert(result.scenario.path)
            switch result.outcome {
            case .pass: tallies[group, default: Tally()].passed += 1
            case .skip: tallies[group, default: Tally()].skipped += 1
            case .fail: tallies[group, default: Tally()].failed += 1
            }
        }
        return tallies.keys.sorted().map { group in
            var tally = tallies[group] ?? Tally()
            tally.files = files[group]?.count ?? 0
            return (group, tally)
        }
    }

    static func status(for results: [Result]) -> String {
        let groups = tallies(for: results)
        var total = Tally()
        var lines = [
            "# Test262 status",
            "",
            "Generated by `TEST262_RECORD=1 swift test --filter Test262ConformanceTests`. A scenario is one test",
            "file in one mode. Files without `onlyStrict`, `noStrict` or `raw` run in both modes.",
            "",
            "| Group | Files | Pass | Skip | Fail |",
            "| --- | ---: | ---: | ---: | ---: |",
        ]
        for (group, tally) in groups {
            lines.append(
                "| `\(group)` | \(tally.files) | \(tally.passed) | \(tally.skipped) | \(tally.failed) |"
            )
            total.files += tally.files
            total.passed += tally.passed
            total.skipped += tally.skipped
            total.failed += tally.failed
        }
        lines.append("| **Total** | \(total.files) | \(total.passed) | \(total.skipped) | \(total.failed) |")

        func breakdown(_ title: String, _ header: String, _ counts: [String: Int]) {
            guard !counts.isEmpty else { return }
            lines += ["", "## \(title)", "", "| \(header) | Scenarios |", "| --- | ---: |"]
            for (name, count) in counts.sorted(by: { ($1.value, $0.key) < ($0.value, $1.key) }) {
                lines.append("| \(name) | \(count) |")
            }
        }
        var skips: [String: Int] = [:]
        var failures: [String: Int] = [:]
        for result in results {
            switch result.outcome {
            case .pass: break
            case .skip(let reason): skips[reason, default: 0] += 1
            case .fail(let category, _): failures[category, default: 0] += 1
            }
        }
        breakdown("Skipped", "Reason", skips)
        breakdown("Expected failures", "Category", failures)
        return lines.joined(separator: "\n") + "\n"
    }

    // MARK: Integrity

    /// Paths, relative to the corpus root, whose SHA-256 differs from `SHA256SUMS` or is not listed in it.
    func checksumMismatches() throws -> [String] {
        var expected: [String: String] = [:]
        for line in try String(contentsOf: checksumFile, encoding: .utf8).split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
            guard fields.count == 2 else { continue }
            expected[fields[1].trimmingCharacters(in: .whitespaces)] = String(fields[0])
        }
        var mismatches: [String] = []
        var seen: Set<String> = []
        let hexByte = (0...UInt8.max).map { String(format: "%02x", $0) }
        for directory in ["harness", "selected/test"] {
            for subpath in try FileManager.default.subpathsOfDirectory(
                atPath: root.appending(path: directory).path
            )
            where subpath.hasSuffix(".js") {
                let path = "\(directory)/\(subpath)"
                seen.insert(path)
                let digest = SHA256.hash(data: try Data(contentsOf: root.appending(path: path)))
                if expected[path] != digest.map({ hexByte[Int($0)] }).joined() {
                    mismatches.append(path)
                }
            }
        }
        mismatches.append(contentsOf: expected.keys.filter { !seen.contains($0) })
        return mismatches.sorted()
    }
}
