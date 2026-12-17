import Foundation
import Interface
import Web

/// What the pane beside the list says about one request. Every function is pure.
enum NetworkDetail {
    enum Tab: Int, CaseIterable {
        case headers, response, timing

        var title: String {
            switch self {
            case .headers: "Headers"
            case .response: "Response"
            case .timing: "Timing"
            }
        }
    }

    // MARK: Headers

    /// The lines of some headers, in the order of their names, one line for each value.
    static func items(of headers: [String: [String]]) -> [KeyValueItem] {
        headers.sorted { ($0.key.lowercased(), $0.key) < ($1.key.lowercased(), $1.key) }.flatMap {
            name,
            values in
            values.map { KeyValueItem(NetworkFormat.shown(name, limit: 256), NetworkFormat.shown($0)) }
        }
    }

    static func headerGroups(for request: NetworkRequest) -> [KeyValueGroup] {
        let tone: KeyValueItem.Tone =
            switch request.state {
            case .failed: .error
            case .blocked: .warning
            case .pending, .finished: .primary
            }
        var summary = [
            KeyValueItem("Address", NetworkFormat.shown(request.address)),
            KeyValueItem("Method", NetworkFormat.shown(request.method, limit: 64)),
            KeyValueItem("Status", NetworkFormat.statusLine(of: request), tone: tone),
        ]
        if let server = request.serverAddress {
            summary.append(KeyValueItem("Server address", NetworkFormat.shown(server, limit: 256)))
        }
        summary.append(KeyValueItem("Started by", NetworkFormat.initiator(of: request)))
        var groups = [KeyValueGroup("Request", summary)]
        for (title, headers) in [
            ("Response headers", request.responseHeaders), ("Request headers", request.requestHeaders),
        ] where !headers.isEmpty {
            groups.append(KeyValueGroup(title, items(of: headers)))
        }
        return groups
    }

    // MARK: Response

    /// The most bytes of a body that are turned into text, and the most lines of it that are shown.
    static let largestBody = 256 * 1024
    static let mostLines = 2000

    /// What the Response tab shows for a request.
    struct Response: Equatable {
        /// The media type and the size, and whether only the start was kept.
        var type: String
        var size: String
        var truncated = false
        /// The body as it came, in lines. Nil when there is no text to show.
        var raw: [CodeLine]?
        /// The body set out as JSON, when it is JSON by its type and reads as JSON.
        var formatted: [CodeLine]?
        /// Said in place of a body that is not text or is not there.
        var note: String?
    }

    /// A media type without its parameters, in lower case.
    private static func essence(of mediaType: String?) -> String? {
        mediaType?.split(separator: ";").first.map {
            $0.trimmingCharacters(in: .whitespaces).lowercased()
        }
    }

    static func isJSON(_ mediaType: String?) -> Bool {
        guard let type = essence(of: mediaType) else { return false }
        return type == "application/json" || type == "text/json" || type.hasSuffix("+json")
    }

    /// Whether a body of this type is text. A body of no stated type is text when it reads as text.
    private static func isText(_ mediaType: String?, _ data: Data) -> Bool {
        guard let type = essence(of: mediaType), !type.isEmpty else {
            return !data.contains(0) && String(data: data, encoding: .utf8) != nil
        }
        let textual: Set = [
            "application/javascript", "application/x-javascript", "application/ecmascript", "application/xml",
            "application/xhtml+xml", "application/x-www-form-urlencoded", "application/manifest+json",
        ]
        return type.hasPrefix("text/") || isJSON(type) || type.hasSuffix("+xml") || textual.contains(type)
    }

    /// Text as lines for the code view, cut after `mostLines`.
    static func lines(of text: String) -> [CodeLine] {
        // A line ends at any line break; a carriage return with a line feed is one.
        var lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
        if lines.count > 1, lines.last?.isEmpty == true { lines.removeLast() }
        guard lines.count > mostLines else { return lines.map { CodeLine($0) } }
        let more = lines.count - mostLines
        return lines.prefix(mostLines).map { CodeLine($0) }
            + [CodeLine([LogRun("… \(NetworkFormat.count(more, "more line")) not shown", .tertiary)])]
    }

