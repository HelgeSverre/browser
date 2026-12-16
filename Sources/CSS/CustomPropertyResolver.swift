import Foundation

/// Resolve the winning declarations for one element. Inherited custom properties
/// have already been computed in their parent's scope.
struct CustomPropertyResolver {
    private enum State {
        case evaluating(Int)
        case computed(String?)
    }

    private let values: [String: String]
    private let registrations: [String: PropertyRegistration]
    private var states: [String: State] = [:]
    private var path: [String] = []
    private var cyclic: Set<String> = []

    init(values: [String: String], registrations: [String: PropertyRegistration] = [:]) {
        self.values = values
        self.registrations = registrations
    }

    mutating func resolve(_ name: String, depth: Int = 0) -> String? {
        switch states[name] {
        case .computed(let value): return value
        case .evaluating(let start):
            // An outside declaration may recover via its fallback. The members
            // of the cycle itself are all guaranteed-invalid.
            cyclic.formUnion(path[start...])
            return nil
        case nil: break
        }
        guard let value = values[name] ?? registrations[name]?.initialValue else { return nil }
        states[name] = .evaluating(path.count)
        path.append(name)
        let replacement = substitute(value, depth: depth)
        path.removeLast()
        let result = cyclic.contains(name) ? nil : replacement
        states[name] = .computed(result)
        return result
    }

    private mutating func substitute(_ value: String, depth: Int) -> String? {
        guard depth < 128, value.utf8.count <= 131_072 else { return nil }
        var cursor = value.startIndex
        var output = ""
        var invalid = false
        var count = 0
        while let start = value.nextVariable(from: cursor) {
            count += 1
            let open = value.index(start, offsetBy: 3)
            guard count <= 128, let close = matchingParen(in: value, from: open) else { return nil }
            let arguments = value[value.index(after: open)..<close]
            let comma = arguments.firstIndex(of: ",")
            let rawName = String(
                arguments[..<(comma ?? close)].trimmingCharacters(in: .whitespacesAndNewlines)
            )
            guard let name = cssUnescapeIdentifier(rawName), isCustomPropertyReference(name) else {
                return nil
            }

            var replacement = resolve(name, depth: depth + 1)
            // Only a selected fallback creates dependencies. Keep all commas
            // after the first, and distinguish an empty fallback from no fallback.
            if replacement == nil, let comma {
                let fallback = arguments[value.index(after: comma)...].trimmingCharacters(
                    in: .whitespacesAndNewlines
                )
                replacement = substitute(fallback, depth: depth + 1)
            }
            if let replacement {
                guard output.appendSerialized(value[cursor..<start]), output.appendSerialized(replacement)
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
        if count == 0 { return value }
        guard output.appendSerialized(value[cursor...]) else { return nil }
        return output.utf8.count <= 131_072 ? output : nil
    }
}

extension String {
    /// CSS Variables substitutes component values, then serializes the combined
    /// token list. Directly concatenating two serialized values can create a
    /// different token, such as an identifier or a dimension. A preserved
    /// comment is the shortest unambiguous separator.
    fileprivate mutating func appendSerialized<S: StringProtocol>(_ fragment: S) -> Bool
    where S.SubSequence == Substring {
        let incoming = String(fragment)
        guard !incoming.isEmpty else { return true }
        guard !isEmpty else {
            self = incoming
            return utf8.count <= 131_072
        }

        let left = trimmingTrailingBoundaryTrivia()
        let right = incoming.trimmingLeadingBoundaryTrivia()
        self = left
        guard !right.isEmpty else { return utf8.count <= 131_072 }
        if needsSerializedSeparator(after: left, before: right) { append("/**/") }
        append(right)
        return utf8.count <= 131_072
    }

    private func trimmingLeadingBoundaryTrivia() -> String {
        var index = startIndex
        while index < endIndex, self[index] == "/", let close = commentEnd(startingAt: index) {
            index = close == endIndex ? endIndex : self.index(after: close)
        }
        return String(self[index...])
    }

    private func trimmingTrailingBoundaryTrivia() -> String {
        var lastContent = startIndex
        var index = startIndex
        var quote: Character?
        var escaped = false

        while index < endIndex {
            let character = self[index]
            if escaped {
                escaped = false
                lastContent = self.index(after: index)
                index = self.index(after: index)
                continue
            }
            if let activeQuote = quote {
                if character == "\\" { escaped = true }
                if character == activeQuote { quote = nil }
                lastContent = self.index(after: index)
                index = self.index(after: index)
                continue
            }
            if character == "\"" || character == "'" {
                quote = character
                lastContent = self.index(after: index)
                index = self.index(after: index)
            } else if character == "/", let close = commentEnd(startingAt: index) {
                index = close == endIndex ? endIndex : self.index(after: close)
            } else {
                lastContent = self.index(after: index)
                index = self.index(after: index)
            }
        }
        return String(self[..<lastContent])
    }

    private func commentEnd(startingAt start: Index) -> Index? {
        let slash = index(after: start)
        guard slash < endIndex, self[slash] == "*" else { return nil }
        var cursor = index(after: slash)
        while cursor < endIndex {
            guard self[cursor] == "*" else {
                cursor = index(after: cursor)
                continue
            }
            let next = index(after: cursor)
            if next < endIndex, self[next] == "/" { return next }
            cursor = next
        }
        return endIndex
    }
}

private func needsSerializedSeparator(after left: String, before right: String) -> Bool {
    guard let previous = left.last, let next = right.first else { return false }
    if previous == ")" || previous == "]" || previous == "}" || previous == "\"" || previous == "'" {
        return false
    }
    if next == "\"" || next == "'" { return false }
    if previous == "/" && next == "*" { return true }

    let nextName = isCSSNameCodePoint(next)
    let nextNumber = startsCSSNumber(right)
    if isCSSNameCodePoint(previous) {
        return nextName || next == "(" || next == "-" || nextNumber
    }
    if previous == "@" || previous == "#" { return nextName || next == "-" }
    if previous == "-" { return nextName || next == "-" || nextNumber || next == ">" }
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

private func isCustomPropertyReference(_ name: String) -> Bool {
    name.count > 2 && name.hasPrefix("--")
        && name.unicodeScalars.allSatisfy {
            !Character(String($0)).isWhitespace && $0.value >= 0x20
        }
}

extension String {
    fileprivate func nextVariable(from start: Index) -> Index? {
        var quote: Character?
        var escaped = false
        for index in self[start...].indices {
            let character = self[index]
            if escaped {
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else if character == "\"" || character == "'" {
                quote = quote == character ? nil : (quote ?? character)
            } else if quote == nil, character == "v" || character == "V",
                self[index...].prefix(4).lowercased() == "var("
            {
                if index != startIndex {
                    let previous = self[self.index(before: index)]
                    if previous.isLetter || previous.isNumber || previous == "_" || previous == "-" {
                        continue
                    }
                }
                return index
            }
        }
        return nil
    }
}
