import Foundation

/// The kinds of request a rule can cover. The last few are questions about a whole page.
package struct FilterTypes: OptionSet, Hashable, Sendable {
    package let rawValue: UInt32
    package init(rawValue: UInt32) { self.rawValue = rawValue }

    package static let script = Self(rawValue: 1 << 0)
    package static let image = Self(rawValue: 1 << 1)
    package static let stylesheet = Self(rawValue: 1 << 2)
    package static let subdocument = Self(rawValue: 1 << 3)
    package static let xmlhttprequest = Self(rawValue: 1 << 4)
    package static let media = Self(rawValue: 1 << 5)
    package static let font = Self(rawValue: 1 << 6)
    package static let object = Self(rawValue: 1 << 7)
    package static let websocket = Self(rawValue: 1 << 8)
    package static let ping = Self(rawValue: 1 << 9)
    package static let other = Self(rawValue: 1 << 10)
    package static let document = Self(rawValue: 1 << 11)
    package static let popup = Self(rawValue: 1 << 12)
    package static let popunder = Self(rawValue: 1 << 13)
    /// Exceptions that turn off hiding on a page.
    package static let genericHide = Self(rawValue: 1 << 14)
    package static let specificHide = Self(rawValue: 1 << 15)
    package static let elementHide = Self(rawValue: 1 << 16)

    /// What a rule without a type covers.
    static let subresources = Self(rawValue: (1 << 11) - 1)
    static let hiding: Self = [.genericHide, .specificHide, .elementHide]
}

enum FilterParty: UInt8, Sendable {
    case any, first, third, strictFirst, strictThird
}

/// The value of `domain=` and similar options, and the sites of a cosmetic rule.
struct HostSet: Equatable, Sendable {
    /// Numbers of names in the engine's table, sorted. A name ending in `.*` stands for any public suffix.
    var included: [UInt32] = []
    var excluded: [UInt32] = []
    var includedPatterns: [String] = []
    var excludedPatterns: [String] = []

    var isEmpty: Bool { !hasIncluded && excluded.isEmpty && excludedPatterns.isEmpty }
    var hasIncluded: Bool { !included.isEmpty || !includedPatterns.isEmpty }

    /// The order in which a list names hosts has no meaning.
    mutating func sort() {
        included.sort()
        excluded.sort()
        includedPatterns.sort()
        excludedPatterns.sort()
    }
}

struct FilterPattern: Equatable, Sendable {
    enum Kind: UInt8, Sendable {
        case everything
        /// `||name^`, which covers the name and its subdomains.
        case host
        case text
        case regularExpression
    }

    enum Anchor: UInt8, Sendable { case none, start, host }

    var kind = Kind.everything
    var anchor = Anchor.none
    var endsAtEnd = false
    /// Lowercase, except for a regular expression.
    var bytes: [UInt8] = []
}

/// What a rule changes other than blocking.
enum FilterModifier: Equatable, Sendable {
    case redirect(name: String, priority: Int)
    case removeParameter(String)
    case contentSecurityPolicy(String)
    case permissionsPolicy(String)
}

struct NetworkRule: Equatable, Sendable {
    var isException = false
    var isImportant = false
    var pattern = FilterPattern()
    var types: FilterTypes = []
    var party = FilterParty.any
    var matchCase = false
    var source = HostSet()
    var target = HostSet()
    var top = HostSet()
    /// Request hosts that the rule leaves alone.
    var allowedTargets: [UInt32] = []
    var methods: [String] = []
    var excludedMethods: [String] = []
    var modifier: FilterModifier?
    /// False for `redirect-rule` and the other modifiers, which change only requests that go ahead or
    /// that another rule blocks.
    var blocks = true
}

struct CosmeticRule: Equatable, Sendable {
    enum Action: Equatable, Sendable {
        case hide
        /// Declarations for the element, from `:style()`.
        case style(String)
        /// The selector is a `ProceduralSelector`.
        case steps
        /// The selector is the key of the `Scriptlet`. An exception with an empty key is for all of them.
        case scriptlet
    }

    var isException = false
    var sites = HostSet()
    var selector: Bytes
    var action = Action.hide
}

/// Why a line has no effect. Settings and tests count these instead of guessing.
package enum FilterSkipReason: Hashable, Sendable, CustomStringConvertible {
    /// An option that this browser does not implement.
    case unsupportedOption(String)
    case unknownOption(String)
    case invalidOption(String)
    case invalidPattern
    /// A `redirect` to a file that this browser does not have.
    case missingStandIn(String)
    case procedural
    /// A scriptlet that this browser does not have, or that names no site.
    case scriptlet
    /// A scriptlet that the list may not use.
    case untrustedScriptlet
    case responseFilter
    case otherSyntax
    case unsafeStyle
    case invalidSelector

    package var description: String {
        switch self {
        case .unsupportedOption(let name): "unsupported option \(name)"
        case .unknownOption(let name): "unknown option \(name)"
        case .invalidOption(let name): "invalid use of \(name)"
        case .invalidPattern: "invalid pattern"
        case .missingStandIn(let name): "no replacement for \(name)"
        case .procedural: "procedural selector"
        case .scriptlet: "scriptlet"
        case .untrustedScriptlet: "scriptlet that this list may not use"
        case .responseFilter: "response filter"
        case .otherSyntax: "syntax of another product"
        case .unsafeStyle: "style that can load a file"
        case .invalidSelector: "invalid selector"
        }
    }
}

enum ParsedLine: Equatable, Sendable {
    case comment
    case network(NetworkRule)
    /// Cancels the rule that is otherwise the same.
    case cancellation(NetworkRule)
    case cosmetic(CosmeticRule)
    case hosts([Bytes])
    case skipped(FilterSkipReason)
}
