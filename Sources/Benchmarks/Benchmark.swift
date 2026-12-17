import Foundation

enum BenchmarkError: Error, CustomStringConvertible {
    case unavailable(String)
    case invalidResult(String)
    case invalidReport(String)

    var description: String {
        switch self {
        case .unavailable(let reason): reason
        case .invalidResult(let reason): "Benchmark failed: \(reason)"
        case .invalidReport(let reason): "Invalid benchmark report: \(reason)"
        }
    }
}

struct Benchmark {
    let name: String
    let version: Int
    let units: Int
    let unit: String
    let prepare: () async throws -> Trial

    /// Bump the workload version whenever its input, timed boundary or success criteria change.
    init(
        _ name: String,
        version: Int = 1,
        units: Int = 1,
        unit: String = "operation",
        prepare: @escaping () async throws -> Trial
    ) {
        self.name = name
        self.version = version
        self.units = units
        self.unit = unit
        self.prepare = prepare
    }
}

/// Only run() is timed. Setup, per-sample reset, correctness checks and release of the
/// returned value stay outside the measured interval, including during warm-up.
struct Trial {
    let sample: () async throws -> Duration

    init<Value>(
        before: @escaping () throws -> Void = {},
        _ run: @escaping () throws -> Value,
        check: @escaping (Value) throws -> Bool
    ) {
        sample = {
            try autoreleasepool {
                try before()
                let start = ContinuousClock.now
                let value = try run()
                let elapsed = start.duration(to: .now)
                guard try check(value) else { throw BenchmarkError.invalidResult("unexpected output") }
                return elapsed
            }
        }
    }

    private init(sample: @escaping () async throws -> Duration) {
        self.sample = sample
    }

    static func asynchronous<Value>(
        _ run: @escaping () async throws -> Value,
        check: @escaping (Value) throws -> Bool
    ) -> Trial {
        Trial(sample: {
            let start = ContinuousClock.now
            let value = try await run()
            let elapsed = start.duration(to: .now)
            guard try check(value) else { throw BenchmarkError.invalidResult("unexpected output") }
            return elapsed
        })
    }
}
