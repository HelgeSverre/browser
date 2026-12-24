import Automation
import CoreGraphics
import Foundation
import Testing

@Suite("Automation WebSocket codec & HTTP/WebSocket server")
struct AutomationServerTests {
    // MARK: - WebSocketCodec

    @Test func rfc6455HandshakeAcceptKeyVector() {
        let clientKey = "dGhlIHNhbXBsZSBub25jZQ=="
        #expect(WebSocketCodec.acceptKey(for: clientKey) == "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=")
    }

    @Test(arguments: [
        ("", false),
        ("hello world", false),
        ("hello masked", true),
        (String(repeating: "a", count: 125), true),
        (String(repeating: "b", count: 126), true),
        (String(repeating: "c", count: 5_000), true),
        (String(repeating: "d", count: 65_535), false),
        (String(repeating: "e", count: 70_000), true),
        (String(repeating: "f", count: 140_000), false),
    ])
    func frameRoundTripAcrossAllLengthEncodings(payload: String, masked: Bool) throws {
        let mask: (UInt8, UInt8, UInt8, UInt8)? = masked ? (0x37, 0xFA, 0x21, 0x3D) : nil
        let encoded = WebSocketCodec.encodeText(payload, maskingKey: mask)

        // Verify RFC 6455 wire length header selection.
        let byte1 = encoded[1]
        #expect(((byte1 & 0x80) != 0) == masked)
        let len7 = byte1 & 0x7F
        if payload.utf8.count <= 125 {
            #expect(len7 == UInt8(payload.utf8.count))
        } else if payload.utf8.count <= Int(UInt16.max) {
            #expect(len7 == 126)
        } else {
            #expect(len7 == 127)
        }

        var decoder = WebSocketDecoder(requireMasked: masked)
        decoder.append(encoded)
        let messages = try decoder.drainMessages()
        #expect(messages == [.text(payload)])
    }

    @Test func streamingIncrementalDecodeWithFragmentationAndInterleavedPing() throws {
        let mask: (UInt8, UInt8, UInt8, UInt8) = (0x12, 0x34, 0x56, 0x78)
        let part1 = WebSocketCodec.encodeFrame(
            opcode: .text,
            payload: Data("Hello, ".utf8),
            fin: false,
            maskingKey: mask
        )
        let ping = WebSocketCodec.encodePing(Data("beat".utf8), maskingKey: mask)
        let part2 = WebSocketCodec.encodeFrame(
            opcode: .continuation,
            payload: Data("world!".utf8),
            fin: true,
            maskingKey: mask
        )
        let stream = part1 + ping + part2

        var decoder = WebSocketDecoder(requireMasked: true)
        var collected: [WebSocketMessage] = []
        var offset = stream.startIndex
        while offset < stream.endIndex {
            let end = stream.index(
                offset,
                offsetBy: min(3, stream.distance(from: offset, to: stream.endIndex))
            )
            decoder.append(Data(stream[offset..<end]))
            collected.append(contentsOf: try decoder.drainMessages())
            offset = end
        }

        #expect(collected == [.ping(Data("beat".utf8)), .text("Hello, world!")])
    }

