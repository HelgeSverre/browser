import DOM
import Foundation
import JavaScript
import Networking

/// One document-realm request. Only the filtered head and charged body chunks
/// reach this object. ScriptFetches owns scheduling and the underlying transfer.
/// POST accepts null or UTF-8 text up to the Fetch request limit. Cross-origin
/// POST, upload events, binary, form, stream and document uploads are unsupported.
final class ScriptXMLHttpRequest {
    private enum State: Int { case unsent, opened, headersReceived, loading, done }

    private weak var bridge: ScriptBridge?
    private weak var object: JSObject?
    private var state = State.unsent
    private var method = FetchMethod.get
    private var headers = AuthorRequestHeaders()
    private var url: URL?
    private var withCredentials = false
    private var responseType = ""
    private var sending = false
    private var transfer: (id: Int, start: ContinuousClock.Instant)?
    private var timeout: UInt32 = 0 {
        didSet { updateDeadline() }
    }
    private var generation = 0
    private var head: Response?
    private var decoder = TextEncodingInstaller.DecoderState(fatal: false, ignoreBOM: false)
    private var text = ""
    private var loaded = 0
    private var total = 0
    private var lastProgress: ContinuousClock.Instant?

    private init(bridge: ScriptBridge, object: JSObject) {
        self.bridge = bridge
        self.object = object
    }

    static func install(in bridge: ScriptBridge) {
        let context = bridge.context
        let prototype = context.installHostInterface(
            "XMLHttpRequestEventTarget",
            inheriting: bridge.events.targetPrototype
        )
        // The public host state is the ordinary EventTarget used by dispatch.
        let slot = JSHostSlot("request")
        let interface = context.installHostInterface("XMLHttpRequest", length: 0, inheriting: prototype) {
            [weak bridge] object, _ in
            guard let bridge else { throw JSError.host("Document closed") }
            let storage = try bridge.context.makeObject()
            storage.hostState = ScriptXMLHttpRequest(bridge: bridge, object: object)
            slot[object] = .object(storage)
            let target = DOMEventTarget()
            object.hostState = target
            for type in [
                "readystatechange", "loadstart", "progress", "abort", "error", "timeout", "load", "loadend",
            ] {
                bridge.eventListeners.installHandler(type, on: object, target: target)
            }
        }
        func request(_ receiver: JSValue) throws -> ScriptXMLHttpRequest {
            guard case .object(let object) = receiver, case .object(let storage) = slot[object],
                let request = storage.hostState as? ScriptXMLHttpRequest
            else {
                throw JSError.type("Expected an XMLHttpRequest")
            }
            return request
        }
        for (index, name) in ["UNSENT", "OPENED", "HEADERS_RECEIVED", "LOADING", "DONE"].enumerated() {
            let value = JSValue.number(Double(index))
            interface.prototype.defineConstant(name, value: value)
            if case .object(let constructor) = interface.prototype["constructor"] {
                constructor.defineConstant(name, value: value)
            }
        }
        interface.getter("readyState") { .number(Double(try request($0).state.rawValue)) }
        interface.getter("status") { .number(Double(try request($0).head?.status ?? 0)) }
        // URLSession does not expose a reason phrase.
        interface.getter("statusText") {
            _ = try request($0)
            return .string("")
        }
        interface.getter("responseURL") {
            let url = try request($0).head?.url.absoluteString ?? ""
            return .string(String(url.prefix { $0 != "#" }))
        }
        for name in ["response", "responseText"] {
            interface.getter(name) { .string(try request($0).text) }
        }
        interface.accessor(
            "withCredentials",
            get: { .boolean(try request($0).withCredentials) },
            set: {
                receiver,
                value in
                let xhr = try request(receiver)
                guard (xhr.state == .unsent || xhr.state == .opened) && !xhr.sending else {
                    throw JSHostException("InvalidStateError", "Cannot change credentials during a request")
                }
                xhr.withCredentials = value.isTruthy
            }
        )
        interface.accessor(
            "responseType",
            get: { .string(try request($0).responseType) },
            set: {
                [weak context] receiver, value in
                let xhr = try request(receiver)
                let type = try context?.string(value) ?? ""
                guard xhr.state != .loading && xhr.state != .done else {
                    throw JSHostException("InvalidStateError", "Response already loading")
                }
                guard type == "" || type == "text" else {
                    throw JSHostException("NotSupportedError", "Only text responses are supported")
                }
                xhr.responseType = type
            }
        )
        interface.accessor(
            "timeout",
            get: { .number(Double(try request($0).timeout)) },
            set: { [weak context] receiver, value in
                let xhr = try request(receiver)
                guard let context else { return }
                xhr.timeout = UInt32(bitPattern: try context.int32(value))
            }
        )
        interface.method("open", length: 2) { receiver, arguments in
            try request(receiver).open(arguments)
            return .undefined
        }
        interface.method("setRequestHeader", length: 2) { [weak context] receiver, arguments in
            let xhr = try request(receiver)
            guard let context, arguments.count >= 2 else {
                throw JSError.type("Missing header name or value")
            }
            let name = try context.string(arguments[0])
            try ScriptHeaders.validateByteString(name)
            let value = try context.string(arguments[1])
            try ScriptHeaders.validateByteString(value)
            guard xhr.state == .opened, !xhr.sending else {
                throw JSHostException("InvalidStateError", "Cannot set request headers in this state")
            }
            guard let header = FetchHeader(name: name, value: value) else {
                throw JSHostException("SyntaxError", "Invalid request header")
            }
            guard xhr.headers.combine(header) else {
                throw JSHostException("QuotaExceededError", "Request header capacity exceeded")
            }
            return .undefined
        }
        interface.method("send", length: 0) { receiver, arguments in
            try request(receiver).send(arguments.first ?? .null)
            return .undefined
        }
        interface.method("abort", length: 0) { receiver, _ in
            try request(receiver).abort()
            return .undefined
        }
        interface.method("getResponseHeader", length: 1) { [weak context] receiver, arguments in
            let xhr = try request(receiver)
            guard let context, let first = arguments.first else { throw JSError.type("Missing header name") }
            let name = try context.string(first)
            try ScriptHeaders.validateByteString(name)
            guard let values = xhr.head?.headers[name.lowercased()] else { return .null }
            return .string(values.joined(separator: ", "))
        }
        interface.method("getAllResponseHeaders", length: 0) { receiver, _ in
            let fields = try request(receiver).head?.headers ?? [:]
            let sorted = fields.sorted { $0.key.uppercased() < $1.key.uppercased() }
            return .string(sorted.map { "\($0.key): \($0.value.joined(separator: ", "))\r\n" }.joined())
        }
    }

