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

    let name: String
    private let type: String
    private let origin: ContinuousClock.Instant
    private let fetch: NavigationFetchTiming?
    private let status: Int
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
        if let event = Event(rawValue: name) { return .number(events.withLock { $0[event] ?? 0 }) }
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
        case "redirectCount": return .number(Double(fetch?.redirectCount ?? 0))
        case "redirectStart": return .number(timestamp(fetch?.redirectStart))
        case "redirectEnd": return .number(timestamp(fetch?.redirectEnd))
        case "fetchStart": return .number(timestamp(fetch?.fetchStart))
        case "domainLookupStart": return .number(timestamp(fetch?.domainLookupStart))
        case "domainLookupEnd": return .number(timestamp(fetch?.domainLookupEnd))
        case "connectStart": return .number(timestamp(fetch?.connectStart))
        case "connectEnd": return .number(timestamp(fetch?.connectEnd))
        case "secureConnectionStart": return .number(timestamp(fetch?.secureConnectionStart))
        case "requestStart": return .number(timestamp(fetch?.requestStart))
        case "responseStart", "finalResponseHeadersStart": return .number(timestamp(fetch?.responseStart))
        case "responseEnd": return .number(timestamp(fetch?.responseEnd))
        case "workerMatchedSourceType", "workerFinalSourceType": return .string("")
        case "notRestoredReasons", "confidence": return .null
        default: return .number(0)
        }
    }
}
