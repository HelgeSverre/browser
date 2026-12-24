import ConformanceSupport
import ContentBlocking
import Foundation
import Synchronization
import Testing

@testable import Networking

@Suite("Filter list updates") struct FilterListsTests {
    /// A server of files that answers conditional requests, and a clock that tests move.
    private final class Server: Sendable {
        struct State {
            var files: [String: String] = [:]
            var modified: [String: String] = [:]
            /// Raw replies that replace the usual one.
            var replies: [String: String] = [:]
            var log: [String] = []
            var now = Date(timeIntervalSince1970: 1_800_000_000)
        }
        let state = Mutex(State())

        subscript(_ path: String) -> String? {
            get { state.withLock { $0.files[path] } }
            set { state.withLock { $0.files[path] = newValue } }
        }
        func reply(_ text: String?, to path: String) { state.withLock { $0.replies[path] = text } }
        func advance(_ interval: TimeInterval) { state.withLock { $0.now += interval } }
        var now: Date { state.withLock { $0.now } }
        /// The status and path of every answer since the last call.
        func takeLog() -> [String] {
            state.withLock {
                defer { $0.log = [] }
                return $0.log
            }
        }

        func answer(_ request: Data) -> ServerReply {
            let lines = String(decoding: request, as: UTF8.self).split(separator: "\r\n")
            let path = String(lines[0].split(separator: " ")[1].dropFirst())
            let condition = lines.first { $0.lowercased().hasPrefix("if-none-match: ") }?.dropFirst(15)
            return state.withLock { state in
                if let reply = state.replies[path] {
                    state.log.append("special \(path)")
                    return ServerReply(reply)
                }
                guard let body = state.files[path] else {
                    state.log.append("404 \(path)")
                    return ServerReply(
                        "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                    )
                }
                let tag = "\"\(digest(Data(body.utf8)).prefix(12))\""
                if condition.map(String.init) == tag {
                    state.log.append("304 \(path)")
                    return ServerReply(
                        "HTTP/1.1 304 Not Modified\r\nETag: \(tag)\r\nConnection: close\r\n\r\n"
                    )
                }
                state.log.append("200 \(path)")
                return ServerReply(
                    "HTTP/1.1 200 OK\r\nETag: \(tag)\r\nContent-Length: \(body.utf8.count)\r\n"
                        + "Connection: close\r\n\r\n\(body)"
                )
            }
        }
    }

    private struct Fixture {
        let server: Server
        let blocker = ContentBlocker()
        let directory: URL
        let url: URL

        var subscription: FilterSubscription {
            FilterSubscription(id: "a", url: url.appending(path: "a.txt"))
        }

        func lists(isReadOnly: Bool = false) -> FilterLists {
            blocker.isEnabled = true
            return FilterLists(
                directory: directory,
                isReadOnly: isReadOnly,
                blocker: blocker,
                now: { [server] in server.now },
                spread: { 0 }
            )
        }

        func blocks(_ host: String) -> Bool {
            let request = FilterRequest(url: URL(string: "https://\(host)/")!, source: nil, types: .script)!
            return blocker.engine?.decision(for: request).isBlock ?? false
        }

        var versions: [String] {
            let folder = directory.appending(path: "lists/a").path(percentEncoded: false)
            return (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
        }
    }

    private func withServer(
        _ files: [String: String],
        _ body: @Sendable (Fixture) async throws -> Void
    ) async throws {
        let server = Server()
        for (path, text) in files { server[path] = text }
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await withGopherServer(reply: { server.answer($0) }) { url in
            let http = URL(string: "http://127.0.0.1:\(url.port!)/")!
            try await body(Fixture(server: server, directory: directory, url: http))
        }
    }

    @Test func aListIsDownloadedOnceAndThenOnlyChecked() async throws {
        try await withServer(["a.txt": "! Expires: 1 day\n||one.example^"]) { fixture in
            let lists = fixture.lists()
            await lists.use([fixture.subscription])
            #expect(fixture.blocks("one.example"))
            #expect(fixture.server.takeLog() == ["200 a.txt"])
            await lists.updateDue()
            #expect(fixture.server.takeLog() == [])

            fixture.server.advance(24 * 3600)
            await lists.updateDue()
            #expect(fixture.server.takeLog() == ["304 a.txt"])

            // A later launch reads the disk and remembers when it is due.
            let later = fixture.lists()
            fixture.blocker.install(nil)
            await later.use([fixture.subscription])
            #expect(fixture.blocks("one.example"))
            #expect(fixture.server.takeLog() == [])

            fixture.server["a.txt"] = "||two.example^"
            await later.updateNow()
            #expect(fixture.server.takeLog() == ["200 a.txt"])
            #expect(fixture.blocks("two.example") && !fixture.blocks("one.example"))
            #expect(fixture.versions.count == 1)
        }
    }

