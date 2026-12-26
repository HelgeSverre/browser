import Foundation
import Web

/// Decides what text typed into the address field opens.
enum AddressInput {
    enum Destination: Equatable, Sendable {
        case `internal`(InternalPage)
        case web(URL)
        /// The search template filled in with the text.
        case search(URL)
        /// Nothing can be opened. Empty text is invalid too; the field ignores it before resolving.
        case invalid
    }

    /// Resolves trimmed `text`:
    /// - `about:` addresses of internal pages open the page; any other `about:` address is invalid.
    /// - An address with an `http`, `https`, `file`, `gopher`, `gemini`, `ftp`, `ftpes`, `ftps` or `sftp`
    ///   scheme opens as typed; every other scheme is invalid.
    /// - A bare host, with an optional port, path, query or fragment, opens over `https`. It counts as an
    ///   address when it has no spaces and no user name, and its host contains a dot, is `localhost` or
    ///   is an IPv6 literal.
    /// - Other text is searched when `searchTemplate` is a web address containing `%s`. Without one, the
    ///   text opens over `https` when that makes a web address (the field's behaviour before search), and
    ///   is invalid otherwise.
    static func resolve(_ text: String, searchTemplate: String?) -> Destination {
        let input = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty else { return .invalid }
        if let scheme = scheme(of: input) {
            if scheme == "about" {
                return URL(string: input).flatMap(InternalPage.init(url:)).map(Destination.internal)
                    ?? .invalid
            }
            guard let url = URL(string: input), url.isNavigable else { return .invalid }
            return .web(url)
        }
        let address = URL(string: "https://" + input).flatMap { $0.isWebAddress ? $0 : nil }
        if let address, isBareHost(address) {
            return .web(address)
        }
        if let search = search(input, template: searchTemplate) {
            return .search(search)
        }
        return address.map(Destination.web) ?? .invalid
    }

    /// The lowercased scheme that `text` starts with, if any. A host followed by a port, as in
    /// `localhost:8080/app`, has no scheme even though it reads like one.
    private static func scheme(of text: String) -> String? {
        guard let colon = text.firstIndex(of: ":") else { return nil }
        let name = text[..<colon]
        guard let first = name.unicodeScalars.first, first.isASCIILetter,
            name.unicodeScalars.allSatisfy({
                $0.isASCIILetter || $0.isASCIIDigit || "+-.".unicodeScalars.contains($0)
            })
        else { return nil }
        let rest = text[text.index(after: colon)...]
        let port = rest.prefix { $0.isASCII && $0.isNumber }
        if !port.isEmpty, rest.dropFirst(port.count).first.map({ "/?#".contains($0) }) ?? true {
            return nil
        }
        return name.lowercased()
    }

    private static func isBareHost(_ url: URL) -> Bool {
        guard url.user() == nil, let host = url.host()?.lowercased() else { return false }
        return host.contains(".") || host == "localhost" || host.contains(":")
    }

    private static func search(_ text: String, template: String?) -> URL? {
        guard let template, template.contains("%s"),
            let query = text.addingPercentEncoding(withAllowedCharacters: unreserved),
            let url = URL(string: template.replacingOccurrences(of: "%s", with: query)),
            url.isWebAddress
        else { return nil }
        return url
    }

    /// RFC 3986 unreserved characters; everything else in a search query is percent-encoded.
    private static let unreserved = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )
}

extension Unicode.Scalar {
    fileprivate var isASCIILetter: Bool {
        ("a"..."z").contains(self) || ("A"..."Z").contains(self)
    }

    fileprivate var isASCIIDigit: Bool {
        ("0"..."9").contains(self)
    }
}