    static func response(for request: NetworkRequest, body: NetworkRequest.Body?) -> Response {
        let kind = NetworkFormat.title(of: request.kind)
        let type = NetworkFormat.shown(body?.mediaType ?? request.mediaType ?? "Unknown type", limit: 256)
        guard let body else {
            let note =
                switch request.state {
                case .pending: "The response has not arrived yet."
                case .blocked: "The request was blocked, so there is no response."
                case .failed where request.status == nil: "The request failed before a response arrived."
                case .failed, .finished:
                    "\(kind), \(NetworkFormat.bytes(request.decodedSize)). The response body was not kept."
                }
            return Response(type: type, size: NetworkFormat.bytes(request.decodedSize), note: note)
        }
        var response = Response(
            type: type,
            size: body.data.count == 1 ? "1 byte" : "\(body.data.count) bytes",
            truncated: body.truncated
        )
        guard !body.data.isEmpty else {
            response.note = "The response has no body."
            return response
        }
        let mediaType = body.mediaType ?? request.mediaType
        let bytes = body.data.prefix(largestBody)
        guard isText(mediaType, bytes) else {
            let size = NetworkFormat.bytes(max(request.decodedSize, body.data.count))
            response.note = "\(kind), \(size). Binary data is not shown."
            return response
        }
        if bytes.count < body.data.count { response.truncated = true }
        let text = WebTextEncoding.decode(bytes, charset: body.charset)
        response.raw = lines(of: text)
        if isJSON(mediaType) { response.formatted = NetworkJSON.lines(text) }
        return response
    }

    // MARK: Timing

    static let reused = "reused"
    static let barsNote =
        "In the list, the lighter part of a bar is the wait for the first byte and the solid part is the download."
    static let reusedNote =
        "The connection was reused, so no lookup, connect or secure handshake was needed. "
    static let noPhasesNote = "The parts of this request were not measured. "

    /// The parts of a request in the order they happen, each from where the one before ended. A
    /// part that was not measured is left out; one a reused connection made needless is marked so.
    static func phases(for request: NetworkRequest) -> [Phase] {
        let timing = request.timing
        let parts: [(label: String, length: Duration?, tone: Phase.Tone, connects: Bool)] = [
            ("Queued", timing.queued, .neutral, false), ("Name lookup", timing.nameLookup, .neutral, true),
            ("Connect", timing.connect, .neutral, true),
            ("Secure handshake", timing.secureHandshake, .neutral, true),
            ("Request sent", timing.requestSent, .neutral, false),
            ("Waiting for the server", timing.waiting, .light, false),
            ("Download", timing.download, .solid, false),
        ]
        let whole = parts.reduce(0) { $0 + max(0, NetworkFormat.milliseconds($1.length ?? .zero)) }
        func share(_ value: Double) -> Double { whole > 0 ? value / whole : 0 }
        var elapsed = 0.0
        var phases: [Phase] = []
        for part in parts {
            if let length = part.length {
                let time = max(0, NetworkFormat.milliseconds(length))
                phases.append(
                    Phase(
                        part.label,
                        start: share(elapsed),
                        length: share(time),
                        tone: part.tone,
                        trailing: NetworkFormat.duration(length)
                    )
                )
                elapsed += time
            } else if part.connects, timing.reusedConnection == true {
                phases.append(
                    Phase(part.label, start: share(elapsed), length: 0, trailing: reused, isSkipped: true)
                )
            }
        }
        return phases
    }

    static func timingStart(of request: NetworkRequest) -> String {
        "Started \(NetworkFormat.duration(request.start)) after the page began loading"
    }

    static func timingTotal(of request: NetworkRequest) -> String {
        if let duration = request.duration, request.state != .pending {
            return "\(NetworkFormat.duration(duration)) in all"
        }
        return request.state == .pending ? "Not finished" : ""
    }

    static func timingNote(for request: NetworkRequest) -> String {
        let measured = !phases(for: request).isEmpty
        return (request.timing.reusedConnection == true ? reusedNote : "") + (measured ? "" : noPhasesNote)
            + barsNote
    }
}
