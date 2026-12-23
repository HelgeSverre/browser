import Foundation
import Platform

/// Resolve the winning declarations for one element. Inherited custom properties
/// have already been computed in their parent's scope.
struct CustomPropertyResolver {
    fileprivate enum Function {
        case variable
        case environment
    }

    private enum State {
        case evaluating(Int)
        case computed(String?)
    }

    private let environment: CSSLength.Environment
    private let values: [String: String]
    private let inherited: [String: String]
    private let registrations: [String: PropertyRegistration]
    /// Finds the declaration below the current one when a substitution produces a keyword such as `revert`.
    private let rollBack: (String, CSSWideKeyword) -> Declaration?
    private var states: [String: State] = [:]
    private var pending: [String] = []

    init(
        values: [String: String],
        inherited: [String: String] = [:],
        registrations: [String: PropertyRegistration] = [:],
        environment: CSSLength.Environment = .init(),
        rollBack: @escaping (String, CSSWideKeyword) -> Declaration? = { _, _ in nil }
    ) {
        self.environment = environment
        self.values = values
        self.inherited = inherited
        self.registrations = registrations
        self.rollBack = rollBack
    }

    mutating func resolve(_ name: String) -> String? {
        var cycleStart: Int?
        return resolve(name, cycleStart: &cycleStart)
    }

    mutating func substituting(_ value: String) -> String? {
        guard value.contains("(") else { return value }
        var cycleStart: Int?
        return substitute(value, cycleStart: &cycleStart)
    }

    /// A back edge keeps every member of the component pending until its
    /// earliest dependency finishes. A sibling can still point into that
    /// cycle, even after the first recursive call has returned.
    private mutating func resolve(_ name: String, cycleStart: inout Int?) -> String? {
        switch states[name] {
        case .computed(let value): return value
        case .evaluating(let start):
            cycleStart = min(cycleStart ?? start, start)
            return nil
        case nil: break
        }
        guard let value = values[name] ?? registrations[name]?.initialValue else { return nil }
        let index = pending.count
        states[name] = .evaluating(index)
        pending.append(name)

        var root: Int?
        var replacement = substitute(value, cycleStart: &root)
        var keyword = replacement.flatMap(CSSWideKeyword.init(substituted:))
        while let current = keyword, root == nil {
            keyword = nil
            switch current {
            case .inherit: replacement = inherited[name]
            case .initial: replacement = registrations[name]?.initialValue
            case .unset: replacement = unsetValue(of: name)
            case .revert, .revertLayer, .revertRule:
                guard let next = rollBack(name, current) else {
                    replacement = unsetValue(of: name)
                    break
                }
                replacement = substitute(next.value, cycleStart: &root)
                keyword = replacement.flatMap(CSSWideKeyword.init(substituted:))
            }
        }
        if let root, root < index {
            cycleStart = min(cycleStart ?? root, root)
            return nil
        }

        if root == nil {
            if let registration = registrations[name], registration.syntax != .universal {
                replacement =
                    replacement.flatMap { registration.normalizedValue($0) }
                    ?? (registration.inherits ? inherited[name] : nil)
                    ?? registration.initialValue
            }
            for member in pending[index...] { states[member] = .computed(replacement) }
        } else {
            for member in pending[index...] {
                let fallback: String? =
                    if let registration = registrations[member], registration.syntax != .universal {
                        (registration.inherits ? inherited[member] : nil) ?? registration.initialValue
                    } else {
                        nil
                    }
                states[member] = .computed(fallback)
            }
            replacement =
                if let registration = registrations[name], registration.syntax != .universal {
                    (registration.inherits ? inherited[name] : nil) ?? registration.initialValue
                } else {
                    nil
                }
        }
        pending.removeSubrange(index...)
        return replacement
    }

    private func unsetValue(of name: String) -> String? {
        let registration = registrations[name]
        return (registration?.inherits == false ? nil : inherited[name]) ?? registration?.initialValue
    }

