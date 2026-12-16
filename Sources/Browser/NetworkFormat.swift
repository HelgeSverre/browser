import Foundation
import Interface
import Web

/// How the Network tool words sizes, times and addresses. Every function is pure.
enum NetworkFormat {
    /// The most characters of an address or a name that are laid out in a cell.
    static let longestName = 300
    /// The most characters of one value in the pane beside the list.
    static let longestValue = 8192

    /// Text from the network, cut to a length that can be laid out.
    static func shown(_ text: String, limit: Int = longestValue) -> String {
        text.count > limit ? String(text.prefix(limit)) + "…" : text
    }

    /// A number of bytes: whole bytes under a thousand, then kB and MB with one decimal under a
    /// hundred and none from there on.
    static func bytes(_ count: Int) -> String {
        let count = max(0, count)
        guard count >= 1000 else { return "\(count) B" }
        func scaled(_ value: Double, _ unit: String) -> String? {
            let tenths = (value * 10).rounded()
            if tenths < 1000 { return String(format: "%.1f %@", tenths / 10, unit) }
            return value.rounded() < 1000 ? String(format: "%.0f %@", value.rounded(), unit) : nil
        }
        let thousands = Double(count) / 1000
        return scaled(thousands, "kB") ?? scaled(thousands / 1000, "MB")
            ?? String(format: "%.0f MB", (thousands / 1000).rounded())
    }

    static func milliseconds(_ duration: Duration) -> Double {
        let parts = duration.components
        return Double(parts.seconds) * 1000 + Double(parts.attoseconds) / 1e15
    }

    /// A stretch of time: whole milliseconds under a second, then seconds with two decimals.
    static func duration(_ duration: Duration) -> String {
        let rounded = max(0, milliseconds(duration)).rounded()
        return rounded < 1000 ? String(format: "%.0f ms", rounded) : String(format: "%.2f s", rounded / 1000)
    }

    /// The host of an address with its port when it names one, in lower case. Nil for an address
    /// that has no host.
    static func host(of address: String) -> String? {
        guard let parts = URLComponents(string: address), let host = parts.host?.lowercased(), !host.isEmpty
        else { return nil }
        return parts.port.map { "\(host):\($0)" } ?? host
    }

    /// What a request is called in the list: the last part of its path with its query. An address
    /// that ends at its host is called by the host, and one that is no address by itself.
    static func name(of address: String) -> String {
        guard let parts = URLComponents(string: address), let scheme = parts.scheme?.lowercased() else {
            return shown(address, limit: longestName)
        }
        if scheme == "data" {
            // The type alone: what follows it is the content itself.
            let type = address.dropFirst(5).prefix { $0 != "," && $0 != ";" }
            return shown("data:" + type, limit: longestName)
        }
        guard let host = parts.host, !host.isEmpty else { return shown(address, limit: longestName) }
        let path = parts.percentEncodedPath
        let query = parts.percentEncodedQuery.flatMap { $0.isEmpty ? nil : "?" + $0 } ?? ""
        guard let last = path.split(separator: "/").last else {
            return shown(query.isEmpty ? host : query, limit: longestName)
        }
        return shown(last + (path.hasSuffix("/") ? "/" : "") + query, limit: longestName)
    }

    /// What follows a name when the request went to another host than its document: the part of
    /// the host before the document's for one under it, and the whole host otherwise.
    static func hostSuffix(of address: String, document: String?) -> String? {
        guard let host = host(of: address), host != document else { return nil }
        if let document, host.hasSuffix("." + document) {
            return String(host.dropLast(document.count + 1))
        }
        return host
    }

    static func title(of kind: NetworkRequest.Kind) -> String {
        switch kind {
        case .document: "Document"
        case .styleSheet: "Style sheet"
        case .script: "Script"
        case .image: "Image"
        case .font: "Font"
        case .fetch: "Fetch"
        case .other: "Other"
        }
    }

    /// The status as the list shows it: the code, or a word for a request that has none.
    static func status(of request: NetworkRequest) -> String {
        switch request.state {
        case .blocked: "Blocked"
        case .pending: "Pending"
        case .failed: request.status.map(String.init) ?? "Failed"
        case .finished: request.status.map(String.init) ?? ""
        }
    }

