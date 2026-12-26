import DOM
import Foundation
import JavaScript

private enum XPathItem {
    case node(Node)
    case attribute(owner: Node, name: String, value: String)

    var stringValue: String {
        switch self {
        case .node(let node): return node.textContent
        case .attribute(_, _, let value): return value
        }
    }

    var node: Node? {
        if case .node(let node) = self { return node }
        return nil
    }
}

private enum XPathValue {
    case nodes([XPathItem])
    case boolean(Bool)
    case number(Double)
    case string(String)

    var asBoolean: Bool {
        switch self {
        case .nodes(let list): return !list.isEmpty
        case .boolean(let flag): return flag
        case .number(let value): return value != 0 && !value.isNaN
        case .string(let text): return !text.isEmpty
        }
    }

    var asString: String {
        switch self {
        case .nodes(let list): return list.first?.stringValue ?? ""
        case .boolean(let flag): return flag ? "true" : "false"
        case .number(let value):
            if value.isNaN { return "NaN" }
            if value == 0 { return "0" }
            if value.isInfinite { return value > 0 ? "Infinity" : "-Infinity" }
            if value == value.rounded(.towardZero), abs(value) < 1e15 { return String(Int64(value)) }
            return String(value)
        case .string(let text): return text
        }
    }

    var asNumber: Double {
        switch self {
        case .number(let value): return value
        case .boolean(let flag): return flag ? 1 : 0
        case .string(let text):
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? .nan : (Double(trimmed) ?? .nan)
        case .nodes:
            let trimmed = asString.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? .nan : (Double(trimmed) ?? .nan)
        }
    }
}

private final class ScriptXPathResult {
    let resultType: UInt16
    let value: XPathValue
    let nodes: [Node]
    var cursor = 0

    init(requestedType: UInt16, value: XPathValue) throws {
        let resolved: UInt16
        if requestedType == 0 {
            switch value {
            case .number: resolved = 1
            case .string: resolved = 2
            case .boolean: resolved = 3
            case .nodes: resolved = 4
            }
        } else {
            guard requestedType <= 9 else {
                throw JSHostException("NotSupportedError", "Unsupported XPathResult type")
            }
            if requestedType >= 4, case .nodes = value {
                resolved = requestedType
            } else if requestedType <= 3 {
                resolved = requestedType
            } else {
                throw JSHostException("TypeError", "XPath expression did not evaluate to a node-set")
            }
        }
        self.resultType = resolved
        self.value = value
        if case .nodes(let items) = value {
            self.nodes = items.compactMap(\.node)
        } else {
            self.nodes = []
        }
    }
}

private struct XPathParser {
    enum Token: Equatable {
        case slash, doubleSlash, pipe, at, dot, doubleDot, star, colonColon
        case lparen, rparen, lbracket, rbracket, comma
        case op(String)
        case string(String)
        case number(Double)
        case name(String)
    }

    indirect enum Expr {
        case literalString(String)
        case literalNumber(Double)
        case path(absolute: Bool, steps: [Step])
        case union(Expr, Expr)
        case binary(String, Expr, Expr)
        case unaryMinus(Expr)
        case call(String, [Expr])
    }

    enum Axis: String {
        case child, descendant
        case descendantOrSelf = "descendant-or-self"
        case parent, ancestor
        case ancestorOrSelf = "ancestor-or-self"
        case following, preceding
        case followingSibling = "following-sibling"
        case precedingSibling = "preceding-sibling"
        case selfAxis = "self"
        case attribute
    }

    enum NodeTest {
        case any
        case name(String)
        case node
        case text
        case comment
    }

    struct Step {
        let axis: Axis
        let test: NodeTest
        let predicates: [Expr]
    }

    private let tokens: [Token]
    private var index = 0

    static func parse(_ source: String) throws -> Expr {
        let tokens = try tokenize(source)
        var parser = XPathParser(tokens: tokens)
        let expr = try parser.parseOr()
        guard parser.index == parser.tokens.count else {
            throw JSHostException("SyntaxError", "Unexpected token in XPath expression")
        }
        return expr
    }

