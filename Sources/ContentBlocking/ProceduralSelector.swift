import Foundation

/// Text or a regular expression in a rule's argument, such as `Sponsored` or `/sponsor(ed)?/i`.
package struct TextTest: @unchecked Sendable {
    // NSRegularExpression is immutable, and its documentation allows use from several threads.
    private let expression: NSRegularExpression?
    private let text: String
    private let isExact: Bool

    /// Plain text can match anywhere in a value, or with `exact` only the whole value.
    /// An empty argument matches everything.
    package init?(_ argument: String, exact: Bool = false) {
        text = argument
        isExact = exact
        guard argument.count > 2, argument.first == "/",
            let end = argument.lastIndex(of: "/"), end > argument.index(after: argument.startIndex),
            argument[end...].dropFirst().allSatisfy({ "imu".contains($0) })
        else {
            expression = nil
            return
        }
        let flags = argument[end...]
        var options: NSRegularExpression.Options = []
        if flags.contains("i") { options.insert(.caseInsensitive) }
        if flags.contains("m") { options.insert(.anchorsMatchLines) }
        guard
            let expression = try? NSRegularExpression(
                pattern: String(argument[argument.index(after: argument.startIndex)..<end]),
                options: options
            )
        else { return nil }
        self.expression = expression
    }

    package func matches(_ value: String) -> Bool {
        if let expression {
            return expression.firstMatch(in: value, range: NSRange(location: 0, length: value.utf16.count))
                != nil
        }
        return text.isEmpty || (isExact ? value == text : value.contains(text))
    }
}

/// A selector with steps that CSS cannot express. Each step maps the elements that the steps
/// before it found.
package struct ProceduralSelector: Sendable {
    package indirect enum Step: Sendable {
        /// Plain CSS. The first step finds elements with it. A later one continues from each element,
        /// so it can start with a combinator.
        case css(String)
        case hasText(TextTest)
        case minimumTextLength(Int)
        case matchesAttribute(name: TextTest, value: TextTest)
        case matchesStyle(property: String, value: TextTest, pseudoElement: String?)
        case matchesPath(TextTest)
        case ancestor(Int)
        case closestAncestor(String)
        /// Keeps an element when the steps find something from it, or nothing for `:not()`.
        case contains(ProceduralSelector)
        case excludes(ProceduralSelector)
    }

    package enum Action: Sendable {
        case hide
        case remove
        case removeAttributes(TextTest)
        case removeClasses(TextTest)
    }

    package private(set) var steps: [Step] = []
    package private(set) var action = Action.hide

    package init?(_ text: String) {
        var parser = Parser(text: Array(text))
        guard let result = parser.parse(isNested: false) else { return nil }
        self = result
    }

    private init() {}
}

extension ProceduralSelector {
    /// Pseudo-classes that need more than CSS to evaluate, including those that have no support here.
    static let names: Set<String> = [
        "has-text", "matches-attr", "matches-css", "matches-css-before", "matches-css-after", "matches-media",
        "matches-path", "matches-prop", "min-text-length", "others", "upward", "watch-attr", "watch-attrs",
        "xpath", "remove", "remove-attr", "remove-class", "-abp-contains", "-abp-properties", "contains",
        "nth-ancestor", "if", "if-not", "shadow",
    ]

    private struct Parser {
        let text: [Character]
        var index = 0

        mutating func parse(isNested: Bool) -> ProceduralSelector? {
            var result = ProceduralSelector()
            var css = ""
            func flush() {
                // Space after a step is a descendant combinator only when a selector follows it.
                if !css.allSatisfy(\.isWhitespace) { result.steps.append(.css(css)) }
                css = ""
            }
            while index < text.count {
                let start = index
                switch text[index] {
                case ",": return nil
                case ":":
                    guard functionName() != nil else {
                        index += 1
                        css.append(":")
                        continue
                    }
                    guard let (name, argument) = function() else { return nil }
                    let holdsSteps = ["has", "not"].contains(name) && Self.isProcedural(argument)
                    guard holdsSteps || ProceduralSelector.names.contains(name) else {
                        guard !Self.isProcedural(argument) else { return nil }
                        css += String(text[start..<index])
                        continue
                    }
                    flush()
                    if let action = Self.action(name, argument) {
                        guard !isNested, index == text.count else { return nil }
                        result.action = action
                    } else {
                        guard let step = Self.step(name, argument) else { return nil }
                        if let step { result.steps.append(step) }
                    }
                default:
                    guard skip() else { return nil }
                    css += String(text[start..<index])
                }
            }
            flush()
            return result.steps.isEmpty ? nil : result
        }

        static func isProcedural(_ argument: [Character]) -> Bool {
            var parser = Parser(text: argument)
            while parser.index < argument.count {
                if argument[parser.index] == ":", let name = parser.functionName() {
                    if ProceduralSelector.names.contains(name) { return true }
                    guard let (_, inner) = parser.function() else { return false }
                    if isProcedural(inner) { return true }
                } else {
                    guard parser.skip() else { return false }
                }
            }
            return false
        }

        /// The name in `:name(`.
        private func functionName() -> String? {
            let name = text[(index + 1)...].prefix { $0.isASCII && ($0.isLetter || $0 == "-") }
            guard !name.isEmpty, name.endIndex < text.count, text[name.endIndex] == "(" else { return nil }
            return String(name)
        }

