import AppKit
import Interface
import Layout
import Web

/// A link's address split as the pill that shows it draws it: the scheme, the host and the rest.
struct LinkAddress: Equatable, Sendable {
    /// The scheme with what separates it from the rest, as `https://` or `mailto:`.
    var scheme: String
    /// The host with its port, drawn in the primary colour. For an address without a host, such as
    /// `mailto:`, everything after the scheme.
    var host: String
    /// The path, query and fragment.
    var rest: String

    /// The address as the pill reads.
    var text: String { scheme + host + rest }
}

extension LinkAddress {
    /// Splits an absolute address, leaving out the user name and password. A script address shows
    /// only its scheme, never its code.
    init(_ url: URL) {
        let text = url.absoluteString
        guard let colon = text.firstIndex(of: ":") else {
            self.init(scheme: "", host: text, rest: "")
            return
        }
        let name = text[..<colon].lowercased()
        let remainder = text[text.index(after: colon)...]
        if name == "javascript" {
            self.init(scheme: "javascript:", host: "", rest: "")
        } else if remainder.hasPrefix("//") {
            let afterSlashes = remainder.dropFirst(2)
            let end = afterSlashes.firstIndex { "/?#".contains($0) } ?? afterSlashes.endIndex
            let authority = afterSlashes[..<end]
            let host =
                authority.lastIndex(of: "@").map { authority[authority.index(after: $0)...] } ?? authority
            self.init(scheme: name + "://", host: String(host), rest: String(afterSlashes[end...]))
        } else {
            self.init(scheme: name + ":", host: String(remainder), rest: "")
        }
    }
}
