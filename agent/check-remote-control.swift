import CoreGraphics
import Foundation
import ImageIO
import Network

// Checks a browser that already runs with --remote-debugging-port, from a separate process.
// It shares no code with Browser, so it also runs against Chrome as a reference:
//
//     swiftc -O agent/check-remote-control.swift -o /tmp/check-remote-control
//     /tmp/check-remote-control 9222
//
// 1. Two tabs at once: discover, create, attach, enable, navigate, load, evaluate, picture, detach, close.
// 2. A page compares itself before, while and after a client is attached.

typealias Object = [String: Any]

struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

func require<T>(_ value: T?, _ what: String) throws -> T {
    guard let value else { throw Failure("Missing \(what)") }
    return value
}

func check(_ condition: Bool, _ what: String) throws {
    guard condition else { throw Failure(what) }
}

/// One connection. Replies are matched by ID, events are kept until somebody waits for them.
actor Client {
    private let task: URLSessionWebSocketTask
    private var nextID = 1
    private var replies: [Int: Object] = [:]
    private var events: [Object] = []
    private var failure: Error?

    init(_ url: URL) {
        task = URLSession.shared.webSocketTask(with: url)
        task.maximumMessageSize = 64 << 20
        task.resume()
        Task { await read() }
    }

    private func read() async {
        do {
            while true {
                guard case .string(let text) = try await task.receive(),
                    let message = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? Object
                else { throw Failure("Unexpected message") }
                if let id = message["id"] as? Int { replies[id] = message } else { events.append(message) }
            }
        } catch { failure = error }
    }

    private func wait<T>(for what: String, _ find: () -> T?) async throws -> T {
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if let found = find() { return found }
            if let failure { throw failure }
            try await Task.sleep(for: .milliseconds(2))
        }
        throw Failure("Timed out waiting for \(what)")
    }

    func reply(_ method: String, _ params: Object = [:], session: String? = nil) async throws -> Object {
        let id = nextID
        nextID += 1
        var message: Object = ["id": id, "method": method, "params": params]
        message["sessionId"] = session
        let data = try JSONSerialization.data(withJSONObject: message)
        try await task.send(.string(String(decoding: data, as: UTF8.self)))
        return try await wait(for: method) { replies.removeValue(forKey: id) }
    }

    @discardableResult
    func send(_ method: String, _ params: Object = [:], session: String? = nil) async throws -> Object {
        let reply = try await reply(method, params, session: session)
        if let error = reply["error"] { throw Failure("\(method): \(error)") }
        return try require(reply["result"] as? Object, "result of \(method)")
    }

    func event(_ method: String, session: String) async throws -> Object {
        try await wait(for: method) {
            events.firstIndex { $0["method"] as? String == method && $0["sessionId"] as? String == session }
                .map { events.remove(at: $0)["params"] as? Object ?? [:] }
        }
    }

    func close() { task.cancel(with: .normalClosure, reason: nil) }
}

/// Serves the test pages and keeps what the page reports about itself.
final class Pages: @unchecked Sendable {
    static let colors = [(255, 0, 0), (0, 0, 255)]
    private let listener = try! NWListener(using: .tcp, on: .any)
    private let lock = NSLock()
    private var last: (headers: String, body: String)?
    var port: UInt16 { listener.port?.rawValue ?? 0 }

    func start() async throws {
        listener.newConnectionHandler = { [self] connection in
            connection.start(queue: .global())
            receive(connection, Data())
        }
        listener.start(queue: .global())
        for _ in 0..<200 where port == 0 { try await Task.sleep(for: .milliseconds(10)) }
        try check(port != 0, "The page server did not start")
    }

    /// The next report that the page makes from now on.
    func report() async throws -> (headers: String, body: String) {
        lock.withLock { last = nil }
        for _ in 0..<500 {
            if let report = lock.withLock({ last }) { return report }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw Failure("The page does not report")
    }

    private func receive(_ connection: NWConnection, _ data: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) {
            [self] more, _, done, error in
            let data = data + (more ?? Data())
            let text = String(decoding: data, as: UTF8.self)
            guard let end = text.range(of: "\r\n\r\n") else {
                if done || error != nil { connection.cancel() } else { receive(connection, data) }
                return
            }
            let head = text[..<end.lowerBound].components(separatedBy: "\r\n")
            let body = text[end.upperBound...]
            let length =
                head.compactMap { line -> Int? in
                    let parts = line.split(separator: ":", maxSplits: 1)
                    return parts.first?.lowercased() == "content-length"
                        ? Int(parts[1].trimmingCharacters(in: .whitespaces)) : nil
                }.first ?? 0
            guard body.utf8.count >= length else { return receive(connection, data) }
            let path = head[0].split(separator: " ").dropFirst().first.map(String.init) ?? "/"
            if path == "/report" {
                let headers = head.dropFirst().filter { !$0.lowercased().hasPrefix("content-length") }
                lock.withLock { last = (headers.sorted().joined(separator: "\n"), String(body)) }
            }
            let page = Data(Self.page(path).utf8)
            let answer =
                "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: \(page.count)\r\nConnection: close\r\n\r\n"
            connection.send(
                content: Data(answer.utf8) + page,
                completion: .contentProcessed { _ in connection.cancel() }
            )
        }
    }