    private mutating func substitute(_ value: String, cycleStart: inout Int?) -> String? {
        guard NativeStackLimit().hasSpace else { return nil }
        var cursor = value.startIndex
        var output = SerializedComponents()
        var invalid = false
        while let function = value.nextSubstitution(from: cursor) {
            let start = function.index
            let open = value.index(start, offsetBy: 3)
            guard let close = matchingParen(in: value, from: open) else { return nil }
            let arguments = value[value.index(after: open)..<close]
            var replacement: String?
            switch function.kind {
            case .variable:
                let comma = arguments.firstIndex(of: ",")
                guard let name = customPropertyName(arguments[..<(comma ?? close)]) else { return nil }
                replacement = resolve(name, cycleStart: &cycleStart)
                // Only a selected fallback creates dependencies. Keep all commas
                // after the first, and distinguish an empty fallback from no fallback.
                if replacement == nil, let comma {
                    let fallback = arguments[value.index(after: comma)...].trimmingCharacters(
                        in: .cssWhitespace
                    )
                    replacement = substitute(fallback, cycleStart: &cycleStart)
                }
            case .environment:
                replacement = substituteEnvironment(arguments, cycleStart: &cycleStart)
            }
            if let replacement {
                guard output.append(value[cursor..<start]), output.append(replacement)
                else {
                    return nil
                }
            } else {
                // Later references can still put other properties in this cycle.
                invalid = true
            }
            cursor = value.index(after: close)
        }
        guard !invalid else { return nil }
        if cursor == value.startIndex { return value }
        guard output.append(value[cursor...]) else { return nil }
        return output.value
    }

    private mutating func substituteEnvironment(_ arguments: Substring, cycleStart: inout Int?) -> String? {
        guard let args = EnvironmentArguments(arguments),
            let resolvedName = substitute(args.name, cycleStart: &cycleStart)
        else { return nil }
        let tokens = splitWhitespace(resolvedName)
        guard let rawName = tokens.first, let name = cssIdentifier(rawName),
            !CSSPropertyValue.cssWideKeywords.contains(name.asciiLowercased),
            name.asciiLowercased != "default"
        else { return nil }
        // All supported variables are scalar. An indexed name is unknown,
        // while malformed indices invalidate the whole declaration.
        for index in tokens.dropFirst() {
            let digits = index.first == "+" ? index.dropFirst() : index[...]
            guard !digits.isEmpty, digits.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        }
        if tokens.count == 1, let value = environment.value(for: name) {
            return CSSPropertyValue.serialize(value) + "px"
        }
        guard let fallback = args.fallback else { return nil }
        return substitute(fallback, cycleStart: &cycleStart)
    }
}

/// An env() argument has a free-form token grammar. Only the selected
/// argument is interpreted as a variable name or property value later.
private struct EnvironmentArguments {
    let name: String
    let fallback: String?

    init?(_ source: Substring) {
        let comma = CSSComponentScanner.firstTopLevel(0x2C, in: source)
        guard let name = Self.argument(source[..<(comma ?? source.endIndex)]), !name.isEmpty else {
            return nil
        }
        self.name = name
        if let comma {
            guard let value = Self.argument(source[source.index(after: comma)...]) else { return nil }
            fallback = value
        } else {
            fallback = nil
        }
    }

    private static func argument(_ raw: Substring) -> String? {
        let text = raw.trimmingASCIIWhitespace().droppingLeadingComments().trimmingASCIIWhitespaceSlice()
        if text.isEmpty { return "" }
        // A single enclosing {} is permitted, but a top-level block cannot
        // be mixed with other tokens in the same argument.
        guard let part = CSSComponentScanner.declarationValue(text, custom: false), !part.important else {
            return nil
        }
        guard text.first == "{" else { return part.text }
        return text.dropFirst().dropLast().trimmingASCIIWhitespace()
    }
}

/// Builds a substituted custom-property value from component-value fragments.
/// It records boundary state while fragments are appended, so a nested value
/// does not cause the complete accumulated serialization to be rescanned.
private struct SerializedComponents {
    private struct TrailingComment {
        let segment: Int
        let prefix: String
        let precedingToken: Character?
        let precedingWhitespace: Bool
    }

    private var segments: [String] = []
    private var lastToken: Character?
    private var endsWithWhitespace = false
    private var trailingComment: TrailingComment?
    private var byteCount = 0

    // CSS Variables §3.3 requires a bound on var() expansion to prevent
    // exponential growth. It applies only to the substituted token stream.
    private static let maximumExpandedBytes = 131_072

