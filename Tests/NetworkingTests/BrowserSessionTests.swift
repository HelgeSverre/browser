import ConformanceSupport
import Foundation
import Synchronization
import XCTest

@testable import Networking

final class BrowserSessionTests: XCTestCase {

    func testWebSocketHandshakeStoresCookiesOnlyAfterPolicyAndNegotiationSucceed() async throws {
        let owner = URL(string: "http://127.0.0.1/")!
        let session = BrowserSession()
        let headers = [("Set-Cookie", "accepted=yes; Path=/")]
        try await withWebSocketEchoServer(selectedProtocol: "two", headers: headers) { target in
            let deny = ResourceRequestPolicy(
                checkRequest: { _ in true },
                checkResponse: { response in
                    XCTAssertEqual(response.status, 101)
                    XCTAssertTrue(response.headerValues(for: "Set-Cookie").isEmpty)
                    return false
                }
            )
            do {
                _ = try await session.openWebSocket(
                    target,
                    from: owner,
                    protocols: ["two"],
                    requestPolicy: deny
                )
                XCTFail("Expected response policy rejection")
            } catch BrowserSessionError.policyRejected {}
            let before = await session.documentCookie(for: owner)
            XCTAssertEqual(before, "")
            let socket = try await session.openWebSocket(target, from: owner, protocols: ["one", "two"])
            XCTAssertEqual(socket.selectedProtocol, "two")
            let after = await session.documentCookie(for: owner)
            XCTAssertEqual(after, "accepted=yes")
            socket.close(code: 1000)
        }
    }

    func testWebSocketRequiresAnOfferedProtocolWhenNegotiating() async throws {
        for selection in [nil, "other"] {
            try await withWebSocketEchoServer(selectedProtocol: selection) { target in
                do {
                    _ = try await BrowserSession().openWebSocket(
                        target,
                        from: URL(string: "http://127.0.0.1/")!,
                        protocols: ["one"]
                    )
                    XCTFail("Expected a rejected handshake")
                } catch is URLError {}
            }
        }
    }

    func testWebSocketHandshakeAppliesOriginAndSessionCookiesWithoutFollowingRedirects() async throws {
        let requests = Mutex<[[String: String]]>([])
        try await withLoopbackServer { line, fields, _ in
            requests.withLock { $0.append(fields) }
            if fields["origin"] == "null" {
                return ("401 Unauthorized\r\nWWW-Authenticate: Basic realm=\"private\"", "")
            }
            if line.hasPrefix("GET /socket ") {
                return ("302 Found\r\nLocation: /next", "")
            }
            return ("403 Forbidden", "")
        } run: { base in
            let session = BrowserSession()
            await session.setDocumentCookie("name=value; SameSite=Strict", for: base)
            let target = URL(string: "ws://127.0.0.1:\(base.port!)/socket")!
            let other = URL(string: "http://other.test/path")!
            for (owner, ancestors, opaque) in [
                (base, [], false), (other, [], false), (base, [other, base], false), (other, [], true),
            ] {
                do {
                    _ = try await session.openWebSocket(
                        target,
                        from: owner,
                        ancestors: ancestors,
                        opaqueOrigin: opaque,
                        protocols: ["a", "b"]
                    )
                    XCTFail("Handshake unexpectedly succeeded")
                } catch is URLError {}
            }
            let fields = requests.withLock { $0 }
            let origin = "http://127.0.0.1:\(base.port!)"
            XCTAssertEqual(fields.map { $0["origin"] }, [origin, "http://other.test", origin, "null"])
            XCTAssertEqual(fields.map { $0["cookie"] }, ["name=value", nil, nil, nil])
            XCTAssertTrue(fields.allSatisfy { $0["authorization"] == nil })
            XCTAssertEqual(fields.first?["sec-websocket-protocol"], "a, b")
        }
    }

    func testWebSocketRejectsUnauthorizedRequestsBeforeConnecting() async throws {
        let session = BrowserSession()
        let secure = URL(string: "https://example.test/")!
        try await withWebSocketEchoServer { url in
            do {
                _ = try await session.openWebSocket(url, from: URL(fileURLWithPath: "/local.html"))
                XCTFail("A file document must not initiate a network handshake")
            } catch let error as BrowserSessionError {
                XCTAssertEqual(error, .policyRejected)
            }
        }
        let target = URL(string: "wss://example.test/socket")!
        let deny = ResourceRequestPolicy { url in
            XCTAssertEqual(url.absoluteString, "https://example.test/socket")
            return false
        }
        for (url, error) in [
            (target, BrowserSessionError.policyRejected),
            (URL(string: "wss://user:password@example.test/")!, .policyRejected),
            (URL(string: "wss://example.test:25/")!, .policyRejected),
            (URL(string: "ws://example.test/")!, .mixedContent),
        ] {
            do {
                _ = try await session.openWebSocket(url, from: secure, requestPolicy: deny)
                XCTFail("Expected handshake rejection")
            } catch let actual as BrowserSessionError {
                XCTAssertEqual(actual, error)
            }
        }
    }

    func testCrossOriginAncestorSeparatesStorageEvenWhenTheTopOriginMatches() throws {
        let store = BrowserSession().localStorage
        let top = URL(string: "https://a.example.test/")!
        let other = URL(string: "https://b.example.test/")!
        let first = try XCTUnwrap(store.area(for: top, ancestors: []))
        XCTAssertTrue(first.set("key", to: "private"))
        XCTAssertEqual(store.area(for: top, ancestors: [top, top])?.get("key"), "private")
        let nested = try XCTUnwrap(store.area(for: top, ancestors: [other, top]))
        XCTAssertNil(nested.get("key"))
    }

    func testStorageInOtherOriginsDoesNotDisplaceEntries() throws {
        let store = BrowserSession().localStorage
        func area(_ index: Int) throws -> LocalStorage.Area {
            let url = try XCTUnwrap(URL(string: "https://h\(index).example.test/"))
            return try XCTUnwrap(store.area(for: url, ancestors: []))
        }

        let first = try area(0)
        for index in 0..<4097 {
            XCTAssertTrue(first.set(String(index), to: ""))
        }
        XCTAssertTrue(first.set("0", to: "updated"))
        first.remove("1")
        XCTAssertTrue(first.set("extra", to: ""))
        for index in 1..<65 {
            XCTAssertTrue(try area(index).set("", to: ""))
        }
        let next = try area(65)
        XCTAssertTrue(next.set("", to: "last"))
        XCTAssertEqual(first.get("0"), "updated")
        first.clear()
        XCTAssertEqual(next.get(""), "last")
        next.remove("")
        XCTAssertTrue(first.set("0", to: "again"))
    }

    func testBodyFailureAfterHeadersDoesNotBecomeEOF() async throws {
        let url = URL(string: "https://example.test/")!
        let session = BrowserSession(configuration: configuration())
        for oversized in [false, true] {
            let log = NetworkLog()
            log.isRecording = true
            let (events, sender) = AsyncStream<Delivery>.makeStream()
            StubURLProtocol.stream = { transport in
                transport.send(200)
                transport.chunk(Data([1, 2]))
                sender.yield(Delivery(transport: transport))
            }
            let stream = try await session.fetchScriptStream(
                url,
                from: url,
                inspector: NetworkLog.Source(log.navigate(), kind: .fetch),
                maxBytes: 3
            )
            var iterator = events.makeAsyncIterator()
            let transport = await iterator.next()?.transport
            let bytes = try await stream.next()
            XCTAssertEqual(bytes, Data([1, 2]))
            if oversized {
                transport?.chunk(Data([3, 4]))
            } else if let transport {
                transport.client?.urlProtocol(transport, didFailWithError: URLError(.networkConnectionLost))
            }
            do {
                _ = try await stream.next()
                XCTFail("Expected an interrupted response")
            } catch {
                if oversized {
                    XCTAssertEqual(error as? BrowserSessionError, .responseTooLarge)
                } else {
                    XCTAssertEqual((error as? URLError)?.code, .networkConnectionLost)
                }
            }
            let record = try XCTUnwrap(log.snapshot.first)
            XCTAssertEqual(record.status, 200)
            XCTAssertEqual(record.decodedSize, 2)
            XCTAssertNil(log.body(for: record.id))
        }
    }

    func testCancellingAReadOrDroppingAnUnreadBodyStopsTheTransport() async throws {
        let session = BrowserSession(configuration: configuration())
        let url = URL(string: "https://example.test/")!
        enum Phase { case unread, waiting, receiving }
        for phase in [Phase.unread, .waiting, .receiving] {
            let (events, sender) = AsyncStream<Delivery>.makeStream()
            StubURLProtocol.stream = { transport in
                transport.send(200)
                if phase == .receiving { sender.yield(Delivery(transport: transport)) }
            }
            let stopped = XCTestExpectation(description: "transport canceled")
            StubURLProtocol.stopped = { stopped.fulfill() }
            if phase != .unread {
                let stream = try await session.fetchScriptStream(url, from: url)
                let reading = XCTestExpectation(description: "waiting for first bytes")
                let task = Task {
                    reading.fulfill()
                    return try await stream.next()
                }
                await fulfillment(of: [reading], timeout: 2)
                let chunk = Data([1, 2])
                if phase == .receiving {
                    var iterator = events.makeAsyncIterator()
                    let delivery = await iterator.next()
                    try XCTUnwrap(delivery).transport.chunk(chunk)
                }
                task.cancel()
                switch await task.result {
                case .failure(let error): XCTAssertTrue(error is CancellationError)
                case .success(let bytes):
                    // If delivery won the race, cancel the rest of the body.
                    XCTAssertEqual(phase, .receiving)
                    XCTAssertEqual(bytes, chunk)
                    stream.cancel()
                }
            } else {
                _ = try await session.fetchScriptStream(url, from: url)
            }
            await fulfillment(of: [stopped], timeout: 2)
        }
    }

    func testSlowReaderDrainsBoundedChunksWithoutLosingData() async throws {
        let session = BrowserSession(configuration: configuration())
        let url = URL(string: "https://example.test/")!
        let body = Data(repeating: 3, count: 300_000) + Data([4])
        StubURLProtocol.stream = { transport in
            transport.send(200)
            transport.chunk(body)
            transport.end()
        }
        let log = NetworkLog()
        log.isRecording = true
        let stream = try await session.fetchScriptStream(
            url,
            from: url,
            inspector: NetworkLog.Source(log.navigate(), kind: .fetch)
        )
        var received = Data()
        while let part = try await stream.next() {
            XCTAssertLessThanOrEqual(part.count, 65_536)
            XCTAssertFalse(part.isEmpty)
            received.append(part)
        }
        XCTAssertEqual(received, body)
        let row = try XCTUnwrap(log.snapshot.first)
        let preview = try XCTUnwrap(log.body(for: row.id))
        XCTAssertEqual(row.decodedSize, body.count)
        XCTAssertFalse(preview.truncated)
        XCTAssertEqual(preview.data, body)
    }