    private static func tokenize(_ source: String) throws -> [Token] {
        var result: [Token] = []
        let chars = Array(source)
        var i = 0
        func isNameStart(_ c: Character) -> Bool {
            c.isLetter || c == "_"
        }
        func isNameChar(_ c: Character) -> Bool {
            c.isLetter || c.isNumber || c == "_" || c == "-" || c == "." || c == ":"
        }
        while i < chars.count {
            let c = chars[i]
            if c.isWhitespace {
                i += 1
                continue
            }
            switch c {
            case "/":
                if i + 1 < chars.count && chars[i + 1] == "/" {
                    result.append(.doubleSlash)
                    i += 2
                } else {
                    result.append(.slash)
                    i += 1
                }
            case "|":
                result.append(.pipe)
                i += 1
            case "@":
                result.append(.at)
                i += 1
            case "(":
                result.append(.lparen)
                i += 1
            case ")":
                result.append(.rparen)
                i += 1
            case "[":
                result.append(.lbracket)
                i += 1
            case "]":
                result.append(.rbracket)
                i += 1
            case ",":
                result.append(.comma)
                i += 1
            case "+":
                result.append(.op("+"))
                i += 1
            case "-":
                result.append(.op("-"))
                i += 1
            case "=":
                result.append(.op("="))
                i += 1
            case "!":
                guard i + 1 < chars.count && chars[i + 1] == "=" else {
                    throw JSHostException("SyntaxError", "Invalid '!' in XPath")
                }
                result.append(.op("!="))
                i += 2
            case "<", ">":
                if i + 1 < chars.count && chars[i + 1] == "=" {
                    result.append(.op(String(c) + "="))
                    i += 2
                } else {
                    result.append(.op(String(c)))
                    i += 1
                }
            case "*":
                result.append(.star)
                i += 1
            case ".":
                if i + 1 < chars.count && chars[i + 1] == "." {
                    result.append(.doubleDot)
                    i += 2
                } else if i + 1 < chars.count && chars[i + 1].isNumber {
                    let start = i
                    i += 1
                    while i < chars.count && chars[i].isNumber { i += 1 }
                    result.append(.number(Double(String(chars[start..<i])) ?? .nan))
                } else {
                    result.append(.dot)
                    i += 1
                }
            case "'", "\"":
                let quote = c
                i += 1
                let start = i
                while i < chars.count && chars[i] != quote { i += 1 }
                guard i < chars.count else {
                    throw JSHostException("SyntaxError", "Unterminated XPath string")
                }
                result.append(.string(String(chars[start..<i])))
                i += 1
            case ":":
                guard i + 1 < chars.count && chars[i + 1] == ":" else {
                    throw JSHostException("SyntaxError", "Unexpected ':' in XPath")
                }
                result.append(.colonColon)
                i += 2
            default:
                if c.isNumber {
                    let start = i
                    while i < chars.count && chars[i].isNumber { i += 1 }
                    if i < chars.count && chars[i] == "." {
                        i += 1
                        while i < chars.count && chars[i].isNumber { i += 1 }
                    }
                    result.append(.number(Double(String(chars[start..<i])) ?? .nan))
                } else if isNameStart(c) {
                    let start = i
                    while i < chars.count && isNameChar(chars[i]) {
                        if chars[i] == ":" && i + 1 < chars.count && chars[i + 1] == ":" { break }
                        i += 1
                    }
                    result.append(.name(String(chars[start..<i])))
                } else {
                    throw JSHostException("SyntaxError", "Unexpected character '\(c)' in XPath")
                }
            }
        }
        return result
    }

    private var current: Token? { index < tokens.count ? tokens[index] : nil }

    private mutating func consume() -> Token? {
        guard index < tokens.count else { return nil }
        defer { index += 1 }
        return tokens[index]
    }

    private mutating func parseOr() throws -> Expr {
        var left = try parseAnd()
        while current == .name("or") {
            index += 1
            left = .binary("or", left, try parseAnd())
        }
        return left
    }

    private mutating func parseAnd() throws -> Expr {
        var left = try parseEquality()
        while current == .name("and") {
            index += 1
            left = .binary("and", left, try parseEquality())
        }
        return left
    }

    private mutating func parseEquality() throws -> Expr {
        var left = try parseRelational()
        while case .op(let op)? = current, op == "=" || op == "!=" {
            index += 1
            left = .binary(op, left, try parseRelational())
        }
        return left
    }

    private mutating func parseRelational() throws -> Expr {
        var left = try parseAdditive()
        while case .op(let op)? = current, ["<", "<=", ">", ">="].contains(op) {
            index += 1
            left = .binary(op, left, try parseAdditive())
        }
        return left
    }

    private mutating func parseAdditive() throws -> Expr {
        var left = try parseMultiplicative()
        while case .op(let op)? = current, op == "+" || op == "-" {
            index += 1
            left = .binary(op, left, try parseMultiplicative())
        }
        return left
    }

    private mutating func parseMultiplicative() throws -> Expr {
        var left = try parseUnary()
        while true {
            if current == .star {
                index += 1
                left = .binary("*", left, try parseUnary())
            } else if current == .name("div") {
                index += 1
                left = .binary("div", left, try parseUnary())
            } else if current == .name("mod") {
                index += 1
                left = .binary("mod", left, try parseUnary())
            } else {
                break
            }
        }
        return left
    }

    private mutating func parseUnary() throws -> Expr {
        if current == .op("-") {
            index += 1
            return .unaryMinus(try parseUnary())
        }
        return try parseUnion()
    }