    @Test func anIncludedFileIsCheckedEvenWhenTheMainFileIsUnchanged() async throws {
        let files = ["a.txt": "||one.example^\n!#include part/b.txt", "part/b.txt": "||two.example^"]
        try await withServer(files) { fixture in
            let lists = fixture.lists()
            await lists.use([fixture.subscription])
            #expect(fixture.blocks("two.example"))
            fixture.server["part/b.txt"] = "||three.example^"
            _ = fixture.server.takeLog()
            await lists.updateNow()
            #expect(fixture.server.takeLog() == ["304 a.txt", "200 part/b.txt"])
            #expect(fixture.blocks("one.example") && fixture.blocks("three.example"))
        }
    }

    @Test(
        arguments: [
            // Ends before the promised length.
            "HTTP/1.1 200 OK\r\nContent-Length: 500\r\nConnection: close\r\n\r\n||two.example^\n",
            "HTTP/1.1 200 OK\r\nContent-Length: 13\r\nConnection: close\r\n\r\n<html></html>",
            "HTTP/1.1 200 OK\r\nContent-Length: 1\r\nConnection: close\r\n\r\n\n",
            "HTTP/1.1 200 OK\r\nContent-Length: 9\r\nConnection: close\r\n\r\n! nothing",
            "HTTP/1.1 503 Busy\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
            "HTTP/1.1 200 OK\r\nContent-Length: 38\r\nConnection: close\r\n\r\n||two.example^\n!#include missing.txt\n\n",
        ]
    )
    func aBadDownloadLeavesTheOldRulesWorking(reply: String) async throws {
        try await withServer(["a.txt": "||one.example^"]) { fixture in
            let lists = fixture.lists()
            await lists.use([fixture.subscription])
            fixture.server.reply(reply, to: "a.txt")
            await lists.updateNow()
            #expect(fixture.blocks("one.example") && !fixture.blocks("two.example"))
            #expect(await lists.status(of: "a").record?.lastError != nil)
            let later = fixture.lists()
            fixture.blocker.install(nil)
            await later.use([fixture.subscription])
            #expect(fixture.blocks("one.example"))
        }
    }

    @Test func failuresWaitLongerEachTimeAndSurviveARelaunch() async throws {
        try await withServer([:]) { fixture in
            var waits: [Double] = []
            for _ in 0..<7 {
                let lists = fixture.lists()
                await lists.use([fixture.subscription])
                #expect(fixture.server.takeLog() == ["404 a.txt"])
                let next = try #require(await lists.status(of: "a").record?.nextCheckAt)
                waits.append(next.timeIntervalSince(fixture.server.now) / 3600)
                await fixture.lists().use([fixture.subscription])
                #expect(fixture.server.takeLog() == [])
                fixture.server.advance(next.timeIntervalSince(fixture.server.now))
            }
            #expect(waits == [1, 2, 4, 8, 16, 24, 24])
            fixture.server.reply(
                "HTTP/1.1 503 Busy\r\nRetry-After: 360000\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                to: "a.txt"
            )
            let lists = fixture.lists()
            await lists.use([fixture.subscription])
            let next = await lists.status(of: "a").record?.nextCheckAt
            #expect(next == fixture.server.now + 360_000)
        }
    }

    @Test func anOlderCopyIsRefusedUntilTheUserAsksForIt() async throws {
        let newer = "! Last modified: 2026-12-02 10:00 UTC\n! Expires: 4 hours\n||one.example^"
        try await withServer(["a.txt": newer]) { fixture in
            let lists = fixture.lists()
            await lists.use([fixture.subscription])
            fixture.server["a.txt"] = "! Last modified: 2026-12-01 10:00 UTC\n||two.example^"
            fixture.server.advance(4 * 3600)
            await lists.updateDue()
            #expect(fixture.blocks("one.example"))
            await lists.updateNow()
            #expect(fixture.blocks("two.example"))
        }
    }

    @Test func aClockSetBackMakesAListDue() async throws {
        try await withServer(["a.txt": "||one.example^"]) { fixture in
            let lists = fixture.lists()
            await lists.use([fixture.subscription])
            _ = fixture.server.takeLog()
            fixture.server.advance(-3600)
            await lists.updateDue()
            #expect(fixture.server.takeLog() == ["304 a.txt"])
        }
    }

