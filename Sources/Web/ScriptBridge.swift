import DOM
import Foundation
import HTML
import JavaScript
import Networking

extension JSExecutionLimits {
    /// A dense script can have many short tokens. With a 40-byte token and
    /// an 8-byte source offset, this allows 12 MiB of entries at full capacity.
    static let webContent = Self(maximumTokens: 256 * 1024)
}

/// Installs the browser host objects in a fresh realm per document.
final class ScriptBridge {
    enum ReadyState: String { case loading, interactive, complete }

    struct EventHandler: Hashable {
        let object: ObjectIdentifier
        let type: String
    }

    let context = JSContext(limits: .webContent)
    lazy var modules = DocumentModuleLoader(context: context)
    let document: Node
    let authorSheets: DocumentStyleSheets
    let timers: DocumentTimers
    let audio: DocumentAudio
    let messages = ScriptMessageQueue()
    let fetches = DocumentFetches()
    var policy: ScriptPolicy
    private enum JobContinuation {
        case ready
        case deferred(ContinuousClock.Instant)
    }
    private var continuation: JobContinuation?
    var cachedNames: [String: [Node]]?
    var needsLayout = false {
        didSet {
            if needsLayout {
                cachedNames = nil
                authorSheets.invalidate()
            }
        }
    }
    var titleChanged = false
    let windowTarget = DOMEventTarget()
    var window: JSObject { context.globalObject }
    var readyState: ReadyState = .loading
    var listeners: [Listener: (target: DOMEventTarget, token: DOMEventListenerToken)] = [:]
    var eventHandlers:
        [EventHandler: (target: DOMEventTarget, token: DOMEventListenerToken, value: JSValue)] = [:]
    var mediaEvents: [ObjectIdentifier: (media: String, matches: Bool)] = [:]
    private var mediaQueryLists: [ScriptMediaQueryList] = []
    var reportException: () -> Void = {}
    let eventObjects = NSMapTable<DOMEvent, JSObject>(
        keyOptions: [.weakMemory, .objectPointerPersonality],
        valueOptions: .weakMemory
    )
    private var objects: [ObjectIdentifier: JSObject] = [:]
    private(set) var nodes: [ObjectIdentifier: Node] = [:]
    let ruleInterfaces: RuleInterfaces
    var styleSheetObjects:
        [ObjectIdentifier: (source: String, href: String?, originClean: Bool, object: JSObject)] = [:]
    let location: DocumentLocation
    let focus: DocumentFocus
    var viewportWidth: Double
    let computedStyle: (Node) -> [String: String]
    var cookies: CookieView?
    var writes: [String] = []
    var parserInsertion: ParserInsertion?
    var parserWriteDepth = 0
    var remainingParserWrites = 4096
    var remainingParserBytes = 1_048_576
    var remainingWrittenScripts = 128

