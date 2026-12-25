import Foundation

/// A declared value in the form that the cascade stores.
struct CSSCascadedValue {
    let text: String
    /// Whether the computed value also needs the element, see `CSSElementContext`.
    let needsElement: Bool

    /// Nil if a calculation is malformed or ill-typed. The value has no pending substitution.
    init?(_ value: String, for property: String) {
        var text = value
        var needsElement = false
        if !property.hasPrefix("--") {
            guard let result = CSSMathReduction.reduce(value, for: property) else { return nil }
            text = result.text
            needsElement = result.isRelative
        }
        self.text = text
        self.needsElement = needsElement
    }
}

/// What an element supplies to its computed values.
struct CSSElementContext {
    /// Relative units inside of numbers.
    var lengths: CSSLength

    func computed(_ value: String, for property: String) -> String {
        CSSMathReduction.reduce(value, for: property, lengths: lengths)?.text ?? value
    }
}
