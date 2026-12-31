/// What a tab shares with a page, as the macOS picker reported it. The page never learns these
/// names: it gets the pixels and a fixed track label.
struct SharedSurface: Equatable, Sendable {
    enum Kind: Sendable {
        case window, screen, application
        /// macOS did not say what the user picked.
        case unknown
    }

    var kind: Kind
    /// The window's title or the application's name, when macOS tells it.
    var name: String?
    /// The application a shared window belongs to.
    var owner: String?
    /// Whether the sound the computer plays goes along.
    var sound: Bool

    init(kind: Kind, name: String? = nil, owner: String? = nil, sound: Bool = false) {
        self.kind = kind
        self.name = name
        self.owner = owner
        self.sound = sound
    }
}
