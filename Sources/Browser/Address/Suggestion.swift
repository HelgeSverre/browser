import Foundation
import Workspace

/// One row under the address field.
struct Suggestion: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case openTab, bookmark, history, typedAddress, search
    }

    /// What choosing the row does: select an open tab, or open an address in the current tab.
    enum Target: Equatable, Sendable {
        case tab(TabID, url: URL)
        case url(URL)

        var url: URL {
            switch self {
            case .tab(_, let url), .url(let url): url
            }
        }
    }

    let kind: Kind
    let title: String
    /// The address without its scheme, or for the search row, what it does.
    let detail: String
    let target: Target
}
