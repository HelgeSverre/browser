import DOM
import Foundation

/// A selector list shared by stylesheet matching and the DOM query API.
public struct ElementSelector: Sendable {
    private let selectors: [Selector]

    public init(_ source: String) {
        selectors = Selector.list(source)
    }

    /// Parses a selector list for DOM APIs, where an invalid list is an error
    /// instead of a selector that simply has no matches.
    public init?(validating source: String) {
        let selectors = Selector.list(source)
        guard !selectors.isEmpty else { return nil }
        self.selectors = selectors
    }

    public func matches(_ node: Node, scope: Node? = nil) -> Bool {
        !node.tag.hasPrefix("#") && selectors.contains { $0.matches(node, scope: scope) }
    }
}

private struct MatchContext {
    var scope: Node?
    var boundary: Node?
    var relativeRelation: RelativeRelation?
    var remaining = 8_192
}

/// Compile selectors once. A restyle only checks the predicates and relationships
/// against tree nodes, without reparsing pseudo-classes or attribute expressions.
struct Selector: Sendable {
    private let components: [Compound]
    fileprivate var isValid: Bool { !components.isEmpty }
    let specificity: Int
    let indexKey: String
    let pseudoElement: String?
    let userActions: UserActionState
    let containsHas: Bool

    init(_ source: String) { self.init(source, depth: 0, allowsHas: true) }

    static func list(_ source: String, forgiving: Bool = false, depth: Int = 0) -> [Selector] {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        var selectors = splitTopLevel(trimmed, separator: ",").map {
            Selector($0, depth: depth, allowsHas: true)
        }
        if !forgiving, trimmed.last == "," { return [] }
        if forgiving {
            selectors.removeAll { !$0.isValid }
        } else if !selectors.allSatisfy(\.isValid) {
            return []
        }
        return selectors
    }

    fileprivate init(_ source: String, depth: Int, allowsHas: Bool) {
        var parser = SelectorParser(input: Array(source), depth: depth, allowsHas: allowsHas)
        let parts = parser.parse()
        components = parts
        pseudoElement = parser.pseudoElement
        userActions = parser.userActions
        containsHas = parser.containsHas
        indexKey = parts.last?.key ?? "*"
        specificity = parts.reduce(0) { $0 + $1.specificity }
    }

    func matches(_ node: Node, scope: Node? = nil) -> Bool {
        guard pseudoElement == nil else { return false }
        return matchesOriginating(node, scope: scope)
    }

    func matchesOriginating(_ node: Node, scope: Node? = nil) -> Bool {
        guard !components.isEmpty else { return false }
        var context = MatchContext(scope: scope, boundary: nil, relativeRelation: nil)
        return matches(node, index: components.count - 1, context: &context)
    }

    private func matches(_ node: Node, index: Int, context: inout MatchContext) -> Bool {
        guard context.remaining > 0 else { return false }
        context.remaining -= 1
        let component = components[index]
        guard component.matches(node, context: &context) else { return false }
        if index == 0 {
            guard let anchor = context.boundary, let relation = context.relativeRelation else { return true }
            return relation.containsStart(node, for: anchor)
        }
        guard let parent = node.parent else { return false }
        switch component.relation {
        case ">":
            guard parent !== context.boundary else { return false }
            return matches(parent, index: index - 1, context: &context)
        case "+", "~":
            guard let i = parent.children.firstIndex(where: { $0 === node }) else { return false }
            for sibling in parent.children[..<i].reversed() where !sibling.tag.hasPrefix("#") {
                if matches(sibling, index: index - 1, context: &context) { return true }
                if component.relation == "+" || context.remaining == 0 { return false }
            }
        default:
            var ancestor: Node? = parent
            while let current = ancestor, context.remaining > 0 {
                if current === context.boundary {
                    return false
                }
                if matches(current, index: index - 1, context: &context) { return true }
                ancestor = current.parent
            }
        }
        return false
    }

    fileprivate func matches(_ node: Node, context: inout MatchContext) -> Bool {
        !components.isEmpty && matches(node, index: components.count - 1, context: &context)
    }

