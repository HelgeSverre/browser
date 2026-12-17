import Foundation

package enum Runner {
    static func workloads() -> [Benchmark] {
        DocumentBenchmarks.make() + FrameBenchmarks.make() + ScriptBenchmarks.make()
            + BrowserBenchmarks.make() + InteractionBenchmarks.make()
    }

    package static func run(_ arguments: [String]) async throws {
        guard let options = try Options.parse(arguments, workloads: workloads()) else {
            print(Options.command.help)
            return
        }
        if options.list {
            for task in options.selected { print(task.name) }
            return
        }
        if let files = options.comparison {
            let baseline = try Report.read(files[0])
            print(try Report.read(files[1]).describe(relativeTo: baseline))
            return
        }
        let baseline = try options.baseline.map(Report.read)
        var report = Report(
            environment: .current(),
            revision: Environment.revision,
            timestamp: Date.now.ISO8601Format(),
            warmups: options.warmups,
            samples: options.samples
        )
        for task in options.selected {
            do {
                let trial = try await task.prepare()
                for _ in 0..<options.warmups { _ = try await trial.sample() }
                if let seconds = options.profile {
                    let pid = ProcessInfo.processInfo.processIdentifier
                    FileHandle.standardError.write(Data("Profiling \(task.name) in PID \(pid)\n".utf8))
                    let end = ContinuousClock.now.advanced(by: .seconds(seconds))
                    repeat { _ = try await trial.sample() } while ContinuousClock.now < end
                    return
                }
                var times: [Double] = []
                for _ in 0..<options.samples {
                    let time = try await trial.sample().components
                    times.append(Double(time.seconds) * 1e9 + Double(time.attoseconds) / 1e9)
                }
                report.measurements.append(
                    WorkloadResult(
                        name: task.name,
                        version: task.version,
                        units: task.units,
                        unit: task.unit,
                        nanoseconds: times
                    )
                )
            } catch BenchmarkError.unavailable(let reason) {
                if options.profile != nil { throw BenchmarkError.unavailable(reason) }
                report.skipped[task.name] = reason
            } catch {
                throw BenchmarkError.invalidResult("\(task.name) — \(error)")
            }
        }
        if options.chrome {
            let scripts = ScriptBenchmarks.shared.filter { item in
                report.measurements.contains { $0.name == item.name }
            }
            report.chrome = try ChromeReference.run(
                scripts,
                samples: options.samples,
                warmups: options.warmups
            )
        }
        let description = try report.describe(relativeTo: baseline)
        if let output = options.output { try report.write(to: output) }
        print(description)
    }
}
