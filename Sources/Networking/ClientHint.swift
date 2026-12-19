/// Client Hints Infrastructure §7. An opt-in names a field, while a permission
/// controls a feature shared by the modern and legacy spellings of that field.
package enum ClientHint: String, CaseIterable, Sendable {
    case ua = "sec-ch-ua"
    case uaMobile = "sec-ch-ua-mobile"
    case uaPlatform = "sec-ch-ua-platform"
    case uaFullVersion = "sec-ch-ua-full-version"
    case uaFullVersionList = "sec-ch-ua-full-version-list"
    case uaPlatformVersion = "sec-ch-ua-platform-version"
    case uaArch = "sec-ch-ua-arch"
    case uaBitness = "sec-ch-ua-bitness"
    case uaModel = "sec-ch-ua-model"
    case uaWoW64 = "sec-ch-ua-wow64"
    case uaFormFactors = "sec-ch-ua-form-factors"
    case dpr = "sec-ch-dpr"
    case legacyDPR = "dpr"
    case width = "sec-ch-width"
    case legacyWidth = "width"
    case viewportWidth = "sec-ch-viewport-width"
    case legacyViewportWidth = "viewport-width"
    case viewportHeight = "sec-ch-viewport-height"
    case deviceMemory = "sec-ch-device-memory"
    case legacyDeviceMemory = "device-memory"
    case prefersColorScheme = "sec-ch-prefers-color-scheme"
    case prefersReducedMotion = "sec-ch-prefers-reduced-motion"
    case prefersReducedTransparency = "sec-ch-prefers-reduced-transparency"
    case prefersContrast = "sec-ch-prefers-contrast"
    case forcedColors = "sec-ch-forced-colors"
    case saveData = "save-data"
    case rtt = "sec-ch-rtt"
    case legacyRTT = "rtt"
    case downlink = "sec-ch-downlink"
    case legacyDownlink = "downlink"
    case ect = "sec-ch-ect"
    case legacyECT = "ect"

    package var isDefault: Bool {
        switch self {
        case .ua, .uaMobile, .uaPlatform, .saveData: true
        default: false
        }
    }

    package var featureName: String {
        // User Preference Media Features §3.2 uses a different policy prefix.
        if self == .forcedColors { return "ch-prefers-forced-colors" }
        return rawValue.hasPrefix("sec-") ? String(rawValue.dropFirst(4)) : "ch-" + rawValue
    }
}
