import AppKit

/// The application macOS sends links to when they are clicked in other applications.
@MainActor
struct LinkHandler {
    /// Whether links with a scheme open in this application.
    let opens: @MainActor (_ scheme: String) -> Bool
    /// Asks macOS to open links with a scheme here. If macOS prompts and the user declines,
    /// the request fails and the previous handler stays in place.
    let request: @MainActor (_ scheme: String) async throws -> Void
    /// Only a bundled application can be the one that opens links.
    let isAvailable: Bool

    static let system = LinkHandler(
        opens: { scheme in
            // Launch Services remembers an identifier, so another copy of the same bundle counts.
            guard let identifier = Bundle.main.bundleIdentifier, let address = URL(string: scheme + "://"),
                let handler = NSWorkspace.shared.urlForApplication(toOpen: address)
            else { return false }
            return Bundle(url: handler)?.bundleIdentifier == identifier
        },
        request: { scheme in
            try await NSWorkspace.shared.setDefaultApplication(
                at: Bundle.main.bundleURL,
                toOpenURLsWithScheme: scheme
            )
        },
        isAvailable: Bundle.main.bundleIdentifier != nil
    )

    func isDefault(for schemes: [String]) -> Bool { schemes.allSatisfy { opens($0) } }

    func makeDefault(for schemes: [String]) async {
        // Confirming one scheme can settle others, and another request would ask again.
        for scheme in schemes where !opens(scheme) {
            do { try await request(scheme) } catch { return }
        }
    }
}
