struct ReftestReference: Decodable {
    struct Fuzzy: Decodable {
        let channel: ClosedRange<Int>
        let pixels: ClosedRange<Int>
    }

    let url: String
    let relation: String
    let fuzzy: Fuzzy?

    func matches(maximum: Int, count: Int) -> Bool {
        guard let fuzzy else { return count == 0 }
        // wptrunner's check_pass accepts identical images if either lower bound
        // is zero. Non-identical images must satisfy both inclusive ranges.
        if count == 0 { return fuzzy.channel.lowerBound == 0 || fuzzy.pixels.lowerBound == 0 }
        return fuzzy.channel.contains(maximum) && fuzzy.pixels.contains(count)
    }
}

enum ReftestOutcome: String {
    case match = "MATCH"
    case mismatch = "MISMATCH"
    case solid = "SOLID"
    case error = "ERROR"

    struct Comparison {
        let relation: String
        let matches: Bool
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
                guard comparison.matches else { continue }
                if comparison.solid {
                    matchedSolidReference = true
                } else {
                    matchedReference = true
                }
            case "!=":
                // A negative reference must differ even when another
                // positive reference already matches.
                if comparison.matches { return .mismatch }
            default:
                return .error
            }
        }
        if matchedReference { return .match }
        if matchedSolidReference { return .solid }
        return hasMatchReference ? .mismatch : .match
    }
}