    fileprivate func matchesRelative(
        _ node: Node, anchor: Node, relation: RelativeRelation, context: inout MatchContext
    ) -> Bool {
        let previous = context.boundary
        let previousScope = context.scope
        let previousRelation = context.relativeRelation
        context.boundary = anchor
        context.scope = anchor
        context.relativeRelation = relation
        defer {
            context.boundary = previous
            context.scope = previousScope
            context.relativeRelation = previousRelation
        }
        return matches(node, context: &context)
    }
}

/// A selector evaluated from the element carrying `:has()`. Its leading
/// combinator chooses the candidates while the compiled selector keeps the
/// ordinary relationship matching and selector budget.
private enum RelativeRelation: Sendable {
    case descendant, child, adjacent, subsequent

    func containsStart(_ node: Node, for anchor: Node) -> Bool {
        switch self {
        case .descendant:
            return node.elementAncestors.dropFirst().contains { $0 === anchor }
        case .child:
            return node.parent === anchor
        case .adjacent, .subsequent:
            guard let parent = anchor.parent,
                  let start = parent.children.firstIndex(where: { $0 === anchor }),
                  node.parent === parent
            else { return false }
            let following = parent.children[parent.children.index(after: start)...]
            for sibling in following where !sibling.tag.hasPrefix("#") {
                if sibling === node { return true }
                if self == .adjacent { return false }
            }
            return false
        }
    }
}

private struct RelativeSelector: Sendable {

    private let relation: RelativeRelation
    private let selector: Selector

    var specificity: Int { selector.specificity }
    var userActions: UserActionState { selector.userActions }

    static func list(_ source: String, depth: Int) -> [RelativeSelector] {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.last != "," else { return [] }
        let entries = splitTopLevel(trimmed, separator: ",")
        guard !entries.isEmpty, entries.allSatisfy({ !$0.isEmpty }) else { return [] }
        let result = entries.map { RelativeSelector($0, depth: depth + 1) }
        return result.allSatisfy(\.isValid) ? result : []
    }

    private let isValid: Bool

    private init(_ source: String, depth: Int) {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let first = trimmed.first
        switch first {
        case ">": relation = .child
        case "+": relation = .adjacent
        case "~": relation = .subsequent
        default: relation = .descendant
        }
        let remainder: String
        if first == ">" || first == "+" || first == "~" {
            remainder = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            remainder = trimmed
        }
        selector = Selector(remainder, depth: depth, allowsHas: false)
        isValid = !remainder.isEmpty && selector.isValid && selector.pseudoElement == nil && !selector.containsHas
    }

    func matches(anchor: Node, context: inout MatchContext) -> Bool {
        switch relation {
        case .child, .descendant:
            return matchesDescendants(of: anchor, anchor: anchor, context: &context)
        case .adjacent, .subsequent:
            guard let parent = anchor.parent,
                  let start = parent.children.firstIndex(where: { $0 === anchor })
            else { return false }
            let siblings = parent.children[parent.children.index(after: start)...]
            for sibling in siblings where !sibling.tag.hasPrefix("#") {
                if matchesTree(sibling, anchor: anchor, context: &context) { return true }
                if context.remaining == 0 { return false }
            }
            return false
        }
    }

    private func matchesDescendants(of root: Node, anchor: Node, context: inout MatchContext) -> Bool {
        matchesTree(root, anchor: anchor, context: &context, includeRoot: false)
    }

    private func matchesTree(
        _ root: Node, anchor: Node, context: inout MatchContext, includeRoot: Bool = true
    ) -> Bool {
        // Keep only the current ancestor path. DOM depth is independently
        // bounded, unlike a flat stack of every sibling in a large tree.
        var path: [(node: Node, child: Int, entered: Bool)] = [(root, 0, !includeRoot)]
        while let frame = path.last {
            if !frame.entered {
                path[path.endIndex - 1].entered = true
                if !frame.node.tag.hasPrefix("#"), selector.matchesRelative(
                    frame.node, anchor: anchor, relation: relation, context: &context)
                { return true }
                if context.remaining == 0 { return false }
                continue
            }
            guard frame.child < frame.node.children.count else {
                path.removeLast()
                continue
            }
            path[path.endIndex - 1].child += 1
            path.append((frame.node.children[frame.child], 0, false))
        }
        return false
    }
}