    init(
        document: Node,
        authorSheets: DocumentStyleSheets,
        url: URL,
        policy: ScriptPolicy,
        now: @escaping @Sendable () -> ContinuousClock.Instant,
        focus: DocumentFocus,
        audio: DocumentAudio,
        viewportWidth: Double,
        computedStyle: @escaping (Node) -> [String: String]
    ) {
        self.policy = policy
        timers = DocumentTimers(now: now)
        self.document = document
        self.authorSheets = authorSheets
        self.focus = focus
        self.audio = audio
        self.viewportWidth = viewportWidth
        self.computedStyle = computedStyle
        location = DocumentLocation(url: url)
        ruleInterfaces = RuleInterfaces(context)
        let host = JSObject()
        document.documentWindow = windowTarget
        objects[ObjectIdentifier(document)] = host
        nodes[ObjectIdentifier(host)] = document
        objects[ObjectIdentifier(windowTarget)] = window
        window["document"] = .object(host)
        DOMException.install(in: context)
        for name in ["window", "self", "frames", "parent", "top"] {
            window.defineAccessor(name) { [weak window] in window.map(JSValue.object) ?? .undefined }
        }
        window["opener"] = .null
        installWindowNames()
        location.install(document: host, window: window)
        installListeners(on: host, target: document)
        installSelectors(on: host, scope: document)
        installNodeFactory(on: host)
        installNodeOperations(on: host, node: document)
        installDocumentWrites(on: host)
        installDocumentFocus(on: host)
        installStyleSheets(on: host)
        installListeners(on: window, target: windowTarget)
        installEventHandler("onload", on: window, target: windowTarget, type: "load")
        installMediaQueries()
        installComputedStyle()
        installTimers()
        installMessaging()
        installFetch()
        window.defineHostFunction("queueMicrotask") { [weak self] arguments in
            guard let self else { return .undefined }
            let callback = try context.callback(from: arguments.first ?? .undefined)
            try context.enqueueMicrotask(callback)
            return .undefined
        }
        host.defineAccessor("defaultView", getter: { [weak window] in window.map(JSValue.object) ?? .null })
        host.defineAccessor("readyState", getter: { [weak self] in .string(self?.readyState.rawValue ?? "") })
        host.defineAccessor(
            "title",
            getter: { .string(document.documentTitle ?? "") },
            setter: { [weak self] value in
                document.setDocumentTitle(value.description)
                self?.titleChanged = true
            }
        )
        host.defineAccessor(
            "cookie",
            getter: { [weak self] in .string(self?.cookies?.value ?? "") },
            setter: { [weak self] value in
                guard let self else { return }
                writes.append(value.description)
                cookies?.set(value.description)
            }
        )
        host.defineAccessor(
            "documentElement",
            getter: { [weak self] in
                self?.wrap(document.children.first { !$0.tag.hasPrefix("#") }) ?? .null
            }
        )
        for name in ["head", "body"] {
            host.defineAccessor(
                name,
                getter: { [weak self] in
                    let root = document.children.first { $0.tag == "html" }
                    return self?.wrap(root?.children.first { $0.tag == name }) ?? .null
                }
            )
        }
        host.defineHostFunction("getElementById") { [weak self] args in
            guard let id = args.first?.description,
                let node = document.descendants.first(where: { $0["id"] == id })
            else { return .null }
            return self?.wrap(node) ?? .null
        }
    }

    func evaluate(_ source: String) throws { try context.evaluate(source) }

    var nextTaskDeadline: ContinuousClock.Instant? {
        var deadline = timers.nextDeadline
        if let reply = fetches.nextDeadline { deadline = min(deadline ?? reply, reply) }
        if let event = audio.nextDeadline { deadline = min(deadline ?? event, event) }
        if messages.hasPending { deadline = min(deadline ?? timers.now(), timers.now()) }
        switch continuation {
        case .none: return deadline
        case .ready: return timers.now()
        case .deferred(let time): return min(deadline ?? time, time)
        }
    }

    var hasDueTask: Bool {
        nextTaskDeadline.map { $0 <= timers.now() } ?? false
    }

    func runNextTask(session: BrowserSession) throws {
        // The host performs a checkpoint after each task. An immediate continuation
        // takes that turn before a timer, while a sustained chain lets timers run.
        if case .ready = continuation { return }
        if let event = audio.nextDeadline, event <= timers.now(),
            event <= (timers.nextDeadline ?? event), event <= (fetches.nextDeadline ?? event)
        {
            try audio.deliver(in: self, session: session)
        } else if messages.hasPending {
            try messages.deliver(in: context, target: windowTarget, source: window, at: location.url)
        } else if try !fetches.deliver(before: timers.nextDeadline, in: context) {
            try timers.runNext(in: context, window: window)
        }
    }

