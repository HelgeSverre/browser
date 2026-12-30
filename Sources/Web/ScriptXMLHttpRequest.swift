import DOM
import Foundation
import HTML
import JavaScript
import Networking

/// XMLHttpRequestUpload, and the part that it shares with XMLHttpRequest.
class ScriptXMLHttpRequestEventTarget: ScriptEventTarget {
    let target = DOMEventTarget()
    let listeners: ScriptEventListeners

    init(events: EventInterfaces) {
        listeners = events.listeners.forSingleTarget()
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        listeners.visitReferences(&graph)
    }
}

/// The realm's Fetch queue supplies filtered headers and body chunks and
/// cancels outstanding transfers when the document or worker closes.
final class ScriptXMLHttpRequest: ScriptXMLHttpRequestEventTarget {
    private enum State: Int { case unsent, opened, headersReceived, loading, done }
    private enum ResponseType: String {
        case empty = ""
        case text
        case arrayBuffer = "arraybuffer"
        case blob, json, document

        var isText: Bool { self == .empty || self == .text }
        var supportsDocument: Bool { self == .empty || self == .document }
    }

    /// A request body that the upload object observes until its last byte is sent or the request fails.
    private struct Upload {
        let length: Int
        var progress = RequestBodyProgress()
        var lastEvent: ContinuousClock.Instant?
    }

    private enum RequestBody {
        case document(data: Data, contentType: String)
        case standard(ScriptBodyInit)
    }

    private let settings: () -> ScriptRequest.Settings
    private weak var context: JSContext?
    private weak var fetches: ScriptFetches?
    private weak var object: JSObject?
    /// Created when script first reads `upload`. Until then nothing can listen to it.
    private var uploadObject: JSObject?
    private var state = State.unsent
    private var method = FetchMethod.get
    private var headers = AuthorRequestHeaders()
    private var url: URL?
    private var withCredentials = false
    private var responseType = ResponseType.empty
    private var sending = false
    private var upload: Upload?
    private var transfer: (id: Int, start: ContinuousClock.Instant)?
    private var timeout: UInt32 = 0 {
        didSet { updateDeadline() }
    }
    private var generation = 0
    private var head: Response?
    private enum TextDecoder {
        case streaming(TextEncodingInstaller.DecoderState)
        case replacement
    }
    private var decoder: TextDecoder?
    private var overrideCharset: String?
    private var text = ""
    private var bytes = Data()
    private var cachedResponse: JSValue?
    private var cachedDocument: JSValue?
    private var overrideMIME: String?
    private var loaded = 0
    private var total = 0
    private var lastProgress: ContinuousClock.Instant?

    private init(
        in context: JSContext,
        object: JSObject,
        events: EventInterfaces,
        fetches: ScriptFetches,
        settings: @escaping () -> ScriptRequest.Settings
    ) {
        self.context = context
        self.object = object
        self.fetches = fetches
        self.settings = settings
        super.init(events: events)
    }

    override func visitReferences(_ graph: inout JSReferenceGraph) {
        super.visitReferences(&graph)
        if let uploadObject { graph.visit(.object(uploadObject)) }
        if let cachedResponse { graph.visit(cachedResponse) }
        if let cachedDocument { graph.visit(cachedDocument) }
    }