private struct Compound: Sendable {
    let relation: Character
    var type: String?
    var id: String?
    var classes = [String]()
    var conditions = [Condition]()
    var specificity = 0

    var key: String {
        if let id { return "i:\(id)" }
        if let name = classes.first { return "c:\(name)" }
        if let type { return "t:\(type)" }
        return "*"
    }

    func matches(_ node: Node, context: inout MatchContext) -> Bool {
        if let type, type != node.tag { return false }
        if let id, id != node["id"] { return false }
        if !classes.isEmpty {
            guard let list = node["class"] else { return false }
            let names = list.split(whereSeparator: \.isWhitespace)
            for name in classes where !names.contains(Substring(name)) { return false }
        }
        for condition in conditions {
            if !condition.matches(node, context: &context) { return false }
        }
        return true
    }
}

private enum Condition: Sendable {
    case action(UserActionState)
    case attribute(String, String, String, insensitive: Bool)
    case alternatives([Selector], negated: Bool)
    case has([RelativeSelector])
    case nth(Int, Int, reversed: Bool, sameType: Bool)
    case pseudo(String)
    case never

    func matches(_ node: Node, context: inout MatchContext) -> Bool {
        switch self {
        case .action(let state):
            return node.userActionState.contains(state)
        case let .attribute(name, operation, expected, insensitive):
            guard let raw = node[name] else { return false }
            let actual = insensitive ? raw.lowercased() : raw
            switch operation {
            case "": return true
            case "=": return actual == expected
            case "~=": return actual.split(whereSeparator: \.isWhitespace).contains(Substring(expected))
            case "|=": return actual == expected || actual.hasPrefix(expected + "-")
            case "^=": return !expected.isEmpty && actual.hasPrefix(expected)
            case "$=": return !expected.isEmpty && actual.hasSuffix(expected)
            case "*=": return !expected.isEmpty && actual.contains(expected)
            default: return false
            }
        case let .alternatives(selectors, negated):
            for selector in selectors where selector.matches(node, context: &context) { return !negated }
            return negated && context.remaining > 0
        case let .has(selectors):
            return selectors.contains { $0.matches(anchor: node, context: &context) }
        case let .nth(a, b, reversed, sameType):
            guard let parent = node.parent else { return false }
            var count = 0
            var position = 0
            for child in parent.children where !child.tag.hasPrefix("#") && (!sameType || child.tag == node.tag) {
                count += 1
                if child === node { position = count }
            }
            guard position > 0 else { return false }
            let n = reversed ? count - position + 1 : position
            if a == 0 { return n == b }
            return (n - b).isMultiple(of: a) && (n - b) / a >= 0
        case .pseudo(let name):
            switch name {
            case "scope":
                if let scope = context.scope, scope.tag != "#document" { return node === scope }
                return node.parent?.tag == "#document"
            case "root": return node.parent?.tag == "#document"
            case "link", "any-link": return (node.tag == "a" || node.tag == "area") && node["href"] != nil
            case "empty": return !node.children.contains { $0.tag != "#comment" }
            case "only-child":
                return node.parent?.children.allSatisfy { $0 === node || $0.tag.hasPrefix("#") } == true
            case "only-of-type":
                return node.parent?.children.allSatisfy { $0 === node || $0.tag != node.tag } == true
            case "checked": return node["checked"] != nil || (node.tag == "option" && node["selected"] != nil)
            case "disabled", "enabled":
                return ["button","input","select","textarea","option","optgroup","fieldset"].contains(node.tag)
                    && (node["disabled"] != nil) == (name == "disabled")
            default: return false
            }
        case .never: return false
        }
    }
}

/// Cursor over a single complex selector. Invalid predicates fail closed.
private struct SelectorParser {
    let input: [Character]
    let depth: Int
    let allowsHas: Bool
    var index = 0
    var pseudoElement: String?
    var userActions: UserActionState = []
    var containsHas = false
    var next: Character? { index < input.count ? input[index] : nil }

