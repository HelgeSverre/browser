import Foundation

/// A parsed author rule exposed through the browser's read-only CSSOM subset.
package struct CSSStyleRule: Sendable {
    package let selectorText: String
    package let style: CSSStyleDeclaration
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

    init(_ declarations: [CSSSpecifiedDeclaration]) {
        self.declarations = declarations
    }

    package var propertyNames: [String] {
        var names: [String] = []
        for declaration in declarations where !names.contains(declaration.name) {
            names.append(declaration.name)
        }
        return names
    }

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
        let name = normalizedProperty(property)
        var updated = declarations.filter { $0.name != name }
        updated.append(CSSSpecifiedDeclaration(name: name, value: value, important: important))
        return CSSStyleDeclaration(updated)
    }

    package func removing(property: String) -> CSSStyleDeclaration {
        let name = normalizedProperty(property)
        return CSSStyleDeclaration(declarations.filter { $0.name != name })
    }

    private func selectedDeclaration(for property: String) -> CSSSpecifiedDeclaration? {
        let name = normalizedProperty(property)
        var selected: CSSSpecifiedDeclaration?
        for declaration in declarations where declaration.name == name {
            if selected?.important != true || declaration.important {
                selected = declaration
            }
        }
        return selected
    }

    private func normalizedProperty(_ property: String) -> String {
        property.hasPrefix("--") ? property : property.lowercased()
    }
}