    private func open(_ arguments: [JSValue]) throws {
        guard arguments.count >= 2, let bridge else { throw JSError.type("Missing method or URL") }
        let name = try bridge.context.string(arguments[0])
        try ScriptHeaders.validateByteString(name)
        let address = try bridge.context.string(arguments[1])
        guard FetchHeader.isToken(name) else { throw JSHostException("SyntaxError", "Invalid method") }
        guard let normalized = FetchMethod.normalized(name) else {
            throw JSHostException("SecurityError", "Forbidden method")
        }
        guard let method = FetchMethod(normalized) else {
            throw JSHostException("NotSupportedError", "Unsupported request method")
        }
        guard let parsed = try? ScriptRequest.parse(address, base: bridge.documentBaseURL),
            let url = URL(string: parsed.href)
        else { throw JSHostException("SyntaxError", "Invalid request URL") }
        guard arguments.count < 3 || arguments[2].isTruthy else {
            throw JSHostException("InvalidAccessError", "Synchronous requests are unavailable")
        }
        guard url.isWebAddress, url.user == nil, url.password == nil,
            arguments.dropFirst(3).prefix(2).allSatisfy({ value in
                switch value {
                case .null, .undefined: true
                default: false
                }
            })
        else { throw JSHostException("NotSupportedError", "Expected HTTP(S) without URL credentials") }

        cancelTransfer()
        clearResponse()
        self.url = url
        self.method = method
        headers = AuthorRequestHeaders()
        if state != .opened { try change(to: .opened) }
    }

    private func textBody(_ input: JSValue, in bridge: ScriptBridge) throws -> String? {
        guard case .post = method else { return nil }
        let unsupported = JSHostException("NotSupportedError", "Only text request bodies are supported")
        if case .object(let object) = input, (object.hostState as? Node)?.tag == "#document" {
            throw unsupported
        }
        guard bridge.fetches.streams?.contains(input) != true else { throw unsupported }
        guard let body = try ScriptBodyInit(input, in: bridge.context) else { return nil }
        guard case .text(let text) = body else { throw unsupported }
        return text
    }

