import Foundation

/// HTML §4.10.5. Number, date and time inputs compute with one unit per type: days, weeks, months,
/// seconds or the number itself.
extension Node {
    func inputUnits(_ value: String?, type: String) -> Double? {
        guard let value else { return nil }
        return type == "number" ? HTMLNumber.parse(value) : TemporalInput(value, type: type)?.units
    }

    /// The step base and the allowed step, or nil when any value is allowed.
    func inputStep(type: String, minimum: Double?) -> (base: Double, step: Double)? {
        guard self["step"]?.asciiLowercased != "any" else { return nil }
        let fallback: Double = type == "time" || type == "datetime-local" ? 60 : 1
        let requested = HTMLNumber.parse(self["step"]) ?? fallback
        return (minimum ?? inputUnits(self["value"], type: type) ?? 0, requested > 0 ? requested : fallback)
    }

    package var controlNumber: Double {
        switch inputType {
        case "range": rangeValue.value
        case "number": HTMLNumber.parse(controlValue) ?? .nan
        case "month": TemporalInput(controlValue, type: "month")?.units ?? .nan
        default: controlTime ?? .nan
        }
    }

    /// The milliseconds since 1970 that a date or time control holds.
    package var controlTime: Double? {
        guard TemporalInput.types.contains(inputType) else { return nil }
        return TemporalInput(controlValue, type: inputType)?.milliseconds(type: inputType)
    }

    package func setControlTime(_ milliseconds: Double) {
        setControlValue(TemporalInput.text(milliseconds: milliseconds, type: inputType) ?? "")
    }

    package func setControlMonths(_ months: Double) {
        setControlValue(TemporalInput.text(units: months.rounded(.down), type: "month") ?? "")
    }

    /// Moves the value by whole steps. Returns false for a control that has no steps.
    package func stepControlValue(by count: Int) -> Bool {
        let type = inputType
        guard type == "number" || TemporalInput.types.contains(type) else { return false }
        let minimum = inputUnits(self["min"], type: type)
        let maximum = inputUnits(self["max"], type: type)
        guard let (base, step) = inputStep(type: type, minimum: minimum) else { return false }
        guard count != 0, let origin = Decimal(string: String(base)),
            let increment = Decimal(string: String(step)),
            let current = Decimal(string: String(inputUnits(controlValue, type: type) ?? 0))
        else { return true }
        func aligned(_ value: Decimal, _ mode: NSDecimalNumber.RoundingMode) -> Decimal {
            var steps = (value - origin) / increment
            var whole = Decimal()
            NSDecimalRound(&whole, &steps, 0, mode)
            return origin + whole * increment
        }
        // A value between two steps moves to the next one in that direction.
        var result = aligned(current, count > 0 ? .up : .down)
        if result == current { result += increment * Decimal(count) }
        let lowest = minimum.flatMap { Decimal(string: String($0)) }.map { aligned($0, .up) }
        let highest = maximum.flatMap { Decimal(string: String($0)) }.map { aligned($0, .down) }
        if let lowest, let highest, lowest > highest { return true }
        if let lowest, result < lowest { result = lowest }
        if let highest, result > highest { result = highest }
        guard count > 0 ? result >= current : result <= current else { return true }
        if type == "number" {
            setControlValue(result.description)
        } else if let text = TemporalInput.text(units: (result as NSDecimalNumber).doubleValue, type: type) {
            setControlValue(text)
        }
        return true
    }
}
