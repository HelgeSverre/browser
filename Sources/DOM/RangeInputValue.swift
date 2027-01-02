import Foundation

enum HTMLNumber {
    static func parse(_ raw: String?, strict: Bool = false) -> Double? {
        guard let raw else { return nil }
        if raw.utf8.allSatisfy({ $0 == 45 || $0 == 46 || (48...57).contains($0) }),
            !strict || raw.last != ".", let value = Double(raw), value.isFinite
        {
            return value
        }
        let token: Substring?
        if strict {
            token = raw.wholeMatch(of: /-?(?:[0-9]+(?:\.[0-9]+)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?/)?.0
        } else {
            let digits = String(
                decoding: raw.utf8.drop(while: isHTMLSpace),
                as: UTF8.self
            )
            token = digits.prefixMatch(of: /[+-]?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?/)?.0
        }
        guard let token, let value = Double(token), value.isFinite else { return nil }
        return value
    }
}

/// The sanitized numeric value of an HTML range input. The content attribute
/// also supplies the step base when the input has no usable minimum attribute.
package struct RangeInputValue {
    package let minimum: Double
    package let maximum: Double
    package let value: Double
    package let step: Double?

    package init(minimum: String?, maximum: String?, value: String?, step: String?, current: String? = nil) {
        let specifiedMinimum = HTMLNumber.parse(minimum)
        let low = specifiedMinimum ?? 0
        let high = HTMLNumber.parse(maximum) ?? 100
        self.minimum = low
        self.maximum = high

        let span = high - low
        let middle = span.isFinite ? low + span / 2 : low / 2 + high / 2
        let initial = HTMLNumber.parse(current ?? value, strict: true) ?? (high >= low ? middle : low)
        let bounds = low...(high >= low ? high : .infinity)
        let clamped = min(max(initial, bounds.lowerBound), bounds.upperBound)
        if step?.asciiLowercased == "any" {
            self.step = nil
            self.value = clamped
        } else {
            let base = specifiedMinimum ?? HTMLNumber.parse(value) ?? 0
            let requestedStep = HTMLNumber.parse(step) ?? 1
            let increment = requestedStep > 0 ? requestedStep : 1
            self.step = increment
            self.value = Self.snapped(
                clamped,
                within: bounds,
                step: increment,
                base: base
            )
        }
    }

    package var fraction: Double {
        guard maximum > minimum else { return 0 }
        let span = maximum - minimum
        if span.isFinite { return (value - minimum) / span }
        return (value / 2 - minimum / 2) / (maximum / 2 - minimum / 2)
    }

    /// The result still goes through the control's sanitization algorithm.
    package func value(at fraction: Double) -> Double {
        guard maximum > minimum, fraction > 0 else { return minimum }
        guard fraction < 1 else { return maximum }
        let span = maximum - minimum
        if span.isFinite { return minimum.addingProduct(span, fraction) }
        return minimum * (1 - fraction) + maximum * fraction
    }

    package func advanced(by steps: Int) -> Double {
        guard maximum > minimum else { return value }
        // With no step restriction a keyboard arrow travels one percent.
        guard let step else { return self.value(at: fraction + Double(steps) / 100) }
        let result = value.addingProduct(step, Double(steps))
        return min(max(result, minimum), maximum)
    }

    var serialized: String {
        if value == 0 { return "0" }
        let text = String(value)
        return text.hasSuffix(".0") ? String(text.dropLast(2)) : text
    }

    private static func snapped(
        _ value: Double,
        within bounds: ClosedRange<Double>,
        step: Double,
        base: Double
    )
        -> Double
    {
        func index(of number: Double) -> Double {
            let delta = number - base
            let quotient = delta.isFinite ? delta / step : number / step - base / step
            let nearest = quotient.rounded()
            // A decimal endpoint such as 0.3 / 0.1 can land just below an integer.
            return abs(quotient - nearest) <= min(quotient.ulp * 2, 1e-7) ? nearest : quotient
        }

        let first = index(of: bounds.lowerBound).rounded(.up)
        let last = index(of: bounds.upperBound).rounded(.down)
        let current = index(of: value)
        guard first <= last, current.isFinite else { return value }

        let lower = current.rounded(.down)
        // Prefer the larger value at a tie, including negative step indices.
        let half = 0.5 - min(current.ulp * 2, 1e-7)
        let closest = current - lower >= half ? lower + 1 : lower
        let index = min(max(closest, first), last)
        var snapped = base.addingProduct(index, step)
        // Decimal steps should not expose binary multiplication artifacts through .value.
        if snapped.isFinite, base.rounded() != base || step.rounded() != step,
            let origin = Decimal(string: String(base)), let increment = Decimal(string: String(step)),
            let count = Decimal(string: String(index)),
            let exact = Double((origin + count * increment).description), exact.isFinite
        {
            snapped = exact
        }
        return snapped.isFinite ? min(max(snapped, bounds.lowerBound), bounds.upperBound) : value
    }
}
