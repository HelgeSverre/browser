/// HTML's dimension microsyntax consumes an initial unsigned decimal. A
/// percent sign immediately after that number changes its unit.
enum DimensionHint {
    case length(Double)
    case percentage(Double)

    init?(html text: String) {
        guard let match = text.prefixMatch(of: /[\x09\x0A\x0C\x0D\x20]*([0-9]+(?:\.[0-9]*)?)(%?)/),
            let value = Double(match.1), value.isFinite
        else { return nil }
        self = match.2.isEmpty ? .length(value) : .percentage(value)
    }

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
