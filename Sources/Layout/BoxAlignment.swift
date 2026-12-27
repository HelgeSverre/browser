import DOM

/// CSS Box Alignment 3 §4.4. A value of an alignment property, split into its position and the
/// keyword that tells how to place a box that is larger than its container.
struct BoxAlignment: Sendable, Equatable {
    enum Position: Sendable, Equatable {
        case normal
        case auto
        case stretch
        case center
        case start
        case end
        case selfStart
        case selfEnd
        case flexStart
        case flexEnd
        case left
        case right
        case top
        case bottom
        case baseline
        case firstBaseline
        case lastBaseline
        case spaceBetween
        case spaceAround
        case spaceEvenly
        case anchorCenter
        case other

        init(_ raw: String) {
            switch raw {
            case "normal": self = .normal
            case "auto": self = .auto
            case "stretch": self = .stretch
            case "center": self = .center
            case "start": self = .start
            case "end": self = .end
            case "self-start": self = .selfStart
            case "self-end": self = .selfEnd
            case "flex-start": self = .flexStart
            case "flex-end": self = .flexEnd
            case "left": self = .left
            case "right": self = .right
            case "top": self = .top
            case "bottom": self = .bottom
            case "baseline": self = .baseline
            case "first baseline": self = .firstBaseline
            case "last baseline": self = .lastBaseline
            case "space-between": self = .spaceBetween
            case "space-around": self = .spaceAround
            case "space-evenly": self = .spaceEvenly
            case "anchor-center": self = .anchorCenter
            default: self = .other
            }
        }
    }

    let position: String
    let kind: Position
    /// Whether an overflowing box starts at the start edge.
    let isSafe: Bool
    /// Whether an overflowing box is explicitly allowed to overflow the start edge.
    let isUnsafe: Bool

    init(_ value: String) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized =
            trimmed.utf8.contains(where: { $0 >= 0x80 }) ? trimmed.lowercased() : trimmed.asciiLowercased
        isSafe = normalized.hasPrefix("safe ")
        isUnsafe = normalized.hasPrefix("unsafe ")
        position =
            isSafe || isUnsafe
            ? String(normalized.drop { $0 != " " }.drop { $0 == " " }) : normalized
        kind = Position(position)
    }

    /// Whether a box in a reversed axis is placed as in one that is not. `free` is the space around it.
    func ignoresReversal(free: Double) -> Bool {
        switch kind {
        case .start, .end, .left, .right, .selfStart, .selfEnd: return true
        // These fall back to a safe center.
        case .spaceAround, .spaceEvenly: return free < 0
        default: return isSafe && free < 0
        }
    }
}
