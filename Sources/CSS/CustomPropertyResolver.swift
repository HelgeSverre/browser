import Foundation
import Platform

/// Resolve the winning declarations for one element. Inherited custom properties
/// have already been computed in their parent's scope.
struct CustomPropertyResolver {
    private enum State {
        case evaluating(Int)
        case computed(String?)
    }

    private let values: [String: String]
    private let inherited: [String: String]
    private let registrations: [String: PropertyRegistration]
    private var states: [String: State] = [:]
    private var pending: [String] = []

    init(
        values: [String: String],
        inherited: [String: String] = [:],
        registrations: [String: PropertyRegistration] = [:]
    ) {
        self.values = values
        self.inherited = inherited
        self.registrations = registrations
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

    private mutating func substitute(_ value: String, cycleStart: inout Int?) -> String? {
        guard NativeStackLimit().hasSpace else { return nil }
        var cursor = value.startIndex
        var output = SerializedComponents()
        var invalid = false
        while let start = value.nextVariable(from: cursor) {
            let open = value.index(start, offsetBy: 3)
            guard let close = matchingParen(in: value, from: open) else { return nil }
            let arguments = value[value.index(after: open)..<close]
            let comma = arguments.firstIndex(of: ",")
            guard let name = customPropertyName(arguments[..<(comma ?? close)]) else { return nil }

            var replacement = resolve(name, cycleStart: &cycleStart)
            // Only a selected fallback creates dependencies. Keep all commas
            // after the first, and distinguish an empty fallback from no fallback.
            if replacement == nil, let comma {
                let fallback = arguments[value.index(after: comma)...].trimmingCharacters(
                    in: .cssWhitespace
                )
                replacement = substitute(fallback, cycleStart: &cycleStart)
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
        while let variable = nextVariable(from: cursor) {
            cursor = index(variable, offsetBy: 4)
            let token = self[cursor...].prefix { $0 != "," && $0 != ")" && $0 != "(" }
            if let name = customPropertyName(token) { names.insert(name) }
        }
        return names
    }

    fileprivate func nextVariable(from start: Index) -> Index? {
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
            } else if quote == nil, character == "v" || character == "V",
                self[index...].prefix(4).lowercased() == "var("
            {
                if index != startIndex {
                    let previous = self[self.index(before: index)]
                    if previous.isLetter || previous.isNumber || previous == "_" || previous == "-" {
                        index = self.index(after: index)
                        continue
                    }
                }
                return index
            }
            index = self.index(after: index)
        }
        return nil
    }
}
