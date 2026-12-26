import Foundation

/// The two highlight colors that can affect selected text. Color dependencies
/// stay symbolic through inheritance, so a descendant can resolve currentColor
/// using the colors that apply to its own text.
package struct SelectionStyle: Sendable, Equatable {
    private enum Color: Sendable, Equatable {
        case currentColor
        case rgba(SIMD4<Float>)
        /// A function of the current color.
        case dependent(String)

        func resolved(currentColor: SIMD4<Float>) -> SIMD4<Float> {
            switch self {
            case .currentColor: currentColor
            case .rgba(let value): value
            case .dependent(let source): parseColor(source, currentColor: currentColor) ?? currentColor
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
        switch self.foreground {
        case nil, .currentColor: foreground = nil
        case let color?: foreground = color.resolved(currentColor: currentColor)
        }
        return (
            foreground,
            background?.resolved(currentColor: foreground ?? currentColor) ?? .zero
        )
    }

    init(
        declarations: [String: Declaration],
        originatingStyle: ComputedStyle,
        inheriting parent: SelectionStyle,
        registrations: [String: PropertyRegistration],
        isDark: Bool,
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
            var values = originatingStyle.customProperties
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
                inherited: originatingStyle.customProperties,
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
            initial: .rgba(SIMD4(0, 0, 0, 1)),
            isDark: isDark
        )
        background = Self.resolve(
            backgroundColor,
            using: &resolver,
            rollBack: rollBack,
            inherited: parent.background,
            rootInherited: .rgba(.zero),
            initial: .rgba(.zero),
            isDark: isDark
        )
    }

    private static func resolve(
        _ declaration: Declaration?,
        using resolver: inout CustomPropertyResolver?,
        rollBack: (String, CSSWideKeyword) -> Declaration?,
        inherited: Color?,
        rootInherited: Color,
        initial: Color,
        isDark: Bool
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
                    let longhand = expanded.first { $0.name == declaration.name }
                    return longhand.flatMap { color($0.value, isDark: isDark) } ?? inherited
                }
                return color(value, isDark: isDark) ?? inherited
            }
        }
    }

    private static func color(_ value: String, isDark: Bool) -> Color? {
        let value = CSSElementContext.replacingSystemColors(
            in: CSSElementContext.replacingLightDark(in: value, isDark: isDark),
            isDark: isDark
        )
        if value.lowercased() == "currentcolor" { return .currentColor }
        return parseColor(value).map(Color.rgba) ?? (isCSSColor(value) ? .dependent(value) : nil)
    }
}