    private mutating func parseUnion() throws -> Expr {
        var left = try parsePathOrPrimary()
        while current == .pipe {
            index += 1
            left = .union(left, try parsePathOrPrimary())
        }
        return left
    }

    private mutating func parsePathOrPrimary() throws -> Expr {
        switch current {
        case .string(let s)?:
            index += 1
            return .literalString(s)
        case .number(let n)?:
            index += 1
            return .literalNumber(n)
        case .lparen?:
            index += 1
            let inner = try parseOr()
            guard consume() == .rparen else {
                throw JSHostException("SyntaxError", "Expected ')' in XPath")
            }
            return inner
        case .name(let fn)?
        where index + 1 < tokens.count && tokens[index + 1] == .lparen
            && !["node", "text", "comment"].contains(fn):
            index += 2
            var args: [Expr] = []
            if current != .rparen {
                while true {
                    args.append(try parseOr())
                    if current == .comma {
                        index += 1
                    } else {
                        break
                    }
                }
            }
            guard consume() == .rparen else {
                throw JSHostException("SyntaxError", "Expected ')' after XPath function arguments")
            }
            return .call(fn, args)
        default:
            return try parsePath()
        }
    }

    private mutating func parsePath() throws -> Expr {
        var absolute = false
        var steps: [Step] = []
        if current == .slash {
            absolute = true
            index += 1
            if !canStartStep(current) { return .path(absolute: true, steps: []) }
        } else if current == .doubleSlash {
            absolute = true
            index += 1
            steps.append(Step(axis: .descendantOrSelf, test: .node, predicates: []))
        }
        steps.append(try parseStep())
        while true {
            if current == .slash {
                index += 1
                steps.append(try parseStep())
            } else if current == .doubleSlash {
                index += 1
                steps.append(Step(axis: .descendantOrSelf, test: .node, predicates: []))
                steps.append(try parseStep())
            } else {
                break
            }
        }
        return .path(absolute: absolute, steps: steps)
    }

    private func canStartStep(_ token: Token?) -> Bool {
        switch token {
        case .at, .dot, .doubleDot, .star, .name: return true
        default: return false
        }
    }

    private mutating func parseStep() throws -> Step {
        if current == .dot {
            index += 1
            return Step(axis: .selfAxis, test: .node, predicates: [])
        }
        if current == .doubleDot {
            index += 1
            return Step(axis: .parent, test: .node, predicates: [])
        }
        var axis = Axis.child
        if current == .at {
            index += 1
            axis = .attribute
        } else if case .name(let axisName)? = current, index + 1 < tokens.count,
            tokens[index + 1] == .colonColon
        {
            guard let parsed = Axis(rawValue: axisName) else {
                throw JSHostException("SyntaxError", "Unsupported XPath axis '\(axisName)'")
            }
            axis = parsed
            index += 2
        }
        let test: NodeTest
        switch current {
        case .star?:
            index += 1
            test = .any
        case .name(let name)?:
            index += 1
            if current == .lparen {
                index += 1
                guard consume() == .rparen else {
                    throw JSHostException("SyntaxError", "Expected ')' in XPath node test")
                }
                switch name {
                case "node": test = .node
                case "text": test = .text
                case "comment": test = .comment
                default: throw JSHostException("SyntaxError", "Unknown XPath node test '\(name)()'")
                }
            } else {
                test = .name(name)
            }
        default:
            throw JSHostException("SyntaxError", "Expected XPath node test")
        }
        var predicates: [Expr] = []
        while current == .lbracket {
            index += 1
            predicates.append(try parseOr())
            guard consume() == .rbracket else {
                throw JSHostException("SyntaxError", "Expected ']' in XPath predicate")
            }
        }
        return Step(axis: axis, test: test, predicates: predicates)
    }
}

private struct XPathEvaluatorEngine {
    let document: Node
    let isHTML: Bool