    /// The status as the pane beside the list shows it, with the reason for a request that has
    /// no reply.
    static func statusLine(of request: NetworkRequest) -> String {
        if let status = request.status, request.state != .pending {
            return [String(status), request.statusText.map { shown($0, limit: 256) }].compactMap { $0 }
                .joined(separator: " ")
        }
        return switch request.state {
        case .pending: "Pending"
        case .finished: "Finished"
        case .failed(let reason): "Failed: \(shown(reason, limit: 256))"
        case .blocked(let reason): "Blocked: \(shown(reason, limit: 256))"
        }
    }

    /// What went over the network for a request: nothing for one that never got a reply, and the
    /// word cache for one answered from it.
    static func size(of request: NetworkRequest) -> String {
        switch request.state {
        case .blocked, .pending: return ""
        case .failed where request.status == nil: return ""
        case .failed, .finished: return request.fromCache ? "cache" : bytes(request.transferredSize)
        }
    }

    static func time(of request: NetworkRequest) -> String {
        if case .blocked = request.state { return "" }
        return request.duration.map(duration) ?? ""
    }

    /// What asked for a request: the name of the source with the line, or the words the engine gave.
    static func initiator(of request: NetworkRequest) -> String {
        let source =
            request.initiator.contains(":")
            ? name(of: request.initiator) : shown(request.initiator, limit: longestName)
        return request.line.map { "\(source):\($0)" } ?? source
    }