    var value: String { segments.joined() }

    mutating func append<S: StringProtocol>(_ fragment: S) -> Bool where S.SubSequence == Substring {
        var incoming = String(fragment)
        guard !incoming.isEmpty else { return true }

        if !segments.isEmpty {
            incoming = incoming.droppingLeadingComments()
            guard !incoming.isEmpty else { return true }
            discardTrailingComment()
        }
        if let lastToken, !endsWithWhitespace,
            let first = incoming.first, !isCSSBoundaryWhitespace(first),
            needsSerializedSeparator(after: lastToken, before: incoming)
        {
            segments.append("/**/")
            byteCount += 4
        }

        let information = incoming.serializedFragmentInformation()
        segments.append(incoming)
        byteCount += incoming.utf8.count
        lastToken = information.lastToken
        endsWithWhitespace = information.endsWithWhitespace
        if let trailing = information.trailingComment {
            trailingComment = TrailingComment(
                segment: segments.count - 1,
                prefix: trailing.prefix,
                precedingToken: trailing.precedingToken,
                precedingWhitespace: trailing.precedingWhitespace
            )
        } else {
            trailingComment = nil
        }
        return byteCount <= Self.maximumExpandedBytes
    }

    private mutating func discardTrailingComment() {
        guard let trailingComment else { return }
        let previous = segments[trailingComment.segment]
        byteCount -= previous.utf8.count
        segments[trailingComment.segment] = trailingComment.prefix
        byteCount += trailingComment.prefix.utf8.count
        lastToken = trailingComment.precedingToken
        endsWithWhitespace = trailingComment.precedingWhitespace
        self.trailingComment = nil
    }
}

extension String {
    fileprivate struct SerializedFragmentInformation {
        struct TrailingComment {
            let prefix: String
            let precedingToken: Character?
            let precedingWhitespace: Bool
        }

        let lastToken: Character?
        let endsWithWhitespace: Bool
        let trailingComment: TrailingComment?
    }

    fileprivate func droppingLeadingComments() -> String {
        var index = startIndex
        while index < endIndex, self[index] == "/", let close = cssCommentEnd(startingAt: index) {
            index = close == endIndex ? endIndex : self.index(after: close)
        }
        return String(self[index...])
    }

    fileprivate func serializedFragmentInformation() -> SerializedFragmentInformation {
        var lastToken: Character?
        var endsWithWhitespace = false
        var trailingComment: SerializedFragmentInformation.TrailingComment?
        var index = startIndex
        var quote: Character?
        var escaped = false

        while index < endIndex {
            let character = self[index]
            if escaped {
                escaped = false
                lastToken = character
                endsWithWhitespace = false
                trailingComment = nil
                index = self.index(after: index)
                continue
            }
            if let activeQuote = quote {
                if character == "\\" { escaped = true }
                if character == activeQuote { quote = nil }
                lastToken = character
                endsWithWhitespace = false
                trailingComment = nil
                index = self.index(after: index)
                continue
            }
            if character == "\"" || character == "'" {
                quote = character
                lastToken = character
                endsWithWhitespace = false
                trailingComment = nil
                index = self.index(after: index)
            } else if character == "/", let close = cssCommentEnd(startingAt: index) {
                trailingComment = SerializedFragmentInformation.TrailingComment(
                    prefix: String(self[..<index]),
                    precedingToken: lastToken,
                    precedingWhitespace: endsWithWhitespace
                )
                index = close == endIndex ? endIndex : self.index(after: close)
            } else if isCSSBoundaryWhitespace(character) {
                endsWithWhitespace = true
                trailingComment = nil
                index = self.index(after: index)
            } else {
                lastToken = character
                endsWithWhitespace = false
                trailingComment = nil
                index = self.index(after: index)
            }
        }
        return SerializedFragmentInformation(
            lastToken: lastToken,
            endsWithWhitespace: endsWithWhitespace,
            trailingComment: trailingComment
        )
    }

}