    func evaluate(_ expr: XPathParser.Expr, context item: XPathItem, position: Int = 1, size: Int = 1)
        -> XPathValue
    {
        switch expr {
        case .literalString(let s): return .string(s)
        case .literalNumber(let n): return .number(n)
        case .unaryMinus(let inner):
            return .number(-evaluate(inner, context: item, position: position, size: size).asNumber)
        case .union(let lhs, let rhs):
            let a =
                if case .nodes(let list) = evaluate(lhs, context: item, position: position, size: size) {
                    list
                } else { [XPathItem]() }
            let b =
                if case .nodes(let list) = evaluate(rhs, context: item, position: position, size: size) {
                    list
                } else { [XPathItem]() }
            return .nodes(deduplicated(a + b))
        case .binary(let op, let lhs, let rhs):
            if op == "and" {
                return .boolean(
                    evaluate(lhs, context: item, position: position, size: size).asBoolean
                        && evaluate(rhs, context: item, position: position, size: size).asBoolean
                )
            }
            if op == "or" {
                return .boolean(
                    evaluate(lhs, context: item, position: position, size: size).asBoolean
                        || evaluate(rhs, context: item, position: position, size: size).asBoolean
                )
            }
            let l = evaluate(lhs, context: item, position: position, size: size)
            let r = evaluate(rhs, context: item, position: position, size: size)
            switch op {
            case "=": return .boolean(compareEqual(l, r, equal: true))
            case "!=": return .boolean(compareEqual(l, r, equal: false))
            case "<": return .boolean(l.asNumber < r.asNumber)
            case "<=": return .boolean(l.asNumber <= r.asNumber)
            case ">": return .boolean(l.asNumber > r.asNumber)
            case ">=": return .boolean(l.asNumber >= r.asNumber)
            case "+": return .number(l.asNumber + r.asNumber)
            case "-": return .number(l.asNumber - r.asNumber)
            case "*": return .number(l.asNumber * r.asNumber)
            case "div": return .number(l.asNumber / r.asNumber)
            case "mod": return .number(l.asNumber.truncatingRemainder(dividingBy: r.asNumber))
            default: return .boolean(false)
            }
        case .call(let name, let args):
            return evaluateFunction(name, args: args, context: item, position: position, size: size)
        case .path(let absolute, let steps):
            var current: [XPathItem] = absolute ? [.node(rootNode(of: item))] : [item]
            for step in steps {
                var next: [XPathItem] = []
                for entry in current {
                    var candidates = selectAxis(step.axis, from: entry).filter {
                        matches($0, test: step.test, axis: step.axis)
                    }
                    for predicate in step.predicates {
                        let count = candidates.count
                        candidates = candidates.enumerated().compactMap { offset, candidate in
                            let val = evaluate(
                                predicate,
                                context: candidate,
                                position: offset + 1,
                                size: count
                            )
                            if case .number(let num) = val {
                                return num == Double(offset + 1) ? candidate : nil
                            }
                            return val.asBoolean ? candidate : nil
                        }
                    }
                    next.append(contentsOf: candidates)
                }
                current = deduplicated(next)
            }
            return .nodes(current)
        }
    }