    func testStreamExposesOnlyTheAllowedFinalResponseBeforeEOF() async throws {
        let client = URL(string: "https://example.test/")!
        let target = URL(string: "https://other.test/bytes")!
        let session = BrowserSession(configuration: configuration())
        let log = NetworkLog()
        log.isRecording = true
        let (events, sender) = AsyncStream<Delivery>.makeStream()
        StubURLProtocol.stream = { transport in
            if transport.request.url == client {
                transport.send(302, ["Location": target.absoluteString])
            } else {
                transport.send(200, ["Access-Control-Allow-Origin": "*", "X-Hidden": "ignored"])
                transport.chunk(Data("first".utf8))
                sender.yield(Delivery(transport: transport))
            }
        }
        var iterator = events.makeAsyncIterator()
        let stream = try await session.fetchScriptStream(
            client,
            from: client,
            inspector: NetworkLog.Source(log.navigate(), kind: .fetch)
        )
        let transport = await iterator.next()?.transport
        XCTAssertEqual(stream.head.url, target)
        XCTAssertTrue(stream.head.redirected && stream.head.isCORS)
        XCTAssertTrue(stream.head.data.isEmpty)
        XCTAssertEqual(stream.head.headerValues(for: "x-hidden"), [])
        let first = try await stream.next()
        XCTAssertEqual(first, Data("first".utf8))
        XCTAssertEqual(log.snapshot.map(\.state), [.finished, .pending])
        transport?.chunk(Data("second".utf8))
        transport?.end()
        let second = try await stream.next()
        XCTAssertEqual(second, Data("second".utf8))
        let end = try await stream.next()
        XCTAssertNil(end)
        let last = try XCTUnwrap(log.snapshot.last)
        XCTAssertEqual(last.state, .finished)
        XCTAssertEqual(last.decodedSize, 11)
        XCTAssertEqual(log.body(for: last.id)?.data, Data("firstsecond".utf8))
    }

    func testStreamingRejectsPolicyAndCORSErrorsBeforeHandingOutTheHead() async throws {
        let session = BrowserSession(configuration: configuration())
        let client = URL(string: "https://example.test/")!
        let target = URL(string: "https://other.test/")!
        StubURLProtocol.stream = { transport in transport.send(200) }
        for blocked in [false, true] {
            do {
                _ = try await session.fetchScriptStream(
                    target,
                    from: client,
                    requestPolicy: ResourceRequestPolicy(
                        checkRequest: { _ in true },
                        checkResponse: { _ in !blocked }
                    )
                )
                XCTFail("Received an unapproved head")
            } catch let error as BrowserSessionError {
                XCTAssertEqual(error, blocked ? .policyRejected : .corsRejected)
            }
        }
    }

    func testMediaRangeUsesSessionPolicyCookiesAndStreamsTheResponse() async throws {
        let document = URL(string: "https://app.example.test/page")!
        let start = URL(string: "https://media.example.test/start")!
        let final = URL(string: "https://cdn.example.test/clip.mp4")!
        let session = BrowserSession(configuration: configuration())
        let requests = Mutex<[URLRequest]>([])
        let checked = Mutex<[URL]>([])
        StubURLProtocol.handler = { request in
            requests.withLock { $0.append(request) }
            if request.url == start { return response(start, 302, ["Location": final.absoluteString]) }
            return response(
                final,
                206,
                ["Content-Type": "video/mp4", "Content-Range": "bytes 2048-2051/4096"],
                Data("clip".utf8)
            )
        }
        await session.setDocumentCookie("session=value; SameSite=None; Secure", for: final)
        let policy = ResourceRequestPolicy(
            checkRequest: { url in
                checked.withLock { $0.append(url) }
                return true
            },
            checkResponse: { $0.status == 302 || $0.status == 206 }
        )

        let stream = try await session.fetchMediaRange(
            start,
            from: document,
            requestPolicy: policy,
            range: 2048..<4096
        )
        var bytes = Data()
        while let chunk = try await stream.next() { bytes.append(chunk) }

        XCTAssertEqual(stream.head.status, 206)
        XCTAssertEqual(bytes, Data("clip".utf8))
        XCTAssertEqual(checked.withLock(\.self), [start, final])
        let sent = requests.withLock(\.self)
        XCTAssertEqual(
            sent.map { $0.value(forHTTPHeaderField: "Range") },
            ["bytes=2048-4095", "bytes=2048-4095"]
        )
        XCTAssertEqual(sent.last?.value(forHTTPHeaderField: "Cookie"), "session=value")
    }

    override func tearDown() {
        StubURLProtocol.handler = nil
        StubURLProtocol.stream = nil
        StubURLProtocol.stopped = nil
        super.tearDown()
    }

    func testCriticalClientHintsRestartTheOriginalNavigationOnlyOnce() async throws {
        let start = URL(string: "https://first.example.test/start")!
        let final = URL(string: "https://second.example.test/end")!
        let session = BrowserSession(configuration: configuration())
        let requests = Mutex<[URLRequest]>([])
        StubURLProtocol.handler = { request in
            let count = requests.withLock {
                $0.append(request)
                return $0.count
            }
            if request.url == start { return response(start, 302, ["Location": final.absoluteString]) }
            let hint = count <= 2 ? "Sec-CH-UA-Arch" : "Sec-CH-UA-Bitness"
            return response(final, 200, ["Accept-CH": hint, "Critical-CH": hint])
        }
        let document = try await session.navigate(to: start)
        XCTAssertEqual(document.acceptedClientHints, [.uaBitness])
        XCTAssertEqual(document.url, final)
        XCTAssertTrue(document.redirected)
        let sent = requests.withLock { $0 }
        XCTAssertEqual(sent.compactMap(\.url), [start, final, start, final])
        XCTAssertTrue(sent.dropLast().allSatisfy { $0.value(forHTTPHeaderField: "Sec-CH-UA-Arch") == nil })
        XCTAssertNotNil(sent.last?.value(forHTTPHeaderField: "Sec-CH-UA-Arch"))
        XCTAssertTrue(sent.allSatisfy { $0.value(forHTTPHeaderField: "Sec-CH-UA") != nil })
    }

    func testClientHintsApplyPerRedirectAndStayOutOfPreflight() async throws {
        let client = URL(string: "https://a.example.test/")!
        let remote = URL(string: "https://b.example.test/resource")!
        let session = BrowserSession(configuration: configuration())
        let context = ClientHintContext(policy: ClientHintPolicy(url: client), requested: [.uaArch])
        let methods = Mutex<[String]>([])
        StubURLProtocol.handler = { request in
            let url = request.url!
            methods.withLock { $0.append(request.httpMethod!) }
            if url == client {
                XCTAssertNotNil(request.value(forHTTPHeaderField: "Sec-CH-UA-Arch"))
                return response(url, 302, ["Location": remote.absoluteString])
            }
            XCTAssertNil(request.value(forHTTPHeaderField: "Sec-CH-UA-Arch"))
            XCTAssertNil(request.value(forHTTPHeaderField: "DPR"))
            var fields = ["Access-Control-Allow-Origin": "*", "Accept-CH": "Sec-CH-UA-Arch"]
            if request.httpMethod == "OPTIONS" {
                XCTAssertNil(request.value(forHTTPHeaderField: "Sec-CH-UA"))
                XCTAssertEqual(request.value(forHTTPHeaderField: "Access-Control-Request-Headers"), "x-test")
                fields["Access-Control-Allow-Headers"] = "X-Test"
            } else {
                XCTAssertNotNil(request.value(forHTTPHeaderField: "Sec-CH-UA"))
            }
            return response(url, 200, fields)
        }
        var headers = AuthorRequestHeaders()
        for name in [
            "DPR", "Save-Data", "Device-Memory", "Width", "Viewport-Width", "Sec-CH-UA-Arch", "X-Test",
        ] {
            headers.combine(try XCTUnwrap(FetchHeader(name: name, value: "spoof")))
        }
        let stream = try await session.fetchScriptStream(
            client,
            from: client,
            headers: headers,
            clientHints: context
        )
        XCTAssertTrue(stream.head.isCORS)
        XCTAssertEqual(methods.withLock { $0 }, ["GET", "OPTIONS", "GET"])
    }

    func testOnlyCredentialedSameOriginSubresourcesCanClearClientHints() async throws {
        let first = URL(string: "https://app.example.test/")!
        let other = URL(string: "https://remote.example.test/")!
        let session = BrowserSession(configuration: configuration())
        StubURLProtocol.handler = { request in
            let url = request.url!
            if url.path == "/grant" { return response(url, 200, ["Accept-CH": "Sec-CH-UA-Arch"]) }
            if url.path == "/clear" {
                var fields = ["Clear-Site-Data": "\"clientHints\""]
                fields["Access-Control-Allow-Origin"] = request.value(forHTTPHeaderField: "Origin")
                fields["Access-Control-Allow-Credentials"] = "true"
                return response(url, 200, fields)
            }
            return response(url, 200, [:])
        }
        _ = try await session.navigate(to: first.appending(path: "grant"))
        let clear = first.appending(path: "clear")
        _ = try await session.fetchForScript(clear, from: first, credentials: .omit)
        _ = try await session.fetchForScript(clear, from: other, credentials: .include)
        _ = try await session.fetchScriptStream(clear, from: first, topLevel: other)
        let parent = ClientHintPolicy(url: other)
        let frame = ClientHintPolicy(
            url: first,
            container: parent.container(allow: nil, src: first)
        )
        _ = try await session.fetch(clear, topLevel: first, clientHints: ClientHintContext(policy: frame))
        let retained = try await session.navigate(to: first)
        XCTAssertEqual(retained.acceptedClientHints, [.uaArch])
        _ = try await session.fetchForScript(clear, from: first)
        let cleared = try await session.navigate(to: first)
        XCTAssertTrue(cleared.acceptedClientHints.isEmpty)
    }

