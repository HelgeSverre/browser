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
        let snapshot = ClientHintPreferences(dark: dark, reducedMotion: !dark, reducedTransparency: dark)
        #expect(snapshot.headers[.prefersColorScheme] == (dark ? "\"dark\"" : "\"light\""))
        #expect(snapshot.headers[.prefersReducedMotion] == (dark ? "\"no-preference\"" : "\"reduce\""))
        #expect(snapshot.headers[.prefersReducedTransparency] == (dark ? "\"reduce\"" : "\"no-preference\""))
    }
}