    private func evaluateFunction(
        _ name: String,
        args: [XPathParser.Expr],
        context item: XPathItem,
        position: Int,
        size: Int
    ) -> XPathValue {
        func arg(_ i: Int) -> XPathValue? {
            guard i < args.count else { return nil }
            return evaluate(args[i], context: item, position: position, size: size)
        }
        switch name {
        case "not": return .boolean(!(arg(0)?.asBoolean ?? false))
        case "true": return .boolean(true)
        case "false": return .boolean(false)
        case "boolean": return .boolean(arg(0)?.asBoolean ?? false)
        case "string": return .string(arg(0)?.asString ?? item.stringValue)
        case "number": return .number(arg(0)?.asNumber ?? XPathValue.string(item.stringValue).asNumber)
        case "position": return .number(Double(position))
        case "last": return .number(Double(size))
        case "count":
            if case .nodes(let list)? = arg(0) { return .number(Double(list.count)) }
            return .number(0)
        case "contains":
            return .boolean((arg(0)?.asString ?? "").contains(arg(1)?.asString ?? ""))
        case "starts-with":
            return .boolean((arg(0)?.asString ?? "").hasPrefix(arg(1)?.asString ?? ""))
        case "string-length":
            return .number(Double((arg(0)?.asString ?? item.stringValue).count))
        case "normalize-space":
            let raw = arg(0)?.asString ?? item.stringValue
            let normalized = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return .string(normalized)
        case "concat":
            return .string(args.indices.map { arg($0)?.asString ?? "" }.joined())
        case "substring":
            let scalars = Array((arg(0)?.asString ?? "").unicodeScalars)
            guard let rawStart = arg(1)?.asNumber else { return .string("") }
            let start = Self.xpathRound(rawStart)
            guard !start.isNaN else { return .string("") }
            let end: Double
            if args.count >= 3 {
                guard let rawLength = arg(2)?.asNumber else { return .string("") }
                let length = Self.xpathRound(rawLength)
                guard !length.isNaN else { return .string("") }
                end = start + length
                guard !end.isNaN else { return .string("") }
            } else {
                end = .infinity
            }
            var out = String.UnicodeScalarView()
            for (index, scalar) in scalars.enumerated() {
                let pos = Double(index + 1)
                if pos >= start && pos < end { out.append(scalar) }
            }
            return .string(String(out))
        case "substring-before":
            let text = arg(0)?.asString ?? ""
            let needle = arg(1)?.asString ?? ""
            guard !needle.isEmpty, let range = text.range(of: needle) else { return .string("") }
            return .string(String(text[..<range.lowerBound]))
        case "substring-after":
            let text = arg(0)?.asString ?? ""
            let needle = arg(1)?.asString ?? ""
            if needle.isEmpty { return .string(text) }
            guard let range = text.range(of: needle) else { return .string("") }
            return .string(String(text[range.upperBound...]))
        case "translate":
            let text = arg(0)?.asString ?? ""
            let from = Array((arg(1)?.asString ?? "").unicodeScalars)
            let to = Array((arg(2)?.asString ?? "").unicodeScalars)
            var mapping: [Unicode.Scalar: Unicode.Scalar?] = [:]
            for (index, scalar) in from.enumerated() where mapping[scalar] == nil {
                mapping[scalar] = index < to.count ? to[index] : nil
            }
            var out = String.UnicodeScalarView()
            for scalar in text.unicodeScalars {
                if let mapped = mapping[scalar] {
                    if let replacement = mapped { out.append(replacement) }
                } else {
                    out.append(scalar)
                }
            }
            return .string(String(out))
        case "sum":
            guard case .nodes(let list)? = arg(0) else { return .number(.nan) }
            var total = 0.0
            for entry in list {
                total += XPathValue.string(entry.stringValue).asNumber
            }
            return .number(total)
        case "floor":
            guard let value = arg(0)?.asNumber else { return .number(.nan) }
            if value.isNaN || value.isInfinite || value == 0 { return .number(value) }
            return .number(value.rounded(.down))
        case "ceiling":
            guard let value = arg(0)?.asNumber else { return .number(.nan) }
            if value.isNaN || value.isInfinite || value == 0 { return .number(value) }
            return .number(value.rounded(.up))
        case "round":
            guard let value = arg(0)?.asNumber else { return .number(.nan) }
            return .number(Self.xpathRound(value))
        case "id":
            var tokens = Set<String>()
            if case .nodes(let list)? = arg(0) {
                for entry in list {
                    for part in entry.stringValue.split(whereSeparator: \.isWhitespace) {
                        tokens.insert(String(part))
                    }
                }
            } else if let text = arg(0)?.asString {
                for part in text.split(whereSeparator: \.isWhitespace) {
                    tokens.insert(String(part))
                }
            }
            guard !tokens.isEmpty else { return .nodes([]) }
            var found: [XPathItem] = []
            var seenIDs = Set<String>()
            for node in document.descendants where node.isElement {
                if let id = node["id"], tokens.contains(id), seenIDs.insert(id).inserted {
                    found.append(.node(node))
                }
            }
            return .nodes(found)
        case "namespace-uri":
            let target: XPathItem? =
                if case .nodes(let list)? = arg(0) { list.first } else if args.isEmpty { item } else { nil }
            if case .node(let node) = target, node.isElement {
                return .string(node.namespace.uri ?? "")
            }
            return .string("")
        case "local-name", "name":
            let target: XPathItem? =
                if case .nodes(let list)? = arg(0) { list.first } else if args.isEmpty { item } else { nil }
            switch target {
            case .attribute(_, let attrName, _): return .string(attrName)
            case .node(let node) where node.isElement: return .string(node.tag)
            default: return .string("")
            }
        default:
            return .string("")
        }
    }

    private static func xpathRound(_ value: Double) -> Double {
        if value.isNaN || value.isInfinite || value == 0 { return value }
        if value >= -0.5 && value < 0 { return -0.0 }
        if value.rounded(.down) == value { return value }
        return (value + 0.5).rounded(.down)
    }

    private func compareEqual(_ lhs: XPathValue, _ rhs: XPathValue, equal: Bool) -> Bool {
        func check(_ a: String, _ b: String) -> Bool { equal ? a == b : a != b }
        switch (lhs, rhs) {
        case (.nodes(let a), .nodes(let b)):
            return a.contains { x in b.contains { y in check(x.stringValue, y.stringValue) } }
        case (.nodes(let list), .string(let s)), (.string(let s), .nodes(let list)):
            return list.contains { check($0.stringValue, s) }
        case (.nodes(let list), .number(let n)), (.number(let n), .nodes(let list)):
            return list.contains {
                let v = XPathValue.string($0.stringValue).asNumber
                return equal ? v == n : v != n
            }
        case (.boolean(let a), _): return equal ? a == rhs.asBoolean : a != rhs.asBoolean
        case (_, .boolean(let b)): return equal ? lhs.asBoolean == b : lhs.asBoolean != b
        case (.number(let a), _): return equal ? a == rhs.asNumber : a != rhs.asNumber
        case (_, .number(let b)): return equal ? lhs.asNumber == b : lhs.asNumber != b
        default: return check(lhs.asString, rhs.asString)
        }
    }

