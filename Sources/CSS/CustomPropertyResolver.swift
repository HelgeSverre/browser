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
        guard value.utf8.contains(0x28) else { return value }
        var cycleStart: Int?
        return substitute(value, cycleStart: &cycleStart)
    }

    /// A back edge keeps every member of the component pending until its
    /// earliest dependency finishes. A sibling can still point into that
    /// cycle, even after the first recursive call has returned.
    private mutating func resolve(_ name: String, cycleStart: inout Int?) -> String? {
        if !states.isEmpty {
            switch states[name] {
            case .computed(let value): return value
            case .evaluating(let start):
                cycleStart = min(cycleStart ?? start, start)
                return nil
            case nil: break
            }
        }
        guard let value = values[name] ?? registrations[name]?.initialValue else { return nil }
        // Fast path: a plain value with no `var()`/`env()` and no CSS-wide keyword cannot
        // participate in a dependency cycle, so avoid allocating `states` / `pending`.
        if !containsSubstitutionFunction(value) && CSSWideKeyword(substituted: value) == nil {
            if !registrations.isEmpty, let registration = registrations[name],
                registration.syntax != .universal
            {
                return registration.normalizedValue(value)
                    ?? (registration.inherits ? inherited[name] : nil)
                    ?? registration.initialValue
            }
            return value
        }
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
        guard value.utf8.contains(0x28) else { return value }
        var cursor = value.startIndex
        var output = SerializedComponents()
        var invalid = false
        while let function = value.nextSubstitution(from: cursor) {
            let start = function.index
            let open = value.utf8.index(start, offsetBy: 3)
            guard let close = matchingParen(in: value, from: open) else { return nil }
            let afterOpen = value.utf8.index(after: open)
            let arguments = value[afterOpen..<close]
            var replacement: String?
            switch function.kind {
            case .variable:
                let comma = arguments.utf8.firstIndex(of: 0x2C /* , */)
                guard let name = customPropertyName(arguments[..<(comma ?? close)]) else { return nil }
                replacement = resolve(name, cycleStart: &cycleStart)
                // Only a selected fallback creates dependencies. Keep all commas
                // after the first, and distinguish an empty fallback from no fallback.
                if replacement == nil, let comma {
                    let fallback = arguments[value.utf8.index(after: comma)...].trimmingASCIIWhitespace()
                    replacement = substitute(fallback, cycleStart: &cycleStart)
                }
            case .environment:
                replacement = substituteEnvironment(arguments, cycleStart: &cycleStart)
            }
            let afterClose = value.utf8.index(after: close)
            // Fast path: the entire value is a single `var(...)` or `env(...)` with no surrounding text.
            if cursor == value.startIndex && start == value.startIndex && afterClose == value.endIndex {
                guard let replacement, replacement.utf8.count <= SerializedComponents.maximumExpandedBytes
                else { return nil }
                return replacement
            }
            if let replacement {
                guard output.append(value[cursor..<start]), output.append(replacement[...])
                else {
                    return nil
                }
            } else {
                // Later references can still put other properties in this cycle.
                invalid = true
            }
            cursor = afterClose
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
        let text = raw.trimmingASCIIWhitespaceSlice().droppingLeadingCommentsSlice()
            .trimmingASCIIWhitespaceSlice()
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
        let startIndex: String.Index
        let precedingToken: Character?
        let precedingWhitespace: Bool
    }

    private var buffer = ""
    private var lastToken: Character?
    private var endsWithWhitespace = false
    private var trailingComment: TrailingComment?

    // CSS Variables §3.3 requires a bound on var() expansion to prevent
    // exponential growth. It applies only to the substituted token stream.
    static let maximumExpandedBytes = 131_072

    var value: String { buffer }

    mutating func append(_ fragment: Substring) -> Bool {
        guard !fragment.isEmpty else { return true }
        var incoming = fragment

        if !buffer.isEmpty {
            if incoming.utf8.first == 0x2F /* / */ {
                incoming = incoming.droppingLeadingCommentsSlice()
                guard !incoming.isEmpty else { return true }
            }
            discardTrailingComment()
        }
        if let lastToken, !endsWithWhitespace,
            let first = incoming.first, !isCSSBoundaryWhitespace(first),
            needsSerializedSeparator(after: lastToken, before: incoming)
        {
            buffer.append("/**/")
        }

        let fragmentStart = buffer.endIndex
        let information = incoming.serializedFragmentInformation()
        buffer.append(contentsOf: incoming)
        lastToken = information.lastToken
        endsWithWhitespace = information.endsWithWhitespace
        if let trailing = information.trailingComment {
            trailingComment = TrailingComment(
                startIndex: buffer.utf8.index(fragmentStart, offsetBy: trailing.utf8Offset),
                precedingToken: trailing.precedingToken,
                precedingWhitespace: trailing.precedingWhitespace
            )
        } else {
            trailingComment = nil
        }
        return buffer.utf8.count <= Self.maximumExpandedBytes
    }

    private mutating func discardTrailingComment() {
        guard let trailingComment else { return }
        buffer.removeSubrange(trailingComment.startIndex...)
        lastToken = trailingComment.precedingToken
        endsWithWhitespace = trailingComment.precedingWhitespace
        self.trailingComment = nil
    }
}