    @Test func controlAndBinaryFramesRoundTrip() throws {
        let mask: (UInt8, UInt8, UInt8, UInt8) = (0xAA, 0xBB, 0xCC, 0xDD)
        let binaryPayload = Data((0..<300).map { UInt8($0 & 0xFF) })
        let bytes =
            WebSocketCodec.encodeBinary(binaryPayload, maskingKey: mask)
            + WebSocketCodec.encodePing(Data([1, 2, 3]), maskingKey: mask)
            + WebSocketCodec.encodePong(Data([4, 5]), maskingKey: mask)
            + WebSocketCodec.encodeClose(code: 1001, reason: "going away", maskingKey: mask)
            + WebSocketCodec.encodeFrame(opcode: .close, payload: Data(), fin: true, maskingKey: mask)

        var decoder = WebSocketDecoder(requireMasked: true)
        decoder.append(bytes)
        let messages = try decoder.drainMessages()
        #expect(
            messages == [
                .binary(binaryPayload),
                .ping(Data([1, 2, 3])),
                .pong(Data([4, 5])),
                .close(code: 1001, reason: "going away"),
                .close(code: 1005, reason: ""),
            ]
        )
    }

    @Test func decoderRejectsMalformedFrames() {
        var strictDecoder = WebSocketDecoder(requireMasked: true)
        strictDecoder.append(WebSocketCodec.encodeText("unmasked"))
        #expect(throws: WebSocketCodecError.unmaskedClientFrame) {
            _ = try strictDecoder.nextMessage()
        }

        var rsvDecoder = WebSocketDecoder()
        rsvDecoder.append(Data([0xC1, 0x00]))
        #expect(throws: WebSocketCodecError.reservedBitsSet(0x40)) {
            _ = try rsvDecoder.nextMessage()
        }

        var fragControlDecoder = WebSocketDecoder()
        fragControlDecoder.append(WebSocketCodec.encodeFrame(opcode: .ping, payload: Data(), fin: false))
        #expect(throws: WebSocketCodecError.fragmentedControlFrame) {
            _ = try fragControlDecoder.nextMessage()
        }

        var strayContDecoder = WebSocketDecoder()
        strayContDecoder.append(WebSocketCodec.encodeFrame(opcode: .continuation, payload: Data("x".utf8)))
        #expect(throws: WebSocketCodecError.unexpectedContinuation) {
            _ = try strayContDecoder.nextMessage()
        }

        var badUTF8Decoder = WebSocketDecoder()
        badUTF8Decoder.append(WebSocketCodec.encodeFrame(opcode: .text, payload: Data([0xFF, 0xFE])))
        #expect(throws: WebSocketCodecError.invalidUTF8) {
            _ = try badUTF8Decoder.nextMessage()
        }
    }

    // MARK: - HTTPWireCodec

    @Test func httpRequestParserHandlesChunkedBodyAndHeaders() {
        let raw =
            "PUT /json/new?https://example.org/a HTTP/1.1\r\n"
            + "Host: 127.0.0.1:9222\r\n"
            + "Content-Length: 5\r\n"
            + "X-Test: one\r\n"
            + "x-test: two\r\n"
            + "\r\n"
            + "hello"
        let full = Data(raw.utf8)

        #expect(HTTPWireCodec.parseRequest(full.prefix(20)) == .incomplete)
        #expect(HTTPWireCodec.parseRequest(full.dropLast(2)) == .incomplete)

        guard case .complete(let request, let consumed) = HTTPWireCodec.parseRequest(full) else {
            Issue.record("Expected complete HTTP request")
            return
        }
        #expect(consumed == full.count)
        #expect(request.method == "PUT")
        #expect(request.path == "/json/new")
        #expect(request.query == "https://example.org/a")
        #expect(request.header("host") == "127.0.0.1:9222")
        #expect(request.header("X-Test") == "one, two")
        #expect(request.body == Data("hello".utf8))
    }

    @Test func httpRequestParserRejectsMalformedInput() {
        let bad = Data("INVALID\r\n\r\n".utf8)
        guard case .invalid = HTTPWireCodec.parseRequest(bad) else {
            Issue.record("Expected invalid HTTP request error")
            return
        }

        let badLength = Data("GET /status HTTP/1.1\r\nContent-Length: abc\r\n\r\n".utf8)
        guard case .invalid = HTTPWireCodec.parseRequest(badLength) else {
            Issue.record("Expected invalid Content-Length error")
            return
        }
    }

    // MARK: - Live AutomationServer

    @Test func rejectsNonLoopbackHost() async {
        let backend = MockAutomationBackend()
        let server = AutomationServer(backend: backend, routers: [], host: "0.0.0.0", port: 0)
        await #expect(throws: AutomationServerError.nonLoopbackHost("0.0.0.0")) {
            _ = try await server.start()
        }
    }

    @Test func httpDiscoveryEndpointsWorkEndToEnd() async throws {
        let backend = MockAutomationBackend(
            initialTargets: [
                AutomationTargetInfo(
                    id: "target-1",
                    type: "page",
                    title: "Example Home",
                    url: "https://example.org/"
                )
            ]
        )
        let server = AutomationServer(backend: backend, routers: [], port: 0)
        let port = try await server.start()
        defer { Task { await server.stop() } }

        #expect(port > 0)
        #expect(await server.actualPort == port)
        let browserId = await server.browserId
        #expect(await server.webSocketDebuggerURL == "ws://127.0.0.1:\(port)/devtools/browser/\(browserId)")
        #expect(await server.bidiWebSocketURL == "ws://127.0.0.1:\(port)/session")

        let base = "http://127.0.0.1:\(port)"
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        // /json/version (with and without trailing slash)
        let (versionData, versionResp) = try await session.data(from: URL(string: "\(base)/json/version")!)
        #expect((versionResp as? HTTPURLResponse)?.statusCode == 200)
        let (versionSlashData, versionSlashResp) = try await session.data(
            from: URL(string: "\(base)/json/version/")!
        )
        #expect((versionSlashResp as? HTTPURLResponse)?.statusCode == 200)
        #expect(try JSONValue.decode(versionSlashData) == JSONValue.decode(versionData))
        let version = try JSONValue.decode(versionData)
        #expect(version["Browser"]?.stringValue == "TestBrowser/1.0.0")
        #expect(version["Protocol-Version"]?.stringValue == "1.3")
        #expect(version["User-Agent"]?.stringValue == "TestBrowser/1.0")
        #expect(version["V8-Version"]?.stringValue == "0.0.0")
        #expect(version["WebKit-Version"]?.stringValue == "0.0.0")
        #expect(
            version["webSocketDebuggerUrl"]?.stringValue
                == "ws://127.0.0.1:\(port)/devtools/browser/\(browserId)"
        )

        // /json and /json/list
        for path in ["/json", "/json/list"] {
            let (listData, listResp) = try await session.data(from: URL(string: "\(base)\(path)")!)
            #expect((listResp as? HTTPURLResponse)?.statusCode == 200)
            let list = try JSONValue.decode(listData).arrayValue ?? []
            #expect(list.count == 1)
            #expect(list[0]["id"]?.stringValue == "target-1")
            #expect(list[0]["type"]?.stringValue == "page")
            #expect(list[0]["title"]?.stringValue == "Example Home")
            #expect(list[0]["url"]?.stringValue == "https://example.org/")
            #expect(list[0]["description"]?.stringValue == "")
            #expect(
                list[0]["webSocketDebuggerUrl"]?.stringValue
                    == "ws://127.0.0.1:\(port)/devtools/page/target-1"
            )
            #expect(
                list[0]["devtoolsFrontendUrl"]?.stringValue
                    == "/devtools/inspector.html?ws=127.0.0.1:\(port)/devtools/page/target-1"
            )
        }

        // PUT /json/new?<url>
        var putRequest = URLRequest(url: URL(string: "\(base)/json/new?https://example.org/docs")!)
        putRequest.httpMethod = "PUT"
        let (newData, newResp) = try await session.data(for: putRequest)
        #expect((newResp as? HTTPURLResponse)?.statusCode == 200)
        let created = try JSONValue.decode(newData)
        let createdID = try #require(created["id"]?.stringValue)
        #expect(created["url"]?.stringValue == "https://example.org/docs")

        // /json/new defaults to about:blank. Like Chrome, only PUT opens a tab.
        let newURL = URL(string: "\(base)/json/new")!
        let (_, refusedResp) = try await session.data(from: newURL)
        #expect((refusedResp as? HTTPURLResponse)?.statusCode == 404)
        var blankRequest = URLRequest(url: newURL)
        blankRequest.httpMethod = "PUT"
        let (blankData, blankResp) = try await session.data(for: blankRequest)
        #expect((blankResp as? HTTPURLResponse)?.statusCode == 200)
        let blankTarget = try JSONValue.decode(blankData)
        #expect(blankTarget["url"]?.stringValue == "about:blank")

        // GET /json/activate/<id>
        let (activateData, activateResp) = try await session.data(
            from: URL(string: "\(base)/json/activate/\(createdID)")!
        )
        #expect((activateResp as? HTTPURLResponse)?.statusCode == 200)
        #expect(String(decoding: activateData, as: UTF8.self) == "Target activated")
        #expect(await backend.activatedIDs == [createdID])

        // GET /json/close/<id>
        let (closeData, closeResp) = try await session.data(
            from: URL(string: "\(base)/json/close/\(createdID)")!
        )
        #expect((closeResp as? HTTPURLResponse)?.statusCode == 200)
        #expect(String(decoding: closeData, as: UTF8.self) == "Target is closing")
        #expect(await backend.closedIDs == [createdID])

        // Missing target returns 404
        let (_, missingActivateResp) = try await session.data(
            from: URL(string: "\(base)/json/activate/does-not-exist")!
        )
        #expect((missingActivateResp as? HTTPURLResponse)?.statusCode == 404)

        // GET /json/protocol
        let (protoData, protoResp) = try await session.data(from: URL(string: "\(base)/json/protocol")!)
        #expect((protoResp as? HTTPURLResponse)?.statusCode == 200)
        let proto = try JSONValue.decode(protoData)
        #expect(proto["version"]?["major"]?.stringValue == "1")
        #expect(proto["version"]?["minor"]?.stringValue == "3")
        #expect(proto["domains"]?.arrayValue == [])

        // GET /status
        let (statusData, statusResp) = try await session.data(from: URL(string: "\(base)/status")!)
        #expect((statusResp as? HTTPURLResponse)?.statusCode == 200)
        let status = try JSONValue.decode(statusData)
        #expect(status["value"]?["ready"]?.boolValue == true)
        #expect(status["value"]?["message"]?.stringValue == "")

        // Unknown route returns 404
        let (_, notFoundResp) = try await session.data(from: URL(string: "\(base)/unknown")!)
        #expect((notFoundResp as? HTTPURLResponse)?.statusCode == 404)

        await server.stop()
    }

    @Test func webSocketRoutingEchoesSmallAndLargeMessagesAndCleansUp() async throws {
        let backend = MockAutomationBackend()
        let cdpRouter = EchoProtocolRouter(prefix: "/devtools/", tag: "cdp")
        let bidiRouter = EchoProtocolRouter(prefix: "/session", tag: "bidi")
        let server = AutomationServer(backend: backend, routers: [cdpRouter, bidiRouter], port: 0)
        let port = try await server.start()

        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        // Connect to /devtools/browser/<browserId>
        let cdpURL = try #require(URL(string: await server.webSocketDebuggerURL!))
        let cdpTask = session.webSocketTask(with: cdpURL)
        cdpTask.resume()

        let smallPayload = "ping-small"
        try await cdpTask.send(.string(smallPayload))
        let smallReply = try await cdpTask.receive()
        guard case .string(let smallText) = smallReply else {
            Issue.record("Expected string reply for small message")
            return
        }
        #expect(smallText == "cdp:\(smallPayload)")

        // Verify server auto-replies pong to ping. URLSession reports a pong only while a receive is pending.
        async let largeReply = cdpTask.receive()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            cdpTask.sendPing { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }

        // Large payload (> 70 KB) exercises 64-bit extended frame length both ways.
        let largePayload = String(repeating: "L", count: 72_000)
        try await cdpTask.send(.string(largePayload))
        guard case .string(let largeText) = try await largeReply else {
            Issue.record("Expected string reply for large message")
            return
        }
        #expect(largeText == "cdp:\(largePayload)")

        cdpTask.cancel(with: .normalClosure, reason: nil)
        try await waitUntil { await cdpRouter.disconnectedCount == 1 }
        #expect(await cdpRouter.connectedCount == 1)
        #expect(await cdpRouter.receivedTexts == [smallPayload, largePayload])

        // Connect to /session (BiDi route)
        let bidiURL = try #require(URL(string: await server.bidiWebSocketURL!))
        let bidiTask = session.webSocketTask(with: bidiURL)
        bidiTask.resume()

        try await bidiTask.send(.string("session-check"))
        let bidiReply = try await bidiTask.receive()
        guard case .string(let bidiText) = bidiReply else {
            Issue.record("Expected string reply for BiDi message")
            return
        }
        #expect(bidiText == "bidi:session-check")

        let largeBidi = String(repeating: "B", count: 80_000)
        try await bidiTask.send(.string(largeBidi))
        let largeBidiReply = try await bidiTask.receive()
        guard case .string(let largeBidiText) = largeBidiReply else {
            Issue.record("Expected string reply for large BiDi message")
            return
        }
        #expect(largeBidiText == "bidi:\(largeBidi)")

        // Stopping server closes active connections and fires clientDisconnected.
        await server.stop()
        #expect(await bidiRouter.disconnectedCount == 1)
        #expect(await server.actualPort == nil)
        _ = port
    }
}

