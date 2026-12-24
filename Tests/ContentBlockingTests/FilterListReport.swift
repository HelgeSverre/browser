import Foundation
import Testing

@testable import ContentBlocking

/// Reports what the engine leaves out of real lists and what they cost. It runs only when `FILTER_LISTS`
/// names a folder with downloaded `.txt` lists, because the lists change every day and are not ours to keep.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["FILTER_LISTS"] != nil))
struct FilterListReport {
    @Test func report() throws {
        let folder = URL(filePath: try #require(ProcessInfo.processInfo.environment["FILTER_LISTS"]))
        let lists = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "txt" }
            .sorted { $0.path < $1.path }
            .map {
                FilterList(
                    id: $0.deletingPathExtension().lastPathComponent,
                    main: Array(try Data(contentsOf: $0)),
                    trust: .full
                )
            }
        let engine = FilterEngine(lists)
        for (id, summary) in engine.summaries.sorted(by: { $0.key < $1.key }) {
            print("\(id): \(summary.applied) applied, \(summary.skipped.values.reduce(0, +)) skipped")
        }
        let reasons = engine.summaries.values.reduce(into: [String: Int]()) { counts, summary in
            for (reason, count) in summary.skipped { counts[reason.description, default: 0] += count }
        }
        for (reason, count) in reasons.sorted(by: { ($1.value, $0.key) < ($0.value, $1.key) }) {
            print("  \(count) \(reason)")
        }

        let page = try #require(URL(string: "https://www.news.example/article"))
        let requests = (0..<2000).compactMap { index in
            URL(
                string:
                    "https://cdn\(index % 97).site\(index % 53).example/js/\(index)/main.min.js?v=\(index)"
            )
            .flatMap { FilterRequest(url: $0, source: page, types: .script) }
        }
        print("compile", median { _ = FilterEngine(lists) })
        print(
            "decision",
            median { for request in requests { _ = engine.decision(for: request) } } / requests.count
        )
        print("hiding rules", median { _ = engine.hidingRules(for: page) })
    }

    /// The time that this thread ran, which other work on the computer hardly changes.
    private func median(_ body: () -> Void) -> Duration {
        let times = (0..<5).map { _ in
            let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            body()
            return clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start
        }
        return .nanoseconds(Int64(times.sorted()[2]))
    }
}
