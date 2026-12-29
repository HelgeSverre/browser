import AppKit
import TerminalFonts
import TerminalUI

/// Holds the shared Metal renderer and clipboard bridge for embedded `about:terminal` tabs.
@MainActor
final class TerminalRuntime {
    private var rendererAttempted = false
    private var cachedRendering: TerminalRendering?
    private(set) var renderingError: String?
    var clipboard: ClipboardAccess { ClipboardAccess.general }

    func rendering() -> TerminalRendering? {
        if !rendererAttempted {
            rendererAttempted = true
            TerminalResources.registerFontBundle(TerminalFontPack.bundle)
            do {
                cachedRendering = try TerminalRendering()
            } catch {
                renderingError = String(describing: error)
                fputs("[about:terminal] Failed to create TerminalRendering: \(error)\n", stderr)
            }
        }
        return cachedRendering
    }
}