    /// Native callbacks may finish with an empty script stack even while
    /// event dispatch continues. A nested callback returns to its caller first.
    func checkpoint() {
        guard !context.isExecuting else { return }
        do {
            if needsLayout { try audio.reconcile(in: context) }
            let result = try context.performMicrotaskCheckpoint()
            if !result.uncaughtErrors.isEmpty { reportException() }
            if result.pendingJobs == 0 {
                continuation = nil
            } else if continuation == nil {
                continuation = .ready
            } else {
                continuation = .deferred(timers.now().advanced(by: .milliseconds(4)))
            }
        } catch {
            continuation = nil
            reportException()
        }
    }

    func close() {
        for (listener, registration) in listeners {
            registration.target.removeEventListener(listener.type, token: registration.token)
        }
        listeners.removeAll()
        for (handler, registration) in eventHandlers {
            registration.target.removeEventListener(handler.type, token: registration.token)
        }
        eventHandlers.removeAll()
        mediaQueryLists.removeAll()
        mediaEvents.removeAll()
        if document.documentWindow === windowTarget { document.documentWindow = nil }
        continuation = nil
        timers.cancelAll()
        messages.cancelAll()
        fetches.cancelAll()
        context.invalidate()
        eventObjects.removeAllObjects()
        objects.removeAll()
        nodes.removeAll()
        styleSheetObjects.removeAll()
    }

    func viewportDidResize(to width: Double) -> Bool {
        viewportWidth = width
        let changed = mediaQueryLists.filter { $0.update(width: width) }
        let wasDirty = needsLayout
        needsLayout = false
        for list in changed {
            let event = DOMEvent(type: "change")
            mediaEvents[ObjectIdentifier(event)] = (list.media, list.matches)
            defer { mediaEvents.removeValue(forKey: ObjectIdentifier(event)) }
            do {
                try list.target.dispatchEvent(event)
            } catch {
                reportException()
            }
        }
        let requiresLayout = wasDirty || needsLayout
        needsLayout = false
        return requiresLayout
    }

    func appendMediaQueryList(_ list: ScriptMediaQueryList) {
        mediaQueryLists.append(list)
    }

    func register(_ object: JSObject, for target: DOMEventTarget) {
        objects[ObjectIdentifier(target)] = object
    }

    func wrap(_ target: DOMEventTarget?) -> JSValue {
        guard let target else { return .null }
        let id = ObjectIdentifier(target)
        if let cached = objects[id] { return .object(cached) }
        guard let node = target as? Node else { return .null }
        let object = JSObject()
        objects[id] = object
        nodes[ObjectIdentifier(object)] = node
        installListeners(on: object, target: node)
        if !node.tag.hasPrefix("#") { installSelectors(on: object, scope: node) }
        installNodeOperations(on: object, node: node)
        let setText: (JSValue) -> Void = { [weak self] value in
            let text = value.description
            if node.tag == "style" {
                self?.authorSheets.resetRules(in: node)
                self?.styleSheetObjects[ObjectIdentifier(node)] = nil
            } else if node.children.count == 1, let child = node.children.first,
                child.tag == "#text", child.data == text
            {
                return
            }
            node.textContent = text
            self?.needsLayout = true
        }
        object.defineAccessor("textContent", getter: { .string(node.textContent) }, setter: setText)
        guard !node.tag.hasPrefix("#") else { return .object(object) }
        if node.tag == "style" || node.tag == "link" {
            object.defineAccessor("innerText", getter: { .string(node.textContent) }, setter: setText)
            installStyleSheet(on: object, node: node)
        }
        if node.namespace == .html, node.tag == "audio" { installAudio(on: object, node: node) }
        installElementStyle(on: object, node: node)
        installElementFocus(on: object, node: node)
        for (key, attribute) in [("id", "id"), ("className", "class")] {
            object.defineAccessor(
                key,
                getter: { .string(node[attribute] ?? "") },
                setter: { [weak self] value in
                    let text = value.description
                    guard node.attributes[attribute] != text else { return }
                    node.setAttribute(attribute, value: text)
                    self?.needsLayout = true
                }
            )
        }
        return .object(object)
    }
}
