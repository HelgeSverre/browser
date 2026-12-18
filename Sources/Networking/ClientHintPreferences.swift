import Foundation

/// A snapshot of the embedding view's appearance and accessibility settings.
public struct ClientHintPreferences: Sendable, Equatable {
    public let dark: Bool
    public let reducedMotion: Bool
    public let reducedTransparency: Bool
    public let increasedContrast: Bool

    public init(dark: Bool, reducedMotion: Bool, reducedTransparency: Bool, increasedContrast: Bool = false) {
        self.dark = dark
        self.reducedMotion = reducedMotion
        self.reducedTransparency = reducedTransparency
        self.increasedContrast = increasedContrast
    }

    package var headers: [ClientHint: String] {
        [
            ClientHint.prefersColorScheme: dark ? "dark" : "light",
            .prefersReducedMotion: reducedMotion ? "reduce" : "no-preference",
            .prefersReducedTransparency: reducedTransparency ? "reduce" : "no-preference",
            .prefersContrast: increasedContrast ? "more" : "no-preference",
            // Increase Contrast does not enforce a palette on web content.
            .forcedColors: "none",
        ].compactMapValues(StructuredField.string)
    }

    package static let deviceMemory = memoryGiB(bytes: ProcessInfo.processInfo.physicalMemory)

    /// Device Memory §2. Use desktop privacy bounds of 2…32 GiB for both
    /// Navigator and HTTP. Move to the next power of two only past the midpoint.
    static func memoryGiB(bytes: UInt64) -> Double {
        var lower: UInt64 = 2
        while lower < 32 && bytes > ((lower + lower / 2) << 30) { lower *= 2 }
        return Double(lower)
    }
}