    func testOnlyTopLevelSecureNavigationsNegotiateClientHints() async throws {
        let url = URL(string: "https://app.example.test/page")!
        let session = BrowserSession(configuration: configuration())
        let requests = Mutex<[URLRequest]>([])
        StubURLProtocol.handler = { request in
            requests.withLock { $0.append(request) }
            return response(
                request.url!,
                200,
                ["Accept-CH": "Sec-CH-UA-Arch", "Critical-CH": "Sec-CH-UA-Arch"]
            )
        }
        var restricted = ClientHintContext.navigation
        restricted.isSecureContext = false
        let denied = try await session.navigate(to: url, clientHints: restricted)
        XCTAssertTrue(denied.acceptedClientHints.isEmpty)
        let insecure = try await session.navigate(to: URL(string: "http://app.example.test/")!)
        XCTAssertTrue(insecure.acceptedClientHints.isEmpty)
        var worker = ClientHintContext(policy: ClientHintPolicy(url: url), requested: [.uaArch])
        worker.isWorkerRequest = true
        _ = try await session.fetchForScript(url, from: url, clientHints: worker)
        _ = try await session.fetch(url, topLevel: url)
        let context = ClientHintContext(policy: ClientHintPolicy(url: url))
        let image = try await session.fetch(url, topLevel: url, clientHints: context)
        XCTAssertTrue(image.acceptedClientHints.isEmpty)
        let sent = requests.withLock { $0 }
        XCTAssertEqual(
            sent.map { $0.value(forHTTPHeaderField: "Sec-CH-UA") != nil },
            [false, false, false, false, true]
        )
        StubURLProtocol.handler = { request in
            XCTAssertNil(request.value(forHTTPHeaderField: "Sec-CH-UA-Arch"))
            return response(url, 200, [:])
        }
        _ = try await session.navigate(to: url)
    }

    func testCachedResponseTransfersNoBytes() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .returnCacheDataDontLoad
        let cache = URLCache(memoryCapacity: 1_000_000, diskCapacity: 0)
        configuration.urlCache = cache
        let url = URL(string: "https://example.test/cached")!
        let (http, bytes) = response(url, 200, ["Cache-Control": "max-age=600"], Data("cached".utf8))
        cache.storeCachedResponse(CachedURLResponse(response: http, data: bytes), for: URLRequest(url: url))

