/// HTML's dimension microsyntax consumes an initial unsigned decimal. A
/// percent sign immediately after that number changes its unit.
package enum DimensionHint {
    case length(Double)
    case percentage(Double)

    package init?(html text: String) {
        guard let match = text.prefixMatch(of: /[\x09\x0A\x0C\x0D\x20]*([0-9]+(?:\.[0-9]*)?)(%?)/),
            let value = Double(match.1), value.isFinite
        else { return nil }
        self = match.2.isEmpty ? .length(value) : .percentage(value)
    }
}
