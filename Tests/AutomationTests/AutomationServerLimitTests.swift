import Darwin
import Foundation
import Testing

@testable import Automation

/// A client that writes and reads bytes only when told to.
private final class RawSocket: @unchecked Sendable {
    private let descriptor: Int32

    init(port: UInt16) throws {
        descriptor = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        try #require(connected == 0)
        var limit = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        var on: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    deinit { close() }

    func close() { Darwin.close(descriptor) }

    func send(_ data: Data) {
        _ = data.withUnsafeBytes { Darwin.send(descriptor, $0.baseAddress, $0.count, 0) }
    }

    /// What arrives next, or `nil` when the server closed the connection.
    func read() -> Data? {
        var bytes = [UInt8](repeating: 0, count: 65536)
        let count = recv(descriptor, &bytes, bytes.count, 0)
        return count > 0 ? Data(bytes[..<count]) : nil
    }

    func request(_ target: String, _ headers: [String], method: String = "GET") -> String {
        send(Data(("\(method) \(target) HTTP/1.1\r\n" + headers.map { "\($0)\r\n" }.joined() + "\r\n").utf8))
        return String(decoding: read() ?? Data(), as: UTF8.self)
    }

    func upgrade(_ path: String, _ headers: [String] = []) -> String {
        request(
            path,
            [
                "Host: 127.0.0.1", "Upgrade: websocket", "Connection: Upgrade", "Sec-WebSocket-Version: 13",
                "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==",
            ] + headers
        )
    }

    func sendText(_ text: String) {
        send(WebSocketCodec.encodeFrame(opcode: .text, payload: Data(text.utf8), maskingKey: (1, 2, 3, 4)))
    }

    func readMessage() throws -> WebSocketMessage? {
        var decoder = WebSocketDecoder()
        while let data = read() {
            decoder.append(data)
            if let message = try decoder.nextMessage() { return message }
        }
        return nil
    }
}

@Suite("Remote control server limits")
struct AutomationServerLimitTests {
    private func withServer(
        _ body: (AutomationServer, HeadlessBrowserHost, UInt16) async throws -> Void
    ) async throws {
        let host = HeadlessBrowserHost()
        let server = AutomationServer.makeDefault(backend: host, port: 0)
        let port = try await server.start()
        do {
            try await body(server, host, port)
        } catch {
            await server.stop()
            await host.closeBrowser()
            throw error
        }
        await server.stop()
        await host.closeBrowser()
    }

    @Test func aWebPageCannotReachAnyEndpoint() async throws {
        try await withServer { server, host, port in
            let browser = "/devtools/browser/\(await server.browserId)"
            for path in ["/session", browser] {
                for header in ["Origin: https://evil.test", "Origin: null", "Origin: http://localhost:3000"] {
                    #expect(try RawSocket(port: port).upgrade(path, [header]).hasPrefix("HTTP/1.1 403"))
                }
                #expect(try RawSocket(port: port).upgrade(path).hasPrefix("HTTP/1.1 101"))
            }
            let refused = [
                ["Host: 127.0.0.1", "Origin: https://evil.test"],
                ["Host: 127.0.0.1", "Sec-Fetch-Site: cross-site"],
                ["Host: 127.0.0.1", "Sec-Fetch-Site: same-origin"], ["Host: evil.test:\(port)"],
                ["Host: localhost.evil.test"], ["Host: 127.0.0.1.evil.test"],
            ]
            for headers in refused {
                let reply = try RawSocket(port: port).request("/json/new?about:blank", headers, method: "PUT")
                #expect(reply.hasPrefix("HTTP/1.1 403"), "\(headers)")
            }
            #expect(await host.listTargets().isEmpty)
            let accepted = [["Host: 127.0.0.1:\(port)"], ["Host: LOCALHOST"], ["Host: [::1]:\(port)"], []]
            for headers in accepted + [["Host: localhost", "Sec-Fetch-Site: none"]] {
                let reply = try RawSocket(port: port).request("/json/version", headers)
                #expect(reply.hasPrefix("HTTP/1.1 200"), "\(headers)")
            }
        }
    }

