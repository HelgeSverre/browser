import Foundation
import Testing

@testable import Networking

struct ClientHintPreferencesTests {
    @Test func memoryRoundsToNearestDesktopBucketWithTiesDown() {
        let gib: UInt64 = 1 << 30
        for lower: UInt64 in [2, 4, 8, 16] {
            let middle = (lower + lower / 2) * gib
            #expect(ClientHintPreferences.memoryGiB(bytes: middle) == Double(lower))
            #expect(ClientHintPreferences.memoryGiB(bytes: middle + 1) == Double(lower * 2))
        }
        #expect(ClientHintPreferences.memoryGiB(bytes: gib) == 2)
        #expect(ClientHintPreferences.memoryGiB(bytes: 128 * gib) == 32)
    }

    @Test(arguments: [true, false])
    func preferencesUseQuotedMediaValues(dark: Bool) {
        let snapshot = ClientHintPreferences(
            dark: dark,
            reducedMotion: !dark,
            reducedTransparency: dark,
            increasedContrast: !dark
        )
        #expect(snapshot.headers[.prefersColorScheme] == (dark ? "\"dark\"" : "\"light\""))
        #expect(snapshot.headers[.prefersReducedMotion] == (dark ? "\"no-preference\"" : "\"reduce\""))
        #expect(snapshot.headers[.prefersReducedTransparency] == (dark ? "\"reduce\"" : "\"no-preference\""))
        #expect(snapshot.headers[.prefersContrast] == (dark ? "\"no-preference\"" : "\"more\""))
        #expect(snapshot.headers[.forcedColors] == "\"none\"")
    }

    @Test func contrastAndPaletteRequireAnOptInAndTheirOwnPermission() {
        let url = URL(string: "https://example.test/")!
        var context = ClientHintContext.navigation
        context.preferences = .init(dark: false, reducedMotion: false, reducedTransparency: false)
        let initial = context.sent(for: url, persisted: [])
        #expect(initial[.prefersContrast] == nil)
        #expect(initial[.forcedColors] == nil)
        let accepted: Set<ClientHint> = [.prefersContrast, .forcedColors]
        let hints = context.sent(for: url, persisted: accepted)
        #expect(hints[.prefersContrast] == "\"no-preference\"")
        #expect(hints[.forcedColors] == "\"none\"")
        context.policy = ClientHintPolicy(url: url, permissionsPolicy: ["ch-prefers-forced-colors=()"])
        let restricted = context.sent(for: url, persisted: accepted)
        #expect(restricted[.prefersContrast] == hints[.prefersContrast])
        #expect(restricted[.forcedColors] == nil)
    }
}
