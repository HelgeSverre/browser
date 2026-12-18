import Foundation

package func canonicalCSSProperty(_ property: String) -> String {
    guard !property.hasPrefix("--") else { return property }
    let lower = property.lowercased()
    if lower.hasPrefix("-webkit-animation") || lower.hasPrefix("-webkit-transition") {
        return String(lower.dropFirst("-webkit-".count))
    }
    return lower == "font-stretch" ? "font-width" : lower
}

/// An author rule. A declaration run following a child rule is a separate
/// CSSNestedDeclarations object, keeping the original cascade order intact.
package struct CSSRule: Sendable {
    package enum Kind: Sendable {
        case style, media, fontFace, page, keyframes, supports, nestedDeclarations, other

        /// Modern at-rules and nested declarations have no legacy CSSRule.type.
        package var type: Int {
            switch self {
            case .style: 1
            case .media: 4
            case .fontFace: 5
            case .page: 6
            case .keyframes: 7
            case .supports: 12
            case .nestedDeclarations, .other: 0
            }
        }
    }

    package let kind: Kind
    package var selectorText: String
    package var style: CSSStyleDeclaration?
    package var children: [CSSRule] = []
    package var mediaQueries: [String] = []

    package var mediaText: String { mediaQueries.joined(separator: ", ") }

    /// Invalid alternatives serialize independently. A syntactically valid
    /// but unknown feature keeps its condition, even when it never matches.
    package static func parseMediaQueries(_ input: String) -> [String] {
        let text = CSSComponentScanner.strippingComments(CSSInput.preprocess(input)).trimmingCSSWhitespace()
        guard !text.isEmpty else { return [] }
        return CSSComponentScanner.splitTopLevel(text, separator: ",", keepEmptyLast: true).map { query in
            guard MediaQuery.isValid(query) else { return "not all" }
            var result = ""
            var state = CSSComponentScanner.State()
            var space = false
            var previous: Unicode.Scalar?
            for index in query.indices {
                let literal = state.quote != nil || state.escaped
                let (_, token) = state.consume(query, at: index)
                defer { previous = token }
                let character = query[index]
                if !literal && isCSSWhitespace(character) {
                    space = true
                    continue
                }
                let comparison = token == "<" || token == ">" || token == "="
                let paired = token == "=" && (previous == "<" || previous == ">")
                if (space || comparison) && token != ":" && token != ")" && result.last != "(" && !paired {
                    result.append(" ")
                }
                result += literal || !character.isASCII ? String(character) : character.lowercased()
                space = token == ":" || comparison
            }
            return result.hasPrefix("all and ") ? String(result.dropFirst("all and ".count)) : result
        }
    }

    package var cssText: String {
        guard style != nil || kind == .media else { return selectorText }
        let prelude = kind == .media ? "@media " + mediaText : selectorText
        let text = style?.cssText ?? ""
        if kind == .nestedDeclarations { return text }
        if children.isEmpty {
            if kind == .media { return prelude + " {\n}" }
            return prelude + (text.isEmpty ? " { }" : " { " + text + " }")
        }
        var parts = text.isEmpty ? [] : [text]
        parts.append(contentsOf: children.lazy.map(\.cssText).filter { !$0.isEmpty })
        let body = parts.joined(separator: "\n").replacingOccurrences(of: "\n", with: "\n  ")
        return prelude + " {\n  " + body + "\n}"
    }
}

/// A declaration as it appeared in a style rule, before cascade resolution.
package struct CSSSpecifiedDeclaration: Sendable {
    package let name: String
    package let value: String
    package let important: Bool
}

/// Specified declaration values shared by style rules and inline styles.
package struct CSSStyleDeclaration: Sendable {
    private let declarations: [CSSSpecifiedDeclaration]
    private let indices: [String: Int]

    init(_ input: [CSSSpecifiedDeclaration]) {
        var declarations: [CSSSpecifiedDeclaration] = []
        var indices: [String: Int] = [:]
        for declaration in input {
            if let index = indices[declaration.name] {
                if !declarations[index].important || declaration.important {
                    declarations[index] = declaration
                }
            } else {
                indices[declaration.name] = declarations.count
                declarations.append(declaration)
            }
        }
        self.declarations = declarations
        self.indices = indices
    }

    package var propertyNames: [String] { declarations.map(\.name) }

    package func value(for property: String) -> String {
        selectedDeclaration(for: property)?.value ?? ""
    }

    package func priority(for property: String) -> String {
        selectedDeclaration(for: property)?.important == true ? "important" : ""
    }

    package var cssText: String {
        declarations.map { declaration in
            declaration.name + ": " + declaration.value + (declaration.important ? " !important" : "") + ";"
        }.joined(separator: " ")
    }

    /// Returns a declaration with the same CSS property replaced. A property
    /// with an empty value is removed by the CSSOM setter before reaching here.
    package func setting(
        property: String,
        value: String,
        important: Bool
    ) -> CSSStyleDeclaration {
        let name = canonicalCSSProperty(property)
        var updated = declarations
        let declaration = CSSSpecifiedDeclaration(name: name, value: value, important: important)
        if let index = indices[name] {
            updated[index] = declaration
        } else {
            updated.append(declaration)
        }
        return CSSStyleDeclaration(updated)
    }

    package func removing(property: String) -> CSSStyleDeclaration {
        let name = canonicalCSSProperty(property)
        return CSSStyleDeclaration(declarations.filter { $0.name != name })
    }

    private func selectedDeclaration(for property: String) -> CSSSpecifiedDeclaration? {
        indices[canonicalCSSProperty(property)].map { declarations[$0] }
    }
}