    private static func page(_ path: String) -> String {
        if let index = Int(path.dropFirst()), colors.indices.contains(index) {
            let color = colors[index]
            return
                "<title>Page \(index)</title><body style='margin:0;background:rgb(\(color.0),\(color.1),\(color.2))'>"
        }
        guard path == "/observe" else { return "" }
        return """
            <title>Observe</title><body><p id="p">Text</p><input autofocus><script>
            let changes = 0, reads = 0, logs = 0, focus = 0;
            Object.defineProperty(window, 'probe', { enumerable: true, get() { reads++; return 1; } });
            const watched = { get secret() { reads++; return 1; } };
            console.log(watched);
            for (const name of ['log', 'error', 'debug']) {
              const old = console[name];
              console[name] = (...all) => { logs++; old.apply(console, all); };
            }
            for (const name of ['focus', 'blur', 'visibilitychange', 'resize']) addEventListener(name, () => focus++, true);
            new MutationObserver(all => changes += all.length)
              .observe(document, { subtree: true, childList: true, attributes: true, characterData: true });
            const describe = object => {
              const all = {};
              for (let o = object; o && o !== Object.prototype; o = Object.getPrototypeOf(o))
                for (const key of Reflect.ownKeys(o)) {
                  const d = Object.getOwnPropertyDescriptor(o, key);
                  all[String(key)] ??= [d.enumerable, d.configurable, d.writable, String(d.get ?? '')].join();
                }
              return all;
            };
            const report = () => JSON.stringify({
              changes, reads, logs, focus, focused: document.hasFocus(), visible: document.visibilityState,
              size: [innerWidth, innerHeight, outerWidth, outerHeight, devicePixelRatio, scrollY],
              agent: navigator.userAgent, webdriver: String(navigator.webdriver),
              html: document.documentElement.outerHTML.length, active: document.activeElement?.tagName,
              window: describe(window), navigator: describe(navigator)
            });
            setInterval(() => fetch('/report', { method: 'POST', body: report() }), 100);
            </script>
            """
    }
}

func colors(of png: Data, width: Int, height: Int) throws -> Set<[Int]> {
    let source = try require(CGImageSourceCreateWithData(png as CFData, nil), "PNG")
    let image = try require(CGImageSourceCreateImageAtIndex(source, 0, nil), "picture")
    try check(
        image.width == width && image.height == height,
        "The picture is \(image.width) × \(image.height)"
    )
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    try bytes.withUnsafeMutableBytes {
        let context = try require(
            CGContext(
                data: $0.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ),
            "bitmap"
        )
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    }
    return Set(stride(from: 0, to: bytes.count, by: 4).map { bytes[$0..<$0 + 3].map(Int.init) })
}

func fetch(_ address: String, method: String = "GET") async throws -> Any {
    var request = URLRequest(url: try require(URL(string: address), "address"))
    request.httpMethod = method
    return try JSONSerialization.jsonObject(with: try await URLSession.shared.data(for: request).0)
}