private func needsSerializedSeparator(after previous: Character, before right: String) -> Bool {
    guard let next = right.first else { return false }
    if previous == ")" || previous == "]" || previous == "}" || previous == "\"" || previous == "'" {
        return false
    }
    if next == "\"" || next == "'" { return false }
    if previous == "/" && next == "*" { return true }

    let nextName = isCSSNameCodePoint(next)
    let nextNumber = startsCSSNumber(right)
    // `-` can begin an identifier, but it can also combine with `>` into a
    // CDC token. Classify it before the generic identifier branch.
    if previous == "-" { return nextName || nextNumber || next == ">" }
    if isCSSNameCodePoint(previous) {
        return nextName || next == "(" || next == "-" || nextNumber
    }
    if previous == "@" || previous == "#" { return nextName || next == "-" || nextNumber }
    if previous == "." || previous == "+" { return nextNumber }
    if previous.isNumber { return nextName || next.isNumber || next == "." || next == "%" }
    return false
}

private func isCSSNameCodePoint(_ character: Character) -> Bool {
    character == "_" || character == "\\" || character == "-" || character.isLetter || !character.isASCII
}

private func startsCSSNumber(_ source: String) -> Bool {
    guard let first = source.first else { return false }
    if first.isNumber { return true }
    if first == "." { return source.dropFirst().first?.isNumber == true }
    guard first == "+" || first == "-" else { return false }
    let rest = source.dropFirst()
    return rest.first?.isNumber == true || (rest.first == "." && rest.dropFirst().first?.isNumber == true)
}

private func isCSSBoundaryWhitespace(_ character: Character) -> Bool {
    character == " " || character == "\t" || character == "\n" || character == "\r" || character == "\u{000C}"
}

private func customPropertyName(_ raw: Substring) -> String? {
    guard let name = cssUnescapeIdentifier(raw.trimmingCharacters(in: .cssWhitespace)),
        name.count > 2, name.hasPrefix("--"),
        name.unicodeScalars.allSatisfy({ !Character(String($0)).isWhitespace && $0.value >= 0x20 })
    else { return nil }
    return name
}

extension String {
    /// Include references inside fallback values. Resource discovery runs before
    /// the cascade determines which of the possible substitutions is active.
    var referencedCustomProperties: Set<String> {
        var names = Set<String>()
        var cursor = startIndex
        while let function = nextSubstitution(from: cursor) {
            cursor = index(function.index, offsetBy: 4)
            guard function.kind == .variable else { continue }
            let token = self[cursor...].prefix { $0 != "," && $0 != ")" && $0 != "(" }
            if let name = customPropertyName(token) { names.insert(name) }
        }
        return names
    }

    /// nil means there was no substitution outside strings and comments.
    var pendingSubstitutionIsValid: Bool? {
        var cursor = startIndex
        var found = false
        while let function = nextSubstitution(from: cursor) {
            found = true
            let open = index(function.index, offsetBy: 3)
            cursor = index(after: open)
            if function.kind == .environment {
                guard let end = matchingParen(in: self, from: open),
                    EnvironmentArguments(self[cursor..<end]) != nil
                else { return false }
            }
        }
        return found ? true : nil
    }

    fileprivate func nextSubstitution(from start: Index) -> (
        index: Index, kind: CustomPropertyResolver.Function
    )? {
        var quote: Character?
        var escaped = false
        var index = start
        while index < endIndex {
            let character = self[index]
            if escaped {
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else if character == "\"" || character == "'" {
                quote = quote == character ? nil : (quote ?? character)
            } else if quote == nil, character == "/", let close = cssCommentEnd(startingAt: index) {
                index = close == endIndex ? endIndex : self.index(after: close)
                continue
            } else if quote == nil,
                let function = substitutionFunction(at: index)
            {
                return (index, function)
            }
            index = self.index(after: index)
        }
        return nil
    }

    private func substitutionFunction(at index: Index) -> CustomPropertyResolver.Function? {
        let first = self[index]
        guard first == "v" || first == "V" || first == "e" || first == "E" else { return nil }
        let prefix = self[index...].utf8.prefix(4)
        let kind: CustomPropertyResolver.Function
        if isASCIIEqualIgnoringCase(prefix, "var(") {
            kind = .variable
        } else if isASCIIEqualIgnoringCase(prefix, "env(") {
            kind = .environment
        } else {
            return nil
        }
        if index != startIndex {
            let previous = self[self.index(before: index)]
            guard !previous.isLetter, !previous.isNumber, previous != "_", previous != "-" else { return nil }
        }
        return kind
    }
}
