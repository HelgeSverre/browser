import Foundation

/// The two highlight colors that can affect selected text. Color dependencies
/// stay symbolic through inheritance, so a descendant can resolve currentColor
/// using the colors that apply to its own text.
package struct SelectionStyle: Sendable, Equatable {
    private enum Color: Sendable, Equatable {
        case currentColor
        case rgba(SIMD4<Float>)

        func resolved(currentColor: SIMD4<Float>) -> SIMD4<Float> {
            switch self {
            case .currentColor: currentColor
            case .rgba(let value): value
            }
        }
    }

    private let foreground: Color?
    private let background: Color?

    package init() {
        foreground = nil
        background = nil
    }

    /// No colors means the paired UA defaults apply. Within an authored pair,
    /// a nil foreground preserves the ordinary text color and the background
    /// defaults to transparent.
    package func colors(currentColor: SIMD4<Float>) -> (foreground: SIMD4<Float>?, background: SIMD4<Float>)?
    {
        guard foreground != nil || background != nil else { return nil }
        let foreground: SIMD4<Float>?
        if case .rgba(let value) = self.foreground {
            foreground = value
        } else {
            foreground = nil
        }
        return (
            foreground,
            background?.resolved(currentColor: foreground ?? currentColor) ?? .zero
        )
    }

    init(
        declarations: [String: Declaration],
        originatingStyle: [String: String],
        inheriting parent: SelectionStyle,
        registrations: [String: PropertyRegistration],
        rollBack: @escaping (String, CSSWideKeyword) -> Declaration?
    ) {
        let color = declarations["color"]
        let backgroundColor = declarations["background-color"]
        guard color != nil || backgroundColor != nil else {
            self = parent
            return
        }

        var resolver: CustomPropertyResolver?
        if [color, backgroundColor].contains(where: { $0?.hasSubstitution == true }) {
            // Highlights inherit custom properties from their originating
            // element, including registrations that opt out of inheritance.
            var values = originatingStyle.filter { $0.key.hasPrefix("--") }
            for (name, declaration) in declarations where name.hasPrefix("--") {
                let keyword = declaration.value.lowercased()
                if keyword == "initial" || (keyword == "unset" && registrations[name]?.inherits == false) {
                    values[name] = registrations[name]?.initialValue
                } else if keyword != "inherit" && keyword != "unset" {
                    values[name] = declaration.value
                }
            }
            resolver = CustomPropertyResolver(
                values: values,
                inherited: originatingStyle,
                registrations: registrations,
                rollBack: rollBack
            )
        }

        foreground = Self.resolve(
            color,
            using: &resolver,
            rollBack: rollBack,
            inherited: parent.foreground,
            rootInherited: .currentColor,
            initial: .rgba(SIMD4(0, 0, 0, 1))
        )
        background = Self.resolve(
            backgroundColor,
            using: &resolver,
            rollBack: rollBack,
            inherited: parent.background,
            rootInherited: .rgba(.zero),
            initial: .rgba(.zero)
        )
    }

    private static func resolve(
        _ declaration: Declaration?,
        using resolver: inout CustomPropertyResolver?,
        rollBack: (String, CSSWideKeyword) -> Declaration?,
        inherited: Color?,
        rootInherited: Color,
        initial: Color
    ) -> Color? {
        guard var declaration else { return inherited }
        let inherited = inherited ?? rootInherited
        while true {
            let substituted =
                declaration.hasSubstitution
                ? resolver?.substituting(declaration.value) : declaration.value
            guard let substituted else { return inherited }
            let value = CSSComponentScanner.strippingComments(substituted)
                .trimmingCharacters(in: .cssWhitespace)
                .lowercased()
            switch CSSWideKeyword(value) {
            case .initial: return initial
            case .inherit, .unset: return inherited
            case let keyword?:
                guard let next = rollBack(declaration.name, keyword) else { return inherited }
                declaration = next
            case nil:
                if declaration.pendingShorthand == "background" {
                    let expanded = CSS.background(value) {
                        Declaration(name: $0, value: $1, important: declaration.important)
                    }
                    return expanded.first { $0.name == declaration.name }.flatMap { color($0.value) }
                        ?? inherited
                }
                return color(value) ?? inherited
            }
        }
    }

    private static func color(_ value: String) -> Color? {
        value.lowercased() == "currentcolor" ? .currentColor : parseColor(value).map(Color.rgba)
    }
}
