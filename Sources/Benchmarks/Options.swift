import Commands
import Foundation
import JavaScript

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
    let page: URL?
    let traceLayouts: Bool
    let jitMode: JSJITMode?

    private static let page = Option<URL>(
        "page",
        valueName: "url",
        help: "Measure a scripted HTTP(S) navigation in fresh sessions at 1280 × 900."
    ) { value in
        guard let url = URL(string: value), let scheme = url.scheme?.lowercased(),
            scheme == "http" || scheme == "https", url.host?.isEmpty == false,
            url.user == nil, url.password == nil
        else { return nil }
        return url
    }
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
    ) { Int($0).flatMap { $0 > 0 ? $0 : nil } }
    private static let warmups = Option<Int>(
        "warmups",
        valueName: "count",
        help: "Untimed warm-up samples (default 3)."
    ) { Int($0).flatMap { $0 >= 0 ? $0 : nil } }
    private static let profile = Option<Int>(
        "profile",
        valueName: "seconds",
        help: "Loop a page or a single filtered workload for an external CPU sampler."
    ) { Int($0).flatMap { $0 > 0 ? $0 : nil } }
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
        help: "Also measure shared script functions or page load events in a temporary Chrome profile."
    )
    private static let traceLayouts = Flag(
        "trace-layouts",
        help: "Count and summarize forced layouts triggered during --page runs."
    )
    private static let noJIT = Flag("no-jit", help: "Disable baseline JavaScript JIT compilation.")
    private static let jit = Option<JSJITMode>(
        "jit",
        valueName: "mode",
        help: "Baseline JavaScript JIT mode: auto, off, or force."
    ) { JSJITMode(rawValue: $0.lowercased()) }

    static let command = Command(
        "Benchmarks",
        summary: "Measure checked browser workloads. Use an optimized build for comparisons.",
        parameters: [
            filter, page, traceLayouts, noJIT, jit, samples, warmups, output, baseline, chrome, profile,
            compare, list,
        ]
    )

    static func parse(_ arguments: [String], workloads: [Benchmark]) throws(CommandError) -> Options? {
        let parsed = try command.parse(arguments)
        if parsed.helpRequested { return nil }
        let comparison = parsed[compare]?.map { URL(fileURLWithPath: $0) }
        let filters = parsed.values(for: filter)
        let profile = parsed[profile]
        let page = parsed[page]
        if page != nil, comparison != nil || parsed[list] || !filters.isEmpty {
            throw parsed.error("Use --page without --filter, --compare or --list.")
        }
        if parsed[traceLayouts], page == nil {
            throw parsed.error("Use --trace-layouts with --page.")
        }
        let reportOptions = parsed[output] != nil || parsed[baseline] != nil || parsed[chrome]
        if comparison != nil || parsed[list] {
            guard !reportOptions, parsed[samples] == nil, parsed[warmups] == nil, profile == nil,
                comparison == nil || (!parsed[list] && filters.isEmpty)
            else { throw parsed.error("Use --compare by itself or --list with optional filters.") }
        }
        if profile != nil && (reportOptions || parsed[samples] != nil) {
            throw parsed.error("Use --profile with one filter or page and optional warm-ups.")
        }
        if filters.contains("") { throw parsed.error("A filter must not be empty.") }
        for prefix in filters where !workloads.contains(where: { $0.name.hasPrefix(prefix) }) {
            throw parsed.error("No workload matching '\(prefix)'. See --list.")
        }
        let selected = workloads.filter { task in
            page == nil && (filters.isEmpty || filters.contains { task.name.hasPrefix($0) })
        }
        if profile != nil && page == nil && selected.count != 1 {
            throw parsed.error("Profiling requires exactly one workload.")
        }
        if parsed[chrome], page == nil,
            !ScriptBenchmarks.shared.contains(where: { item in selected.contains { $0.name == item.name } })
        {
            throw parsed.error("No selected workload has a Chrome equivalent.")
        }
        guard !(parsed[noJIT] && parsed[jit] != nil) else {
            throw parsed.error("--no-jit cannot be combined with --jit.")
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
            profile: profile,
            page: page,
            traceLayouts: parsed[traceLayouts],
            jitMode: parsed[noJIT] ? .off : parsed[jit]
        )
    }
}
