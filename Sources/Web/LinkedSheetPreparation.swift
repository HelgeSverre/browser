import CSS
import Synchronization

/// Prepare only immutable CSS. The document still decides which sheets to
/// consume and where to report their diagnostics on its first style read.
final class LinkedSheetPreparation {
    private struct Result: Sendable {
        let sheet: ParsedAuthorStyleSheet
        let warnings: [(String, Int, Int)]
    }

    private final class Job: Sendable {
        let css: String
        let preferences: MediaPreferences
        private let result = Mutex<Result?>(nil)

        init(_ css: String, preferences: MediaPreferences) {
            self.css = css
            self.preferences = preferences
        }

        // A synchronous style read can run this parse itself. No suspension,
        // DOM access or console callbacks occur while holding the per-sheet lock.
        func parse(at width: Double) -> Result {
            result.withLock { result in
                if let result { return result }
                var warnings: [(String, Int, Int)] = []
                let sheet = StyleSheet.parseAuthorSheet(css, viewportWidth: width, preferences: preferences) {
                    warnings.append(($0, $1, $2))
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
        let ordered = inputs.map { Job($0.css, preferences: preferences) }
        jobs = Dictionary(uniqueKeysWithValues: zip(inputs.map(\.identifier), ordered))
        worker = Task(executorPreference: DocumentExecutor.shared) {
            for job in ordered {
                guard !Task.isCancelled else { return }
                _ = job.parse(at: viewportWidth)
            }
        }
    }

    deinit { worker.cancel() }

    func sheet(for input: DocumentStyleSheets.Input, unsupported: (String, Int, Int) -> Void)
        -> ParsedAuthorStyleSheet?
    {
        guard let job = jobs[input.identifier], job.css == input.css else { return nil }
        let result = job.parse(at: width)
        for (name, line, column) in result.warnings { unsupported(name, line, column) }
        return result.sheet
    }
}
