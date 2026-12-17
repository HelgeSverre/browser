import Foundation

/// One entry of a document's console as the shell shows it. Its shape follows the engine's
/// `PageConsole.Entry` field for field, so the adapter only copies.
///
/// Everything that comes from the page is untrusted display text, already bounded by the engine.
/// The shell draws it as plain text and never reads it as markup, a link or formatting.
struct ConsoleMessage: Identifiable, Equatable, Sendable {
    enum Level: String, CaseIterable, Sendable {
        case log, info, debug, warn, error
    }

    enum Origin: Sendable {
        /// Output the page's script asked for.
        case console
        /// An error the page's script did not catch.
        case exception
        /// A note from the engine about the page.
        case diagnostic
        /// Code run at the prompt, and what came back for it. A thrown value is a result at level error.
        case input, result
    }

    /// The part of the page a message is about, named by the chip before its text.
    enum Category: Sendable, CaseIterable {
        case js, css, html, layout, network

        var chip: String {
            switch self {
            case .js: "JS"
            case .css: "CSS"
            case .html: "HTML"
            case .layout: "Layout"
            case .network: "Network"
            }
        }
    }

    /// A place in a source.
    struct Position: Equatable, Sendable {
        var address: String
        /// The short name of the source, as shown.
        var resource: String
        /// Counted from one.
        var line: Int
        var column: Int?

        /// The place as a row shows it at its end, such as `cart.js:18`.
        var text: String { "\(resource):\(line)" }
        /// The place as a stack line shows it, with the column when it is known.
        var fullText: String { column.map { "\(text):\($0)" } ?? text }
    }

    /// One call of a stack. Stacks list the newest call first.
    struct Frame: Equatable, Sendable {
        var functionName: String?
        var position: Position?
    }

    /// A request that failed.
    struct NetworkFailure: Equatable, Sendable {
        var method: String
        var address: String
        var status: Int?
    }

    /// Names a value the document still holds, to ask for its properties. It means nothing outside
    /// the feed it came from.
    struct Handle: Hashable, Sendable {
        private let base: any Sendable
        private let hash: Int
        private let matches: @Sendable (any Sendable) -> Bool

        init<Base: Hashable & Sendable>(_ base: Base) {
            self.base = base
            hash = base.hashValue
            matches = { ($0 as? Base) == base }
        }

        /// The engine's own handle, for the adapter to hand back.
        func base<Base>(as type: Base.Type) -> Base? { base as? Base }

        static func == (lhs: Handle, rhs: Handle) -> Bool { lhs.matches(rhs.base) }
        func hash(into hasher: inout Hasher) { hasher.combine(hash) }
    }

    /// A value as the engine describes it without running any code of the page.
    struct Preview: Equatable, Sendable {
        enum Kind: Sendable, CaseIterable {
            case undefined, null, boolean, number, bigint, string, symbol, function, array, object, element,
                error, proxy, accessor
        }

        var kind: Kind
        var text: String
        /// Set when the value has properties that can be asked for.
        var handle: Handle?
        /// The first few properties, for the value on one line.
        var properties: [Property] = []
    }

    struct Property: Equatable, Sendable {
        var name: String
        var value: Preview
    }

    let id: UInt64
    let level: Level
    let origin: Origin
    /// The whole message as text. Rows fall back to it when nothing more precise is present.
    let text: String
    var category = Category.js
    var position: Position?
    var frames: [Frame] = []
    /// The class of an error, from a fixed list, and its message.
    var errorClass: String?
    var message: String?
    /// Time since the document started. The console does not show it yet.
    var offset = Duration.zero
    var network: NetworkFailure?
    var preview: Preview?

    /// Whether the row belongs to the prompt and not to the page's own output.
    var isFromPrompt: Bool { origin == .input || origin == .result }

    /// The text of the chip that names where the message came from. Prompt rows have none.
    var chip: String? { isFromPrompt ? nil : category.chip }

    /// What the row says: a failed request, an uncaught error by class and message, or the text.
    var summary: String {
        if let network {
            return ["\(network.method) \(network.address)", network.status.map(String.init)]
                .compactMap { $0 }.joined(separator: "  ")
        }
        if let errorClass {
            let named = [errorClass, message].compactMap { $0 }.joined(separator: ": ")
            return origin == .exception ? "Uncaught \(named)" : named
        }
        if origin == .exception { return "Uncaught \(message ?? text)" }
        return text
    }

    /// Only fold rows whose displayed details match, including the full stack.
    /// What the prompt ran is never folded together.
    func repeats(_ other: ConsoleMessage) -> Bool {
        !isFromPrompt && level == other.level && origin == other.origin && text == other.text
            && category == other.category && position == other.position && frames == other.frames
            && errorClass == other.errorClass && message == other.message && network == other.network
            && preview == other.preview
    }
}