    @Test func malformedMessagesGetAnErrorAndTheServerGoesOn() async throws {
        try await withServer { server, _, port in
            for path in ["/session", "/devtools/browser/\(await server.browserId)"] {
                let socket = try RawSocket(port: port)
                _ = socket.upgrade(path)
                let malformed = [
                    "{", "[]", "{}", #"{"id":9223372036854775808,"method":"x"}"#,
                    #"{"id":1e300,"method":"Browser.getVersion"}"#, #"{"id":1,"method":"x","params":[]}"#,
                ]
                for text in malformed {
                    socket.sendText(text)
                    guard case .text(let reply) = try #require(try socket.readMessage()) else {
                        Issue.record("No reply to \(text)")
                        continue
                    }
                    #expect(try JSONValue.decode(reply)["error"] != nil, "\(text)")
                }
                // A frame that announces almost 2^63 bytes.
                socket.send(Data([0x81, 0xFF, 0x7F] + [UInt8](repeating: 0xFF, count: 7)))
                #expect(try socket.readMessage() == .close(code: 1009, reason: "Message too large"))
                #expect(socket.read() == nil)
            }
            let large = try RawSocket(port: port)
            large.send(Data("GET / HTTP/1.1\r\nX: ".utf8) + Data(repeating: 65, count: 70_000))
            #expect(String(decoding: large.read() ?? Data(), as: UTF8.self).hasPrefix("HTTP/1.1 400"))
            #expect(try RawSocket(port: port).request("/json/version", []).hasPrefix("HTTP/1.1 200"))
        }
    }

    @Test func aMessageInPartsHasTheSameLimit() throws {
        var decoder = WebSocketDecoder(maximumMessageBytes: 10)
        decoder.append(WebSocketCodec.encodeFrame(opcode: .text, payload: Data(count: 6), fin: false))
        #expect(try decoder.nextMessage() == nil)
        decoder.append(WebSocketCodec.encodeFrame(opcode: .continuation, payload: Data(count: 5)))
        #expect(throws: WebSocketCodecError.messageTooLarge) { try decoder.nextMessage() }
    }

