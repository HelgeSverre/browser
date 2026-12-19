import Foundation
import Network
import Synchronization

/// Passive observations for one BrowserSession. Origins never learn about
/// other origins' transfers. The caller applies opt-in and Permissions Policy.
final class NetworkHints: Sendable {
    private let estimates = Mutex(Estimates())
    private let monitor = Mutex<NWPathMonitor?>(nil)

    deinit {
        monitor.withLock { $0?.cancel() }
    }

    private func observePath() {
        monitor.withLock { active in
            guard active == nil else { return }
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { [weak self] path in
                self?.estimates.withLock {
                    $0.updatePath(
                        connected: path.status == .satisfied,
                        constrained: path.isConstrained,
                        at: Date()
                    )
                }
            }
            monitor.start(queue: DispatchQueue(label: "Networking.NetworkHints"))
            active = monitor
        }
    }

    var savesData: Bool {
        observePath()
        return estimates.withLock { $0.constrained }
    }

    func headers(for url: URL) -> [ClientHint: String] {
        guard url.scheme?.lowercased() == "https" else { return [:] }
        observePath()
        return estimates.withLock { $0.headers(for: url, at: Date()) }
    }

    func record(_ metrics: URLSessionTaskMetrics) {
        for metric in metrics.transactionMetrics {
            guard let url = metric.request.url, let response = metric.response as? HTTPURLResponse,
                (200..<300).contains(response.statusCode), let remote = metric.remoteAddress,
                remote != metric.localAddress, let requestEnd = metric.requestEndDate,
                let first = metric.responseStartDate, let last = metric.responseEndDate
            else { continue }
            let transaction = Transaction(
                url: url,
                fetch: metric.resourceFetchType,
                proxy: metric.isProxyConnection,
                remote: remote,
                requestEnd: requestEnd,
                first: first,
                last: last,
                bytes: metric.countOfResponseBodyBytesReceived
            )
            estimates.withLock { $0.record(transaction, at: Date()) }
        }
    }

    struct Transaction {
        var url: URL
        var fetch: URLSessionTaskMetrics.ResourceFetchType
        var proxy: Bool
        var remote: String
        var requestEnd: Date
        var first: Date
        var last: Date
        var bytes: Int64

        // Use the actual peer, never a DNS guess from the request hostname.
        // Exclude local and special-use space (IANA special-purpose registries).
        fileprivate var publicPeer: Bool {
            if let address = IPv4Address(remote) { return Self.publicIPv4(address) }
            guard let address = IPv6Address(remote) else { return false }
            if address.isIPv4Mapped, let mapped = address.asIPv4 { return Self.publicIPv4(mapped) }
            let ip = address.rawValue
            guard ip[0] & 0xe0 == 0x20 else { return false }  // global unicast 2000::/3
            switch (ip[0], ip[1], ip[2], ip[3]) {
            case (0x20, 1, 0...1, _), (0x20, 1, 0x0d, 0xb8), (0x20, 2, _, _), (0x3f, 0xff, 0...15, _):
                return false
            default: return true
            }
        }

        private static func publicIPv4(_ address: IPv4Address) -> Bool {
            let ip = address.rawValue
            switch (ip[0], ip[1], ip[2]) {
            case (0, _, _), (10, _, _), (100, 64...127, _), (127, _, _), (169, 254, _), (172, 16...31, _),
                (192, 0, 0), (192, 0, 2), (192, 88, 99), (192, 168, _), (198, 18...19, _),
                (198, 51, 100), (203, 0, 113), (224..., _, _):
                return false
            default: return true
            }
        }
    }

    struct Estimates {
        private var samples: [String: Sample] = [:]
        private var connected: Bool?
        private(set) var constrained = false
        private var pathStart = Date.distantPast
        private var lastPrune = Date.distantPast

        // NetInfo calls for recent observations. Use a single minute (the
        // observation half-life in Chromium's network quality estimator) as
        // a hard expiry, even if no path-change notification arrived.
        private static let freshness: TimeInterval = 60

