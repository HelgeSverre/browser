import JavaScript

/// Controls baseline ARM64 JIT compilation for JavaScript realms created by `Web`.
public enum WebJITMode: String, Sendable, Equatable {
    case auto
    case off
    case force

    /// Applies (or clears with `nil`) the process-wide launch default for new realms.
    public static func setDefault(_ mode: WebJITMode?) {
        JSJITMode.setDefault(
            mode.map {
                switch $0 {
                case .auto: .auto
                case .off: .off
                case .force: .force
                }
            }
        )
    }
}
