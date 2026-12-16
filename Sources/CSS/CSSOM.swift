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

/// Read-only specified declaration values for CSSOM consumers.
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

    private func selectedDeclaration(for property: String) -> CSSSpecifiedDeclaration? {
        let name = property.hasPrefix("--") ? property : property.lowercased()
        var selected: CSSSpecifiedDeclaration?
        for declaration in declarations where declaration.name == name {
            if selected?.important != true || declaration.important {
                selected = declaration
            }
        }
        return selected
    }
}
