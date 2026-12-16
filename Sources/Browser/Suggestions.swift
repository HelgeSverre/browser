import Foundation
import Profile
import Workspace

/// One row under the address field.
struct Suggestion: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case openTab, bookmark, history, typedAddress, search
    }

    /// What choosing the row does: select an open tab, or open an address in the current tab.
    enum Target: Equatable, Sendable {
        case tab(TabID)
        case url(URL)
    }

    let kind: Kind
    let title: String
    /// The address without its scheme, or for the search row, what it does.
    let detail: String
    let target: Target
}

/// Ranks address field suggestions from open tabs, bookmarks and recent visits.
enum Suggestions {
    struct BookmarkCandidate: Equatable, Sendable {
        var title: String
        var url: URL
    }

    struct TabCandidate: Equatable, Sendable {
        var id: TabID
        var title: String
        var url: URL
    }

    /// Orders the suggestions for `text`, which resolved to `destination`, keeping at most `limit` rows.
    ///
    /// - The typed address comes first when `destination` is a web address; a search row comes last when
    ///   it is a search. Both are kept within the limit before any match.
    /// - A candidate matches when its title, or the host, port and path of its URL, contains the text,
    ///   ignoring case and a typed `http://` or `https://`. The query and fragment are not matched.
    /// - Matches whose address starts with the text, with or without `www.`, come before other matches.
    ///   For equal matches, tabs come before bookmarks, then history, newest first.
    /// - Each page appears once. A bookmark is dropped when the typed address or an open tab already shows
    ///   its URL; the first of several tabs on one page is kept.
    static func rank(
        _ text: String,
        destination: AddressInput.Destination,
        openTabs: [TabCandidate],
        bookmarks: [BookmarkCandidate],
        history: [BrowsingHistory.Visit] = [],
        limit: Int = 8
    ) -> [Suggestion] {
        guard limit > 0 else { return [] }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var first: [Suggestion] = []
        var last: [Suggestion] = []
        var opened: Set<String> = []
        var shownTabs: Set<String> = []
        if case .web(let url) = destination {
            first.append(
                Suggestion(
                    kind: .typedAddress,
                    title: address(url),
                    detail: url.absoluteString,
                    target: .url(url)
                )
            )
            opened.insert(key(url))
        }
        if case .search(let url) = destination {
            last.append(
                Suggestion(kind: .search, title: trimmed, detail: "Search the web", target: .url(url))
            )
        }

        // Source order breaks ties between matches, including repeated visits to a page.
        let query = Query(trimmed)
        let candidates =
            openTabs.map { Candidate(title: $0.title, url: $0.url, kind: .openTab, target: .tab($0.id)) }
            + bookmarks.map { Candidate(title: $0.title, url: $0.url, kind: .bookmark, target: .url($0.url)) }
            + history.map { Candidate(title: $0.title, url: $0.url, kind: .history, target: .url($0.url)) }
        let ranked = candidates.enumerated().compactMap { position, candidate in
            query.match(title: candidate.title, url: candidate.url).map {
                (match: $0, position: position, candidate: candidate)
            }
        }
        var matches: [Suggestion] = []
        for (_, _, candidate) in ranked.sorted(by: { ($0.match, $0.position) < ($1.match, $1.position) }) {
            let page = key(candidate.url)
            if candidate.kind == .openTab {
                guard shownTabs.insert(page).inserted else { continue }
            } else {
                guard !shownTabs.contains(page), opened.insert(page).inserted else { continue }
            }
            matches.append(
                Suggestion(
                    kind: candidate.kind,
                    title: candidate.title.isEmpty ? address(candidate.url) : candidate.title,
                    detail: address(candidate.url),
                    target: candidate.target
                )
            )
        }
        let rows = first + Array(matches.prefix(max(0, limit - first.count - last.count))) + last
        return Array(rows.prefix(limit))
    }

    private struct Candidate {
        let title: String
        let url: URL
        let kind: Suggestion.Kind
        let target: Suggestion.Target
    }

    /// How well a candidate matches; the earlier case ranks first.
    private enum Match: Comparable {
        case addressPrefix, contains
    }

    private struct Query {
        /// The lowercased text without a typed web scheme.
        let text: String
        /// `text` without a leading `www.`, compared with addresses that also lose theirs.
        let bareText: String

        init(_ typed: String) {
            var text = typed.lowercased()
            for scheme in ["https://", "http://"] where text.hasPrefix(scheme) {
                text.removeFirst(scheme.count)
            }
            self.text = text
            bareText = text.droppingWWW
        }

        func match(title: String, url: URL) -> Match? {
            guard !text.isEmpty else { return nil }
            let host = url.host(percentEncoded: false)?.lowercased() ?? ""
            let address =
                host + (url.port.map { ":\($0)" } ?? "") + url.path(percentEncoded: false).lowercased()
            if !host.isEmpty, address.hasPrefix(text) || address.droppingWWW.hasPrefix(bareText) {
                return .addressPrefix
            }
            return title.lowercased().contains(text) || address.contains(text) ? .contains : nil
        }
    }

    /// The address as shown in a row: no scheme, and no slash for a bare root path.
    private static func address(_ url: URL) -> String {
        var text = url.absoluteString
        if let scheme = url.scheme, url.host() != nil,
            text.lowercased().hasPrefix(scheme.lowercased() + "://")
        {
            text.removeFirst(scheme.count + 3)
        }
        if url.path() == "/", url.query() == nil, url.fragment() == nil, text.hasSuffix("/") {
            text.removeLast()
        }
        return text
    }

    /// Identifies a page for de-duplication: scheme and host ignore case, and an empty path is the root.
    private static func key(_ url: URL) -> String {
        guard let scheme = url.scheme?.lowercased(), let host = url.host(percentEncoded: true)?.lowercased()
        else {
            return url.absoluteString.lowercased()
        }
        let path = url.path(percentEncoded: true)
        return scheme + "://" + host + (url.port.map { ":\($0)" } ?? "") + (path.isEmpty ? "/" : path)
            + (url.query(percentEncoded: true).map { "?" + $0 } ?? "")
            + (url.fragment(percentEncoded: true).map { "#" + $0 } ?? "")
    }
}

extension String {
    fileprivate var droppingWWW: String {
        hasPrefix("www.") ? String(dropFirst(4)) : self
    }
}
