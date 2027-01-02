import Foundation

/// All realms use the same monotonic estimate of the Unix epoch. Quantize both
/// endpoints to millisecond ticks, including timestamps passed to callbacks.
struct PerformanceClock: Sendable {
    private static let epoch = ContinuousClock.now - .seconds(Date().timeIntervalSince1970)
    let now: @Sendable () -> ContinuousClock.Instant
    let timeOrigin: Double
    let origin: ContinuousClock.Instant

    init(
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
        origin: ContinuousClock.Instant? = nil
    ) {
        self.now = now
        self.origin = origin ?? now()
        timeOrigin = Self.ticks(self.origin)
    }

    private static func ticks(_ instant: ContinuousClock.Instant) -> Double {
        let elapsed = epoch.duration(to: instant).components
        return Double(elapsed.seconds * 1_000 + elapsed.attoseconds / 1_000_000_000_000_000)
    }

    func timestamp(at instant: ContinuousClock.Instant) -> Double {
        max(0, Self.ticks(instant) - timeOrigin)
    }

    var currentTime: Double { timestamp(at: now()) }
}
