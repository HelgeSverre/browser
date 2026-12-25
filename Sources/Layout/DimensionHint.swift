import CSS

extension DimensionHint {
    func resolved(against basis: Double, percentagesAreAuto: Bool = false) -> Double? {
        let result: Double
        switch self {
        case .length(let value): result = value
        case .percentage(let percent):
            guard !percentagesAreAuto else { return nil }
            result = basis * percent / 100
        }
        return result.isFinite ? result.layoutUnit() : nil
    }
}
