/// The sanitized numeric value of an HTML range input. The content attribute
/// also supplies the step base when the input has no usable minimum attribute.
package struct RangeInputValue {
    package let minimum: Double
    package let maximum: Double
    package let value: Double

    package init(minimum: String?, maximum: String?, value: String?, step: String?) {
        let specifiedMinimum = Self.number(minimum)
        let low = specifiedMinimum ?? 0
        let high = Self.number(maximum) ?? 100
        self.minimum = low
        self.maximum = high

        let span = high - low
        let middle = span.isFinite ? low + span / 2 : low / 2 + high / 2
        let initial = Self.number(value, strict: true) ?? (high >= low ? middle : low)
        let bounds = low...(high >= low ? high : .infinity)
        let clamped = min(max(initial, bounds.lowerBound), bounds.upperBound)
        if step?.asciiLowercased == "any" {
            self.value = clamped
        } else {
            let base = specifiedMinimum ?? Self.number(value) ?? 0
            let requestedStep = Self.number(step) ?? 1
            self.value = Self.snapped(
                clamped,
                within: bounds,
                step: requestedStep > 0 ? requestedStep : 1,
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

    private static func number(_ raw: String?, strict: Bool = false) -> Double? {
        guard let raw else { return nil }
        let token: Substring?
        if strict {
            token = raw.wholeMatch(of: /-?(?:[0-9]+(?:\.[0-9]+)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?/)?.0
        } else {
            let digits = String(
                decoding: raw.utf8.drop(while: { [9, 10, 12, 13, 32].contains($0) }),
                as: UTF8.self
            )
            token = digits.prefixMatch(of: /[+-]?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?/)?.0
        }
        guard let token, let value = Double(token), value.isFinite else { return nil }
        return value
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
        let snapped = base.addingProduct(index, step)
        return snapped.isFinite ? min(max(snapped, bounds.lowerBound), bounds.upperBound) : value
    }
}