    mutating func parse() -> [Compound] {
        guard depth < 12, input.count < 32_768 else { return [] }
        var parts = [Compound]()
        var relation: Character = " "
        skipWhitespace()
        while next != nil {
            guard parts.count < 64 else { return [] }
            let start = index
            var part = Compound(relation: relation)
            if !take("*"), let name = identifier() {
                part.type = name.lowercased()
                part.specificity += 1
            }
            while let char = next, ".#[:".contains(char) {
                guard pseudoElement == nil else { return [] }
                index += 1
                switch char {
                case ".":
                    guard let name = identifier() else { return [] }
                    part.classes.append(name)
                    part.specificity += 100
                case "#":
                    guard let name = identifier(), part.id == nil || part.id == name else { return [] }
                    part.id = name
                    part.specificity += 10_000
                case "[":
                    guard let attribute = attribute() else { return [] }
                    part.conditions.append(attribute)
                    part.specificity += 100
                case ":":
                    let pseudoElement = take(":")
                    guard let name = identifier()?.lowercased() else { return [] }
                    if pseudoElement || ["before", "after", "first-line", "first-letter"].contains(name) {
                        guard depth == 0, pseudoElements.contains(name), next != "("
                        else { return [] }
                        self.pseudoElement = name
                        part.specificity += 1
                    } else if take("(") {
                        guard let argument = argument() else { return [] }
                        if ["not", "is", "where"].contains(name) {
                            let list = Selector.list(
                                argument, forgiving: name != "not", depth: depth + 1)
                            guard name != "not" || !list.isEmpty else { return [] }
                            for selector in list { userActions.formUnion(selector.userActions) }
                            part.conditions.append(.alternatives(list, negated: name == "not"))
                            if name != "where" { part.specificity += list.map(\.specificity).max() ?? 0 }
                        } else if name == "has" {
                            guard allowsHas else { return [] }
                            let list = RelativeSelector.list(argument, depth: depth)
                            guard !list.isEmpty else { return [] }
                            containsHas = true
                            for selector in list { userActions.formUnion(selector.userActions) }
                            part.conditions.append(.has(list))
                            part.specificity += list.map(\.specificity).max() ?? 0
                        } else if ["lang", "dir", "state", "nth-col", "nth-last-col"].contains(name) {
                            guard !argument.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
                            part.conditions.append(.never)
                            part.specificity += 100
                        } else {
                            guard let condition = nth(name, expression: argument) else { return [] }
                            part.conditions.append(condition)
                            part.specificity += 100
                        }
                    } else {
                        switch name {
                        case "first-child", "last-child", "first-of-type", "last-of-type":
                            part.conditions.append(.nth(0, 1, reversed: name.hasPrefix("last"), sameType: name.hasSuffix("type")))
                        default:
                            if let action = userActionClasses[name] {
                                part.conditions.append(.action(action))
                                userActions.formUnion(action)
                            } else {
                                guard pseudoClasses.contains(name) else { return [] }
                                part.conditions.append(.pseudo(name))
                            }
                        }
                        part.specificity += 100
                    }
                default:
                    return []
                }
            }
            guard index > start else { return [] }
            parts.append(part)
            let end = index
            skipWhitespace()
            // A pseudo-element terminates a selector. It cannot be followed
            // by another compound selector or predicate.
            if pseudoElement != nil, next != nil { return [] }
            if let combinator = next, ">+~".contains(combinator) {
                relation = combinator
                index += 1
                skipWhitespace()
                guard next != nil else { return [] }
            } else {
                if next != nil, end == index { return [] }
                relation = " "
            }
        }
        return parts
    }

    private mutating func take(_ char: Character) -> Bool {
        guard next == char else { return false }
        index += 1
        return true
    }

    private mutating func skipWhitespace() {
        while next?.isWhitespace == true { index += 1 }
    }

