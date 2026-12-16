import Commands
import Foundation

struct Options {
    let selected: [Benchmark]
    let samples: Int
    let warmups: Int
    let output: URL?
    let baseline: URL?
    let comparison: [URL]?
    let list: Bool
    let chrome: Bool
    let profile: Int?

    private static let filter = Option<String>(
        "filter",
        short: "f",
        valueName: "prefix",
        repeatable: true,
        help: "Run names starting with this prefix. Repeat for multiple subsets."
    )
    private static let samples = Option<Int>(
        "samples",
        short: "n",
        valueName: "count",
        help: "Measured samples per workload (default 11)."
    ) { Int($0).flatMap { (1...1_000).contains($0) ? $0 : nil } }
    private static let warmups = Option<Int>(
        "warmups",
        valueName: "count",
        help: "Untimed warm-up samples (default 3)."
    ) { Int($0).flatMap { (0...100).contains($0) ? $0 : nil } }
    private static let profile = Option<Int>(
        "profile",
        valueName: "seconds",
        help: "Loop a single filtered workload for an external CPU sampler."
    ) { Int($0).flatMap { (1...300).contains($0) ? $0 : nil } }
    private static let output = Option<String>(
        "output",
        short: "o",
        valueName: "path",
        help: "Write a versioned JSON report."
    )
    private static let baseline = Option<String>(
        "baseline",
        valueName: "path",
        help: "Show timing changes from a previous report."
    )
    private static let compare = MultiValueOption(
        "compare",
        valueNames: ["old.json", "new.json"],
        help: "Compare saved reports without running workloads."
    )
    private static let list = Flag("list", help: "List matching workloads.")
    private static let chrome = Flag(
        "chrome",
        help: "Also time shared script functions in a temporary Chrome profile."
    )

    static let command = Command(
        "Benchmarks",
        summary: "Measure checked browser workloads. Use an optimized build for comparisons.",
        parameters: [filter, samples, warmups, output, baseline, chrome, profile, compare, list]
    )

    static func parse(_ arguments: [String], workloads: [Benchmark]) throws(CommandError) -> Options? {
        let parsed = try command.parse(arguments)
        if parsed.helpRequested { return nil }
        let comparison = parsed[compare]?.map { URL(fileURLWithPath: $0) }
        let filters = parsed.values(for: filter)
        let profile = parsed[profile]
        let reportOptions = parsed[output] != nil || parsed[baseline] != nil || parsed[chrome]
        if comparison != nil || parsed[list] {
            guard !reportOptions, parsed[samples] == nil, parsed[warmups] == nil, profile == nil,
                comparison == nil || (!parsed[list] && filters.isEmpty)
            else { throw parsed.error("Use --compare by itself or --list with optional filters.") }
        }
        if profile != nil && (reportOptions || parsed[samples] != nil) {
            throw parsed.error("Use --profile with one filter and optional warm-ups.")
        }
        if filters.contains("") { throw parsed.error("A filter must not be empty.") }
        for prefix in filters where !workloads.contains(where: { $0.name.hasPrefix(prefix) }) {
            throw parsed.error("No workload matching '\(prefix)'. See --list.")
        }
        let selected = workloads.filter { task in
            filters.isEmpty || filters.contains { task.name.hasPrefix($0) }
        }
        if profile != nil && selected.count != 1 {
            throw parsed.error("Profiling requires exactly one workload.")
        }
        if parsed[chrome]
            && !ScriptBenchmarks.shared.contains(where: { item in selected.contains { $0.name == item.name } }
            )
        {
            throw parsed.error("No selected workload has a Chrome equivalent.")
        }
        return Options(
            selected: selected,
            samples: parsed[samples] ?? 11,
            warmups: parsed[warmups] ?? 3,
            output: parsed[output].map { URL(fileURLWithPath: $0) },
            baseline: parsed[baseline].map { URL(fileURLWithPath: $0) },
            comparison: comparison,
            list: parsed[list],
            chrome: parsed[chrome],
            profile: profile
        )
    }
}