        mutating func updatePath(connected: Bool, constrained: Bool, at now: Date) {
            if self.connected != nil || !connected {
                samples.removeAll()
                pathStart = now
            }
            self.connected = connected
            self.constrained = connected && constrained
        }

        mutating func record(_ transaction: Transaction, at now: Date) {
            guard connected != false, transaction.fetch == .networkLoad, !transaction.proxy,
                let origin = HTTPOrigin(transaction.url), origin.scheme == "https",
                transaction.requestEnd >= pathStart, transaction.requestEnd < transaction.first,
                transaction.first <= transaction.last, transaction.last <= now, transaction.bytes >= 0,
                now.timeIntervalSince(transaction.requestEnd) <= Self.freshness, transaction.publicPeer
            else { return }
            if now.timeIntervalSince(lastPrune) >= Self.freshness {
                samples = samples.filter { $0.value.isFresh(at: now) }
                lastPrune = now
            }
            let rtt = transaction.first.timeIntervalSince(transaction.requestEnd) * 1_000
            let duration = transaction.last.timeIntervalSince(transaction.first)
            let key = origin.serialized
            // Count bytes before decoding. A bodyless or instantaneous transfer
            // still has an observed request-to-first-byte interval.
            samples[key, default: Sample()].latency.update(rtt, at: transaction.first, ceiling: 3_000)
            if transaction.bytes > 0, duration > 0 {
                let kbps = Double(transaction.bytes) * 8 / 1_000 / duration
                samples[key]?.bandwidth.update(kbps, at: transaction.last, ceiling: 10_000)
            }
        }

        func headers(for url: URL, at now: Date) -> [ClientHint: String] {
            guard let origin = HTTPOrigin(url), origin.scheme == "https" else { return [:] }
            var values: [ClientHint: String] = constrained ? [.saveData: "on"] : [:]
            guard let sample = samples[origin.serialized] else { return values }
            let latency = sample.latency.current(at: now)
            let bandwidth = sample.bandwidth.current(at: now)
            if let latency {
                let rtt = StructuredField.integer(Int(latency.rounded))
                values[.rtt] = rtt
                values[.legacyRTT] = rtt
            }
            if let bandwidth {
                let downlink = StructuredField.decimal(bandwidth.rounded / 1_000)
                values[.downlink] = downlink
                values[.legacyDownlink] = downlink
            }
            if let latency, let bandwidth {
                let type = Self.effectiveType(milliseconds: latency.measured, kbps: bandwidth.measured)
                values[.ect] = type
                values[.legacyECT] = type
            }
            return values
        }

        // WICG Network Information, table of effective connection types.
        private static func effectiveType(milliseconds: Double, kbps: Double) -> String {
            if milliseconds >= 2_000 || kbps <= 50 { return "slow-2g" }
            if milliseconds >= 1_400 || kbps <= 70 { return "2g" }
            if milliseconds >= 270 || kbps <= 700 { return "3g" }
            return "4g"
        }

        private struct Sample {
            var latency = Measurement()
            var bandwidth = Measurement()

            func isFresh(at now: Date) -> Bool {
                latency.current(at: now) != nil || bandwidth.current(at: now) != nil
            }
        }

        private struct Measurement {
            var measured = 0.0
            var rounded = 0.0
            var date = Date.distantPast

            func current(at now: Date) -> Self? {
                date <= now && now.timeIntervalSince(date) <= freshness ? self : nil
            }

            mutating func update(_ value: Double, at time: Date, ceiling: Double) {
                guard value.isFinite, value > 0, time >= date else { return }
                // NetInfo uses 25 ms and 25 kbit/s buckets with a 10% deadband.
                // Match Blink's privacy ceilings only on the exposed numbers.
                let bucket = (min(value, ceiling) / 25).rounded() * 25
                if current(at: time) == nil || abs(bucket - rounded) >= rounded * 0.1 {
                    rounded = bucket
                }
                measured = value
                date = time
            }
        }
    }
}
