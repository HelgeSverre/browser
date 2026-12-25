import Foundation
import Testing

@testable import Benchmarks

struct BenchmarkTests {
    @Test func computesUnscaledDeviationAndNearestRankWithoutSortingAwayRawSamples() throws {
        let values = [5.0, 1, 3, 100, 2, 7, 6, 8, 9, 4]
        let stats = try Statistics(values)
        #expect(stats.median == 5.5)
        #expect(stats.p90 == 9)
        #expect(stats.medianAbsoluteDeviation == 2.5)
        #expect(try Statistics([2, 100, 1]).median == 2)
        #expect(try Statistics([25]).medianAbsoluteDeviation == 0)
        for invalid in [[], [0.0], [-1], [.infinity], [.nan]] {
            #expect(throws: BenchmarkError.self) { try Statistics(invalid) }
        }
    }

    @Test func comparesOnlyCompatibleMeasurementsAndReportsMissingWorkloads() throws {
        let old = report()
        var current = report()
        current.measurements = [measurement("load", [5, 10, 15]), measurement("new", [1, 2, 3])]
        current.skipped["gpu"] = "Unavailable"
        let summary = try current.describe(relativeTo: old)
        #expect(summary.contains("-50.0%"))
        #expect(summary.contains("Missing paint"))
        #expect(summary.contains("no baseline"))
        #expect(summary.contains("Skipped gpu"))
        current.measurements[0] = measurement("load", [1, 2, 3], version: 2)
        let incompatible = try current.describe(relativeTo: old)
        #expect(incompatible.contains("incompatible"))
        #expect(!incompatible.contains("-90.0%"))
        let otherBuild = try old.describe(relativeTo: report(configuration: "debug"))
        #expect(otherBuild.contains("Incompatible environment"))
        #expect(!otherBuild.contains("+0.0%"))

        let url = try #require(URL(string: "https://example.test/"))
        var page = report()
        page.page = .init(url: url, destination: url, title: "Title", width: 1280, height: 900)
        let changed = try page.describe(relativeTo: old)
        #expect(changed.contains("Different pages"))
        #expect(!changed.contains("+0.0%"))
        #expect(try page.describe(relativeTo: page).contains("+0.0%"))
    }

    @Test func validatesRawSamplesAndExternalResultsBeforeComparison() throws {
        var value = report()
        let data = try JSONEncoder().encode(value)
        let decoded = try JSONDecoder().decode(Report.self, from: data)
        try decoded.validate()
        #expect(decoded.measurements[0].nanoseconds == [30, 10, 20])
        value.schemaVersion = 2
        #expect(throws: BenchmarkError.self) { try value.validate() }
        value = report()
        value.measurements.append(value.measurements[0])
        #expect(throws: BenchmarkError.self) { try value.validate() }
        value.measurements[2] = measurement("new", [1])
        #expect(throws: BenchmarkError.self) { try value.validate() }
        value = report()
        value.chrome = ChromeReference(
            version: "1",
            results: [.init(name: "unknown", batchSize: 32, nanoseconds: [4, 5, 6])]
        )
        #expect(throws: BenchmarkError.self) { try value.validate() }
    }

    @Test func selectsOnceAndRejectsInvalidRunCombinations() throws {
        let tasks = Runner.workloads()
        #expect(Set(tasks.map(\.name)).count == tasks.count)
        let valid = try Options.parse(
            ["-f", "js.", "--filter", "js.sum", "-n1001", "--warmups", "101"],
            workloads: tasks
        )
        #expect(valid?.selected.map(\.name) == tasks.map(\.name).filter { $0.hasPrefix("js.") })
        #expect(valid?.samples == 1001 && valid?.warmups == 101)
        let page = try #require(
            try Options.parse(["--page", "https://example.test/", "--chrome"], workloads: tasks)
        )
        #expect(
            page.page?.host == "example.test" && page.selected.isEmpty && page.chrome && !page.traceLayouts
        )
        let traced = try #require(
            try Options.parse(["--page", "https://example.test/", "--trace-layouts"], workloads: tasks)
        )
        #expect(traced.page?.host == "example.test" && traced.traceLayouts)
        for arguments in [
            ["--page", "missing"], ["--page", "file:///tmp"], ["--page", "https://example.test", "--list"],
            ["--page", "https://example.test", "-f", "js."],
            ["--trace-layouts"], ["--trace-layouts", "-f", "js."],
            ["-n0"], ["--warmups", "-2"], ["--filter", "missing."],
            ["--profile", "5"], ["-f", "css.", "--chrome"], ["--list", "-o", "out"],
            ["--compare", "old", "new", "-n4"],
        ] {
            #expect(throws: (any Error).self) { try Options.parse(arguments, workloads: tasks) }
        }
    }

    @Test func resetsThenChecksEachTrialAndRejectsAnIncorrectResult() async throws {
        var input = 0
        let trial = Trial(before: { input += 1 }, { input }, check: { $0 == 1 })
        _ = try await trial.sample()
        await #expect(throws: BenchmarkError.self) { try await trial.sample() }
        #expect(input == 2)
    }

    private func measurement(_ name: String, _ times: [Double], version: Int = 1) -> WorkloadResult {
        WorkloadResult(name: name, version: version, units: 1, unit: "operation", nanoseconds: times)
    }

    private func report(configuration: String = "release") -> Report {
        Report(
            environment: Environment(
                configuration: configuration,
                compiler: "Swift",
                system: "macOS",
                architecture: "arm64",
                cpu: "CPU",
                logicalCPUs: 4,
                memoryBytes: 8_000_000_000,
                gpu: nil
            ),
            revision: nil,
            timestamp: "2026-01-01T00:00:00Z",
            warmups: 1,
            samples: 3,
            measurements: [measurement("load", [30, 10, 20]), measurement("paint", [5, 5, 6])]
        )
    }
}
