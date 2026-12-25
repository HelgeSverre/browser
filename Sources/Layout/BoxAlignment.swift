/// CSS Box Alignment 3 §4.4. A value of an alignment property, split into its position and the
/// keyword that tells how to place a box that is larger than its container.
struct BoxAlignment {
    let position: String
    /// Whether an overflowing box starts at the start edge.
    let isSafe: Bool
    /// Whether an overflowing box is explicitly allowed to overflow the start edge.
    let isUnsafe: Bool

    init(_ value: String) {
        let value = value.lowercased()
        isSafe = value.hasPrefix("safe ")
        isUnsafe = value.hasPrefix("unsafe ")
        position =
            isSafe || isUnsafe
            ? String(value.drop { $0 != " " }.drop { $0 == " " }) : value
    }

    /// Whether a box in a reversed axis is placed as in one that is not. `free` is the space around it.
    func ignoresReversal(free: Double) -> Bool {
        switch position {
        case "start", "end", "left", "right", "self-start", "self-end": return true
        // These fall back to a safe center.
        case "space-around", "space-evenly": return free < 0
        default: return isSafe && free < 0
        }
    }
}
