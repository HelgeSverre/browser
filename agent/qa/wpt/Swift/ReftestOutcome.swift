enum ReftestOutcome: String {
    case match = "MATCH"
    case mismatch = "MISMATCH"
    case solid = "SOLID"
    case error = "ERROR"

    struct Comparison {
        let relation: String
        let identical: Bool
        let solid: Bool
    }

    static func evaluate(_ comparisons: [Comparison]) -> Self {
        guard !comparisons.isEmpty else { return .error }
        var hasMatchReference = false
        var matchedReference = false
        var matchedSolidReference = false
        for comparison in comparisons {
            switch comparison.relation {
            case "==":
                hasMatchReference = true
                guard comparison.identical else { continue }
                if comparison.solid {
                    matchedSolidReference = true
                } else {
                    matchedReference = true
                }
            case "!=":
                // A negative reference must differ even when another
                // positive reference already matches.
                if comparison.identical { return .mismatch }
            default:
                return .error
            }
        }
        if matchedReference { return .match }
        if matchedSolidReference { return .solid }
        return hasMatchReference ? .mismatch : .match
    }
}