    private func rootNode(of item: XPathItem) -> Node {
        var current: Node
        switch item {
        case .node(let n): current = n
        case .attribute(let owner, _, _): current = owner
        }
        while let parent = current.parent { current = parent }
        return current
    }

    private func selectAxis(_ axis: XPathParser.Axis, from item: XPathItem) -> [XPathItem] {
        switch axis {
        case .selfAxis:
            return [item]
        case .parent:
            switch item {
            case .attribute(let owner, _, _): return [.node(owner)]
            case .node(let node): return node.parent.map { [.node($0)] } ?? []
            }
        case .attribute:
            guard case .node(let node) = item, node.isElement else { return [] }
            return node.attributeList.entries.map {
                .attribute(owner: node, name: $0.name.qualified, value: $0.value)
            }
        case .child:
            guard case .node(let node) = item else { return [] }
            return node.children.map { .node($0) }
        case .descendant:
            guard case .node(let node) = item else { return [] }
            return node.descendants.map { .node($0) }
        case .descendantOrSelf:
            guard case .node(let node) = item else { return [item] }
            return [.node(node)] + node.descendants.map { .node($0) }
        case .ancestor:
            var list: [XPathItem] = []
            var cur: Node? =
                switch item {
                case .attribute(let owner, _, _): owner
                case .node(let n): n.parent
                }
            while let p = cur {
                list.append(.node(p))
                cur = p.parent
            }
            return list
        case .ancestorOrSelf:
            return [item] + selectAxis(.ancestor, from: item)
        case .following:
            var list: [XPathItem] = []
            var cur: Node?
            switch item {
            case .attribute(let owner, _, _):
                list.append(contentsOf: owner.descendants.map { .node($0) })
                cur = owner
            case .node(let node):
                cur = node
            }
            while let node = cur, let parent = node.parent,
                let idx = parent.children.firstIndex(where: { $0 === node })
            {
                for sibling in parent.children[(idx + 1)...] {
                    list.append(.node(sibling))
                    list.append(contentsOf: sibling.descendants.map { .node($0) })
                }
                cur = parent
            }
            return list
        case .preceding:
            var list: [XPathItem] = []
            var cur: Node? =
                switch item {
                case .attribute(let owner, _, _): owner
                case .node(let node): node
                }
            while let node = cur, let parent = node.parent,
                let idx = parent.children.firstIndex(where: { $0 === node })
            {
                for sibling in parent.children[..<idx].reversed() {
                    list.append(contentsOf: sibling.descendants.reversed().map { .node($0) })
                    list.append(.node(sibling))
                }
                cur = parent
            }
            return list
        case .followingSibling:
            guard case .node(let node) = item, let parent = node.parent,
                let idx = parent.children.firstIndex(where: { $0 === node })
            else { return [] }
            return parent.children[(idx + 1)...].map { .node($0) }
        case .precedingSibling:
            guard case .node(let node) = item, let parent = node.parent,
                let idx = parent.children.firstIndex(where: { $0 === node })
            else { return [] }
            return parent.children[..<idx].reversed().map { .node($0) }
        }
    }

    private func matches(_ item: XPathItem, test: XPathParser.NodeTest, axis: XPathParser.Axis) -> Bool {
        switch test {
        case .node: return true
        case .text:
            if case .node(let n) = item { return n.tag == "#text" }
            return false
        case .comment:
            if case .node(let n) = item { return n.tag == "#comment" }
            return false
        case .any:
            switch item {
            case .attribute: return axis == .attribute
            case .node(let n): return n.isElement
            }
        case .name(let target):
            switch item {
            case .attribute(_, let name, _):
                return isHTML ? name.lowercased() == target.lowercased() : name == target
            case .node(let n):
                guard n.isElement else { return false }
                return isHTML && n.namespace == .html
                    ? n.tag.lowercased() == target.lowercased()
                    : n.tag == target
            }
        }
    }

    private func deduplicated(_ items: [XPathItem]) -> [XPathItem] {
        var seenNodes = Set<ObjectIdentifier>()
        var seenAttrs = Set<String>()
        var result: [XPathItem] = []
        for item in items {
            switch item {
            case .node(let node):
                if seenNodes.insert(ObjectIdentifier(node)).inserted { result.append(item) }
            case .attribute(let owner, let name, _):
                let key = "\(ObjectIdentifier(owner)):\(name)"
                if seenAttrs.insert(key).inserted { result.append(item) }
            }
        }
        return result
    }
}

enum ScriptXPath {
    private final class CompiledExpression {
        let ast: XPathParser.Expr

        init(_ ast: XPathParser.Expr) {
            self.ast = ast
        }
    }

    private final class EvaluatorState {}

    private static func requireResult(_ receiver: JSValue) throws -> ScriptXPathResult {
        guard case .object(let object) = receiver, let result = object.hostState as? ScriptXPathResult else {
            throw JSError.type("Expected an XPathResult")
        }
        return result
    }

