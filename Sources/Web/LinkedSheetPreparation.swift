import CSS
import Synchronization

/// Prepare only immutable CSS. The document still decides which sheets to
/// consume and where to report their diagnostics on its first style read.
final class LinkedSheetPreparation {
    private typealias Warning = (String, Int, Int, ExternalStyleSheet?)

    private struct Result: Sendable {
        let sheet: ParsedAuthorStyleSheet
        let warnings: [Warning]
    }

    private final class Job: Sendable {
        let content: StyleSheetContent
        let preferences: MediaPreferences
        private let result = Mutex<Result?>(nil)

        init(_ content: StyleSheetContent, preferences: MediaPreferences) {
            self.content = content
            self.preferences = preferences
        }

        // A synchronous style read can run this parse itself. No suspension,
        // DOM access or console callbacks occur while holding the per-sheet lock.
        func parse(at width: Double) -> Result {
            result.withLock { result in
                if let result { return result }
                var warnings: [Warning] = []
                let sheet = content.parse(viewportWidth: width, preferences: preferences) {
                    warnings.append(($0, $1, $2, $3))
                }
                let parsed = Result(sheet: sheet, warnings: warnings)
                result = parsed
                return parsed
            }
        }
    }

    private let jobs: [ObjectIdentifier: Job]
    private let width: Double
    private let worker: Task<Void, Never>

    init?(_ inputs: [DocumentStyleSheets.Input], viewportWidth: Double, preferences: MediaPreferences) {
        guard !inputs.isEmpty else { return nil }
        width = viewportWidth
        let ordered = inputs.map { Job($0.content, preferences: preferences) }
        jobs = Dictionary(uniqueKeysWithValues: zip(inputs.map(\.identifier), ordered))
        worker = Task(executorPreference: DocumentExecutor.shared) {
            // The synchronous style read consumes sheet order from the front.
            // Starting at the end lets its independent immutable parse overlap
            // that first read instead of contending for the same sheet lock.
            for job in ordered.reversed() {
                guard !Task.isCancelled else { return }
                _ = job.parse(at: viewportWidth)
            }
        }
    }

    deinit { worker.cancel() }

    func sheet(for input: DocumentStyleSheets.Input, report: StyleSheetContent.Report)
        -> ParsedAuthorStyleSheet?
    {
        guard let job = jobs[input.identifier], job.content == input.content else { return nil }
        let result = job.parse(at: width)
        for (name, line, column, sheet) in result.warnings { report(name, line, column, sheet) }
        return result.sheet
    }
}
