import Foundation
import Networking

extension Page {
    /// Capture tools run console scripts after load, then service due tasks
    /// until the deadline. Replies without a deadline are picked up on the
    /// next short poll.
    package func settle(
        evaluating scripts: [String],
        for duration: Duration?,
        session: BrowserSession = BrowserSession(),
        isolation: isolated (any Actor)? = #isolation
    ) async throws {
        for source in scripts {
            _ = try await evaluateConsole(source, in: console, session: session, isolation: isolation)
        }
        guard let duration else { return }
        let clock = ContinuousClock()
        let end = clock.now + duration
        let (_, wake) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        defer { wake.finish() }
        while clock.now < end {
            try Task.checkCancellation()
            let (deadline, _) = observeTasks(wake)
            if let deadline, deadline <= clock.now {
                _ = try await runDueTask(session: session, isolation: isolation)
                continue
            }
            let poll = clock.now + .milliseconds(10)
            try await Task.sleep(until: min(deadline ?? poll, poll, end), clock: clock)
        }
    }
}