    private static func requireExpression(_ receiver: JSValue) throws -> CompiledExpression {
        guard case .object(let object) = receiver, let expression = object.hostState as? CompiledExpression
        else {
            throw JSError.type("Expected an XPathExpression")
        }
        return expression
    }

    private static func requireEvaluator(_ receiver: JSValue) throws {
        guard case .object(let object) = receiver, object.hostState is EvaluatorState else {
            throw JSError.type("Expected an XPathEvaluator")
        }
    }

    private static func parseRequestedType(_ value: JSValue?, in context: JSContext) throws -> UInt16 {
        guard let value else { return 0 }
        if case .undefined = value { return 0 }
        return UInt16(truncatingIfNeeded: try context.int32(value))
    }

    private static func runExpression(
        _ ast: XPathParser.Expr,
        contextNode: Node,
        document: Node,
        requestedType: UInt16,
        resultPrototype: JSObject,
        in context: JSContext
    ) throws -> JSValue {
        let ownerDocument =
            contextNode.tag == "#document" ? contextNode : (contextNode.nodeDocument ?? document)
        let engine = XPathEvaluatorEngine(document: ownerDocument, isHTML: ownerDocument.isHTMLDocument)
        let value = engine.evaluate(ast, context: .node(contextNode))
        let result = try ScriptXPathResult(requestedType: requestedType, value: value)
        let object = context.makeHostObject(prototype: resultPrototype)
        object.hostState = result
        return .object(object)
    }