        let session = BrowserSession(configuration: configuration)
        let log = NetworkLog()
        log.isRecording = true
        _ = try await session.fetch(url, inspector: NetworkLog.Source(log.navigate(), kind: .image))
        let row = try XCTUnwrap(log.snapshot.first)
        XCTAssertTrue(row.fromCache)
        XCTAssertEqual(row.transferredSize, 0)
        XCTAssertEqual(row.decodedSize, bytes.count)
        XCTAssertEqual(log.body(for: row.id)?.data, bytes)
    }

    func testCaptureIsOptInAndKeepsRecordsUntilCleared() async throws {
        let session = BrowserSession(configuration: configuration())
        let url = URL(string: "https://example.test/preview")!
        StubURLProtocol.handler = { request in
            let bypassed = request.cachePolicy == .reloadIgnoringLocalCacheData
            return response(
                request.url!,
                200,
                [
                    "X-Large": String(repeating: "a", count: 9000),
                    "Content-Type": "text/plain; charset=iso-8859-1",
                ],
                Data(repeating: 1, count: bypassed ? 100_000 : 1)
            )
        }
        let log = NetworkLog()
        log.disableCache = true
        let source = NetworkLog.Source(log.navigate(), kind: .fetch)
        let ordinary = try await session.fetch(url, inspector: source)
        XCTAssertEqual(ordinary.data.count, 1)
        XCTAssertTrue(log.snapshot.isEmpty)
        log.isRecording = true
        let result = try await session.fetch(url, inspector: source)
        let row = try XCTUnwrap(log.snapshot.first)
        XCTAssertEqual(result.data.count, 100_000)
        XCTAssertEqual(row.decodedSize, result.data.count)
        XCTAssertEqual(row.responseHeaders["x-large"]?.first?.count, 9000)
        let body = try XCTUnwrap(log.body(for: row.id))
        XCTAssertEqual(body.charset, "iso-8859-1")
        XCTAssertFalse(body.truncated)
        XCTAssertEqual(body.data, result.data)

        let secret = URL(string: "https://name:secret@example.test/")!
        for _ in 0..<256 { source.begin(secret).fail(BrowserSessionError.policyRejected) }
        XCTAssertEqual(log.snapshot.count, 257)
        XCTAssertEqual(log.snapshot.last?.address, "https://example.test/")
        XCTAssertEqual(log.body(for: row.id)?.data, result.data)
        let pending = source.begin(url)
        XCTAssertEqual(log.snapshot.last?.state, .pending)
        log.clear()
        pending.finish(result)
        XCTAssertTrue(log.snapshot.isEmpty)
    }

    func testInspectorRequestEventReadinessWaitsForPreparationOrFailure() throws {
        let log = NetworkLog()
        log.isRecording = true
        let url = URL(string: "https://example.test/neutral")!
        let source = NetworkLog.Source(log.navigate(), kind: .fetch)

        let prepared = source.begin(url, method: "POST")
        XCTAssertFalse(try XCTUnwrap(log.snapshot.last).isReadyForRequestEvent)
        var request = URLRequest(url: url)
        request.setValue("value", forHTTPHeaderField: "X-Neutral")
        prepared.prepare(&request)
        let captured = try XCTUnwrap(log.snapshot.last)
        XCTAssertTrue(captured.isReadyForRequestEvent)
        XCTAssertEqual(captured.requestHeaders["x-neutral"], ["value"])

        let rejected = source.begin(url)
        XCTAssertFalse(try XCTUnwrap(log.snapshot.last).isReadyForRequestEvent)
        rejected.fail(BrowserSessionError.policyRejected)
        XCTAssertTrue(try XCTUnwrap(log.snapshot.last).isReadyForRequestEvent)
    }

    func testInspectorUsesTheSelectedContentTypesCharset() throws {
        let log = NetworkLog()
        log.isRecording = true
        let url = URL(string: "https://example.test/data")!
        let source = NetworkLog.Source(log.navigate(), kind: .fetch)
        let fields: [(String, String?)] = [
            (#"text/plain; param="x;charset=bad,y"; Charset="UTF-8""#, "utf-8"),
            ("text/plain; charset=latin1, text/plain", "latin1"),
            ("text/plain; charset=latin1, text/css", nil),
            ("text/plain; charset=first; charset=second", "first"),
        ]
        for (field, expected) in fields {
            source.begin(url).finish(
                Response(
                    data: Data(),
                    url: url,
                    status: 200,
                    mimeType: nil,
                    headers: ["Content-Type": [field]]
                )
            )
            let row = try XCTUnwrap(log.snapshot.last)
            XCTAssertEqual(try XCTUnwrap(log.body(for: row.id)).charset, expected)
        }
    }

    func testDocumentCookiesRespectHostPathSecureExpiryAndHttpOnly() async throws {
        let session = BrowserSession(configuration: configuration())
        let document = URL(string: "https://app.example.test/account/profile")!

        await session.setDocumentCookie("host=yes", for: document)
        await session.setDocumentCookie("path=yes; Path=/account", for: document)
        await session.setDocumentCookie("secure=yes; Secure", for: document)
        await session.setDocumentCookie("gone=yes; Max-Age=0", for: document)
        await session.setDocumentCookie("hidden=yes; HttpOnly", for: document)

        let visible = await session.documentCookie(for: document)
        let elsewhere = await session.documentCookie(for: URL(string: "https://app.example.test/elsewhere")!)
        let insecure = await session.documentCookie(
            for: URL(string: "http://app.example.test/account/profile")!
        )
        let subdomain = await session.documentCookie(
            for: URL(string: "https://other.example.test/account/profile")!
        )
        XCTAssertEqual(visible, "host=yes; path=yes; secure=yes")
        XCTAssertEqual(elsewhere, "")
        XCTAssertEqual(insecure, "host=yes; path=yes")
        XCTAssertEqual(subdomain, "")
    }

    func testCookiePrefixesRequireSecureHTTPProvenanceAndHostScope() async throws {
        let secure = URL(string: "https://prefix.example.test/nested/page")!
        StubURLProtocol.handler = { request in
            let url = request.url!
            if url.path == "/network" {
                let cookies = [
                    "__Http-network=accepted; Secure; HttpOnly; Path=/",
                    "__Host-Http-network=accepted; Secure; HttpOnly; Path=/",
                    "__Http-missing=rejected; HttpOnly; Path=/",
                    "__Host-subpath=rejected; Secure; Path=/nested",
                    "__Secure-network=rejected; Path=/",
                ]
                return response(url, 200, ["Set-Cookie": cookies.joined(separator: ", ")])
            }
            return response(url, 200, [:], Data((request.value(forHTTPHeaderField: "Cookie") ?? "").utf8))
        }

        let session = BrowserSession(configuration: configuration())
        for cookie in [
            "__Secure-client=accepted; Secure", "__Host-client=accepted; Secure; Path=/",
            "__SECURE-case=rejected", "__Host-missing-path=rejected; Secure",
            "__Host-domain=rejected; Secure; Path=/; Domain=prefix.example.test",
            "__Http-client=rejected; Secure", "__Host-Http-client=rejected; Secure; Path=/",
        ] {
            await session.setDocumentCookie(cookie, for: secure)
        }
        _ = try await session.fetch(URL(string: "https://prefix.example.test/network")!)
        let documentCookies = await session.documentCookie(for: secure)
        XCTAssertEqual(documentCookies, "__Secure-client=accepted; __Host-client=accepted")
        let result = try await session.fetch(secure)
        XCTAssertEqual(
            String(decoding: result.data, as: UTF8.self),
            "__Secure-client=accepted; __Host-client=accepted; __Http-network=accepted; __Host-Http-network=accepted"
        )
    }

    func testInsecureResponseCannotOverlayASecureCookie() async throws {
        let secure = URL(string: "https://example.test/secure/check")!
        let session = BrowserSession(configuration: configuration())
        await session.setDocumentCookie("session=protected; Secure; Path=/secure", for: secure)
        StubURLProtocol.handler = { request in
            let cookies =
                "session=overwrite; Path=/secure, session=shadow; Path=/secure/check, session=independent; Path=/other"
            return response(request.url!, 200, ["Set-Cookie": cookies])
        }
        _ = try await session.fetch(URL(string: "http://example.test/")!)
        let protected = await session.documentCookie(for: secure)
        let independent = await session.documentCookie(for: URL(string: "https://example.test/other")!)
        XCTAssertEqual(protected, "session=protected")
        XCTAssertEqual(independent, "session=independent")
    }

    func testValidCookiesAreKeptAcrossManyWrites() async throws {
        let session = BrowserSession(configuration: configuration())
        let url = URL(string: "https://limits.example.test/")!
        await session.setDocumentCookie("oversized=" + String(repeating: "x", count: 4_100), for: url)
        let oversized = await session.documentCookie(for: url)
        XCTAssertEqual(oversized, "")

        let pair = "x=" + String(repeating: "a", count: 4095)
        await session.setDocumentCookie(pair + "; Path=/; Secure", for: url)
        let accepted = await session.documentCookie(for: url)
        XCTAssertEqual(accepted.count, pair.count)
        await session.setDocumentCookie("x=; Max-Age=0; Path=/; Secure", for: url)

        for index in 0...180 {
            await session.setDocumentCookie("item\(index)=yes", for: url)
        }
        let names = await session.documentCookie(for: url).split(separator: ";").map {
            $0.trimmingCharacters(in: .whitespaces).split(separator: "=")[0]
        }
        XCTAssertEqual(names.count, 181)
        XCTAssertTrue(names.contains("item0"))
        XCTAssertTrue(names.contains("item180"))
    }

    func testRedirectsApplyCookiesToTheNextHop() async throws {
        StubURLProtocol.handler = { request in
            let url = request.url!
            if url.path == "/start" {
                return response(
                    url,
                    302,
                    ["Location": "/finish", "Set-Cookie": "redirect=yes; Path=/; HttpOnly"]
                )
            }
            return response(url, 200, [:], Data((request.value(forHTTPHeaderField: "Cookie") ?? "").utf8))
        }

        let session = BrowserSession(configuration: configuration())
        let log = NetworkLog()
        log.isRecording = true
        let result = try await session.fetch(
            URL(string: "https://redirect.example.test/start")!,
            inspector: NetworkLog.Source(log.navigate(), kind: .document)
        )
        XCTAssertEqual(log.snapshot.map(\.status), [302, 200])
        XCTAssertNil(log.snapshot.first?.responseHeaders["set-cookie"])
        XCTAssertEqual(log.snapshot.last?.requestHeaders["cookie"], ["[redacted]"])
        XCTAssertEqual(result.status, 200)
        XCTAssertEqual(result.url.path, "/finish")
        XCTAssertEqual(String(decoding: result.data, as: UTF8.self), "redirect=yes")
        await session.setDocumentCookie("redirect=no; Path=/", for: result.url)
        await session.setDocumentCookie("redirect=; Path=/; Max-Age=0", for: result.url)
        let repeated = try await session.fetch(result.url)
        XCTAssertEqual(String(decoding: repeated.data, as: UTF8.self), "redirect=yes")
        let documentVisible = await session.documentCookie(for: result.url)
        XCTAssertEqual(documentVisible, "")
    }

    func testCrossSiteTopLevelNavigationRedirectAndUserReloadSendOnlyLaxCookies() async throws {
        StubURLProtocol.handler = { request in
            let url = request.url!
            switch (url.host, url.path) {
            case ("destination.example.test", "/set"):
                return response(
                    url,
                    200,
                    [
                        "Set-Cookie": "strict=1; Path=/; SameSite=Strict, lax=1; Path=/; SameSite=Lax"
                    ]
                )
            case ("destination.example.test", "/via"):
                return response(url, 302, ["Location": "https://origin.unrelated.test/start"])
            case ("origin.unrelated.test", "/start"):
                return response(url, 302, ["Location": "https://destination.example.test/finished"])
            default:
                return response(url, 200, [:], Data((request.value(forHTTPHeaderField: "Cookie") ?? "").utf8))
            }
        }

        let session = BrowserSession(configuration: configuration())
        _ = try await session.fetch(URL(string: "https://destination.example.test/set")!)
        let typed = try await session.navigate(to: URL(string: "https://destination.example.test/finished")!)
        XCTAssertEqual(String(decoding: typed.data, as: UTF8.self), "strict=1; lax=1")
        let initiated = try await session.navigate(
            to: URL(string: "https://destination.example.test/finished")!,
            source: .initiatedBy(URL(string: "https://origin.unrelated.test/link-source")!)
        )
        XCTAssertEqual(String(decoding: initiated.data, as: UTF8.self), "lax=1")
        let redirected = try await session.navigate(
            to: URL(string: "https://destination.example.test/via#section")!
        )
        XCTAssertEqual(redirected.url.absoluteString, "https://destination.example.test/finished#section")
        XCTAssertEqual(redirected.navigationContext, .crossSite)
        XCTAssertEqual(String(decoding: redirected.data, as: UTF8.self), "lax=1")
        let reloaded = try await session.navigate(
            to: redirected.url,
            source: .userReload(redirected.navigationContext)
        )
        XCTAssertEqual(String(decoding: reloaded.data, as: UTF8.self), "lax=1")
    }

    func testFormRedirectUpdatesBodyHeadersAndLaxCookiesForEachMethod() async throws {
        let source = URL(string: "https://user:secret@sender.test:9443/page?private#fragment")!
        let action = URL(string: "https://receiver.test/submit")!
        let form = FormPost(data: Data("item=a+b".utf8), contentType: "application/x-www-form-urlencoded")
        for status in [301, 302, 303, 307, 308] {
            let session = BrowserSession(configuration: configuration())
            await session.setDocumentCookie("public=1; SameSite=None; Secure", for: action)
            await session.setDocumentCookie("strict=1; SameSite=Strict", for: action)
            let preservesPost = status == 307 || status == 308
            StubURLProtocol.handler = { request in
                let url = request.url!
                let first = url == action
                let post = first || preservesPost
                XCTAssertEqual(request.httpMethod, post ? "POST" : "GET")
                XCTAssertEqual(requestBody(request), post ? form.data : nil)
                XCTAssertEqual(
                    request.value(forHTTPHeaderField: "Content-Type"),
                    post ? form.contentType : nil
                )
                XCTAssertEqual(
                    request.value(forHTTPHeaderField: "Origin"),
                    post ? "https://sender.test:9443" : nil
                )
                XCTAssertEqual(request.value(forHTTPHeaderField: "Referer"), "https://sender.test:9443/")
                XCTAssertEqual(
                    request.value(forHTTPHeaderField: "Cookie"),
                    post ? "public=1" : "public=1; lax=1"
                )
                return first
                    ? response(url, status, ["Location": "/done", "Set-Cookie": "lax=1; SameSite=Lax"])
                    : response(url, 200, ["Accept-CH": "Sec-CH-UA-Arch", "Critical-CH": "Sec-CH-UA-Arch"])
            }
            let log = NetworkLog()
            log.isRecording = true
            let result = try await session.navigate(
                to: action,
                source: .initiatedBy(source),
                inspector: NetworkLog.Source(log.navigate(), kind: .document),
                formPost: form
            )
            XCTAssertEqual(result.navigationContext, .crossSite)
            XCTAssertEqual(result.acceptedClientHints, [.uaArch])
            XCTAssertEqual(log.snapshot.map(\.method), ["POST", preservesPost ? "POST" : "GET"])
            XCTAssertEqual(
                log.snapshot.last?.requestHeaders["content-type"],
                preservesPost ? [form.contentType] : nil
            )
            XCTAssertEqual(log.snapshot.first?.requestHeaders["cookie"], ["[redacted]"])
        }
    }

    func testOpaqueFormInitiatorHidesItsAddressButKeepsItsCookieSite() async throws {
        let session = BrowserSession(configuration: configuration())
        let source = URL(string: "https://example.test/page?private#part")!
        let action = URL(string: "https://example.test/send")!
        let post = FormPost(data: Data("a=b".utf8), contentType: "application/x-www-form-urlencoded")
        await session.setDocumentCookie("strict=1; SameSite=Strict", for: source)
        StubURLProtocol.handler = { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "Origin"), "null")
            XCTAssertNil(request.value(forHTTPHeaderField: "Referer"))
            XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), "strict=1")
            return response(request.url!, 200, [:])
        }
        _ = try await session.navigate(
            to: action,
            source: .initiatedBy(source),
            referrerPolicy: .unsafeURL,
            formPost: post,
            opaqueInitiator: true
        )
        _ = try await session.fetch(
            action,
            topLevel: source,
            referrer: source,
            referrerPolicy: .unsafeURL,
            formPost: post,
            opaqueInitiator: true
        )
    }

    func testGetNavigationRequiresAnExplicitReferrerPolicyAndNonopaqueSource() async throws {
        let session = BrowserSession(configuration: configuration())
        let source = URL(string: "https://example.test/page?private#part")!
        let action = URL(string: "https://example.test/search?q=a")!
        StubURLProtocol.handler = { request in
            XCTAssertNil(request.value(forHTTPHeaderField: "Origin"))
            let referrer = request.value(forHTTPHeaderField: "Referer") ?? ""
            return response(request.url!, 200, [:], Data(referrer.utf8))
        }
        let ordinary = try await session.navigate(to: action, source: .initiatedBy(source))
        XCTAssertTrue(ordinary.data.isEmpty)
        for opaque in [false, true] {
            let form = try await session.navigate(
                to: action,
                source: .initiatedBy(source),
                referrerPolicy: .origin,
                opaqueInitiator: opaque
            )
            XCTAssertEqual(String(decoding: form.data, as: UTF8.self), opaque ? "" : "https://example.test/")
        }
    }

    func testNestedFormUsesSubmitterOriginAndChecksEveryRedirect() async throws {
        let top = URL(string: "https://parent.test/home")!
        let child = URL(string: "https://child.test/page")!
        let form = FormPost(data: Data("n=1\r\n".utf8), contentType: "text/plain")
        let session = BrowserSession(configuration: configuration())
        let log = NetworkLog()
        log.isRecording = true
        await session.setDocumentCookie("private=1; SameSite=Strict", for: top)
        StubURLProtocol.handler = { request in
            let url = request.url!
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(requestBody(request), form.data)
            XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
            if url == top {
                XCTAssertEqual(request.value(forHTTPHeaderField: "Origin"), "https://child.test")
                return response(url, 307, ["Location": child.absoluteString])
            }
            XCTAssertEqual(url, child)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Origin"), "null")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Referer"), "https://child.test/")
            return response(url, 308, ["Location": "/blocked"])
        }
        do {
            _ = try await session.fetch(
                top,
                topLevel: top,
                requestPolicy: ResourceRequestPolicy { $0.path != "/blocked" },
                referrer: child,
                inspector: NetworkLog.Source(log.navigate(), kind: .document),
                formPost: form
            )
            XCTFail("Submitted to a blocked redirect target")
        } catch let error as BrowserSessionError {
            XCTAssertEqual(error, .policyRejected)
        }
        XCTAssertEqual(log.snapshot.map(\.status), [307, 308, nil])
    }

    func testFormRejectsInvalidContentTypesAndRedirectCredentials() async throws {
        let document = URL(string: "https://example.test/form#fragment")!
        let action = URL(string: "https://example.test/action")!
        let multipart = "multipart/form-data; boundary=abc"
        let session = BrowserSession(configuration: configuration())
        StubURLProtocol.handler = { request in
            XCTAssertEqual(request.url, action)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), multipart)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Origin"), "null")
            XCTAssertNil(request.value(forHTTPHeaderField: "Referer"))
            return response(action, 303, ["Location": "https://user:secret@example.test/"])
        }
        for type in ["application/json", multipart + "\r\nBad: value", multipart] {
            let log = NetworkLog()
            log.isRecording = true
            do {
                _ = try await session.navigate(
                    to: action,
                    source: .initiatedBy(document),
                    inspector: NetworkLog.Source(log.navigate(), kind: .document),
                    referrerPolicy: .noReferrer,
                    formPost: FormPost(data: Data("--abc--\r\n".utf8), contentType: type)
                )
                XCTFail("Expected form policy rejection")
            } catch let error as BrowserSessionError {
                XCTAssertEqual(error, .policyRejected)
            }
            XCTAssertEqual(log.snapshot.map(\.status), type == multipart ? [303, nil] : [nil])
        }
    }

    func testReloadRevalidatesAFreshDocumentAndUpdatesTheCachedCopy() async throws {
        let server = Mutex((edited: false, validators: [String?]()))
        let modified = "Wed, 01 Jan 2020 00:00:00 GMT"
        try await withLoopbackServer { line, headers, _ in
            if line.hasPrefix("GET /redirect ") {
                return ("302 Found\r\nLocation: /document", "")
            }
            guard line.hasPrefix("GET /document ") else { return ("400 Bad Request", "") }
            let validator = headers["if-modified-since"]
            let edited = server.withLock {
                $0.validators.append(validator)
                return $0.edited
            }
            let date = edited ? "Fri, 01 Jan 2021 00:00:00 GMT" : modified
            if validator == date {
                return ("304 Not Modified\r\nLast-Modified: \(date)", nil)
            }
            return (
                "200 OK\r\nLast-Modified: \(date)\r\nContent-Type: text/html", edited ? "edited" : "original"
            )
        } run: { base in
            let url = base.appendingPathComponent("document")
            let session = BrowserSession()
            let original = try await session.navigate(to: url)
            let cached = try await session.navigate(to: url)
            XCTAssertEqual(original.data, Data("original".utf8))
            XCTAssertEqual(cached.data, original.data)
            XCTAssertEqual(server.withLock { $0.validators }, [nil])

            let redirect = base.appendingPathComponent("redirect")
            let validated = try await session.navigate(to: redirect, source: .scriptReload)
            XCTAssertEqual(validated.url, url)
            XCTAssertEqual(validated.data, original.data)
            server.withLock { $0.edited = true }
            let changed = try await session.navigate(to: url, source: .userReload(.sameSite))
            XCTAssertEqual(changed.data, Data("edited".utf8))
            let revisited = try await session.navigate(to: url)
            XCTAssertEqual(revisited.data, changed.data)
            XCTAssertEqual(server.withLock { $0.validators }, [nil, modified, modified])

            let log = NetworkLog()
            log.isRecording = true
            log.disableCache = true
            _ = try await session.navigate(
                to: url,
                source: .userReload(.sameSite),
                inspector: NetworkLog.Source(log.navigate(), kind: .document)
            )
            XCTAssertEqual(server.withLock { $0.validators }, [nil, modified, modified, nil])
        }
    }

    func testNavigationRedirectsRemainCrossSiteAfterASchemeChange() async throws {
        let account = URL(string: "https://account.example.test/set")!
        let start = URL(string: "https://account.example.test/start")!
        let middle = URL(string: "http://account.example.test/middle")!
        let finish = URL(string: "https://account.example.test/finish")!
        StubURLProtocol.handler = { request in
            let url = request.url!
            switch url {
            case account:
                return response(
                    url,
                    200,
                    [
                        "Set-Cookie":
                            "strict=1; Path=/; SameSite=Strict, lax=1; Path=/; SameSite=Lax, none=1; Path=/; SameSite=None; Secure"
                    ]
                )
            case start:
                XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), "strict=1; lax=1; none=1")
                return response(url, 302, ["Location": middle.absoluteString])
            case middle:
                XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), "lax=1")
                return response(
                    url,
                    302,
                    [
                        "Location": finish.absoluteString,
                        "Set-Cookie":
                            "strict-on-navigation=1; Path=/; SameSite=Strict, lax-on-navigation=1; Path=/; SameSite=Lax",
                    ]
                )
            case finish:
                return response(
                    url,
                    200,
                    [:],
                    Data((request.value(forHTTPHeaderField: "Cookie") ?? "").utf8)
                )
            default:
                return response(url, 404, [:])
            }
        }

        let session = BrowserSession(configuration: configuration())
        _ = try await session.navigate(to: account)
        let redirected = try await session.navigate(
            to: start,
            source: .initiatedBy(URL(string: "https://portal.example.test/document")!)
        )
        XCTAssertEqual(
            String(decoding: redirected.data, as: UTF8.self),
            "lax=1; none=1; lax-on-navigation=1"
        )

        let direct = try await session.navigate(to: finish)
        XCTAssertEqual(
            String(decoding: direct.data, as: UTF8.self),
            "strict=1; lax=1; none=1; strict-on-navigation=1; lax-on-navigation=1"
        )
    }

    func testRedirectFragmentOverridesTheRequestedFragment() async throws {
        StubURLProtocol.handler = { request in
            let url = request.url!
            if url.path == "/start" {
                return response(url, 302, ["Location": "/finished#replacement"])
            }
            return response(url, 200, [:])
        }

        let session = BrowserSession(configuration: configuration())
        let result = try await session.fetch(URL(string: "https://navigation.example.test/start#original")!)
        XCTAssertEqual(result.url.absoluteString, "https://navigation.example.test/finished#replacement")
    }

    func testSecureDocumentRejectsInsecureSubresourcesAtEveryHop() async throws {
        let insecure = URL(string: "http://assets.example.test/plain.css")!
        let secure = URL(string: "https://assets.example.test/secure.css")!
        let document = URL(string: "https://document.example.test/page")!
        StubURLProtocol.handler = { request in
            request.url == secure
                ? response(secure, 302, ["Location": insecure.absoluteString])
                : response(insecure, 200, [:])
        }
        let session = BrowserSession(configuration: configuration())
        for url in [insecure, secure] {
            do {
                _ = try await session.fetch(url, topLevel: document)
                XCTFail("Loaded insecure subresource")
            } catch let error as BrowserSessionError {
                XCTAssertEqual(error, .mixedContent)
            }
        }
        let navigation = try await session.fetch(insecure)
        XCTAssertEqual(navigation.status, 200)
    }

    func testRequestPolicyBlocksTheRedirectTargetAndResponseExposesHeaders() async throws {
        StubURLProtocol.handler = { request in
            let url = request.url!
            if url.path == "/start" {
                return response(url, 302, ["Location": "/blocked"])
            }
            return response(url, 200, ["Content-Security-Policy": "default-src 'self'"])
        }
        let policy = ResourceRequestPolicy { $0.path != "/blocked" }
        let session = BrowserSession(configuration: configuration())

        do {
            _ = try await session.fetch(
                URL(string: "https://document.example.test/start")!,
                requestPolicy: policy
            )
            XCTFail("expected policyRejected")
        } catch let error as BrowserSessionError {
            XCTAssertEqual(error, .policyRejected)
        }

        let allowed = try await session.fetch(
            URL(string: "https://document.example.test/allowed")!,
            requestPolicy: policy
        )
        XCTAssertEqual(allowed.headerValues(for: "content-security-policy"), ["default-src 'self'"])
    }

    func testCancellationBeforeAndDuringAFetch() async throws {
        let session = BrowserSession(configuration: configuration())
        let url = URL(string: "https://wait.example.test/resource")!
        for cancelBeforeStart in [true, false] {
            let started = XCTestExpectation(description: "request reached the transport")
            StubURLProtocol.handler = { _ in
                started.fulfill()
                return nil
            }
            let task = Task {
                if cancelBeforeStart { withUnsafeCurrentTask { $0?.cancel() } }
                return try await session.fetch(url)
            }
            if !cancelBeforeStart {
                await fulfillment(of: [started], timeout: 3)
                task.cancel()
            }
            switch await task.result {
            case .success:
                XCTFail("expected cancellation")
            case .failure(let error):
                XCTAssertTrue(error is CancellationError || (error as? URLError)?.code == .cancelled)
            }
        }
    }

    func testSubresourcesApplySameSiteToSendingAndStoringCookies() async throws {
        let origin = URL(string: "https://www.example.test/")!
        let remote = URL(string: "https://unrelated.test/")!
        let seed = URL(string: "https://site.example.test/set")!
        let check = URL(string: "https://site.example.test/check")!
        StubURLProtocol.handler = { request in
            let url = request.url!
            if url == seed {
                let cookies =
                    "lax=1; Path=/, strict=1; Path=/; SameSite=Strict, none=1; Path=/; SameSite=None; Secure"
                return response(url, 200, ["Set-Cookie": cookies])
            }
            if url == remote { return response(url, 302, ["Location": check.absoluteString]) }
            return response(url, 200, [:], Data((request.value(forHTTPHeaderField: "Cookie") ?? "").utf8))
        }

        let session = BrowserSession(configuration: configuration())
        _ = try await session.fetch(seed, topLevel: remote)
        let stored = try await session.fetch(check)
        XCTAssertEqual(String(decoding: stored.data, as: UTF8.self), "none=1")

        let firstParty = BrowserSession(configuration: configuration())
        _ = try await firstParty.fetch(seed)
        let sameSite = try await firstParty.fetch(check, topLevel: origin)
        XCTAssertEqual(String(decoding: sameSite.data, as: UTF8.self), "lax=1; strict=1; none=1")
        for (url, document) in [(check, remote), (remote, origin)] {
            let crossSite = try await firstParty.fetch(url, topLevel: document)
            XCTAssertEqual(String(decoding: crossSite.data, as: UTF8.self), "none=1")
        }
    }

    func testPublicSuffixPreventsCookiesCrossingHostedSites() async throws {
        StubURLProtocol.handler = { request in
            let url = request.url!
            if url.path == "/set" {
                return response(
                    url,
                    200,
                    ["Set-Cookie": "escaped=1; Domain=github.io; Path=/; SameSite=None; Secure"]
                )
            }
            return response(url, 200, [:], Data((request.value(forHTTPHeaderField: "Cookie") ?? "").utf8))
        }
        let session = BrowserSession(configuration: configuration())
        _ = try await session.fetch(URL(string: "https://project.github.io/set")!)
        let otherSite = try await session.fetch(URL(string: "https://unrelated.github.io/check")!)
        XCTAssertEqual(String(decoding: otherSite.data, as: UTF8.self), "")
    }

    func testSchemefulSameSiteUsesTheRegistrableDomainFromPSL() async throws {
        StubURLProtocol.handler = { request in
            let url = request.url!
            if url.path == "/set" {
                return response(
                    url,
                    200,
                    ["Set-Cookie": "strict=1; Domain=example.co.uk; Path=/; SameSite=Strict"]
                )
            }
            return response(url, 200, [:], Data((request.value(forHTTPHeaderField: "Cookie") ?? "").utf8))
        }
        let session = BrowserSession(configuration: configuration())
        _ = try await session.fetch(URL(string: "https://api.example.co.uk/set")!)

        let related = try await session.fetch(
            URL(string: "https://www.example.co.uk/check")!,
            topLevel: URL(string: "https://portal.example.co.uk/")!
        )
        XCTAssertEqual(String(decoding: related.data, as: UTF8.self), "strict=1")

        let unrelated = try await session.fetch(
            URL(string: "https://www.example.co.uk/check")!,
            topLevel: URL(string: "https://different.co.uk/")!
        )
        XCTAssertEqual(String(decoding: unrelated.data, as: UTF8.self), "")
    }

    func testCookieViewAppliesTheSessionCookiePolicyToAValueSnapshot() async throws {
        let session = BrowserSession(configuration: configuration())
        let url = URL(string: "https://app.example.co.uk/account/profile")!
        await session.setDocumentCookie("initial=yes", for: url)

        var view = await session.cookieView(for: url)
        view.set("next=yes; Path=/account")
        view.set("hidden=yes; HttpOnly")

        XCTAssertEqual(view.value, "initial=yes; next=yes")
        let sessionValue = await session.documentCookie(for: url)
        XCTAssertEqual(sessionValue, "initial=yes")
        await session.setDocumentCookie("next=yes; Path=/account", for: url)
        let replayedValue = await session.documentCookie(for: url)
        XCTAssertEqual(replayedValue, "initial=yes; next=yes")
    }

    func testRepeatedCookieReadsRefreshAfterAWriteAndDeletion() async throws {
        let session = BrowserSession(configuration: configuration())
        let url = URL(string: "https://app.example.test/account/profile")!
        await session.setDocumentCookie("state=first; Path=/", for: url)

        let first = await session.documentCookie(for: url)
        let repeated = await session.documentCookie(for: url)
        XCTAssertEqual(first, "state=first")
        XCTAssertEqual(repeated, "state=first")

        await session.setDocumentCookie("state=second; Path=/", for: url)
        let changed = await session.documentCookie(for: url)
        XCTAssertEqual(changed, "state=second")

        await session.setDocumentCookie("state=; Path=/; Max-Age=0", for: url)
        let deleted = await session.documentCookie(for: url)
        XCTAssertEqual(deleted, "")
    }

    func testResponseSizeLimitChecksBothHeadersAndReceivedBytes() async throws {
        let size = 9
        let session = BrowserSession(configuration: configuration())
        for declared in [true, false] {
            StubURLProtocol.handler = { request in
                declared
                    ? response(request.url!, 200, ["Content-Length": String(size)])
                    : response(request.url!, 200, [:], Data(repeating: 0, count: size))
            }
            do {
                _ = try await session.fetch(URL(string: "https://size.example.test/large")!, maxBytes: 8)
                XCTFail("expected responseTooLarge")
            } catch let error as BrowserSessionError {
                XCTAssertEqual(error, .responseTooLarge)
            }
        }
    }

    func testResponseBodyLimitIsOptInAndIndependentOfHeaders() async throws {
        let url = URL(string: "https://example.test/")!
        let session = BrowserSession(configuration: configuration())
        let size = 20 * 1024 * 1024 + 1
        StubURLProtocol.handler = { request in
            response(request.url!, 200, ["Content-Length": String(size)], Data(count: size))
        }
        let result = try await session.fetch(url)
        XCTAssertEqual(result.data.count, size)

        let value = String(repeating: "x", count: 131_073)
        StubURLProtocol.stream = {
            $0.send(200, ["X-Long": value])
            $0.end()
        }
        let stream = try await session.fetchScriptStream(url, from: url, maxBytes: 8)
        XCTAssertEqual(stream.head.headerValues(for: "x-long").first?.count, value.count)

        StubURLProtocol.stream = { $0.send(200, ["Content-Length": "9"]) }
        do {
            _ = try await session.fetchScriptStream(url, from: url, maxBytes: 8)
            XCTFail("Oversized response was accepted")
        } catch let error as BrowserSessionError {
            XCTAssertEqual(error, .responseTooLarge)
        }
    }

    func testPreflightPermissionsExpirePerHeaderAndCredentialsMode() throws {
        let url = URL(string: "https://api.example.test/path")!
        let key = CORSPreflight.Key(
            topLevelSite: "https://example.test",
            client: "https://example.test",
            origin: "https://example.test",
            url: url
        )
        func check(_ header: String, credentials: Bool = false) -> CORSPreflight {
            CORSPreflight(key: key, method: "GET", headers: [header], includeCredentials: credentials)
        }
        var cache = CORSPreflightCache()
        let now = ContinuousClock.now
        let wildcard = Response(
            data: Data(),
            url: url,
            status: 204,
            mimeType: nil,
            headers: ["access-control-allow-headers": ["*"]]
        )
        try cache.validate(wildcard, for: check("x-first"), now: now)
        XCTAssertTrue(cache.allows(check("x-second"), now: now + .seconds(4)))
        XCTAssertFalse(cache.allows(check("x-second"), now: now + .seconds(5)))
        XCTAssertFalse(cache.allows(check("authorization"), now: now))
        XCTAssertFalse(cache.allows(check("x-first", credentials: true), now: now))
        let permitted = Response(
            data: Data(),
            url: url,
            status: 200,
            mimeType: nil,
            headers: ["access-control-allow-headers": ["X-First, X-Other"], "access-control-max-age": ["30"]]
        )
        try cache.validate(permitted, for: check("x-first", credentials: true), now: now)
        XCTAssertTrue(cache.allows(check("x-other"), now: now + .seconds(29)))
        XCTAssertFalse(cache.allows(check("x-other"), now: now + .seconds(30)))
        let refresh = Response(
            data: Data(),
            url: url,
            status: 204,
            mimeType: nil,
            headers: ["access-control-allow-headers": ["X-Other, X-New"], "access-control-max-age": ["0"]]
        )
        try cache.validate(refresh, for: check("x-new"), now: now + .seconds(6))
        XCTAssertFalse(cache.allows(check("x-other"), now: now + .seconds(6)))
        XCTAssertTrue(cache.allows(check("x-first"), now: now + .seconds(6)))

        // An observed upload also needs a grant for its safelisted method. A server that lists
        // other methods lets the request through but does not grant one.
        let forced = CORSPreflight(
            key: key,
            method: "POST",
            headers: [],
            includeCredentials: false,
            isForced: true
        )
        for (fields, isCached) in [(["access-control-allow-methods": ["PUT"]], false), ([:], true)] {
            var cache = CORSPreflightCache()
            let response = Response(data: Data(), url: url, status: 204, mimeType: nil, headers: fields)
            try cache.validate(response, for: forced, now: now)
            XCTAssertEqual(cache.allows(forced, now: now), isCached)
        }
    }

    func testRedirectPreflightsUseTheCurrentURLAndTaintedOrigin() async throws {
        let owner = URL(string: "https://app.example.test/")!
        let start = URL(string: "https://api.example.test/start")!
        let end = URL(string: "https://files.example.test/data")!
        let session = BrowserSession(configuration: configuration())
        let options = Mutex<[String]>([])
        StubURLProtocol.handler = { request in
            let url = request.url!
            let origin = request.value(forHTTPHeaderField: "Origin")!
            var fields = ["Access-Control-Allow-Origin": origin]
            if request.httpMethod == "OPTIONS" {
                options.withLock { $0.append(url.path + " " + origin) }
                fields["Access-Control-Allow-Headers"] = "X-Sample"
                fields["Access-Control-Max-Age"] = "60"
                return response(url, 204, fields)
            }
            if url == start {
                fields["Location"] = end.absoluteString
                return response(url, 307, fields)
            }
            return response(url, 200, fields)
        }
        var headers = AuthorRequestHeaders()
        headers.combine(try XCTUnwrap(FetchHeader(name: "X-Sample", value: "one")))
        for url in [start, end, end, end.appending(queryItems: [URLQueryItem(name: "index", value: "1")])] {
            let stream = try await session.fetchScriptStream(
                url,
                from: owner,
                method: .post(nil),
                headers: headers
            )
            XCTAssertEqual(stream.head.status, 200)
        }
        XCTAssertEqual(
            options.withLock { $0 },
            [
                "/start https://app.example.test", "/data null", "/data https://app.example.test",
                "/data https://app.example.test",
            ]
        )
    }

    func testPreflightCannotBypassTheRequestPolicyOrTheFinalCORSCheck() async throws {
        let owner = URL(string: "https://app.example.test/")!
        let target = URL(string: "https://api.example.test/data")!
        let session = BrowserSession(configuration: configuration())
        let methods = Mutex<[String]>([])
        StubURLProtocol.handler = { request in
            methods.withLock { $0.append(request.httpMethod!) }
            if request.httpMethod == "OPTIONS" {
                return response(
                    request.url!,
                    200,
                    ["Access-Control-Allow-Origin": "*", "Access-Control-Allow-Headers": "*"]
                )
            }
            return response(request.url!, 200, [:])
        }
        var headers = AuthorRequestHeaders()
        headers.combine(try XCTUnwrap(FetchHeader(name: "X-Sample", value: "one")))
        for (url, allowed) in [
            (target, false), (URL(string: "https://api.example.test:25/")!, true),
            (target, true), (target, true),
        ] {
            do {
                _ = try await session.fetchScriptStream(
                    url,
                    from: owner,
                    requestPolicy: ResourceRequestPolicy { _ in allowed },
                    headers: headers
                )
                XCTFail("expected policy or CORS rejection")
            } catch let error as BrowserSessionError {
                XCTAssertEqual(error, allowed && url == target ? .corsRejected : .policyRejected)
            }
        }
        // A network error invalidates permissions for the failing URL.
        XCTAssertEqual(methods.withLock { $0 }, ["OPTIONS", "GET", "OPTIONS", "GET"])
    }

    func testCORSPreflightSeparatesCredentialsAndAuthorHeadersFromTheActualRequest() async throws {
        let document = URL(string: "https://app.example.test/page")!
        let remote = URL(string: "https://api.example.test/data")!
        let session = BrowserSession(configuration: configuration())
        await session.setDocumentCookie("user=1; Path=/; Secure", for: remote)
        let methods = Mutex<[String]>([])
        StubURLProtocol.handler = { request in
            methods.withLock { $0.append(request.httpMethod!) }
            XCTAssertEqual(request.url, remote)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Origin"), "https://app.example.test")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Sec-Fetch-Dest"), "empty")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Sec-Fetch-Mode"), "cors")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Sec-Fetch-Site"), "same-site")
            XCTAssertNil(request.value(forHTTPHeaderField: "Sec-Fetch-User"))
            var fields = [
                "Access-Control-Allow-Origin": "https://app.example.test",
                "Access-Control-Allow-Credentials": "true",
            ]
            if request.httpMethod == "OPTIONS" {
                XCTAssertEqual(request.value(forHTTPHeaderField: "Access-Control-Request-Method"), "POST")
                XCTAssertEqual(
                    request.value(forHTTPHeaderField: "Access-Control-Request-Headers"),
                    "authorization,content-type,user-agent,x-sample"
                )
                for name in ["Cookie", "Authorization", "X-Sample", "Content-Type"] {
                    XCTAssertNil(request.value(forHTTPHeaderField: name))
                }
                XCTAssertNil(requestBody(request))
                XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), BrowserSession.userAgent)
                fields["Set-Cookie"] = "ignored=1; Path=/"
                fields["Access-Control-Allow-Headers"] = "X-Sample, Content-Type, Authorization, User-Agent"
                return response(remote, 204, fields)
            }
            XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "text/plain")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), "user=1")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "test")
            XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "sample")
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Sample"), "one, two")
            XCTAssertNil(request.value(forHTTPHeaderField: "Access-Control-Request-Headers"))
            XCTAssertEqual(requestBody(request), Data("{}".utf8))
            return response(remote, 201, fields)
        }
        var headers = AuthorRequestHeaders()
        for (name, value) in [
            ("Sec-Fetch-Site", "forged"), ("X-Sample", "one"), ("Accept", "text/plain"),
            ("Content-Type", "application/json"),
            ("x-sample", "two"), ("Authorization", "test"), ("User-Agent", "sample"),
        ] {
            headers.combine(try XCTUnwrap(FetchHeader(name: name, value: value)))
        }
        let result = try await session.fetchScriptStream(
            remote,
            from: document,
            credentials: .include,
            method: .post(Data("{}".utf8)),
            headers: headers
        )
        XCTAssertEqual(result.head.status, 201)
        XCTAssertTrue(result.head.isCORS)
        XCTAssertEqual(methods.withLock { $0 }, ["OPTIONS", "POST"])
    }

    func testScriptFetchMetadataTracksTheLeastTrustedRedirectRelationship() async throws {
        let start = URL(string: "https://app.example.test/start")!
        let related = URL(string: "https://cdn.example.test/next")!
        let remote = URL(string: "https://origin.other.test/bridge")!
        let returned = URL(string: "https://app.example.test/returned")!
        let redirects = [start: related, related: remote, remote: returned]
        let sites = Mutex<[String?]>([])
        StubURLProtocol.handler = { request in
            let url = request.url!
            sites.withLock { $0.append(request.value(forHTTPHeaderField: "Sec-Fetch-Site")) }
            var fields = ["Access-Control-Allow-Origin": "*"]
            guard let next = redirects[url] else { return response(url, 200, fields) }
            fields["Location"] = next.absoluteString
            return response(url, 302, fields)
        }

        _ = try await BrowserSession(configuration: configuration()).fetchForScript(start, from: start)
        XCTAssertEqual(sites.withLock { $0 }, ["same-origin", "same-site", "cross-site", "cross-site"])
    }

    func testRequestHeadersDescribeTheDestination() async throws {
        let page = URL(string: "https://app.example.test/page")!
        let other = URL(string: "https://other.example.org/file")!
        let session = BrowserSession(configuration: configuration())
        let sent = Mutex<[URLRequest]>([])
        StubURLProtocol.handler = { request in
            sent.withLock { $0.append(request) }
            return response(request.url!, 200, [:])
        }
        func headers(_ names: [String]) -> [String?] {
            let request = sent.withLock { $0.removeLast() }
            return names.map { request.value(forHTTPHeaderField: $0) }
        }
        let html = "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8"
        let names = [
            "Accept", "Sec-Fetch-Dest", "Sec-Fetch-Mode", "Sec-Fetch-Site", "Sec-Fetch-User",
            "Upgrade-Insecure-Requests",
        ]
        for (source, site, user) in [
            (NavigationSource.direct, "none", "?1" as String?), (.initiatedBy(other), "cross-site", nil),
            (.initiatedBy(page), "same-origin", nil),
        ] {
            _ = try await session.navigate(to: page, source: source)
            XCTAssertEqual(headers(names), [html, "document", "navigate", site, user, "1"])
        }
        for (destination, accept, mode, upgrade) in [
            (RequestDestination.iframe, html, "navigate", "1" as String?),
            (.image, "image/png,image/svg+xml,image/*;q=0.8,*/*;q=0.5", "no-cors", nil),
            (.style, "text/css,*/*;q=0.1", "no-cors", nil), (.script, "*/*", "no-cors", nil),
        ] {
            _ = try await session.fetch(other, topLevel: page, referrer: page, destination: destination)
            XCTAssertEqual(
                headers(names),
                [accept, destination.rawValue, mode, "cross-site", nil, upgrade]
            )
        }
        let plain = URL(string: "http://plain.example.test/")!
        _ = try await session.navigate(to: plain)
        XCTAssertEqual(headers(names), [html, nil, nil, nil, nil, "1"])
    }

    func testAcceptLanguageListsEachLanguageAfterItsLastRegionalForm() {
        for (tags, expected) in [
            (["en-NO", "nb-NO"], "en-NO,en;q=0.9,nb-NO;q=0.8,nb;q=0.7"),
            (["en-GB", "en-US", "en"], "en-GB,en-US;q=0.9,en;q=0.8"),
            (["fr"], "fr"),
        ] {
            XCTAssertEqual(PreferredLanguages.header(for: PreferredLanguages.expanded(tags)), expected)
        }
    }

    func testScriptFetchMetadataRequiresATrustworthyDestination() async throws {
        let loopback = URL(string: "http://127.0.0.1/data")!
        let plain = URL(string: "http://plain.example.test/data")!
        let session = BrowserSession(configuration: configuration())
        let modes = Mutex<[String?]>([])
        StubURLProtocol.handler = { request in
            let url = request.url!
            modes.withLock { $0.append(request.value(forHTTPHeaderField: "Sec-Fetch-Mode")) }
            XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "*/*")
            XCTAssertEqual(
                request.value(forHTTPHeaderField: "Sec-Fetch-Dest"),
                url == loopback ? "empty" : nil
            )
            XCTAssertEqual(
                request.value(forHTTPHeaderField: "Sec-Fetch-Site"),
                url == loopback ? "same-origin" : nil
            )
            return response(url, 200, [:])
        }
        for mode in [ScriptFetchMode.cors, .sameOrigin, .noCORS] {
            _ = try await session.fetchScriptStream(loopback, from: loopback, fetchMode: mode)
        }
        _ = try await session.fetchForScript(plain, from: plain)
        XCTAssertEqual(modes.withLock { $0 }, ["cors", "same-origin", "no-cors", nil])
    }

    func testFailedCORSPreflightNeverDispatchesTheActualRequest() async throws {
        let document = URL(string: "https://app.example.test/page")!
        let remote = URL(string: "https://api.example.test/data")!
        let origin = "https://app.example.test"
        var headers = AuthorRequestHeaders()
        headers.combine(try XCTUnwrap(FetchHeader(name: "Authorization", value: "test")))
        for (status, allowed, extra, credentials) in [
            (302, "authorization", ["Location": "/elsewhere"], ScriptCredentials.omit),
            (403, "authorization", [:], .omit),
            (200, "*", [:], .omit),
            (200, "authorization, bad value", [:], .omit),
            (200, "authorization", ["Access-Control-Allow-Methods": "bad value"], .omit),
            (200, "authorization", ["Access-Control-Allow-Origin": "null"], .omit),
            (200, "authorization", ["Access-Control-Allow-Credentials": "True"], .include),
            (
                200, "authorization",
                ["Access-Control-Allow-Origin": "*", "Access-Control-Allow-Credentials": "true"], .include
            ),
        ] {
            let methods = Mutex<[String]>([])
            StubURLProtocol.handler = { request in
                methods.withLock { $0.append(request.httpMethod!) }
                let fields = ["Access-Control-Allow-Origin": origin, "Access-Control-Allow-Headers": allowed]
                return response(request.url!, status, fields.merging(extra) { _, new in new })
            }
            do {
                _ = try await BrowserSession(configuration: configuration()).fetchScriptStream(
                    remote,
                    from: document,
                    credentials: credentials,
                    headers: headers
                )
                XCTFail("expected CORS rejection")
            } catch let error as BrowserSessionError {
                XCTAssertEqual(error, .corsRejected)
            }
            XCTAssertEqual(methods.withLock { $0 }, ["OPTIONS"])
        }
    }

    func testCORSChecksTheCombinedRequestHeaderValue() throws {
        let owner = URL(string: "https://app.example.test/")!
        let remote = URL(string: "https://api.example.test/")!
        let part = String(repeating: "a", count: 63)
        for (name, values, safe) in [
            ("Accept", [part, part], true),
            ("Accept", [part, part + "b"], false),
            ("Accept", ["text/plain", "x:y"], false),
            ("Accept-Language", ["en-US, fr;q=0.2"], true),
            ("Content-Language", ["en_US"], false),
            ("Content-Type", ["Text/Plain; charset=UTF-8"], true),
            ("Content-Type", ["application/json", "text/plain"], false),
            ("Content-Type", ["text/plain; charset=\"utf-8\""], false),
            ("Range", ["bytes=01-"], true),
            ("Range", ["bytes=2-1"], false),
            ("Range", ["bytes=-5"], false),
            ("Range", ["bytes=1-2,3-4"], false),
            ("Authorization", ["test"], false),
        ] {
            var headers = AuthorRequestHeaders()
            for value in values {
                headers.combine(try XCTUnwrap(FetchHeader(name: name, value: value)))
            }
            var request = try ScriptRequest(documentURL: owner, credentials: .include, headers: headers)
            let preflight = try request.prepare(for: remote)
            XCTAssertEqual(preflight?.headers, safe ? nil : [name.lowercased()], "\(name) \(values)")
        }
    }

    func testScriptFetchUsesOriginCorsAndCredentialModesAcrossRedirects() async throws {
        let document = URL(string: "https://APP.example.test:443/page")!
        let remote = URL(string: "https://api.other.test/start")!
        let finish = URL(string: "https://api.other.test/finish")!
        let session = BrowserSession(configuration: configuration())
        await session.setDocumentCookie("remote=1; Path=/; SameSite=None; Secure", for: remote)

        StubURLProtocol.handler = { request in
            let url = request.url!
            XCTAssertEqual(request.value(forHTTPHeaderField: "Origin"), "https://app.example.test")
            if url == remote {
                XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
                return response(
                    url,
                    302,
                    [
                        "Location": finish.absoluteString,
                        "Access-Control-Allow-Origin": "https://app.example.test",
                    ]
                )
            }
            return response(
                url,
                200,
                [
                    "Access-Control-Allow-Origin": "https://app.example.test",
                    "Content-Type": "text/plain",
                    "X-Private": "not-exposed",
                    "Access-Control-Expose-Headers": "X-Public",
                    "X-Public": "exposed",
                ],
                Data("ok".utf8)
            )
        }

        let result = try await session.fetchForScript(remote, from: document)
        XCTAssertEqual(result.url, finish)
        XCTAssertTrue(result.redirected && result.isCORS)
        XCTAssertEqual(String(decoding: result.data, as: UTF8.self), "ok")
        XCTAssertEqual(result.headerValues(for: "content-type"), ["text/plain"])
        XCTAssertEqual(result.headerValues(for: "x-public"), ["exposed"])
        XCTAssertEqual(result.headerValues(for: "x-private"), [])
    }

    func testScriptFetchRejectsMissingCorsWildcardCredentialsAndBlockedResponses() async throws {
        let document = URL(string: "https://app.example.test/page")!
        let remote = URL(string: "https://api.other.test/resource")!
        let session = BrowserSession(configuration: configuration())
        await session.setDocumentCookie("remote=1; Path=/; SameSite=None; Secure", for: remote)

        for headers in [
            [:],
            ["Access-Control-Allow-Origin": "*"],
            ["Access-Control-Allow-Origin": "https://elsewhere.example.test"],
        ] {
            StubURLProtocol.handler = { request in
                var fields = headers
                fields["Set-Cookie"] = "applied=1; SameSite=None; Secure; Path=/"
                return response(request.url!, 200, fields)
            }
            do {
                _ = try await session.fetchForScript(remote, from: document, credentials: .include)
                XCTFail("expected CORS rejection")
            } catch let error as BrowserSessionError {
                XCTAssertEqual(error, .corsRejected)
            }
        }

        StubURLProtocol.handler = { request in
            // Credentials apply independently of whether the response can be read.
            XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), "remote=1; applied=1")
            return response(
                request.url!,
                200,
                [
                    "Access-Control-Allow-Origin": "https://app.example.test",
                    "Access-Control-Allow-Credentials": "true",
                    "Set-Cookie": "received=1; Path=/; SameSite=None; Secure",
                ]
            )
        }
        _ = try await session.fetchForScript(remote, from: document, credentials: .include)
        let cookies = await session.documentCookie(for: remote)
        XCTAssertEqual(cookies, "remote=1; applied=1; received=1")

        let denied = ResourceRequestPolicy { $0.path != "/resource" }
        do {
            _ = try await session.fetchForScript(remote, from: document, requestPolicy: denied)
            XCTFail("expected policy rejection")
        } catch let error as BrowserSessionError {
            XCTAssertEqual(error, .policyRejected)
        }

        let credentialRedirect = URL(string: "https://app.example.test/credential-redirect")!
        StubURLProtocol.handler = { request in
            response(request.url!, 302, ["Location": "https://user:secret@bridge.other.test/private"])
        }
        do {
            _ = try await session.fetchForScript(credentialRedirect, from: document)
            XCTFail("expected redirected credentials rejection")
        } catch let error as BrowserSessionError {
            XCTAssertEqual(error, .policyRejected)
        }
    }

    func testScriptFetchDefaultsToSameOriginCredentialsAndOmitDoesNotStoreCookies() async throws {
        let document = URL(string: "https://app.example.test/page")!
        let session = BrowserSession(configuration: configuration())
        await session.setDocumentCookie("existing=1; Path=/", for: document)
        StubURLProtocol.handler = { request in
            if request.url?.path == "/default" {
                XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), "existing=1")
                XCTAssertNil(request.value(forHTTPHeaderField: "Origin"))
            } else {
                XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
            }
            return response(
                request.url!,
                200,
                request.url?.path == "/omit" ? ["Set-Cookie": "ignored=1; Path=/"] : [:]
            )
        }

        let defaultResponse = try await session.fetchForScript(
            URL(string: "https://app.example.test/default")!,
            from: document
        )
        XCTAssertEqual(defaultResponse.headerValues(for: "set-cookie"), [])
        _ = try await session.fetchForScript(
            URL(string: "https://app.example.test/omit")!,
            from: document,
            credentials: .omit
        )
        let cookies = await session.documentCookie(for: document)
        XCTAssertEqual(cookies, "existing=1")
    }

    func testScriptFetchPreservesRedirectTaintAndRejectsMalformedCorsFields() async throws {
        let document = URL(string: "https://app.example.test/page")!
        let start = URL(string: "https://app.example.test/start")!
        let bridge = URL(string: "https://bridge.other.test/hop")!
        let returned = URL(string: "https://app.example.test/returned")!
        let session = BrowserSession(configuration: configuration())
        await session.setDocumentCookie("local=1; Path=/", for: document)
        StubURLProtocol.handler = { request in
            switch request.url! {
            case start:
                XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), "local=1")
                XCTAssertNil(request.value(forHTTPHeaderField: "Origin"))
                return response(start, 302, ["Location": bridge.absoluteString])
            case bridge:
                XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
                XCTAssertEqual(request.value(forHTTPHeaderField: "Origin"), "https://app.example.test")
                return response(
                    bridge,
                    302,
                    [
                        "Location": returned.absoluteString,
                        "Access-Control-Allow-Origin": "https://app.example.test",
                    ]
                )
            case returned:
                XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
                XCTAssertEqual(request.value(forHTTPHeaderField: "Origin"), "null")
                return response(returned, 200, ["Access-Control-Allow-Origin": "null"])
            default:
                return response(request.url!, 500, [:])
            }
        }
        _ = try await session.fetchForScript(start, from: document)

        for headers in [
            ["Access-Control-Allow-Origin": "https://app.example.test, https://app.example.test"],
            [
                "Access-Control-Allow-Origin": "https://app.example.test",
                "Access-Control-Allow-Credentials": "true, true",
            ],
        ] {
            StubURLProtocol.handler = { request in response(request.url!, 200, headers) }
            do {
                _ = try await session.fetchForScript(bridge, from: document, credentials: .include)
                XCTFail("expected malformed CORS rejection")
            } catch let error as BrowserSessionError {
                XCTAssertEqual(error, .corsRejected)
            }
        }

        do {
            _ = try await session.fetchForScript(
                URL(string: "https://user:secret@bridge.other.test/private")!,
                from: document
            )
            XCTFail("expected embedded credentials rejection")
        } catch let error as BrowserSessionError {
            XCTAssertEqual(error, .policyRejected)
        }
    }

    func testScriptIncludeRetainsSameSiteCookieRulesAcrossOrigins() async throws {
        let document = URL(string: "https://app.example.test/page")!
        let target = URL(string: "https://api.example.test/read")!
        let session = BrowserSession(configuration: configuration())
        await session.setDocumentCookie(
            "strict=1; Domain=example.test; Path=/; SameSite=Strict",
            for: document
        )
        StubURLProtocol.handler = { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), "strict=1")
            return response(
                request.url!,
                200,
                [
                    "Access-Control-Allow-Origin": "https://app.example.test",
                    "Access-Control-Allow-Credentials": "true",
                    "Set-Cookie2": "never-exposed=1",
                ]
            )
        }
        let result = try await session.fetchForScript(target, from: document, credentials: .include)
        XCTAssertEqual(result.headerValues(for: "set-cookie2"), [])
        let stored = await session.documentCookie(for: target)
        XCTAssertEqual(stored, "strict=1")
    }

    func testResponseStatusTextFollowsHTTPVersion() async throws {
        XCTAssertEqual(Response.reasonPhrase(for: 200, networkProtocol: "http/1.1"), "OK")
        XCTAssertEqual(Response.reasonPhrase(for: 200, networkProtocol: "HTTP/1.0"), "OK")
        XCTAssertEqual(Response.reasonPhrase(for: 201, networkProtocol: "http/1.1"), "Created")
        XCTAssertEqual(Response.reasonPhrase(for: 404, networkProtocol: "http/1.1"), "Not Found")
        XCTAssertEqual(Response.reasonPhrase(for: 500, networkProtocol: "http/1.1"), "Internal Server Error")
        XCTAssertEqual(Response.reasonPhrase(for: 200, networkProtocol: "h2"), "")
        XCTAssertEqual(Response.reasonPhrase(for: 404, networkProtocol: "h2"), "")
        XCTAssertEqual(Response.reasonPhrase(for: 200, networkProtocol: "h3"), "")
        XCTAssertEqual(Response.reasonPhrase(for: 200, networkProtocol: nil), "")
        XCTAssertEqual(Response.reasonPhrase(for: 200, networkProtocol: "unknown"), "")

        try await withLoopbackServer { line, _, _ in
            if line.hasPrefix("GET /missing ") {
                return ("404 Not Found\r\nContent-Type: text/plain", "missing")
            }
            return ("200 OK\r\nContent-Type: text/plain", "ok")
        } run: { base in
            let session = BrowserSession()
            let ok = try await session.fetchForScript(base.appendingPathComponent("ok"), from: base)
            XCTAssertEqual(ok.status, 200)
            XCTAssertEqual(ok.statusText, "OK")
            let missing = try await session.fetchForScript(base.appendingPathComponent("missing"), from: base)
            XCTAssertEqual(missing.status, 404)
            XCTAssertEqual(missing.statusText, "Not Found")
        }
    }

    private func configuration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        return configuration
    }
}