    private func send(_ input: JSValue) throws {
        guard let bridge else { throw JSError.host("Document closed") }
        // Conversion can run script, including another open() or send().
        let body = try textBody(input, in: bridge)
        guard state == .opened, !sending, let url, let object else {
            throw JSHostException("InvalidStateError", "Request is not open or has already been sent")
        }
        var outgoing = method
        var fields = headers
        if case .post = method, let body {
            outgoing = .post(
                try ScriptBodyInit.encode(body, byteLimit: bridge.context.maximumBufferSourceByteLength)
            )
            guard fields.prepareTextBody() else {
                throw JSHostException("QuotaExceededError", "Request header capacity exceeded")
            }
        }
        let current = generation
        sending = true
        try fire("loadstart")
        // A loadstart handler can abort, reopen and send again before returning.
        guard generation == current, sending else { return }
        let client = bridge.location.url
        do {
            let id = try bridge.fetches.enqueue(
                .stream { [object] update in
                    try withExtendedLifetime(object) { try self.receive(update, generation: current) }
                },
                url: url,
                client: client,
                referrer: RequestReferrer(client, policy: bridge.policy.referrerPolicy),
                method: outgoing,
                headers: fields,
                credentials: withCredentials ? .include : .sameOrigin,
                policy: bridge.policy,
                now: bridge.timers.now,
                context: bridge.context
            )
            transfer = (id, bridge.timers.now())
            updateDeadline()
        } catch {
            sending = false
            throw error
        }
    }

    private func updateDeadline() {
        guard let transfer, let bridge else { return }
        let deadline = timeout == 0 ? nil : transfer.start + .milliseconds(Int64(timeout))
        bridge.fetches.setDeadline(deadline, for: transfer.id, now: bridge.timers.now())
    }

    private func cancelTransfer() {
        generation &+= 1
        if let transfer { bridge?.fetches.cancel(transfer.id) }
        transfer = nil
        sending = false
    }

    private func clearResponse() {
        head = nil
        decoder = TextEncodingInstaller.DecoderState(fatal: false, ignoreBOM: false)
        text = ""
        loaded = 0
        total = 0
        lastProgress = nil
    }

    private func abort() throws {
        let active = sending
        cancelTransfer()
        if active { try finish("abort") }
        // The error events may have opened another request.
        if state == .done {
            clearResponse()
            state = .unsent
        }
    }

    private func change(to next: State) throws {
        state = next
        if let object { try bridge?.events.dispatch(DOMEvent(type: "readystatechange"), on: object) }
    }

    private func fire(_ type: String) throws {
        guard let object else { return }
        try bridge?.events.dispatchProgress(type, on: object, loaded: loaded, total: total)
    }

    private func finish(_ event: String) throws {
        if event != "load" { clearResponse() }
        sending = false
        transfer = nil
        // The terminal events describe this transfer even if a handler calls open().
        let sent = loaded
        let length = total
        try change(to: .done)
        guard let object else { return }
        for type in [event, "loadend"] {
            try bridge?.events.dispatchProgress(type, on: object, loaded: sent, total: length)
        }
    }

    private func receive(_ update: ScriptFetches.Update, generation current: Int) throws {
        guard generation == current, sending, let bridge else { return }
        switch update {
        case .headers(let response):
            head = response
            if let field = response.headers["content-length"]?.first,
                field.utf8.allSatisfy({ (48...57).contains($0) })
            {
                total = Int(field) ?? 0
            }
            try change(to: .headersReceived)
        case .bytes(let bytes):
            if case .head = method { return }
            guard let head, ![101, 103, 204, 205, 304].contains(head.status) else { return }
            loaded += bytes.count
            text += try TextEncodingInstaller.decode(Array(bytes), state: decoder, stream: true)
            let now = bridge.timers.now()
            if let lastProgress, now - lastProgress < .milliseconds(50) { return }
            lastProgress = now
            try change(to: .loading)
            if generation == current, sending { try fire("progress") }
        case .complete:
            text += try TextEncodingInstaller.decode([], state: decoder, stream: false)
            try fire("progress")
            if generation == current, sending { try finish("load") }
        case .failure:
            try finish("error")
        case .timeout:
            try finish("timeout")
        }
    }
}