    static func install(
        in context: JSContext,
        events: EventInterfaces,
        fetches: ScriptFetches,
        isWindow: Bool,
        settings: @escaping () -> ScriptRequest.Settings
    ) {
        func request(_ receiver: JSValue) throws -> ScriptXMLHttpRequest {
            guard case .object(let object) = receiver, let request = object.hostState as? ScriptXMLHttpRequest
            else { throw JSError.type("Expected an XMLHttpRequest") }
            return request
        }
        let prototype = context.installHostInterface(
            "XMLHttpRequestEventTarget",
            inheriting: events.targetPrototype
        ) { target in
            target.eventHandlers(
                ["loadstart", "progress", "abort", "error", "timeout", "load", "loadend"]
            ) { receiver in
                guard case .object(let object) = receiver,
                    let target = object.hostState as? ScriptXMLHttpRequestEventTarget
                else { throw JSError.type("Expected an XMLHttpRequestEventTarget") }
                return target
            }
        }
        let uploadPrototype = context.installHostInterface("XMLHttpRequestUpload", inheriting: prototype)
        let interface = context.installHostInterface("XMLHttpRequest", length: 0, inheriting: prototype) {
            [weak context, weak events, weak fetches] object, _ in
            guard let context, let events, let fetches else { throw JSError.host("Context closed") }
            object.hostState = ScriptXMLHttpRequest(
                in: context,
                object: object,
                events: events,
                fetches: fetches,
                settings: settings
            )
        }
        interface.eventHandlers(["readystatechange"], request)
        interface.defineConstants(
            ["UNSENT", "OPENED", "HEADERS_RECEIVED", "LOADING", "DONE"].enumerated().map {
                ($1, .number(Double($0)))
            }
        )
        interface.getter("readyState") { .number(Double(try request($0).state.rawValue)) }
        interface.getter("upload") { [weak context, weak events] receiver in
            let xhr = try request(receiver)
            if let upload = xhr.uploadObject { return .object(upload) }
            guard let context, let events else { throw JSError.host("Context closed") }
            let upload = context.makeHostObject(prototype: uploadPrototype)
            upload.hostState = ScriptXMLHttpRequestEventTarget(events: events)
            xhr.uploadObject = upload
            return .object(upload)
        }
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
        interface.getter("response") { try request($0).response() }
        interface.getter("responseText") { receiver in
            let xhr = try request(receiver)
            guard xhr.responseType.isText else {
                throw JSHostException("InvalidStateError", "Expected a text response")
            }
            return .string(xhr.text)
        }
        if isWindow {
            interface.getter("responseXML") { receiver in
                let xhr = try request(receiver)
                guard xhr.responseType.supportsDocument else {
                    throw JSHostException("InvalidStateError", "Expected a document response")
                }
                return xhr.documentResponse()
            }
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
            get: { .string(try request($0).responseType.rawValue) },
            set: {
                [weak context] receiver, value in
                let xhr = try request(receiver)
                guard let context, let type = ResponseType(rawValue: try context.string(value)) else {
                    return
                }
                if type == .document && !isWindow { return }
                guard xhr.state != .loading && xhr.state != .done else {
                    throw JSHostException("InvalidStateError", "Response already loading")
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
            xhr.headers.combine(header)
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
        interface.method("overrideMimeType", length: 1) { [weak context] receiver, arguments in
            let xhr = try request(receiver)
            guard let context, let first = arguments.first else { throw JSError.type("Missing MIME type") }
            guard xhr.state != .loading && xhr.state != .done else {
                throw JSHostException("InvalidStateError", "Cannot override MIME type while loading or done")
            }
            let raw = try context.string(first)
            // The XHR standard substitutes application/octet-stream when MIME parsing fails.
            // Keep the serialized value, including parameters, so Blob.type observes the override.
            let serialized = Response.serializedMediaType(raw)
            xhr.overrideMIME = serialized.isEmpty ? "application/octet-stream" : serialized
            xhr.overrideCharset = Response.mediaType([xhr.overrideMIME ?? "application/octet-stream"]).charset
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
            // XHR retains this legacy ASCII-uppercase comparison for web compatibility.
            let sorted = fields.sorted { $0.key.uppercased() < $1.key.uppercased() }
            return .string(sorted.map { "\($0.key): \($0.value.joined(separator: ", "))\r\n" }.joined())
        }
    }

    /// Text is readable during loading. Other types produce one object per
    /// completed response, even after script transfers its ArrayBuffer.
    private func response() throws -> JSValue {
        if responseType.isText { return .string(text) }
        guard state == .done, let head, let context else { return .null }
        if let cachedResponse { return cachedResponse }

        let value: JSValue
        switch responseType {
        case .arrayBuffer:
            value = try context.makeArrayBuffer(copying: Array(bytes))
        case .blob:
            guard let prototype = fetches?.bodyPrototypes?.blob else { return .null }
            let type =
                overrideMIME
                ?? Response.serializedMediaType(head.headers["content-type"]?.joined(separator: ", "))
            value = ScriptBlob.value(
                bytes: bytes,
                type: type.isEmpty ? "text/xml" : type,
                prototype: prototype,
                in: context
            )
        case .json:
            do {
                value = try context.parseJSON(ScriptBodyInit.decodeText(bytes))
            } catch JSError.syntax {
                value = .null
            }
        case .document:
            return documentResponse()
        case .empty, .text:
            return .null
        }
        cachedResponse = value
        bytes = Data()
        return value
    }

    private func documentResponse() -> JSValue {
        guard state == .done, let head, let fetches else { return .null }
        if let cachedDocument { return cachedDocument }
        let headerMIME = head.headers["content-type"].flatMap { Response.mediaType($0).essence }
        let overrideEssence = overrideMIME.flatMap { Response.mediaType([$0]).essence }
        let resolvedMIME = overrideEssence ?? headerMIME ?? ""
        let finalMIME = resolvedMIME.isEmpty ? "text/xml" : resolvedMIME
        let isXML = finalMIME == "text/xml" || finalMIME == "application/xml" || finalMIME.hasSuffix("+xml")
        let isHTML = finalMIME == "text/html" && responseType == .document
        guard isXML || isHTML else {
            cachedDocument = .null
            if responseType == .document { bytes = Data() }
            return .null
        }
        let sourceData = responseType == .empty ? Data(text.utf8) : bytes
        let value = fetches.parseDocument?(sourceData, finalMIME, head.url) ?? .null
        cachedDocument = value
        if responseType == .document { bytes = Data() }
        return value
    }

    private func open(_ arguments: [JSValue]) throws {
        guard arguments.count >= 2, let context else { throw JSError.type("Missing method or URL") }
        let name = try context.string(arguments[0])
        try ScriptHeaders.validateByteString(name)
        let address = try context.string(arguments[1])
        guard FetchHeader.isToken(name) else { throw JSHostException("SyntaxError", "Invalid method") }
        guard let method = FetchMethod(name) else {
            throw JSHostException("SecurityError", "Forbidden method")
        }
        guard let parsed = try? ScriptRequest.parse(address, base: settings().base()),
            let url = URL(string: String(parsed.href.prefix { $0 != "#" }))
        else { throw JSHostException("SyntaxError", "Invalid request URL") }
        guard arguments.count < 3 || arguments[2].isTruthy else {
            throw JSHostException("InvalidAccessError", "Synchronous requests are unavailable")
        }
        guard url.isWebAddress || url.scheme == "data", url.user == nil, url.password == nil,
            arguments.dropFirst(3).prefix(2).allSatisfy({ value in
                switch value {
                case .null, .undefined: true
                default: false
                }
            })
        else {
            throw JSHostException("NotSupportedError", "Expected HTTP(S) or data URL without credentials")
        }

        cancelTransfer()
        clearResponse()
        upload = nil
        self.url = url
        self.method = method
        headers = AuthorRequestHeaders()
        if state != .opened { try change(to: .opened) }
    }

    private func requestBody(_ input: JSValue, in context: JSContext) throws -> RequestBody? {
        if case .object(let object) = input, let document = object.hostState as? Node,
            document.tag == "#document"
        {
            guard method.allowsBody else { return nil }
            let markup: String
            let contentType: String
            if document.isHTMLDocument {
                markup = try HTMLSerializer.serialize(document, includingElement: false)
                contentType = "text/html;charset=UTF-8"
            } else {
                markup = try XMLSerializer().serializeToString(document).text
                contentType = "application/xml;charset=UTF-8"
            }
            return .document(data: Data(markup.utf8), contentType: contentType)
        }
        // This conversion can run author code, which can call open() and change the method.
        // Defer extracting bytes until send() has rechecked the resulting request state.
        return try ScriptBodyInit(input, in: context).map(RequestBody.standard)
    }

    private func send(_ input: JSValue) throws {
        guard let context, let fetches else { throw JSError.host("Context closed") }
        // Conversion can run script, including another open() or send().
        let body = try requestBody(input, in: context)
        guard state == .opened, !sending, let url, let object else {
            throw JSHostException("InvalidStateError", "Request is not open or has already been sent")
        }
        var outgoing = method
        var fields = headers
        var upload: Upload?
        if method.allowsBody, let body {
            let (data, type, isText): (Data, String?, Bool)
            switch body {
            case .document(let documentData, let documentType):
                (data, type, isText) = (documentData, documentType, true)
            case .standard(let standard):
                (data, type) = try standard.extract(in: context)
                isText = if case .part(.text) = standard { true } else { false }
            }
            fields.prepareBody(contentType: type, isText: isText)
            outgoing = FetchMethod(method.name, body: data)!
            // XHR §3.5.6 decides here whether the upload is observed. Later listeners do not change that.
            if url.isWebAddress,
                (uploadObject?.hostState as? ScriptXMLHttpRequestEventTarget)?.listeners.hasAny == true
            {
                upload = Upload(length: data.count)
            }
        }
        let current = generation
        self.upload = upload
        sending = true
        try fire("loadstart")
        // A loadstart handler can abort, reopen and send again before returning.
        guard generation == current, sending else { return }
        if let upload {
            try fireUpload("loadstart", loaded: 0, total: upload.length)
            guard generation == current, sending else { return }
        }
        let environment = settings()
        let consumer = ScriptFetches.Consumer.stream { [object] update in
            try withExtendedLifetime(object) { try self.receive(update, generation: current) }
        }
        let id: Int
        if url.scheme == "data" {
            let response = ScriptRequest.localResponse(
                url,
                fetches: fetches,
                in: context,
                settings: environment
            )
            id = fetches.enqueueLocal(
                response,
                for: consumer,
                client: environment.client,
                initiatorType: "xmlhttprequest"
            )
        } else {
            id = fetches.enqueue(
                consumer,
                url: url,
                client: environment.client,
                referrer: RequestReferrer(environment.client, policy: environment.policy.referrerPolicy),
                method: outgoing,
                headers: fields,
                credentials: withCredentials ? .include : .sameOrigin,
                policy: environment.policy,
                initiatorType: "xmlhttprequest",
                observesUpload: upload != nil,
                context: context
            )
        }
        transfer = (id, fetches.now())
        updateDeadline()
    }

    private func updateDeadline() {
        guard let transfer, let fetches else { return }
        let deadline = timeout == 0 ? nil : transfer.start + .milliseconds(Int64(timeout))
        fetches.setDeadline(deadline, for: transfer.id, now: fetches.now())
    }

    private func cancelTransfer() {
        generation &+= 1
        if let transfer { fetches?.cancel(transfer.id) }
        transfer = nil
        sending = false
    }

    private func clearResponse() {
        head = nil
        decoder = nil
        text = ""
        bytes = Data()
        cachedResponse = nil
        cachedDocument = nil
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
        if let object { try fetches?.events?.dispatch(DOMEvent(type: "readystatechange"), on: object) }
    }

    private func fire(_ type: String) throws {
        guard let object else { return }
        try fetches?.events?.dispatchProgress(type, on: object, loaded: loaded, total: total)
    }

    private func fireUpload(_ types: String..., loaded: Int, total: Int) throws {
        guard let uploadObject else { return }
        for type in types {
            try fetches?.events?.dispatchProgress(type, on: uploadObject, loaded: loaded, total: total)
        }
    }

    private func bodySent(_ progress: RequestBodyProgress) throws {
        guard var upload, let fetches else { return }
        let previous = upload.progress.sent
        upload.progress.merge(progress)
        let sent = upload.progress.sent
        if upload.progress.finished {
            self.upload = nil
            return try fireUpload("progress", "load", "loadend", loaded: sent, total: upload.length)
        }
        let now = fetches.now()
        let isDue = sent > previous && upload.lastEvent.map { now - $0 >= .milliseconds(50) } ?? true
        if isDue { upload.lastEvent = now }
        self.upload = upload
        if isDue { try fireUpload("progress", loaded: sent, total: upload.length) }
    }

    private func finish(_ event: String) throws {
        if event != "load" { clearResponse() }
        sending = false
        transfer = nil
        // The terminal events describe this transfer even if a handler calls open().
        let sent = loaded
        let length = total
        let current = generation
        try change(to: .done)
        // The request error steps also end the upload, unless a handler called open().
        if event != "load", generation == current, upload != nil {
            upload = nil
            try fireUpload(event, "loadend", loaded: 0, total: 0)
        }
        guard let object else { return }
        for type in [event, "loadend"] {
            try fetches?.events?.dispatchProgress(type, on: object, loaded: sent, total: length)
        }
    }

    private func decodeText(_ chunk: Data, stream: Bool) throws {
        switch decoder {
        case .streaming(let state):
            text += try TextEncodingInstaller.decode(Array(chunk), state: state, stream: stream)
            return
        case .replacement: return
        case nil: break
        }
        bytes.append(chunk)
        // A split BOM takes priority over both the override and the HTTP charset.
        if stream
            && ((bytes.count == 1 && (bytes.first == 0xFF || bytes.first == 0xFE))
                || (bytes.count < 3 && [UInt8]([0xEF, 0xBB, 0xBF]).starts(with: bytes)))
        {
            return
        }
        let bom = WebTextEncoding.bom(bytes)
        let label = overrideCharset ?? head?.charset
        if bom == nil, let label, WebTextEncoding.isReplacementLabel(label) {
            // One decoding error for the entire nonempty stream (Encoding §14.1).
            guard !bytes.isEmpty else { return }
            decoder = .replacement
            text = "\u{FFFD}"
            bytes = Data()
            return
        }
        let encoding = bom ?? label.flatMap(WebTextEncoding.init(label:)) ?? .utf8
        let state = TextEncodingInstaller.DecoderState(encoding: encoding, fatal: false, ignoreBOM: false)
        decoder = .streaming(state)
        let input = Array(bytes)
        bytes = Data()
        text += try TextEncodingInstaller.decode(input, state: state, stream: stream)
    }

    private func receive(_ update: ScriptFetches.Update, generation current: Int) throws {
        guard generation == current, sending, let fetches else { return }
        switch update {
        case .sent(let progress):
            try bodySent(progress)
        case .headers(let response):
            head = response
            if let field = response.headers["content-length"]?.first,
                field.utf8.allSatisfy({ (48...57).contains($0) })
            {
                total = Int(field) ?? 0
            }
            try change(to: .headersReceived)
        case .bytes(let bytes):
            if method == .head { return }
            guard let head, !Response.isNullBodyStatus(head.status) else { return }
            loaded += bytes.count
            if responseType.isText {
                try decodeText(bytes, stream: true)
            } else {
                self.bytes.append(bytes)
            }
            let now = fetches.now()
            if let lastProgress, now - lastProgress < .milliseconds(50) { return }
            lastProgress = now
            try change(to: .loading)
            if generation == current, sending { try fire("progress") }
        case .complete:
            if responseType.isText {
                try decodeText(Data(), stream: false)
            }
            // A buffered data response already reported its complete body in one turn.
            if url?.scheme != "data" { try fire("progress") }
            if generation == current, sending { try finish("load") }
        case .failure, .policyFailure:
            try finish("error")
        case .timeout:
            try finish("timeout")
        }
    }
}