/// Once yielded, only the test drives further calls to the protocol client.
private struct Delivery: @unchecked Sendable { let transport: StubURLProtocol }

private final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) -> (HTTPURLResponse, Data)?
    typealias Start = @Sendable (StubURLProtocol) -> Void
    typealias Stop = @Sendable () -> Void
    private static let handlers = Mutex<(Handler?, Start?, Stop?)>((nil, nil, nil))
    static var handler: Handler? {
        get { handlers.withLock { $0.0 } }
        set { handlers.withLock { $0.0 = newValue } }
    }
    static var stream: Start? {
        get { handlers.withLock { $0.1 } }
        set { handlers.withLock { $0.1 = newValue } }
    }
    static var stopped: Stop? {
        get { handlers.withLock { $0.2 } }
        set { handlers.withLock { $0.2 = newValue } }
    }
    private let onStop = StubURLProtocol.stopped

    func send(_ status: Int, _ headers: [String: String] = [:]) {
        let (head, _) = response(
            request.url!,
            status,
            headers.merging(["Content-Type": "application/octet-stream"]) { value, _ in value }
        )
        client?.urlProtocol(self, didReceive: head, cacheStoragePolicy: .notAllowed)
    }

    func chunk(_ bytes: Data) { client?.urlProtocol(self, didLoad: bytes) }
    func end() { client?.urlProtocolDidFinishLoading(self) }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        if let stream = Self.stream { return stream(self) }
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        guard let (response, data) = handler(request) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() { onStop?() }
}

private func requestBody(_ request: URLRequest) -> Data? {
    guard let stream = request.httpBodyStream else { return request.httpBody }
    stream.open()
    defer { stream.close() }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 1024)
    while true {
        let count = stream.read(&buffer, maxLength: buffer.count)
        guard count > 0 else { return count == 0 ? data : nil }
        data.append(contentsOf: buffer.prefix(count))
    }
}

private func response(_ url: URL, _ status: Int, _ headers: [String: String], _ data: Data = Data()) -> (
    HTTPURLResponse, Data
) {
    (HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!, data)
}