extension Substring {
    fileprivate struct SerializedFragmentInformation {
        struct TrailingComment {
            let utf8Offset: Int
            let precedingToken: Character?
            let precedingWhitespace: Bool
        }

        let lastToken: Character?
        let endsWithWhitespace: Bool
        let trailingComment: TrailingComment?
    }

    fileprivate func droppingLeadingCommentsSlice() -> Substring {
        let bytes = utf8
        var index = bytes.startIndex
        let end = bytes.endIndex
        while index < end, bytes[index] == 0x2F /* / */,
            let close = cssCommentEndUTF8(in: bytes, startingAt: index)
        {
            index = close == end ? end : bytes.index(after: close)
        }
        return self[index...]
    }

    fileprivate func serializedFragmentInformation() -> SerializedFragmentInformation {
        var lastToken: Character?
        var endsWithWhitespace = false
        var trailingComment: SerializedFragmentInformation.TrailingComment?
        let bytes = utf8
        let end = bytes.endIndex
        var index = bytes.startIndex
        var quote: UInt8 = 0
        var escaped = false

        while index < end {
            let byte = bytes[index]
            if byte < 0x80 {
                let character = Character(UnicodeScalar(byte))
                if escaped {
                    escaped = false
                    lastToken = character
                    endsWithWhitespace = false
                    trailingComment = nil
                    bytes.formIndex(after: &index)
                    continue
                }
                if quote != 0 {
                    if byte == 0x5C /* \ */ { escaped = true }
                    if byte == quote { quote = 0 }
                    lastToken = character
                    endsWithWhitespace = false
                    trailingComment = nil
                    bytes.formIndex(after: &index)
                    continue
                }
                if byte == 0x22 /* " */ || byte == 0x27 /* ' */ {
                    quote = byte
                    lastToken = character
                    endsWithWhitespace = false
                    trailingComment = nil
                    bytes.formIndex(after: &index)
                } else if byte == 0x2F /* / */,
                    let close = cssCommentEndUTF8(in: bytes, startingAt: index)
                {
                    trailingComment = SerializedFragmentInformation.TrailingComment(
                        utf8Offset: bytes.distance(from: bytes.startIndex, to: index),
                        precedingToken: lastToken,
                        precedingWhitespace: endsWithWhitespace
                    )
                    index = close == end ? end : bytes.index(after: close)
                } else if isCSSWhitespaceByte(byte) {
                    endsWithWhitespace = true
                    trailingComment = nil
                    bytes.formIndex(after: &index)
                } else {
                    lastToken = character
                    endsWithWhitespace = false
                    trailingComment = nil
                    bytes.formIndex(after: &index)
                }
            } else {
                let character = self[index]
                escaped = false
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

private func needsSerializedSeparator(after previous: Character, before right: Substring) -> Bool {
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

private func startsCSSNumber(_ source: Substring) -> Bool {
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
    let trimmed = raw.trimmingASCIIWhitespaceSlice()
    let bytes = trimmed.utf8
    guard bytes.count > 2 else { return nil }
    var i = bytes.startIndex
    let b0 = bytes[i]
    bytes.formIndex(after: &i)
    let b1 = bytes[i]
    if b0 == 0x2D && b1 == 0x2D {
        var allPlainASCII = true
        bytes.formIndex(after: &i)
        while i < bytes.endIndex {
            let b = bytes[i]
            if b <= 0x20 || b >= 0x7F || b == 0x5C /* \ */ {
                allPlainASCII = false
                break
            }
            bytes.formIndex(after: &i)
        }
        if allPlainASCII { return String(trimmed) }
    }
    guard let name = cssUnescapeIdentifier(String(trimmed)),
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
            cursor = utf8.index(function.index, offsetBy: 4)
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
            let open = utf8.index(function.index, offsetBy: 3)
            cursor = utf8.index(after: open)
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
        let bytes = self.utf8
        let end = bytes.endIndex
        var quote: UInt8 = 0
        var escaped = false
        var index = start
        while index < end {
            let byte = bytes[index]
            if escaped {
                escaped = false
            } else if byte == 0x5C /* \ */ {
                escaped = true
            } else if byte == 0x22 /* " */ || byte == 0x27 /* ' */ {
                if quote == 0 {
                    quote = byte
                } else if quote == byte {
                    quote = 0
                }
            } else if quote == 0, byte == 0x2F /* / */,
                let close = cssCommentEndUTF8(in: self[...].utf8, startingAt: index)
            {
                index = close == end ? end : bytes.index(after: close)
                continue
            } else if quote == 0,
                byte == 0x76 || byte == 0x56 || byte == 0x65 || byte == 0x45,
                let function = substitutionFunctionUTF8(at: index, firstByte: byte)
            {
                return (index, function)
            }
            bytes.formIndex(after: &index)
        }
        return nil
    }

    private func substitutionFunctionUTF8(
        at index: Index,
        firstByte: UInt8
    ) -> CustomPropertyResolver.Function? {
        let bytes = self.utf8
        guard let open = bytes.index(index, offsetBy: 3, limitedBy: bytes.endIndex),
            open < bytes.endIndex, bytes[open] == 0x28 /* ( */
        else { return nil }
        let i1 = bytes.index(after: index)
        let i2 = bytes.index(after: i1)
        let b1 = bytes[i1] | 0x20
        let b2 = bytes[i2] | 0x20
        let kind: CustomPropertyResolver.Function
        if firstByte == 0x76 || firstByte == 0x56 {
            guard b1 == 0x61 /* a */ && b2 == 0x72 /* r */ else { return nil }
            kind = .variable
        } else {
            guard b1 == 0x6E /* n */ && b2 == 0x76 /* v */ else { return nil }
            kind = .environment
        }
        if index != startIndex {
            let prevByte = bytes[bytes.index(before: index)]
            if prevByte < 0x80 {
                let isIdent =
                    (prevByte >= 0x61 && prevByte <= 0x7A)
                    || (prevByte >= 0x41 && prevByte <= 0x5A)
                    || (prevByte >= 0x30 && prevByte <= 0x39)
                    || prevByte == 0x5F /* _ */
                    || prevByte == 0x2D /* - */
                if isIdent { return nil }
            } else {
                let previous = self[self.index(before: index)]
                guard !previous.isLetter, !previous.isNumber, previous != "_", previous != "-" else {
                    return nil
                }
            }
        }
        return kind
    }
}
