import Foundation
import Testing

@testable import Networking

struct NetworkHintsTests {
    private let url = URL(string: "https://a.test/asset")!
    private let first = Date(timeIntervalSinceReferenceDate: 0)
    private var end: Date { first.addingTimeInterval(1) }

    private func transfer(ms: Double = 88, kbps: Int64 = 1_037) -> NetworkHints.Transaction {
        NetworkHints.Transaction(
            url: url,
            fetch: .networkLoad,
            proxy: false,
            remote: "8.8.8.8",
            requestEnd: first.addingTimeInterval(-ms / 1_000),
            first: first,
            last: end,
            bytes: kbps * 125
        )
    }

    private func headers(_ transaction: NetworkHints.Transaction) -> [ClientHint: String] {
        var estimates = NetworkHints.Estimates()
        estimates.record(transaction, at: end)
        return estimates.headers(for: url, at: end)
    }

    @Test func roundsWireRateAndApplicationLatencyForBothFieldNames() {
        #expect(
            headers(transfer()) == [
                .rtt: "100", .legacyRTT: "100", .downlink: "1.025", .legacyDownlink: "1.025",
                .ect: "4g", .legacyECT: "4g",
            ]
        )
        let slow = headers(transfer(ms: 3_100, kbps: 10_200))
        #expect(slow[.rtt] == "3000")
        #expect(slow[.downlink] == "10.0")
        var tiny = transfer(ms: 8)
        tiny.bytes = 125
        tiny.last = first.addingTimeInterval(0.001)
        #expect(headers(tiny)[.rtt] == "0")
        #expect(headers(tiny)[.downlink] == "1.0")
        tiny.bytes = 0
        #expect(headers(tiny) == [.rtt: "0", .legacyRTT: "0"])
        tiny.bytes = 125
        tiny.last = first
        #expect(headers(tiny) == [.rtt: "0", .legacyRTT: "0"])
    }

    @Test func classifiesByTheSlowerUnroundedMetric() {
        for (ms, kbps, expected) in [(2_000.0, 50, "slow-2g"), (1_400, 70, "2g"), (270, 700, "3g")] {
            #expect(headers(transfer(ms: ms))[.ect] == expected)
            #expect(headers(transfer(kbps: Int64(kbps)))[.ect] == expected)
        }
        #expect(headers(transfer(ms: 269, kbps: 701))[.ect] == "4g")
        #expect(headers(transfer(ms: 1_399, kbps: 71))[.ect] == "3g")
        #expect(headers(transfer(ms: 1_999, kbps: 51))[.ect] == "2g")
    }

    @Test func onlyPublicPeersContribute() {
        var sample = transfer()
        for address in [
            "", "invalid", "0.0.0.0", "10.4.0.1", "100.64.0.1", "127.1.2.3", "169.254.0.1",
            "172.31.2.3", "192.168.1.1", "198.18.0.1", "203.0.113.1", "239.1.1.1", "255.255.255.255",
            "::", "::1", "fc00::1", "fe80::1", "ff02::1", "2001:db8::1", "::ffff:192.168.1.1",
            "::ffff:7f00:1",
        ] {
            sample.remote = address
            #expect(headers(sample).isEmpty, "Excluded peer \(address)")
        }
        for address in ["172.32.0.1", "::ffff:8.8.8.8", "2606:4700:4700::1111"] {
            sample.remote = address
            #expect(headers(sample)[.rtt] == "100")
        }
    }

    @Test func rejectsCachedProxiedOrInvalidTransfers() {
        var sample = transfer()
        sample.fetch = .localCache
        #expect(headers(sample).isEmpty)
        sample = transfer()
        sample.proxy = true
        #expect(headers(sample).isEmpty)
        sample = transfer()
        sample.bytes = -1
        #expect(headers(sample).isEmpty)
        sample = transfer()
        sample.last = first.addingTimeInterval(-1)
        #expect(headers(sample).isEmpty)
        sample.last = end.addingTimeInterval(1)
        #expect(headers(sample).isEmpty)
        #expect(headers(transfer(ms: 0)).isEmpty)
        #expect(headers(transfer(ms: -1)).isEmpty)
        #expect(headers(transfer(ms: .infinity)).isEmpty)
        #expect(headers(transfer(ms: 90_000)).isEmpty)
    }

    @Test func suppressesSmallChangesAndIgnoresOlderCompletions() {
        var estimates = NetworkHints.Estimates()
        let initial = transfer(ms: 500, kbps: 1_000)
        estimates.record(initial, at: end)
        var next = transfer(ms: 525, kbps: 1_075)
        next.requestEnd = next.requestEnd.addingTimeInterval(1)
        next.first = end
        next.last = end.addingTimeInterval(1)
        estimates.record(next, at: next.last)
        #expect(estimates.headers(for: url, at: next.last)[.rtt] == "500")
        #expect(estimates.headers(for: url, at: next.last)[.downlink] == "1.0")
        next.requestEnd = next.first.addingTimeInterval(-0.55)
        next.bytes = 137_500
        estimates.record(next, at: next.last)
        estimates.record(initial, at: next.last)
        #expect(estimates.headers(for: url, at: next.last)[.rtt] == "550")
        #expect(estimates.headers(for: url, at: next.last)[.downlink] == "1.1")
    }

    @Test func expiresEachMetricWithinOneSessionAndSecureOrigin() {
        var estimates = NetworkHints.Estimates()
        estimates.record(transfer(), at: end)
        let same = URL(string: "https://a.test:443/b")!
        #expect(estimates.headers(for: same, at: end)[.downlink] == "1.025")
        #expect(NetworkHints.Estimates().headers(for: url, at: end).isEmpty)
        for other in ["http://a.test/", "https://a.test:444/", "https://b.test/"] {
            #expect(estimates.headers(for: URL(string: other)!, at: end).isEmpty)
        }
        #expect(estimates.headers(for: url, at: first.addingTimeInterval(60.5))[.rtt] == nil)
        #expect(estimates.headers(for: url, at: end.addingTimeInterval(61)).isEmpty)
    }

    @Test func pathChangeDropsInFlightObservationsAndOnlyLowDataModeOptsIn() {
        var estimates = NetworkHints.Estimates()
        estimates.updatePath(connected: true, constrained: false, at: first.addingTimeInterval(-1))
        estimates.record(transfer(), at: end)
        #expect(estimates.headers(for: url, at: end)[.saveData] == nil)
        #expect(estimates.headers(for: url, at: end)[.rtt] == "100")
        estimates.updatePath(connected: true, constrained: true, at: end)
        estimates.record(transfer(), at: end)
        #expect(estimates.headers(for: url, at: end) == [.saveData: "on"])
        estimates.updatePath(connected: false, constrained: true, at: end)
        #expect(estimates.headers(for: url, at: end).isEmpty)
    }
}
