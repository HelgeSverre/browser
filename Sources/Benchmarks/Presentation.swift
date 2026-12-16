import Foundation

extension Report {
    func describe(relativeTo baseline: Report? = nil) throws -> String {
        try validate()
        try baseline?.validate()
        let host = environment
        let commit = revision.map { String($0.prefix(12)) + ($0.hasSuffix("-dirty") ? "*" : "") } ?? "unknown"
        var lines = [
            "\(commit)  \(host.configuration)  \(host.cpu)  \(host.system)",
            "\(samples) samples, \(warmups) warm-ups per workload. Times in milliseconds.",
        ]
        let previous = baseline?.measurements ?? []
        var comparable = true
        if let baseline {
            lines.append("Baseline \(baseline.revision ?? "unknown")  \(baseline.samples) samples")
            if baseline.environment != environment || baseline.warmups != warmups {
                comparable = false
                lines.append("Incompatible environment or warm-up count. Timing changes are suppressed.")
            } else {
                lines.append("Change in median time. Negative means faster.")
            }
        }
        func columns(_ name: String, _ median: String, _ p90: String, _ mad: String, _ extra: String)
            -> String
        {
            func right(_ value: String) -> String {
                String(repeating: " ", count: max(1, 11 - value.count)) + value
            }
            return name.padding(toLength: max(33, name.count), withPad: " ", startingAt: 0)
                + right(median) + right(p90) + right(mad) + "   " + extra
        }
        func ms(_ value: Double) -> String { String(format: "%.4f", value / 1e6) }
        lines.append(columns("Workload", "Median", "P90", "MAD", baseline == nil ? "Throughput" : "Change"))
        for item in measurements {
            let stats = try Statistics(item.nanoseconds)
            let extra: String
            if baseline == nil {
                extra = String(format: "%.1f", Double(item.units) * 1e9 / stats.median) + " \(item.unit)/s"
            } else if let old = previous.first(where: { $0.name == item.name }) {
                if comparable && item.matches(old) {
                    let delta = stats.median / (try Statistics(old.nanoseconds).median) - 1
                    extra = String(format: "%+.1f%%", 100 * delta)
                } else {
                    extra = "incompatible"
                }
            } else {
                extra = "no baseline"
            }
            lines.append(
                columns(item.name, ms(stats.median), ms(stats.p90), ms(stats.medianAbsoluteDeviation), extra)
            )
        }
        for key in skipped.keys.sorted() { lines.append("Skipped \(key) — \(skipped[key] ?? "")") }
        let names = Set(measurements.map(\.name)).union(skipped.keys)
        for item in previous where !names.contains(item.name) { lines.append("Missing \(item.name)") }
        if let chrome {
            lines.append(
                "Chrome \(chrome.version)  Warm batched function calls, excluding parse and startup."
            )
            for reference in chrome.results {
                guard let current = measurements.first(where: { $0.name == reference.name }) else { continue }
                let time = try Statistics(reference.nanoseconds).median
                let ratio = try Statistics(current.nanoseconds).median / time
                lines.append(
                    "\(reference.name)  Chrome \(ms(time)) ms/call × \(reference.batchSize) calls/batch"
                        + "  Browser / Chrome \(String(format: "%.1f", ratio))×"
                )
            }
        }
        return lines.joined(separator: "\n")
    }
}