    static func install(on documentInterface: JSHostInterface, in bridge: ScriptBridge) {
        let context = bridge.context
        let resultPrototype = context.installHostInterface("XPathResult") { interface in
            interface.defineConstants([
                ("ANY_TYPE", .number(0)),
                ("NUMBER_TYPE", .number(1)),
                ("STRING_TYPE", .number(2)),
                ("BOOLEAN_TYPE", .number(3)),
                ("UNORDERED_NODE_ITERATOR_TYPE", .number(4)),
                ("ORDERED_NODE_ITERATOR_TYPE", .number(5)),
                ("UNORDERED_NODE_SNAPSHOT_TYPE", .number(6)),
                ("ORDERED_NODE_SNAPSHOT_TYPE", .number(7)),
                ("ANY_UNORDERED_NODE_TYPE", .number(8)),
                ("FIRST_ORDERED_NODE_TYPE", .number(9)),
            ])
            interface.getter("resultType") { .number(Double(try requireResult($0).resultType)) }
            interface.getter("numberValue") { receiver in
                let result = try requireResult(receiver)
                guard result.resultType == 1 else {
                    throw JSHostException("TypeError", "XPathResult is not NUMBER_TYPE")
                }
                return .number(result.value.asNumber)
            }
            interface.getter("stringValue") { receiver in
                let result = try requireResult(receiver)
                guard result.resultType == 2 else {
                    throw JSHostException("TypeError", "XPathResult is not STRING_TYPE")
                }
                return .string(result.value.asString)
            }
            interface.getter("booleanValue") { receiver in
                let result = try requireResult(receiver)
                guard result.resultType == 3 else {
                    throw JSHostException("TypeError", "XPathResult is not BOOLEAN_TYPE")
                }
                return .boolean(result.value.asBoolean)
            }
            interface.getter("singleNodeValue") { [weak bridge] receiver in
                let result = try requireResult(receiver)
                guard result.resultType == 8 || result.resultType == 9 else {
                    throw JSHostException("TypeError", "XPathResult is not a single node type")
                }
                guard let node = result.nodes.first, let bridge else { return .null }
                return bridge.wrap(node)
            }
            interface.getter("invalidIteratorState") { receiver in
                _ = try requireResult(receiver)
                return .boolean(false)
            }
            interface.getter("snapshotLength") { receiver in
                let result = try requireResult(receiver)
                guard result.resultType == 6 || result.resultType == 7 else {
                    throw JSHostException("TypeError", "XPathResult is not a snapshot type")
                }
                return .number(Double(result.nodes.count))
            }
            interface.method("iterateNext", length: 0) { [weak bridge] receiver, _ in
                let result = try requireResult(receiver)
                guard result.resultType == 4 || result.resultType == 5 else {
                    throw JSHostException("TypeError", "XPathResult is not an iterator type")
                }
                guard result.cursor < result.nodes.count, let bridge else { return .null }
                let node = result.nodes[result.cursor]
                result.cursor += 1
                return bridge.wrap(node)
            }
            interface.method("snapshotItem", length: 1) { [weak bridge] receiver, arguments in
                guard let bridge else { return .null }
                let result = try requireResult(receiver)
                guard result.resultType == 6 || result.resultType == 7 else {
                    throw JSHostException("TypeError", "XPathResult is not a snapshot type")
                }
                let index = Int(UInt32(bitPattern: try bridge.context.int32(arguments.first ?? .undefined)))
                guard result.nodes.indices.contains(index) else { return .null }
                return bridge.wrap(result.nodes[index])
            }
        }

        let expressionPrototype = context.installHostInterface("XPathExpression") { interface in
            interface.method("evaluate", length: 1) { [weak bridge] receiver, arguments in
                guard let bridge else { return .undefined }
                let compiled = try requireExpression(receiver)
                guard let first = arguments.first else {
                    throw JSError.type("XPathExpression.evaluate requires a contextNode")
                }
                let contextNode = try bridge.wrappedNode(from: first)
                let requestedType = try parseRequestedType(arguments.dropFirst().first, in: bridge.context)
                return try runExpression(
                    compiled.ast,
                    contextNode: contextNode,
                    document: bridge.document,
                    requestedType: requestedType,
                    resultPrototype: resultPrototype,
                    in: bridge.context
                )
            }
        }

        func makeExpression(_ source: String, in context: JSContext) throws -> JSValue {
            let ast = try XPathParser.parse(source)
            let object = context.makeHostObject(prototype: expressionPrototype)
            object.hostState = CompiledExpression(ast)
            return .object(object)
        }

        func resolveNodeResolver(_ arguments: [JSValue], in bridge: ScriptBridge) throws -> JSValue {
            guard let first = arguments.first else {
                throw JSError.type("createNSResolver requires a nodeResolver")
            }
            _ = try bridge.wrappedNode(from: first)
            return first
        }

        let evaluatorInterface = context.installHostInterface("XPathEvaluator", length: 0) { object, _ in
            object.hostState = EvaluatorState()
        }
        evaluatorInterface.method("createExpression", length: 1) { [weak bridge] receiver, arguments in
            guard let bridge else { return .undefined }
            try requireEvaluator(receiver)
            guard let first = arguments.first else {
                throw JSError.type("XPathEvaluator.createExpression requires an expression")
            }
            return try makeExpression(try bridge.context.string(first), in: bridge.context)
        }
        evaluatorInterface.method("createNSResolver", length: 1) { [weak bridge] receiver, arguments in
            guard let bridge else { return .undefined }
            try requireEvaluator(receiver)
            return try resolveNodeResolver(arguments, in: bridge)
        }
        evaluatorInterface.method("evaluate", length: 2) { [weak bridge] receiver, arguments in
            guard let bridge else { return .undefined }
            try requireEvaluator(receiver)
            guard arguments.count >= 2 else {
                throw JSError.type("XPathEvaluator.evaluate requires expression and contextNode")
            }
            let expression = try bridge.context.string(arguments[0])
            let contextNode = try bridge.wrappedNode(from: arguments[1])
            let requestedType = try parseRequestedType(arguments.dropFirst(3).first, in: bridge.context)
            let ast = try XPathParser.parse(expression)
            return try runExpression(
                ast,
                contextNode: contextNode,
                document: bridge.document,
                requestedType: requestedType,
                resultPrototype: resultPrototype,
                in: bridge.context
            )
        }

        documentInterface.method("createExpression", length: 1) { [weak bridge] receiver, arguments in
            guard let bridge else { return .undefined }
            let doc = try bridge.wrappedNode(from: receiver)
            guard doc.tag == "#document" else { throw JSError.type("Expected a Document") }
            guard let first = arguments.first else {
                throw JSError.type("Document.createExpression requires an expression")
            }
            return try makeExpression(try bridge.context.string(first), in: bridge.context)
        }
        documentInterface.method("createNSResolver", length: 1) { [weak bridge] receiver, arguments in
            guard let bridge else { return .undefined }
            let doc = try bridge.wrappedNode(from: receiver)
            guard doc.tag == "#document" else { throw JSError.type("Expected a Document") }
            return try resolveNodeResolver(arguments, in: bridge)
        }
        documentInterface.method("evaluate", length: 2) { [weak bridge] receiver, arguments in
            guard let bridge else { return .undefined }
            let doc = try bridge.wrappedNode(from: receiver)
            guard doc.tag == "#document" else {
                throw JSError.type("Expected a Document")
            }
            guard arguments.count >= 2 else {
                throw JSError.type("Document.evaluate requires expression and contextNode")
            }
            let expression = try bridge.context.string(arguments[0])
            let contextNode = try bridge.wrappedNode(from: arguments[1])
            let requestedType = try parseRequestedType(arguments.dropFirst(3).first, in: bridge.context)
            let ast = try XPathParser.parse(expression)
            return try runExpression(
                ast,
                contextNode: contextNode,
                document: doc,
                requestedType: requestedType,
                resultPrototype: resultPrototype,
                in: bridge.context
            )
        }
    }
}
