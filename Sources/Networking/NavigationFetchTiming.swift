import Foundation

/// Timing of the final document fetch. Keep only measurements, not URLSession
/// objects, request headers or the URLs of earlier redirects.
package final class NavigationFetchTiming: Sendable {
    package typealias Instant = ContinuousClock.Instant
    package let restart: Instant?
    package let redirectStart: Instant?
    package let redirectEnd: Instant?
    package let redirectCount: Int
    package let fetchStart: Instant
    package let domainLookupStart: Instant
    package let domainLookupEnd: Instant
    package let connectStart: Instant
    package let connectEnd: Instant
    package let secureConnectionStart: Instant?
    package let requestStart: Instant
    package let responseStart: Instant
    package let responseEnd: Instant
    package let nextHopProtocol: String
    package let cached: Bool
    package let encodedBodySize: Int64?

    init(
        restart: Instant?,
        redirectStart: Instant?,
        redirectEnd: Instant?,
        redirectCount: Int,
        fetchStart: Instant,
        result: ResponseCollector.Received
    ) {
        self.restart = restart
        self.redirectStart = redirectStart
        self.redirectEnd = redirectEnd
        self.redirectCount = redirectCount
        self.fetchStart = fetchStart
        let metrics = result.transaction
        let headers = result.responseStart ?? result.responseEnd
        // Anchor transport phase intervals to the monotonic fetch clock. Reject
        // intervals outside this fetch (e.g. after a wall-clock adjustment).
        func timestamp(_ date: Date?, after previous: Instant) -> Instant? {
            guard let date, let start = metrics?.fetchStartDate, date >= start else { return nil }
            let instant = fetchStart + .seconds(date.timeIntervalSince(start))
            guard instant >= previous, instant <= headers else { return nil }
            return instant
        }
        // Resource Timing falls back to the preceding phase when a cached
        // address or a reused connection skips work.
        domainLookupStart = timestamp(metrics?.domainLookupStartDate, after: fetchStart) ?? fetchStart
        domainLookupEnd =
            timestamp(metrics?.domainLookupEndDate, after: domainLookupStart) ?? domainLookupStart
        connectStart = timestamp(metrics?.connectStartDate, after: domainLookupEnd) ?? domainLookupEnd
        connectEnd = timestamp(metrics?.connectEndDate, after: connectStart) ?? connectStart
        secureConnectionStart = timestamp(metrics?.secureConnectionStartDate, after: connectStart)
        requestStart = timestamp(metrics?.requestStartDate, after: connectEnd) ?? connectEnd
        responseStart = timestamp(metrics?.responseStartDate, after: requestStart) ?? headers
        responseEnd = result.responseEnd
        nextHopProtocol = metrics?.networkProtocolName ?? ""
        cached = metrics?.resourceFetchType == .localCache
        encodedBodySize = metrics?.countOfResponseBodyBytesReceived
    }
}
