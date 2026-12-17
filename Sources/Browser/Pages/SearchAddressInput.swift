import AppKit
import Interface
import Profile

/// Reads the search address typed in settings: a template whose `%s` the address field replaces with
/// the text it searches for. No address is shipped, so search stays off until the user gives one.
enum SearchAddressInput {
    enum Reading: Equatable {
        /// The template to save; nil turns search off.
        case valid(String?)
        /// Why the text is refused, as the field shows it.
        case invalid(String)
    }

    static let missingQuery = "Include %s where the search text goes."
    static let notWebAddress = "Enter a web address."

    /// Empty text turns search off. Any other text must hold `%s` and be a template the address field
    /// searches with. Text without a scheme is read over https, as the field reads a bare host.
    static func read(_ text: String) -> Reading {
        let typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !typed.isEmpty else { return .valid(nil) }
        guard typed.contains("%s") else { return .invalid(missingQuery) }
        let template = typed.contains("://") ? typed : "https://" + typed
        guard case .search = AddressInput.resolve(probe, searchTemplate: template) else {
            return .invalid(notWebAddress)
        }
        return .valid(template)
    }

    /// Words that are never an address, so the field searches for them whenever it can.
    private static let probe = "search words"
}