    private mutating func identifier() -> String? {
        var name = ""
        while let c = next {
            if c == "\\", index + 1 < input.count {
                index += 1
                var value: UInt32 = 0
                let start = index
                while let digit = next?.hexDigitValue, index - start < 6 {
                    value = value * 16 + UInt32(digit)
                    index += 1
                }
                if index > start {
                    if next?.isWhitespace == true { index += 1 }
                    name.unicodeScalars.append(Unicode.Scalar(value) ?? "\u{fffd}")
                } else {
                    name.append(input[index])
                    index += 1
                }
            } else if c.isLetter || c.isNumber || c == "-" || c == "_" || !c.isASCII {
                name.append(c)
                index += 1
            } else { break }
        }
        return name.isEmpty ? nil : name
    }

    private mutating func attribute() -> Condition? {
        skipWhitespace()
        guard let name = identifier()?.lowercased() else { return nil }
        skipWhitespace()
        if take("]") { return .attribute(name, "", "", insensitive: false) }
        var operation = ""
        if let op = next, "~|^$*".contains(op) { operation.append(op); index += 1 }
        guard take("=") else { return nil }
        operation.append("=")
        skipWhitespace()
        var value = ""
        if let quote = next, quote == "'" || quote == "\"" {
            index += 1
            while let char = next, char != quote {
                if take("\\"), next == nil { return nil }
                value.append(input[index])
                index += 1
            }
            guard take(quote) else { return nil }
        } else {
            guard let text = identifier() else { return nil }
            value = text
        }
        skipWhitespace()
        let insensitive = take("i") || take("I")
        if !insensitive { _ = take("s") || take("S") }
        skipWhitespace()
        guard take("]") else { return nil }
        return .attribute(name, operation, insensitive ? value.lowercased() : value, insensitive: insensitive)
    }

    private mutating func argument() -> String? {
        let start = index
        var parens = 1
        var quote: Character?
        while let char = next {
            index += 1
            if char == "\\" { if next != nil { index += 1 }; continue }
            if let active = quote { if active == char { quote = nil }; continue }
            if char == "\"" || char == "'" { quote = char }
            if char == "(" { parens += 1 }
            if char == ")" { parens -= 1 }
            if parens == 0 { return String(input[start..<(index - 1)]) }
        }
        return nil
    }

    private func nth(_ name: String, expression: String) -> Condition? {
        guard ["nth-child", "nth-last-child", "nth-of-type", "nth-last-of-type"].contains(name) else { return nil }
        let input = expression.lowercased().filter { !$0.isWhitespace }
        func term(_ a: Int, _ b: Int) -> Condition {
            .nth(a, b, reversed: name.contains("last"), sameType: name.hasSuffix("type"))
        }
        if input == "odd" { return term(2, 1) }
        if input == "even" { return term(2, 0) }
        if let number = Int32(input) { return term(0, Int(number)) }
        guard let n = input.firstIndex(of: "n") else { return nil }
        let coefficient = input[..<n]
        let offset = input[input.index(after: n)...]
        let a: Int32? = coefficient == "-" ? -1 : ["", "+"].contains(coefficient) ? 1 : Int32(coefficient)
        guard let a, let b = offset.isEmpty ? 0 : Int32(offset) else { return nil }
        return term(Int(a), Int(b))
    }
}

private let userActionClasses: [String: UserActionState] = [
    "hover": .hover, "active": .active, "focus": .focus,
    "focus-within": .focusWithin, "focus-visible": .focusVisible,
]

private let pseudoClasses: Set<String> = [
    "any-link", "autofill", "blank", "buffering", "checked", "default", "defined",
    "disabled", "empty", "enabled", "first-child", "first-of-type",
    "fullscreen", "in-range", "indeterminate", "invalid", "last-child",
    "last-of-type", "link", "local-link", "modal", "muted", "only-child", "only-of-type", "open",
    "optional", "out-of-range", "paused", "picture-in-picture", "placeholder-shown", "playing",
    "popover-open", "read-only", "read-write", "required", "root", "scope", "seeking", "stalled",
    "target", "target-within", "user-invalid", "valid", "visited", "volume-locked",
]

private let pseudoElements: Set<String> = [
    "-webkit-scrollbar", "-webkit-scrollbar-thumb", "-webkit-scrollbar-track", "after", "backdrop",
    "before", "cue", "cue-region", "file-selector-button", "first-letter", "first-line", "marker",
    "placeholder", "selection",
]