func visit(_ index: Int, _ client: Client, _ pages: Pages) async throws {
    let (width, height) = (200 + index * 20, 100)
    let target = try require(
        try await client.send("Target.createTarget", ["url": "about:blank"])["targetId"] as? String,
        "targetId"
    )
    let attached = try await client.send("Target.attachToTarget", ["targetId": target, "flatten": true])
    let session = try require(attached["sessionId"] as? String, "sessionId")
    for domain in ["Page", "Runtime"] { try await client.send("\(domain).enable", session: session) }
    let size: Object = ["width": width, "height": height, "deviceScaleFactor": 1, "mobile": false]
    try await client.send("Emulation.setDeviceMetricsOverride", size, session: session)
    let address = "http://127.0.0.1:\(pages.port)/\(index)"
    let navigated = try await client.send("Page.navigate", ["url": address], session: session)
    try check(navigated["frameId"] as? String == target, "The frame ID is not the target ID")
    _ = try await client.event("Page.loadEventFired", session: session)
    let change = "document.body.append('changed'); document.body.textContent + document.title + innerWidth"
    let evaluated = try await client.send(
        "Runtime.evaluate",
        ["expression": change, "returnByValue": true],
        session: session
    )
    let value = (evaluated["result"] as? Object)?["value"] as? String
    try check(value == "changedPage \(index)\(width)", "Evaluated \(value ?? "nothing")")
    try await client.send(
        "Runtime.evaluate",
        ["expression": "document.body.textContent = ''"],
        session: session
    )
    let picture = try await client.send("Page.captureScreenshot", ["format": "png"], session: session)
    let png = try require((picture["data"] as? String).flatMap { Data(base64Encoded: $0) }, "picture data")
    let color = Pages.colors[index]
    let seen = try colors(of: png, width: width, height: height)
    try check(seen == [[color.0, color.1, color.2]], "Tab \(index) has the colors \(seen)")
    try await client.send("Target.detachFromTarget", ["sessionId": session])
    let refused = try await client.reply("Runtime.evaluate", ["expression": "1"], session: session)
    try check(refused["error"] != nil, "A detached session still answers")
    try await client.send("Target.closeTarget", ["targetId": target])
}

/// The names of the values that differ.
func differences(_ a: (headers: String, body: String), _ b: (headers: String, body: String)) throws
    -> [String]
{
    let parsed = try [a, b].map {
        try require(try JSONSerialization.jsonObject(with: Data($0.body.utf8)) as? NSDictionary, "report")
    }
    var names = parsed[0].allKeys.compactMap { $0 as? String }.filter { name in
        !(parsed[0][name] as! NSObject).isEqual(parsed[1][name])
    }.map { "\($0): \(parsed[0][$0]!) → \(parsed[1][$0]!)".prefix(200).description }
    if a.headers != b.headers { names.append("request headers") }
    return names
}

guard CommandLine.arguments.count == 2, let port = UInt16(CommandLine.arguments[1]) else {
    print("usage: check-remote-control <port>")
    exit(2)
}
do {
    let base = "http://127.0.0.1:\(port)"
    let version = try require(try await fetch("\(base)/json/version") as? Object, "version")
    print(version["Browser"] ?? "?", version["Protocol-Version"] ?? "?")
    let socket = try require(
        (version["webSocketDebuggerUrl"] as? String).flatMap(URL.init),
        "browser address"
    )
    let pages = Pages()
    try await pages.start()

    let client = Client(socket)
    let start = ContinuousClock.now
    async let first: Void = visit(0, client, pages)
    async let second: Void = visit(1, client, pages)
    _ = try await (first, second)
    let unknown = try await client.reply("Nothing.here")
    let code = (unknown["error"] as? Object)?["code"] as? Int
    try check(code == -32601, "An unknown method answers \(unknown)")
    await client.close()
    print("Round trip in two tabs: passed in \(start.duration(to: .now))")

    // Opened over HTTP, so no client is attached.
    let address = "\(base)/json/new?http://127.0.0.1:\(pages.port)/observe"
    let opened = try require(try await fetch(address, method: "PUT") as? Object, "new tab")
    let id = try require(opened["id"] as? String, "tab ID")
    try await Task.sleep(for: .seconds(1))
    let before = try await pages.report()
    let observer = Client(socket)
    let attached = try await observer.send("Target.attachToTarget", ["targetId": id, "flatten": true])
    let session = try require(attached["sessionId"] as? String, "sessionId")
    let domains = ["Page", "Runtime", "DOM", "Network", "Log", "Accessibility"]
    for domain in domains { try await observer.send("\(domain).enable", session: session) }
    try await observer.send("Page.setLifecycleEventsEnabled", ["enabled": true], session: session)
    try await Task.sleep(for: .milliseconds(500))
    let during = try await pages.report()
    for domain in domains { try await observer.send("\(domain).disable", session: session) }
    await observer.close()
    try await Task.sleep(for: .milliseconds(500))
    let after = try await pages.report()
    _ = try? await fetch("\(base)/json/close/\(id)")
    let changes = try differences(before, during) + differences(before, after)
    print(changes.isEmpty ? "Attaching: the page sees nothing" : "Attaching: the page sees \(changes)")
    exit(changes.isEmpty ? 0 : 1)
} catch {
    print("Failed: \(error)")
    exit(1)
}
