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
                output += value[cursor..<start]
                guard output.utf8.count + replacement.utf8.count <= 131_072 else { return nil }
                output += replacement
            } else {
                // Later references can still put other properties in this cycle.
                invalid = true
            }
            cursor = value.index(after: close)
        }
        guard !invalid else { return nil }
        if count == 0 { return value }
        output += value[cursor...]
        return output.utf8.count <= 131_072 ? output : nil
    }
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
