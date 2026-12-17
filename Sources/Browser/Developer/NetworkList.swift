import Foundation
import Interface

/// Which requests the list shows and what its rows say. Every function is pure.
enum NetworkList {
    enum KindFilter: Int, CaseIterable {
        case all, document, style, script, image, font, fetch

        var title: String {
            switch self {
            case .all: "All"
            case .document: "Document"
            case .style: "Style"
            case .script: "Script"
            case .image: "Image"
            case .font: "Font"
            case .fetch: "Fetch"
            }
        }

        /// A request of no known kind shows only under All.
        init?(_ kind: NetworkRequest.Kind) {
            switch kind {
            case .document: self = .document
            case .styleSheet: self = .style
            case .script: self = .script
            case .image: self = .image
            case .font: self = .font
            case .fetch: self = .fetch
            case .other: return nil
            }
        }
    }

    /// Count requests matching the address filter across all kinds. Show only the selected kind.
    static func matching(_ requests: [NetworkRequest], kind: KindFilter, text: String)
        -> (shown: [NetworkRequest], counts: [KindFilter: Int])
    {
        let wanted = text.trimmingCharacters(in: .whitespaces)
        var counts: [KindFilter: Int] = [:]
        var shown: [NetworkRequest] = []
        for request in requests {
            guard wanted.isEmpty || request.address.range(of: wanted, options: .caseInsensitive) != nil else {
                continue
            }
            counts[.all, default: 0] += 1
            let category = KindFilter(request.kind)
            if let category { counts[category, default: 0] += 1 }
            if kind == .all || kind == category { shown.append(request) }
        }
        return (shown, counts)
    }

    /// The host of the document of each navigation: that of its first document request.
    static func documentHosts(of requests: [NetworkRequest]) -> [UInt64: String] {
        var hosts: [UInt64: String] = [:]
        for request in requests where request.kind == .document && hosts[request.navigationID] == nil {
            hosts[request.navigationID] = NetworkFormat.host(of: request.address)
        }
        return hosts
    }

    /// When the last request ended, which is what the timeline is as long as.
    static func span(of requests: [NetworkRequest]) -> Duration {
        requests.map { $0.start + ($0.duration ?? .zero) }.max() ?? .zero
    }

    /// Where a request's bars go on a timeline `span` long: the wait from its start to the first
    /// byte, and the download after it. A request with no reply has no length.
    static func timeline(of request: NetworkRequest, span: Duration) -> TimelineSpan {
        let whole = NetworkFormat.milliseconds(span)
        guard whole > 0 else { return TimelineSpan(start: 0, wait: 0, load: 0) }
        let start = NetworkFormat.milliseconds(request.start) / whole
        var length = NetworkFormat.milliseconds(request.duration ?? .zero)
        if case .blocked = request.state { length = 0 }
        let download = min(length, NetworkFormat.milliseconds(request.timing.download ?? .zero))
        return TimelineSpan(start: start, wait: (length - download) / whole, load: download / whole)
    }

    static let columns = [
        TableColumn("Name", width: .flexible(2.2)), TableColumn("Status", width: .fixed(56)),
        TableColumn("Kind", width: .fixed(76)), TableColumn("Started by", width: .flexible(1)),
        TableColumn("Size", width: .fixed(60), alignment: .trailing),
        TableColumn("Time", width: .fixed(56), alignment: .trailing),
        TableColumn("Timeline", width: .flexible(2.2)),
    ]

    /// The identifier of a row for automation.
    static func identifier(of id: UInt64) -> String { "network-row.\(id)" }

    /// The row of a request. With `nameOnly` it has the first column alone, as beside the pane.
    static func row(
        for request: NetworkRequest,
        documentHost: String?,
        span: Duration,
        nameOnly: Bool = false
    ) -> TableRow {
        let name = NetworkFormat.name(of: request.address)
        let host = NetworkFormat.hostSuffix(of: request.address, document: documentHost).map {
            " · " + NetworkFormat.shown($0, limit: NetworkFormat.longestName)
        }
        let status = NetworkFormat.status(of: request)
        let kind = NetworkFormat.title(of: request.kind)
        let size = NetworkFormat.size(of: request)
        let time = NetworkFormat.time(of: request)
        let mark: TableRow.Mark =
            switch request.state {
            case .failed: .error
            case .blocked: .warning
            case .pending, .finished: .none
            }
        var cells = [TableCell(name, suffix: host, tone: .primary)]
        if !nameOnly {
            cells += [
                TableCell(status, tone: .status, isCode: true), TableCell(kind),
                TableCell(NetworkFormat.initiator(of: request)), TableCell(size), TableCell(time),
                .timeline(timeline(of: request, span: span)),
            ]
        }
        return TableRow(
            id: request.id,
            identifier: identifier(of: request.id),
            mark: mark,
            cells: cells,
            label: [name + (host ?? ""), status, kind, size, time].filter { !$0.isEmpty }
                .joined(separator: ", ")
        )
    }

    /// What the foot of the list says about the requests shown.
    struct Totals: Equatable {
        enum Tone: Equatable {
            case plain, error, warning
        }

        struct Part: Equatable {
            var text: String
            var tone = Tone.plain
        }

        var parts: [Part]
        /// The whole line, as assistive technology reads it.
        var text: String { parts.map(\.text).joined(separator: ", ") }
    }

    /// - Parameter all: How many requests there are before the filters.
    static func totals(of shown: [NetworkRequest], all: Int, load: Duration?) -> Totals {
        var failed = 0
        var blocked = 0
        for request in shown {
            switch request.state {
            case .failed: failed += 1
            case .blocked: blocked += 1
            case .pending, .finished: break
            }
        }
        let transferred = shown.reduce(0) { $0 + ($1.fromCache ? 0 : $1.transferredSize) }
        var parts = [
            Totals.Part(
                text: shown.count == all
                    ? NetworkFormat.count(all, "request")
                    : "\(shown.count) of \(NetworkFormat.count(all, "request"))"
            ),
            Totals.Part(text: "\(NetworkFormat.bytes(transferred)) transferred"),
        ]
        if let load { parts.append(Totals.Part(text: "Loaded in \(NetworkFormat.duration(load))")) }
        if failed > 0 { parts.append(Totals.Part(text: "\(failed) failed", tone: .error)) }
        if blocked > 0 { parts.append(Totals.Part(text: "\(blocked) blocked", tone: .warning)) }
        return Totals(parts: parts)
    }
}