    static func count(_ number: Int, _ noun: String) -> String {
        "\(number) \(noun)\(number == 1 ? "" : "s")"
    }
}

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

        /// Whether a kind is shown under this choice. A request of no known kind shows only under All.
        func includes(_ kind: NetworkRequest.Kind) -> Bool {
            switch self {
            case .all: true
            case .document: kind == .document
            case .style: kind == .styleSheet
            case .script: kind == .script
            case .image: kind == .image
            case .font: kind == .font
            case .fetch: kind == .fetch
            }
        }
    }

    /// The requests of a kind whose address contains `text`, whatever its case. Blank text keeps all.
    static func matching(_ requests: [NetworkRequest], kind: KindFilter, text: String) -> [NetworkRequest] {
        let wanted = text.trimmingCharacters(in: .whitespaces)
        return requests.filter { request in
            kind.includes(request.kind)
                && (wanted.isEmpty || request.address.range(of: wanted, options: .caseInsensitive) != nil)
        }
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
    static func essence(of mediaType: String?) -> String? {
        mediaType?.split(separator: ";").first.map {
            $0.trimmingCharacters(in: .whitespaces).lowercased()
        }
    }

    static func isJSON(_ mediaType: String?) -> Bool {
        guard let type = essence(of: mediaType) else { return false }
        return type == "application/json" || type == "text/json" || type.hasSuffix("+json")
    }

    /// Whether a body of this type is text. A body of no stated type is text when it reads as text.
    static func isText(_ mediaType: String?, _ data: Data) -> Bool {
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

/// Sets JSON out one member to a line, coloured by what each piece is. It reads the text and
/// nothing else: no value is ever built from it. A text that is not JSON, is too long or is nested
/// too deep gives nil; one that would take too many lines is read to its end and cut after them.
enum NetworkJSON {
    static let deepest = 64
    static let mostLines = NetworkDetail.mostLines
    static let largest = NetworkDetail.largestBody

    private struct Invalid: Error {}

    private struct Printer {
        let bytes: [UInt8]
        var index = 0
        var lines: [[LogRun]] = [[]]
        /// The spaces the next piece on a new line starts with.
        var indent = ""
        /// How many lines were left out after the last one kept.
        var hidden = 0

        mutating func emit(_ text: String, _ tone: LogRun.Tone) {
            guard hidden == 0 else { return }
            lines[lines.count - 1].append(LogRun(indent + text, tone))
            indent = ""
        }

        mutating func line(depth: Int) {
            guard hidden == 0, lines.count < NetworkJSON.mostLines else {
                hidden += 1
                return
            }
            lines.append([])
            indent = String(repeating: "  ", count: depth)
        }

        mutating func skipSpace() {
            while index < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[index]) { index += 1 }
        }

        var next: UInt8? { index < bytes.count ? bytes[index] : nil }

        func text(from start: Int) -> String { String(decoding: bytes[start..<index], as: UTF8.self) }

        mutating func string() throws -> String {
            let start = index
            guard next == UInt8(ascii: "\"") else { throw Invalid() }
            index += 1
            while let byte = next {
                index += 1
                switch byte {
                case UInt8(ascii: "\""):
                    return text(from: start)
                case UInt8(ascii: "\\"):
                    guard let escaped = next else { throw Invalid() }
                    index += 1
                    if escaped == UInt8(ascii: "u") {
                        guard index + 4 <= bytes.count, bytes[index..<index + 4].allSatisfy(\.isHexDigit)
                        else {
                            throw Invalid()
                        }
                        index += 4
                    } else if !Array("\"\\/bfnrt".utf8).contains(escaped) {
                        throw Invalid()
                    }
                case 0..<0x20:
                    throw Invalid()
                default:
                    break
                }
            }
            throw Invalid()
        }

        mutating func digits() throws {
            let start = index
            while let byte = next, (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) { index += 1 }
            if index == start { throw Invalid() }
        }

        mutating func number() throws -> String {
            let start = index
            if next == UInt8(ascii: "-") { index += 1 }
            if next == UInt8(ascii: "0") { index += 1 } else { try digits() }
            if next == UInt8(ascii: ".") {
                index += 1
                try digits()
            }
            if next == UInt8(ascii: "e") || next == UInt8(ascii: "E") {
                index += 1
                if next == UInt8(ascii: "+") || next == UInt8(ascii: "-") { index += 1 }
                try digits()
            }
            return text(from: start)
        }

        mutating func value(depth: Int) throws {
            skipSpace()
            guard let byte = next else { throw Invalid() }
            switch byte {
            case UInt8(ascii: "{"): try members(depth: depth, close: UInt8(ascii: "}"), named: true)
            case UInt8(ascii: "["): try members(depth: depth, close: UInt8(ascii: "]"), named: false)
            case UInt8(ascii: "\""): emit(try string(), .string)
            case UInt8(ascii: "-"), UInt8(ascii: "0")...UInt8(ascii: "9"): emit(try number(), .number)
            default:
                for word in ["true", "false", "null"] where bytes[index...].starts(with: word.utf8) {
                    index += word.utf8.count
                    emit(word, .keyword)
                    return
                }
                throw Invalid()
            }
        }

        /// The members of an object or the elements of an array, each on a line of its own.
        mutating func members(depth: Int, close: UInt8, named: Bool) throws {
            guard depth < NetworkJSON.deepest else { throw Invalid() }
            emit(String(UnicodeScalar(bytes[index])), .tertiary)
            index += 1
            skipSpace()
            if next == close {
                index += 1
                emit(String(UnicodeScalar(close)), .tertiary)
                return
            }
            while true {
                line(depth: depth + 1)
                skipSpace()
                if named {
                    emit(try string(), .keyword)
                    skipSpace()
                    guard next == UInt8(ascii: ":") else { throw Invalid() }
                    index += 1
                    emit(": ", .tertiary)
                }
                try value(depth: depth + 1)
                skipSpace()
                if next == UInt8(ascii: ",") {
                    index += 1
                    emit(",", .tertiary)
                } else if next == close {
                    index += 1
                    line(depth: depth)
                    emit(String(UnicodeScalar(close)), .tertiary)
                    return
                } else {
                    throw Invalid()
                }
            }
        }
    }

    static func lines(_ text: String) -> [CodeLine]? {
        guard text.utf8.count <= largest else { return nil }
        var printer = Printer(bytes: Array(text.utf8))
        do {
            try printer.value(depth: 0)
            printer.skipSpace()
            guard printer.next == nil else { return nil }
        } catch {
            return nil
        }
        var lines = printer.lines.map { CodeLine($0) }
        if printer.hidden > 0 {
            let more = NetworkFormat.count(printer.hidden, "more line")
            lines.append(CodeLine([LogRun("… \(more) not shown", .tertiary)]))
        }
        return lines
    }
}

extension UInt8 {
    fileprivate var isHexDigit: Bool {
        (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(self)
            || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains(self)
            || (UInt8(ascii: "A")...UInt8(ascii: "F")).contains(self)
    }
}