    /// A date that the record cannot hold would stop the browser at every launch.
    @Test func aServerCannotPutOffTheNextCheckForLong() async throws {
        let month: TimeInterval = 30 * 24 * 3600
        for wait in ["inf", "nan", "1e300", "99999999999999"] {
            try await withServer([:]) { fixture in
                fixture.server.reply(
                    "HTTP/1.1 503 Busy\r\nRetry-After: \(wait)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                    to: "a.txt"
                )
                await fixture.lists().use([fixture.subscription])
                let next = try #require(await fixture.lists().status(of: "a").record?.nextCheckAt)
                #expect(next <= fixture.server.now + month)
            }
        }
        try await withServer(["a.txt": "! Expires: 999999999999 days\n||one.example^"]) { fixture in
            await fixture.lists().use([fixture.subscription])
            let next = try #require(await fixture.lists().status(of: "a").record?.nextCheckAt)
            #expect(next <= fixture.server.now + month * 1.1)
        }
    }

    @Test func aFailureAfterTheClockWasSetBackStillWaits() async throws {
        try await withServer(["a.txt": "||one.example^"]) { fixture in
            let lists = fixture.lists()
            await lists.use([fixture.subscription])
            fixture.server.advance(-24 * 3600)
            fixture.server["a.txt"] = nil
            _ = fixture.server.takeLog()
            await lists.updateDue()
            await lists.updateDue()
            #expect(fixture.server.takeLog() == ["404 a.txt"])
        }
    }

    /// The record is written last, so files without one are leftovers of a crash.
    @Test func aCrashBeforeTheSwitchKeepsTheOldFiles() async throws {
        struct Crash: Error {}
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        func record(_ text: String) -> FilterListRecord {
            var record = FilterListRecord(url: URL(string: "https://lists.example/a.txt")!)
            record.files = ["": .init(sha256: digest(Data(text.utf8)))]
            return record
        }
        var store = FilterListStore(directory: directory, isReadOnly: false)
        try store.install(["": Data("old".utf8)], as: "a", record("old"))
        store.beforeSwitch = { throw Crash() }
        #expect(throws: Crash.self) { try store.install(["": Data("new".utf8)], as: "a", record("new")) }

        let relaunched = FilterListStore(directory: directory, isReadOnly: false)
        #expect(relaunched.files(of: "a") == ["": Data("old".utf8)])
        let folder = directory.appending(path: "lists/a").path(percentEncoded: false)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder).count == 1)
    }

    @Test func aDamagedFileIsDownloadedAgainInFull() async throws {
        try await withServer(["a.txt": "||one.example^"]) { fixture in
            await fixture.lists().use([fixture.subscription])
            let version = try #require(fixture.versions.first)
            let file = fixture.directory.appending(path: "lists/a/\(version)/main.txt")
            try Data("||two.example^".utf8).write(to: file)
            _ = fixture.server.takeLog()
            await fixture.lists().use([fixture.subscription])
            #expect(fixture.server.takeLog() == ["200 a.txt"])
            #expect(fixture.blocks("one.example"))
        }
    }

    @Test func aReadOnlyProfileUsesListsAndNeverFetchesThem() async throws {
        try await withServer(["a.txt": "||one.example^"]) { fixture in
            await fixture.lists().use([fixture.subscription])
            _ = fixture.server.takeLog()
            fixture.server.advance(30 * 24 * 3600)
            fixture.blocker.install(nil)
            let lists = fixture.lists(isReadOnly: true)
            await lists.use([fixture.subscription])
            await lists.updateNow()
            #expect(fixture.blocks("one.example"))
            #expect(fixture.server.takeLog() == [])
        }
    }

    @Test func droppingAListDeletesItAndTheUsersRulesStay() async throws {
        try await withServer(["a.txt": "||one.example^"]) { fixture in
            let lists = fixture.lists()
            await lists.use([fixture.subscription])
            try await lists.setUserRules("||mine.example^")
            #expect(fixture.blocks("one.example") && fixture.blocks("mine.example"))
            await lists.use([])
            #expect(!fixture.blocks("one.example") && fixture.blocks("mine.example"))
            #expect(fixture.versions.isEmpty)
            #expect(await fixture.lists().userRules == "||mine.example^")
        }
    }

    @Test(arguments: [
        ("https://lists.example/a", true), ("http://127.0.0.1/a", true), ("http://lists.example/a", false),
        ("file:///a", false),
    ]) func aListNeedsASecureAddress(address: String, isAllowed: Bool) {
        #expect(FilterLists.isAllowed(URL(string: address)!) == isAllowed)
    }
}
