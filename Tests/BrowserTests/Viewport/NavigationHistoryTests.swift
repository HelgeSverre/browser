import Foundation
import Testing
import Web

@testable import Browser

struct NavigationHistoryTests {
    @Test func commitsOnlyFinalAddressesAndPreservesForwardHistoryOnReload() throws {
        let start = URL(string: "https://example.net/")!
        let destination = URL(string: "https://example.org/article?lang=en#body")!
        let changed = URL(string: "https://example.net/new")!
        var history = NavigationHistory()
        #expect(history.current == nil)
        history.commit(start)
        history.commit(destination)
        let back = try #require(history.previous)
        #expect(back.url == start)
        history.commit(back.url, replacing: back)
        #expect(history.previous == nil)
        #expect(history.next?.url == destination)
        history.commit(changed, replacing: history.current)
        #expect(history.current?.url == changed)
        let forward = try #require(history.next)
        history.commit(forward.url, replacing: forward)
        #expect(history.current?.url == destination)
        #expect(history.previous?.url == changed)
        #expect(history.next == nil)
    }

    @Test func branchingAfterBackDropsOnlyTheForwardEntries() throws {
        var history = NavigationHistory()
        let origin = URL(string: "https://example.org/")!
        history.commit(origin)
        history.commit(origin.appending(path: "other"))
        let stale = try #require(history.current)
        history.commit(origin, replacing: history.previous)
        history.commit(stale.url)
        history.commit(origin, replacing: history.previous)
        history.commit(origin.appending(path: "new"))
        history.commit(stale.url, replacing: stale)
        #expect(history.next == nil)
        #expect(history.previous?.url == origin)
        #expect(history.current?.url.lastPathComponent == "new")
    }
}
