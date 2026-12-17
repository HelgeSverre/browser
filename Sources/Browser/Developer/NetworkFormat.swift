import Foundation
import Interface

/// How the Network tool words sizes, times and addresses. Every function is pure.
enum NetworkFormat {
    /// The most characters of an address or a name that are laid out in a cell.
    static let longestName = 300
    /// The most characters of one value in the pane beside the list.
    private static let longestValue = 8192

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
