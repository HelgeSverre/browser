import Foundation
import Metal

struct Environment: Codable, Equatable {
    let configuration: String
    let compiler: String
    let system: String
    let architecture: String
    let cpu: String
    let logicalCPUs: Int
    let memoryBytes: UInt64
    let gpu: String?

    static func current() -> Environment {
        #if DEBUG
            let build = "debug"
        #else
            let build = "release"
        #endif
        #if arch(arm64)
            let architecture = "arm64"
        #else
            let architecture = "x86_64"
        #endif
        let process = ProcessInfo.processInfo
        return Environment(
            configuration: build,
            compiler: read("swiftc", "--version") ?? "unknown",
            system: process.operatingSystemVersionString,
            architecture: architecture,
            cpu: read("sysctl", "-n", "machdep.cpu.brand_string") ?? "unknown",
            logicalCPUs: process.processorCount,
            memoryBytes: process.physicalMemory,
            gpu: MTLCreateSystemDefaultDevice()?.name
        )
    }

    /// Only record a source revision when running from the package checkout.
    static var revision: String? {
        guard FileManager.default.fileExists(atPath: "Sources/Benchmarks/Runner.swift"),
            let revision = read("git", "rev-parse", "HEAD")
        else { return nil }
        let modified = read("git", "status", "--porcelain", "--", "Package.swift", "Sources") != nil
        return modified ? revision + "-dirty" : revision
    }

    private static func read(_ arguments: String...) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return nil }
            return String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).first.map(
                String.init
            )
        } catch {
            return nil
        }
    }
}

struct Statistics: Equatable {
    let median: Double
    let p90: Double
    let medianAbsoluteDeviation: Double

    init(_ nanoseconds: [Double]) throws {
        guard !nanoseconds.isEmpty, nanoseconds.allSatisfy({ $0.isFinite && $0 > 0 && $0 <= 86_400e9 })
        else { throw BenchmarkError.invalidReport("expected finite, positive sample durations") }
        func midpoint(_ ordered: [Double]) -> Double {
            let mid = ordered.count / 2
            return ordered.count.isMultiple(of: 2) ? (ordered[mid - 1] + ordered[mid]) / 2 : ordered[mid]
        }
        let ordered = nanoseconds.sorted()
        let middle = midpoint(ordered)
        median = middle
        // Nearest-rank percentile. MAD is unscaled and uses the same midpoint rule.
        p90 = ordered[ordered.count - ordered.count / 10 - 1]
        medianAbsoluteDeviation = midpoint(ordered.map { abs($0 - middle) }.sorted())
    }
}

struct WorkloadResult: Codable {
    let name: String
    let version: Int
    let units: Int
    let unit: String
    let nanoseconds: [Double]

    func matches(_ other: WorkloadResult) -> Bool {
        name == other.name && version == other.version && units == other.units && unit == other.unit
    }
}

struct Report: Codable {
    var schemaVersion = 1
    let environment: Environment
    let revision: String?
    let timestamp: String
    let warmups: Int
    let samples: Int
    var measurements: [WorkloadResult] = []
    var skipped: [String: String] = [:]
    var chrome: ChromeReference?
    var page: PageBenchmark.Identity?

    static func read(_ file: URL) throws -> Report {
        let report = try JSONDecoder().decode(Report.self, from: Data(contentsOf: file))
        try report.validate()
        return report
    }

    func write(to file: URL) throws {
        try validate()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(self).write(to: file, options: .atomic)
    }

    func validate() throws {
        guard schemaVersion == 1, samples > 0, warmups >= 0,
            !measurements.isEmpty || !skipped.isEmpty
        else {
            throw BenchmarkError.invalidReport("unsupported version, empty suite or invalid run parameters")
        }
        var names = Set<String>()
        for item in measurements {
            guard !item.name.isEmpty, names.insert(item.name).inserted, skipped[item.name] == nil,
                item.version > 0, item.units > 0, !item.unit.isEmpty, item.nanoseconds.count == samples
            else { throw BenchmarkError.invalidReport("invalid or duplicate workload \(item.name)") }
            _ = try Statistics(item.nanoseconds)
        }
        if let chrome {
            guard !chrome.version.isEmpty, !chrome.results.isEmpty else {
                throw BenchmarkError.invalidReport("missing Chrome version or results")
            }
            for item in chrome.results {
                guard names.remove(item.name) != nil, item.batchSize > 0, item.nanoseconds.count == samples
                else { throw BenchmarkError.invalidReport("unmatched Chrome result \(item.name)") }
                _ = try Statistics(item.nanoseconds)
            }
        }
    }
}
