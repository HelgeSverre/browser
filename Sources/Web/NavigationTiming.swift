import Foundation
import JavaScript
import Networking
import Synchronization

/// One record for a committed document, independent of whether author scripts
/// or a later console evaluation create the Window realm.
final class NavigationTiming: Sendable {
    enum Event: String, CaseIterable {
        case domInteractive, domContentLoadedEventStart, domContentLoadedEventEnd
        case domComplete, loadEventStart, loadEventEnd
    }

    static let resourceFields = [
        "initiatorType", "deliveryType", "nextHopProtocol", "workerStart", "redirectStart", "redirectEnd",
        "fetchStart", "domainLookupStart", "domainLookupEnd", "connectStart", "connectEnd",
        "secureConnectionStart", "requestStart", "finalResponseHeadersStart", "firstInterimResponseStart",
        "responseStart", "responseEnd", "workerRouterEvaluationStart", "workerCacheLookupStart",
        "workerMatchedSourceType", "workerFinalSourceType", "transferSize", "encodedBodySize",
        "decodedBodySize", "responseStatus", "renderBlockingStatus", "contentType", "contentEncoding",
    ]
    static let navigationFields =
        [
            "unloadEventStart", "unloadEventEnd", "type", "redirectCount", "criticalCHRestart",
            "notRestoredReasons", "confidence",
        ] + Event.allCases.map(\.rawValue)
    static let legacyFields = [
        "navigationStart", "unloadEventStart", "unloadEventEnd", "redirectStart", "redirectEnd",
        "fetchStart", "domainLookupStart", "domainLookupEnd", "connectStart", "connectEnd",
        "secureConnectionStart", "requestStart", "responseStart", "responseEnd", "domLoading",
        "domInteractive", "domContentLoadedEventStart", "domContentLoadedEventEnd", "domComplete",
        "loadEventStart", "loadEventEnd",
    ]

    let name: String
    private let type: String
    private let origin: ContinuousClock.Instant
    private let fetch: NavigationFetchTiming?
    let status: Int
    let serverTiming: [ServerTiming]
    private let contentType: String
    private let encoding: String
    private let decodedSize: Int
    private let encodedSize: Int64
    private let events = Mutex<[Event: Double]>([:])

    init(
        response: Response,
        origin: ContinuousClock.Instant,
        source: NavigationSource = .direct,
        restoring: Bool = false
    ) {
        name = response.url.absoluteString
        type =
            switch source {
            case .userReload, .scriptReload: "reload"
            default: restoring ? "back_forward" : "navigate"
            }
        self.origin = origin
        fetch = response.navigationTiming
        status = response.status
        serverTiming = ServerTiming.parse(response)
        contentType = response.mimeType ?? ""
        encoding = response.headerValues(for: "Content-Encoding").first?.lowercased() ?? ""
        decodedSize = response.data.count
        if encoding.isEmpty || encoding == "identity" {
            encodedSize = Int64(response.data.count)
        } else {
            encodedSize = max(
                0,
                response.navigationTiming?.encodedBodySize
                    ?? response.headerValues(for: "Content-Length").first.flatMap(Int64.init) ?? 0
            )
        }
    }

    var redirectCount: Double { Double(fetch?.redirectCount ?? 0) }

    /// The number that `PerformanceNavigation.type` has for this kind of navigation.
    var legacyType: Double { type == "reload" ? 1 : type == "back_forward" ? 2 : 0 }

    // High Resolution Time's default 100 µs granularity keeps short fetch
    // phases useful without exposing the raw monotonic clock.
    private func timestamp(_ time: ContinuousClock.Instant?) -> Double {
        guard let time, time >= origin else { return 0 }
        let elapsed = origin.duration(to: time).components
        return Double(elapsed.seconds * 10_000 + elapsed.attoseconds / 100_000_000_000_000) / 10
    }

    func mark(_ event: Event, at time: ContinuousClock.Instant) {
        events.withLock { $0[event] = timestamp(time) }
    }

    var duration: Double { events.withLock { $0[.loadEventEnd] ?? 0 } }

    func value(for name: String) -> JSValue {
        if let relative = relativePhase(for: name) { return .number(relative) }
        switch name {
        case "type": return .string(type)
        case "initiatorType": return .string("navigation")
        case "deliveryType": return .string(fetch?.cached == true ? "cache" : "")
        case "nextHopProtocol": return .string(fetch?.nextHopProtocol ?? "")
        case "renderBlockingStatus": return .string("non-blocking")
        case "contentType": return .string(contentType)
        case "contentEncoding": return .string(encoding)
        case "responseStatus": return .number(Double(status))
        case "encodedBodySize": return .number(Double(encodedSize))
        case "decodedBodySize": return .number(Double(decodedSize))
        case "transferSize":
            // Resource Timing substitutes 300 bytes for private HTTP headers.
            return .number(fetch?.cached == false ? Double(encodedSize) + 300 : 0)
        case "criticalCHRestart": return .number(timestamp(fetch?.restart))
        case "redirectCount": return .number(redirectCount)
        case "workerMatchedSourceType", "workerFinalSourceType": return .string("")
        case "notRestoredReasons", "confidence": return .null
        default: return .number(0)
        }
    }

    /// Navigation Timing Level 1 reported epoch milliseconds. Zero remains
    /// observable for timings that the modern navigation entry cannot expose.
    func legacyValue(for name: String, timeOrigin: Double) -> Double {
        guard name != "navigationStart" else { return timeOrigin.rounded(.towardZero) }
        guard let relative = relativePhase(for: name) else { return 0 }
        return (timeOrigin + relative).rounded(.towardZero)
    }

    /// An optional result distinguishes a measured zero-duration phase from
    /// an unavailable phase. Modern entries expose the latter as zero.
    private func relativePhase(for name: String) -> Double? {
        if let event = Event(rawValue: name) {
            return events.withLock { $0[event] }
        }
        func timestampIfPresent(_ instant: ContinuousClock.Instant?) -> Double? {
            guard let instant, instant >= origin else { return nil }
            return timestamp(instant)
        }
        switch name {
        case "redirectStart": return timestampIfPresent(fetch?.redirectStart)
        case "redirectEnd": return timestampIfPresent(fetch?.redirectEnd)
        case "fetchStart": return timestampIfPresent(fetch?.fetchStart)
        case "domainLookupStart": return timestampIfPresent(fetch?.domainLookupStart)
        case "domainLookupEnd": return timestampIfPresent(fetch?.domainLookupEnd)
        case "connectStart": return timestampIfPresent(fetch?.connectStart)
        case "connectEnd": return timestampIfPresent(fetch?.connectEnd)
        case "secureConnectionStart": return timestampIfPresent(fetch?.secureConnectionStart)
        case "requestStart": return timestampIfPresent(fetch?.requestStart)
        case "responseStart", "finalResponseHeadersStart": return timestampIfPresent(fetch?.responseStart)
        case "responseEnd": return timestampIfPresent(fetch?.responseEnd)
        default: return nil
        }
    }
}
