import Foundation
import Layout
import Networking

extension Page {
    /// Capture tools run console scripts after load, then service due tasks
    /// until the deadline. Replies without a deadline are picked up on the
    /// next short poll. Paints reach no screen, but scripts that observe
    /// intersections or sizes only hear about them after one.
    package func settle(
        evaluating scripts: [String],
        for duration: Duration?,
        session: BrowserSession = BrowserSession(),
        isolation: isolated (any Actor)? = #isolation
    ) async throws {
        var layout: LayoutEngine?
        func syncLayout(applying update: TaskUpdate? = nil) {
            guard let viewport = clientGeometry?.viewport else { return }
            if let update {
                _ = update.applyLayout(to: &layout)
            }
            if layout == nil {
                layout = makeLayout(
                    viewport: viewport.size,
                    scale: viewport.scale,
                    scrollbarStyle: viewport.scrollbarStyle
                )
            }
            if let bridge = self.scripts,
                bridge.intersectionObservers.hasTargets || bridge.resizeObservers.hasTargets
            {
                _ = layout?.paint(scroll: location.history.scroll ?? 0)
            }
        }
        if duration != nil {
            syncLayout()
        }
        for source in scripts {
            let update = try await evaluateConsole(
                source,
                in: console,
                session: session,
                isolation: isolation
            )
            if duration != nil { syncLayout(applying: update) }
        }
        guard let duration else { return }
        let clock = ContinuousClock()
        let end = clock.now + duration
        let (_, wake) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        defer { wake.finish() }
        while clock.now < end {
            try Task.checkCancellation()
            let (deadline, _) = observeTasks(wake)
            if let deadline, deadline <= frameClock() {
                let update = try await runDueTask(session: session, isolation: isolation)
                syncLayout(applying: update)
                if update != nil { continue }
            }
            let poll = clock.now + .milliseconds(10)
            let future = deadline.flatMap { $0 > clock.now ? $0 : nil }
            try await Task.sleep(until: min(future ?? poll, poll, end), clock: clock)
        }
    }
}
