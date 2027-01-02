import Profile

/// Something a site must be allowed to do before a page can use it.
enum SiteCapability: String, CaseIterable, Sendable {
    case camera, microphone, screen, soundOutput, location, notifications, clipboardRead
    case midi, midiSysex

    var isMIDI: Bool { self == .midi || self == .midiSysex }

    /// The capability in the profile's store, for an answer that can be remembered. Screen sharing and
    /// sound output are chosen afresh every time.
    var stored: SitePermissions.Capability? {
        switch self {
        case .camera: .camera
        case .microphone: .microphone
        case .location: .location
        case .notifications: .notifications
        case .clipboardRead: .clipboardRead
        case .midi: .midi
        case .midiSysex: .midiSysex
        case .screen, .soundOutput: nil
        }
    }

    /// The capability a Permissions API name asks about.
    init?(permissionName: String, sysex: Bool = false) {
        switch permissionName {
        case "camera": self = .camera
        case "microphone": self = .microphone
        case "geolocation": self = .location
        case "notifications": self = .notifications
        case "clipboard-read": self = .clipboardRead
        case "midi": self = sysex ? .midiSysex : .midi
        default: return nil
        }
    }

    /// The name the Permissions API and automation clients use, for a capability that is allowed or
    /// refused rather than chosen.
    var permissionName: String? {
        switch self {
        case .camera: "camera"
        case .microphone: "microphone"
        case .screen: "display-capture"
        case .location: "geolocation"
        case .notifications: "notifications"
        case .clipboardRead: "clipboard-read"
        case .midi, .midiSysex: "midi"
        case .soundOutput: nil
        }
    }

    /// An answer to a notification request has no meaning for one visit, so it is always remembered.
    var isAlwaysRemembered: Bool { self == .notifications }

    /// Capture that the tab and the address field show while it runs.
    var isCapture: Bool { self == .camera || self == .microphone || self == .screen }
}
