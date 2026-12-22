/// What a tab item shows after its title about the page's use of the user's devices.
public enum TabIndicator: Equatable, Sendable {
    case none
    /// A request from the page waits for an answer, shown as a dot.
    case waiting
    /// The page uses a camera, a microphone or the screen, shown as the icon. The label says which.
    case capture(Icon, label: String)

    /// What assistive technology reads, and the tooltip over the mark.
    public var label: String? {
        switch self {
        case .none: nil
        case .waiting: "Waiting for an answer"
        case .capture(_, let label): label
        }
    }

    /// The end of the mark's automation identifier.
    var identifierSuffix: String? {
        switch self {
        case .none: nil
        case .waiting: "waiting"
        case .capture: "capture"
        }
    }
}
