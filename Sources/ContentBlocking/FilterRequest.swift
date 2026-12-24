import Foundation
import Platform

/// A request as the rules see it.
package struct FilterRequest: Sendable {
    package let url: URL
    package let types: FilterTypes
    let method: String
    /// The address without its fragment, which is never sent.
    let text: String
    let bytes: [UInt8]
    let hostRange: Range<Int>
    let source: FilterHost?
    let top: FilterHost?

    /// - Parameters:
    ///   - source: The document that makes the request. A top-level navigation is its own source.
    ///   - top: The document of the tab.
    package init?(url: URL, source: URL?, top: URL? = nil, types: FilterTypes, method: String = "GET") {
        let text = url.absoluteString
        let end = text.utf8.firstIndex(of: .character("#")) ?? text.endIndex
        self.text = String(text[..<end])
        bytes = self.text.utf8.map(\.asciiLowercased)
        guard let range = Self.hostRange(in: bytes) else { return nil }
        self.url = url
        self.types = types
        self.method = method.lowercased()
        hostRange = range
        let isPage = !types.isDisjoint(with: FilterTypes.hiding.union(.document))
        let tab = isPage ? FilterHost(bytes[range]) : top.flatMap(FilterHost.init)
        // A document without a host, such as `about:blank`, belongs to its tab.
        self.source = isPage ? tab : source.flatMap(FilterHost.init) ?? tab
        self.top = tab ?? self.source
    }

    static func hostRange(in bytes: [UInt8]) -> Range<Int>? {
        guard let scheme = bytes[...].position(of: "://") else { return nil }
        let start = scheme + 3
        let end =
            bytes[start...].firstIndex { $0 == .character("/") || $0 == .character("?") } ?? bytes.count
        let hostStart = bytes[start..<end].lastIndex(of: .character("@")).map { $0 + 1 } ?? start
        guard hostStart < end else { return nil }
        if bytes[hostStart] == .character("[") {
            guard let close = bytes[hostStart..<end].firstIndex(of: .character("]")) else { return nil }
            return hostStart..<(close + 1)
        }
        let port = bytes[hostStart..<end].firstIndex(of: .character(":")) ?? end
        return port > hostStart ? hostStart..<port : nil
    }
}

/// A host name with what the rules ask about it.
struct FilterHost: Sendable {
    let bytes: Bytes
    /// The registrable domain, or the whole host when it has none.
    let site: String
    /// The host with its public suffix replaced by `*`, for names such as `example.*`.
    let entity: Bytes?

    init?(_ url: URL) {
        let bytes = Array(url.absoluteString.lowercased().utf8)
        guard let range = FilterRequest.hostRange(in: bytes) else { return nil }
        self.init(bytes[range])
    }

    init(_ host: Bytes) {
        // A trailing dot names the same host.
        bytes = host.last == .character(".") ? host.dropLast() : host
        let name = bytes.text
        let split = PublicSuffixRules.split(name)
        site = split?.registrableDomain ?? name
        entity = split.flatMap { split in
            let suffix = split.publicSuffix
            guard suffix.utf8.count < name.utf8.count else { return nil }
            return (Array(name.utf8.dropLast(suffix.utf8.count)) + [.character("*")])[...]
        }
    }

    /// The numbers of the host, its parents and their `.*` forms that occur in the lists.
    func numbers(in names: ByteTable) -> [UInt32] {
        var found: [UInt32] = []
        for form in [bytes, entity] {
            guard var rest = form else { continue }
            while !rest.isEmpty {
                if !rest.elementsEqual([.character("*")]), let number = names.number(of: rest) {
                    found.append(number)
                }
                guard let dot = rest.firstIndex(of: .character(".")), rest.first != .character("[") else {
                    break
                }
                rest = rest[(dot + 1)...]
            }
        }
        return found
    }
}