func waitUntil(
    timeout: Duration = .seconds(3),
    _ predicate: () async -> Bool
) async throws {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await predicate() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    Issue.record("Timed out waiting for condition")
}

// MARK: - Test Doubles

private actor EchoProtocolRouter: AutomationProtocolRouter {
    nonisolated let prefix: String
    nonisolated let tag: String

    private(set) var connectedCount = 0
    private(set) var disconnectedCount = 0
    private(set) var receivedTexts: [String] = []

    init(prefix: String, tag: String) {
        self.prefix = prefix
        self.tag = tag
    }

    nonisolated func accepts(webSocketPath path: String) -> Bool {
        path == prefix || path.hasPrefix(prefix)
    }

    func clientConnected(_ client: any WebSocketClient) async {
        connectedCount += 1
    }

    func client(_ client: any WebSocketClient, didReceiveText text: String) async {
        receivedTexts.append(text)
        try? await client.send(text: "\(tag):\(text)")
    }

    func clientDisconnected(_ clientID: UUID) async {
        disconnectedCount += 1
    }
}

private actor MockAutomationBackend: AutomationBackend {
    nonisolated let browserName = "TestBrowser"
    nonisolated let browserVersion = "1.0.0"
    nonisolated let userAgent = "TestBrowser/1.0"

    private var targets: [AutomationTargetInfo]
    private var nextID = 2
    private(set) var activatedIDs: [String] = []
    private(set) var closedIDs: [String] = []

    init(initialTargets: [AutomationTargetInfo] = []) {
        self.targets = initialTargets
    }

    func setAdBlockingEnabled(_ isEnabled: Bool) async throws {}

    func setDownloadBehavior(_ behavior: AutomationDownloadBehavior?, userContextId: String?) async throws {}

    func cancelDownload(_ id: String) async throws {}

    func events() async -> AsyncStream<AutomationEvent> {
        AsyncStream { $0.finish() }
    }

    func listTargets() async -> [AutomationTargetInfo] { targets }

    func createTarget(
        url: String,
        width: Int?,
        height: Int?,
        userContextId: String?
    ) async throws -> AutomationTargetInfo {
        let info = AutomationTargetInfo(
            id: "target-\(nextID)",
            type: "page",
            title: "",
            url: url,
            browserContextId: userContextId ?? "default"
        )
        nextID += 1
        targets.append(info)
        return info
    }

    func closeTarget(_ targetId: String) async throws {
        guard let idx = targets.firstIndex(where: { $0.id == targetId }) else {
            throw AutomationError.targetNotFound(targetId)
        }
        closedIDs.append(targetId)
        targets.remove(at: idx)
    }

    func activateTarget(_ targetId: String) async throws {
        guard targets.contains(where: { $0.id == targetId }) else {
            throw AutomationError.targetNotFound(targetId)
        }
        activatedIDs.append(targetId)
    }

    func navigate(
        targetId: String,
        url: String,
        frameId: String?,
        waitUntil: AutomationWaitUntil
    ) async throws -> AutomationNavigateResult {
        throw AutomationError.unsupported("navigate")
    }
    func reload(targetId: String, ignoreCache: Bool) async throws {
        throw AutomationError.unsupported("reload")
    }
    func stopLoading(targetId: String) async throws {
        throw AutomationError.unsupported("stopLoading")
    }
    func navigationHistory(targetId: String) async throws -> AutomationNavigationHistory {
        throw AutomationError.unsupported("navigationHistory")
    }
    func navigateToHistoryEntry(targetId: String, entryId: Int) async throws {
        throw AutomationError.unsupported("navigateToHistoryEntry")
    }
    func traverseHistory(targetId: String, delta: Int) async throws {
        throw AutomationError.unsupported("traverseHistory")
    }
    func frameTree(targetId: String) async throws -> AutomationFrameInfo {
        throw AutomationError.unsupported("frameTree")
    }
    func layoutMetrics(targetId: String) async throws -> AutomationLayoutMetrics {
        throw AutomationError.unsupported("layoutMetrics")
    }
    func captureScreenshot(targetId: String, options: AutomationScreenshotOptions) async throws -> Data {
        throw AutomationError.unsupported("captureScreenshot")
    }
    func evaluate(
        targetId: String,
        frameId: String?,
        expression: String,
        awaitPromise: Bool,
        returnByValue: Bool,
        objectGroup: String?
    ) async throws -> AutomationEvalResult {
        throw AutomationError.unsupported("evaluate")
    }
    func callFunctionOn(
        targetId: String,
        frameId: String?,
        functionDeclaration: String,
        objectId: String?,
        arguments: [AutomationCallArgument],
        awaitPromise: Bool,
        returnByValue: Bool,
        objectGroup: String?
    ) async throws -> AutomationEvalResult {
        throw AutomationError.unsupported("callFunctionOn")
    }
    func getProperties(targetId: String, objectId: String, ownProperties: Bool) async throws
        -> [AutomationPropertyDescriptor]
    {
        throw AutomationError.unsupported("getProperties")
    }
    func releaseObject(targetId: String, objectId: String) async throws {
        throw AutomationError.unsupported("releaseObject")
    }
    func releaseObjectGroup(targetId: String, objectGroup: String) async throws {
        throw AutomationError.unsupported("releaseObjectGroup")
    }
    func addPreloadScript(targetId: String?, source: String) async throws -> String {
        throw AutomationError.unsupported("addPreloadScript")
    }
    func removePreloadScript(identifier: String) async throws {
        throw AutomationError.unsupported("removePreloadScript")
    }
    func getDocument(targetId: String, depth: Int, pierce: Bool) async throws -> AutomationDOMNode {
        throw AutomationError.unsupported("getDocument")
    }
    func describeNode(
        targetId: String,
        nodeId: Int?,
        backendNodeId: Int?,
        objectId: String?,
        depth: Int,
        pierce: Bool
    ) async throws -> AutomationDOMNode {
        throw AutomationError.unsupported("describeNode")
    }
    func querySelector(targetId: String, nodeId: Int, selector: String) async throws -> Int? {
        throw AutomationError.unsupported("querySelector")
    }
    func querySelectorAll(targetId: String, nodeId: Int, selector: String) async throws -> [Int] {
        throw AutomationError.unsupported("querySelectorAll")
    }
    func locateNodes(
        targetId: String,
        frameId: String?,
        locator: AutomationNodeLocator,
        maxNodeCount: Int?,
        startNodeIds: [Int]?
    ) async throws -> [AutomationRemoteObject] {
        throw AutomationError.unsupported("locateNodes")
    }
    func getOuterHTML(targetId: String, nodeId: Int?, backendNodeId: Int?, objectId: String?) async throws
        -> String
    {
        throw AutomationError.unsupported("getOuterHTML")
    }
    func setOuterHTML(targetId: String, nodeId: Int, outerHTML: String) async throws {
        throw AutomationError.unsupported("setOuterHTML")
    }
    func getAttributes(targetId: String, nodeId: Int) async throws -> [String] {
        throw AutomationError.unsupported("getAttributes")
    }
    func setAttributeValue(targetId: String, nodeId: Int, name: String, value: String) async throws {
        throw AutomationError.unsupported("setAttributeValue")
    }
    func removeAttribute(targetId: String, nodeId: Int, name: String) async throws {
        throw AutomationError.unsupported("removeAttribute")
    }
    func getBoxModel(targetId: String, nodeId: Int?, backendNodeId: Int?, objectId: String?) async throws
        -> AutomationBoxModel
    {
        throw AutomationError.unsupported("getBoxModel")
    }
    func getContentQuads(targetId: String, nodeId: Int?, backendNodeId: Int?, objectId: String?) async throws
        -> [[Double]]
    {
        throw AutomationError.unsupported("getContentQuads")
    }
    func resolveNode(targetId: String, nodeId: Int?, backendNodeId: Int?, objectGroup: String?) async throws
        -> AutomationRemoteObject
    {
        throw AutomationError.unsupported("resolveNode")
    }
    func requestNode(targetId: String, objectId: String) async throws -> Int {
        throw AutomationError.unsupported("requestNode")
    }
    func focusNode(targetId: String, nodeId: Int?, backendNodeId: Int?, objectId: String?) async throws {
        throw AutomationError.unsupported("focusNode")
    }
    func scrollIntoViewIfNeeded(targetId: String, nodeId: Int?, backendNodeId: Int?, objectId: String?)
        async throws
    {
        throw AutomationError.unsupported("scrollIntoViewIfNeeded")
    }
    func setFileInputFiles(
        targetId: String,
        files: [String],
        nodeId: Int?,
        backendNodeId: Int?,
        objectId: String?
    ) async throws {
        throw AutomationError.unsupported("setFileInputFiles")
    }
    func nodeForLocation(targetId: String, x: Int, y: Int) async throws -> (
        backendNodeId: Int, frameId: String, nodeId: Int?
    )? {
        throw AutomationError.unsupported("nodeForLocation")
    }
    func getFullAXTree(targetId: String, depth: Int?, frameId: String?) async throws -> [AutomationAXNode] {
        throw AutomationError.unsupported("getFullAXTree")
    }
    func getPartialAXTree(
        targetId: String,
        nodeId: Int?,
        backendNodeId: Int?,
        objectId: String?,
        fetchRelatives: Bool
    ) async throws -> [AutomationAXNode] {
        throw AutomationError.unsupported("getPartialAXTree")
    }
    func queryAXTree(
        targetId: String,
        nodeId: Int?,
        backendNodeId: Int?,
        objectId: String?,
        accessibleName: String?,
        role: String?
    ) async throws -> [AutomationAXNode] {
        throw AutomationError.unsupported("queryAXTree")
    }
    func dispatchMouseEvent(targetId: String, event: AutomationMouseEvent) async throws {
        throw AutomationError.unsupported("dispatchMouseEvent")
    }
    func dispatchKeyEvent(targetId: String, event: AutomationKeyEvent) async throws {
        throw AutomationError.unsupported("dispatchKeyEvent")
    }
    func insertText(targetId: String, text: String) async throws {
        throw AutomationError.unsupported("insertText")
    }
    func setViewport(targetId: String, override: AutomationViewportOverride?) async throws {
        throw AutomationError.unsupported("setViewport")
    }
    func setEmulatedMedia(targetId: String, media: AutomationEmulatedMedia) async throws {
        throw AutomationError.unsupported("setEmulatedMedia")
    }
    func setUserAgent(targetId: String, userAgent: String, acceptLanguage: String?, platform: String?)
        async throws
    {
        throw AutomationError.unsupported("setUserAgent")
    }
    func setGeolocation(targetId: String, geolocation: AutomationGeolocation?) async throws {
        throw AutomationError.unsupported("setGeolocation")
    }
    func setOffline(targetId: String, offline: Bool) async throws {
        throw AutomationError.unsupported("setOffline")
    }
    func setCacheDisabled(targetId: String, disabled: Bool) async throws {
        throw AutomationError.unsupported("setCacheDisabled")
    }
    func setExtraHTTPHeaders(targetId: String, headers: [String: String]) async throws {
        throw AutomationError.unsupported("setExtraHTTPHeaders")
    }
    func setBlockedURLs(targetId: String, patterns: [String]) async throws {
        throw AutomationError.unsupported("setBlockedURLs")
    }
    func getCookies(targetId: String?, urls: [String]?) async throws -> [AutomationCookie] {
        throw AutomationError.unsupported("getCookies")
    }
    func setCookie(targetId: String?, cookie: AutomationCookie, url: String?) async throws {
        throw AutomationError.unsupported("setCookie")
    }
    func deleteCookies(targetId: String?, name: String, url: String?, domain: String?, path: String?)
        async throws
    {
        throw AutomationError.unsupported("deleteCookies")
    }
    func clearCookies(targetId: String?) async throws {
        throw AutomationError.unsupported("clearCookies")
    }
    func getResponseBody(targetId: String, requestId: String) async throws -> (
        body: Data, base64Encoded: Bool
    ) {
        throw AutomationError.unsupported("getResponseBody")
    }
    func handleDialog(targetId: String, accept: Bool, promptText: String?) async throws {
        throw AutomationError.unsupported("handleDialog")
    }
}