    @Test(.timeLimit(.minutes(1)))
    func aClientThatStopsReadingDoesNotHoldUpAnother() async throws {
        try await withServer { server, host, port in
            let target = try await host.createTarget(
                url: "about:blank",
                width: nil,
                height: nil,
                userContextId: nil
            )
            let path = "/devtools/page/\(target.id)"
            let stuck = try RawSocket(port: port)
            _ = stuck.upgrade(path)
            stuck.sendText(#"{"id":1,"method":"Runtime.enable"}"#)
            _ = try stuck.readMessage()
            let reader = try RawSocket(port: port)
            _ = reader.upgrade(path)
            reader.sendText(#"{"id":1,"method":"Runtime.enable"}"#)
            _ = try reader.readMessage()

            let size = 4 << 20
            _ = try await host.evaluate(
                targetId: target.id,
                frameId: nil,
                expression: "for (let i = 0; i < 3; i++) console.log('x'.repeat(\(size)));console.log('end')",
                awaitPromise: false,
                returnByValue: true,
                objectGroup: nil
            )
            var decoder = WebSocketDecoder()
            var sawEnd = false
            while !sawEnd, let data = reader.read() {
                decoder.append(data)
                for case .text(let text) in try decoder.drainMessages() where text.contains(#""end""#) {
                    sawEnd = true
                }
            }
            #expect(sawEnd)
            // Stopping does not wait for the stuck client either.
            let start = ContinuousClock.now
            await server.stop()
            #expect(start.duration(to: .now) < .seconds(3))
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func stoppingEndsARunningCommand() async throws {
        try await withServer { server, host, port in
            let target = try await host.createTarget(
                url: "about:blank",
                width: nil,
                height: nil,
                userContextId: nil
            )
            let socket = try RawSocket(port: port)
            _ = socket.upgrade("/devtools/page/\(target.id)")
            let wait = #"{"expression":"new Promise(() => {})","awaitPromise":true}"#
            socket.sendText(#"{"id":1,"method":"Runtime.evaluate","params":\#(wait)}"#)
            try await Task.sleep(for: .milliseconds(100))
            await server.stop()
            let result = try await host.evaluate(
                targetId: target.id,
                frameId: nil,
                expression: "1 + 1",
                awaitPromise: false,
                returnByValue: true,
                objectGroup: nil
            )
            #expect(result.result.value == .int(2))
        }
    }

    private func openPage(_ host: HeadlessBrowserHost, _ port: UInt16) async throws -> RawSocket {
        let target = try await host.createTarget(
            url: "about:blank",
            width: nil,
            height: nil,
            userContextId: nil
        )
        let socket = try RawSocket(port: port)
        _ = socket.upgrade("/devtools/page/\(target.id)")
        return socket
    }

    /// Reads until each command in `ids` has its reply.
    private func replies(to ids: Set<Int>, on socket: RawSocket) throws -> [Int: JSONValue] {
        var decoder = WebSocketDecoder()
        var found: [Int: JSONValue] = [:]
        while found.count < ids.count, let data = socket.read() {
            decoder.append(data)
            for case .text(let text) in try decoder.drainMessages() {
                let message = try JSONValue.decode(text)
                if let id = message["id"]?.intValue, ids.contains(id) { found[id] = message }
            }
        }
        return found
    }

    /// Its script holds the page, so what the client set cannot be undone yet.
    @Test(.timeLimit(.minutes(1)))
    func stoppingDoesNotWaitForABusyPage() async throws {
        try await withServer { server, host, port in
            let socket = try await openPage(host, port)
            let size = #"{"width":300,"height":200,"deviceScaleFactor":1,"mobile":false}"#
            socket.sendText(#"{"id":1,"method":"Emulation.setDeviceMetricsOverride","params":\#(size)}"#)
            #expect(try replies(to: [1], on: socket).count == 1)
            let loop = "const end = Date.now() + 6000; while (Date.now() < end) {}"
            socket.sendText(#"{"id":2,"method":"Runtime.evaluate","params":{"expression":"\#(loop)"}}"#)
            try await Task.sleep(for: .milliseconds(300))
            let start = ContinuousClock.now
            await server.stop()
            #expect(start.duration(to: .now) < .seconds(3))
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func manyCommandsAtOnceAllGetAReply() async throws {
        try await withServer { _, host, port in
            let socket = try await openPage(host, port)
            let ids = 1...3000
            for id in ids { socket.sendText(#"{"id":\#(id),"method":"Target.getTargets"}"#) }
            #expect(try replies(to: Set(ids), on: socket).count == ids.count)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func anEventAfterALongReplyDoesNotDisconnectAReader() async throws {
        try await withServer { _, host, port in
            let socket = try await openPage(host, port)
            socket.sendText(#"{"id":1,"method":"Runtime.enable"}"#)
            #expect(try replies(to: [1], on: socket).count == 1)
            let code = "'x'.repeat(\(66 << 20))"
            socket.sendText(#"{"id":2,"method":"Runtime.evaluate","params":{"expression":"\#(code)"}}"#)
            for id in 3...40 {
                socket.sendText(#"{"id":\#(id),"method":"Target.getTargets"}"#)
            }
            #expect(try replies(to: Set(2...40), on: socket).count == 39)
        }
    }

    /// The reply to a navigation comes before its events.
    @Test(.timeLimit(.minutes(1)))
    func anIsolatedWorldMadeRightAfterANavigationStays() async throws {
        try await withServer { _, host, port in
            let socket = try await openPage(host, port)
            let frame = try #require(await host.listTargets().first).id
            socket.sendText(#"{"id":1,"method":"Runtime.enable"}"#)
            socket.sendText(#"{"id":2,"method":"Page.enable"}"#)
            #expect(try replies(to: [1, 2], on: socket).count == 2)
            socket.sendText(#"{"id":3,"method":"Page.navigate","params":{"url":"data:text/html,<p>new"}}"#)
            #expect(try replies(to: [3], on: socket).count == 1)
            socket.sendText(#"{"id":4,"method":"Page.createIsolatedWorld","params":{"frameId":"\#(frame)"}}"#)
            let world = try replies(to: [4], on: socket)[4]?["result"]?["executionContextId"]?.intValue
            let context = try #require(world)
            try await Task.sleep(for: .milliseconds(100))
            let parameters = #"{"expression":"document.body.textContent","contextId":\#(context)}"#
            socket.sendText(#"{"id":5,"method":"Runtime.evaluate","params":\#(parameters)}"#)
            let reply = try replies(to: [5], on: socket)[5]
            #expect(reply?["result"]?["result"]?["value"] == .string("new"))
        }
    }

    @Test func thePortFileOfAnotherInstanceStays() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "DevToolsActivePort")
        try await withServer { server, _, _ in
            try await server.publishPort(in: folder)
            try Data("other".utf8).write(to: file)
        }
        #expect(try String(contentsOf: file, encoding: .utf8) == "other")
    }

    @Test func thePortFileIsPrivateAndGoesAwayWithTheServer() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "DevToolsActivePort")
        try Data("old".utf8).write(to: file)
        try await withServer { server, _, port in
            try await server.publishPort(in: folder)
            let text = try String(contentsOf: file, encoding: .utf8)
            #expect(text == "\(port)\n/devtools/browser/\(await server.browserId)")
            let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions]
            #expect(mode as? Int == 0o600)
        }
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }
}