        /// Reads `:name(argument)`, or returns nil when nothing closes it.
        private mutating func function() -> (name: String, argument: [Character])? {
            guard let name = functionName() else { return nil }
            let end = index + 1 + name.count
            index = end + 1
            guard skipArgument(isSelector: !ProceduralSelector.names.contains(name) || name == "upward")
            else { return nil }
            return (name, Array(text[(end + 1)..<(index - 1)]))
        }

        /// Moves past the parenthesis that closes an argument. Free text can hold a lone quote.
        private mutating func skipArgument(isSelector: Bool) -> Bool {
            let start = index
            let quote = index < text.count && !isSelector ? text[index] : " "
            if quote == "\"" || quote == "'" {
                guard skip() else { return false }
            }
            let isExpression = quote == "/"
            var depth = 0
            while index < text.count {
                switch text[index] {
                case "\\": index += 2
                case "(":
                    depth += 1
                    index += 1
                case ")":
                    index += 1
                    if depth == 0 { return true }
                    depth -= 1
                case "[" where isExpression && index > start:
                    // Parentheses in a character class do not nest.
                    index += 1
                    while index < text.count, text[index] != "]" { index += text[index] == "\\" ? 2 : 1 }
                    index += 1
                case ":" where isSelector && functionName() != nil:
                    guard function() != nil else { return false }
                default:
                    if isSelector {
                        guard skip() else { return false }
                    } else {
                        index += 1
                    }
                }
            }
            return false
        }

        /// Moves past one character, or past a whole string.
        private mutating func skip() -> Bool {
            let first = text[index]
            index += first == "\\" ? 2 : 1
            if first == "\"" || first == "'" {
                while index < text.count, text[index] != first { index += text[index] == "\\" ? 2 : 1 }
                index += 1
            }
            return index <= text.count
        }

        private static func action(_ name: String, _ argument: [Character]) -> Action? {
            switch name {
            case "remove" where argument.isEmpty: .remove
            case "remove-attr": TextTest(unquoted(argument), exact: true).map(Action.removeAttributes)
            case "remove-class": TextTest(unquoted(argument), exact: true).map(Action.removeClasses)
            default: nil
            }
        }

        /// The outer nil means that the browser cannot run the step, and the inner one that the
        /// step has nothing to do.
        private static func step(_ name: String, _ argument: [Character]) -> Step?? {
            let text = unquoted(argument)
            switch name {
            case "has-text", "-abp-contains", "contains":
                guard let test = TextTest(text), !text.isEmpty else { return nil }
                return .some(.hasText(test))
            case "min-text-length":
                return Int(text).map { .some(.minimumTextLength($0)) }
            case "matches-path":
                return TextTest(text).map { .some(.matchesPath($0)) }
            case "matches-attr":
                let parts = split(argument, at: "=")
                guard let name = TextTest(unquoted(parts.0), exact: true),
                    let value = TextTest(unquoted(parts.1 ?? []), exact: true)
                else { return nil }
                return .some(.matchesAttribute(name: name, value: value))
            case "matches-css", "matches-css-before", "matches-css-after":
                let parts = split(argument, at: ":")
                guard let value = parts.1.flatMap({ TextTest(trimmed($0), exact: true) }) else { return nil }
                let pseudoElement =
                    name.hasSuffix("before") ? "before" : name.hasSuffix("after") ? "after" : nil
                return .some(
                    .matchesStyle(
                        property: trimmed(parts.0).lowercased(),
                        value: value,
                        pseudoElement: pseudoElement
                    )
                )
            case "upward", "nth-ancestor":
                if let count = Int(text) { return count > 0 ? .some(.ancestor(count)) : nil }
                guard name == "upward", !text.isEmpty, !isProcedural(argument) else { return nil }
                return .some(.closestAncestor(text))
            case "xpath":
                // Lists mostly use XPath to go up some levels. This has no XPath engine for the rest.
                let levels = text.split(separator: "/", omittingEmptySubsequences: false)
                return levels.allSatisfy { $0 == ".." } ? .some(.ancestor(levels.count)) : nil
            case "watch-attr", "watch-attrs":
                // The steps run again after every kind of change.
                return .some(nil)
            case "has", "not":
                var parser = Parser(text: argument)
                guard let inner = parser.parse(isNested: true) else { return nil }
                return .some(name == "has" ? .contains(inner) : .excludes(inner))
            default: return nil
            }
        }

        private static func split(_ text: [Character], at separator: Character) -> ([Character], [Character]?)
        {
            guard let index = text.firstIndex(of: separator) else { return (text, nil) }
            return (Array(text[..<index]), Array(text[(index + 1)...]))
        }

        private static func trimmed(_ text: [Character]) -> String {
            String(text).trimmingCharacters(in: .whitespaces)
        }

        private static func unquoted(_ argument: [Character]) -> String {
            let text = trimmed(argument)
            guard text.count > 1, let quote = text.first, quote == "\"" || quote == "'", text.last == quote
            else { return text }
            return text.dropFirst().dropLast().replacingOccurrences(of: "\\\(quote)", with: String(quote))
        }
    }

    static func isProcedural(_ selector: Bytes) -> Bool {
        if selector.position(of: "[-abp-") != nil { return true }
        // Few selectors have a function, and this runs for every hiding rule.
        guard selector.contains(.character(":")), selector.contains(.character("(")) else { return false }
        return Parser.isProcedural(Array(selector.text))
    }
}
