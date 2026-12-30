import DOM
import Foundation
import JavaScript

/// Wrapper-owned targets trace their own callbacks so a listener can safely
/// capture its target without keeping it alive for the lifetime of the realm.
protocol ScriptEventTarget: JSReferenceHolder {
    var target: DOMEventTarget { get }
    var listeners: ScriptEventListeners { get }
}

/// One event identity per realm. Only the JS wrapper owns the event and the
/// script values it references. In particular, detail can point back to the event.
final class EventInterfaces {
    let context: JSContext
    let clock: PerformanceClock
    private let installTrusted: (JSObject) -> Void
    private let detail = JSHostSlot("detail")
    private let timeStamp = JSHostSlot("timeStamp")
    private var currentEvent: JSValue = .undefined
    private let target = JSHostSlot("target")
    let controllerSignalSlot = JSHostSlot("signal")
    private let messageFields: MessageEventFields
    private(set) lazy var ports = MessagePorts(context: context, events: self)
    private let uiFields: UIEventFields
    private let clipboardData = EventAttribute("clipboardData")
    private let formData = EventAttribute("formData")
    private let submitter = EventAttribute("submitter")
    private let oldURL = EventAttribute("oldURL")
    private let newURL = EventAttribute("newURL")
    private let errorFields = ErrorEventFields()
    private let storageFields = StorageEventFields()
    private let closeCode = EventAttribute("code")
    private let closeReason = EventAttribute("reason")
    private let wasClean = EventAttribute("wasClean")
    private let rejectionPromise = EventAttribute("promise")
    private let rejectionReason = EventAttribute("reason")
    private let webGLStatusMessage = EventAttribute("statusMessage")
    private let progressFields = ["lengthComputable", "loaded", "total"].map(EventAttribute.init)
    let documentFields = DocumentEventFields()
    private let promiseResolve: Result<(constructor: JSValue, resolve: JSCallback), Error>
    private let wrappers = NSMapTable<DOMEvent, JSObject>(
        keyOptions: [.weakMemory, .objectPointerPersonality],
        valueOptions: .weakMemory
    )
    private let targetWrappers = NSMapTable<DOMEventTarget, JSObject>(
        keyOptions: [.weakMemory, .objectPointerPersonality],
        valueOptions: .weakMemory
    )
    var wrapNode: (DOMEventTarget?) -> JSValue = { _ in .null }
    var scrollOffset: () -> CGPoint = { .zero }
    /// A point of the viewport relative to the border edge of a node.
    var targetOffset: (Node, CGPoint) -> CGPoint? = { _, _ in nil }
    var afterCallback: () -> Void = {}
    var reportException: (Error) -> Void = { _ in }
    var reportThrownValue: ((JSValue) -> Void)?

    /// Host-delivered callbacks report a throw to their own global and
    /// continue the enclosing delivery algorithm.
    func invoke(_ callback: JSCallback, this receiver: JSValue = .undefined, arguments: [JSValue]) throws {
        _ = try context.reportingExceptions(to: reportThrownValue) {
            try context.invoke(callback, this: receiver, arguments: arguments)
        }
    }

    private(set) lazy var eventPrototype = installEvent("Event")
    private lazy var uiPrototype = installEvent("UIEvent", staged: true)
    private lazy var focusPrototype = installEvent("FocusEvent", staged: true)
    private lazy var compositionPrototype = installEvent("CompositionEvent", staged: true)
    private lazy var keyboardPrototype = installEvent("KeyboardEvent", staged: true)
    private lazy var inputPrototype = installEvent("InputEvent", staged: true)
    private lazy var clipboardPrototype = installEvent("ClipboardEvent", staged: true)
    private lazy var formDataPrototype = installEvent("FormDataEvent", staged: true)
    private lazy var submitPrototype = installEvent("SubmitEvent", staged: true)
    private lazy var transferPrototype = ScriptDataTransfer.install(in: context, staged: true)
    private lazy var mousePrototype = installEvent("MouseEvent", staged: true)
    private lazy var dragPrototype = installEvent("DragEvent", staged: true)
    private lazy var pointerPrototype = installEvent("PointerEvent", staged: true)
    private lazy var wheelPrototype = installEvent("WheelEvent", staged: true)
    private lazy var messagePrototype = installEvent("MessageEvent")
    private lazy var closePrototype = installEvent("CloseEvent")
    private lazy var errorPrototype = installEvent("ErrorEvent")
    private lazy var promiseRejectionPrototype = installEvent("PromiseRejectionEvent")
    private lazy var hashChangePrototype = installEvent("HashChangeEvent", staged: true)
    private lazy var storagePrototype = installEvent("StorageEvent", staged: true)
    private lazy var customPrototype = installEvent("CustomEvent")
    private lazy var progressPrototype = installEvent("ProgressEvent")
    private lazy var animationPrototype = installEvent("AnimationEvent", staged: true)
    private lazy var transitionPrototype = installEvent("TransitionEvent", staged: true)
    private lazy var animationPlaybackPrototype = installEvent("AnimationPlaybackEvent", staged: true)
    private lazy var mediaQueryListPrototype = installEvent("MediaQueryListEvent", staged: true)
    private lazy var togglePrototype = installEvent("ToggleEvent", staged: true)
    private lazy var commandPrototype = installEvent("CommandEvent", staged: true)
    private lazy var webGLContextPrototype = installEvent("WebGLContextEvent", staged: true)
    private(set) lazy var pageTransitionPrototype = installPageTransitionEvent(staged: true)
    private(set) lazy var pageSwapPrototype = installPageEvent(swap: true)
    private(set) lazy var pageRevealPrototype = installPageEvent(swap: false)
    private(set) lazy var beforeUnloadPrototype = installBeforeUnloadEvent(staged: true)
    private(set) lazy var violationPrototype = installSecurityPolicyViolationEvent()
    private(set) lazy var targetPrototype = installTarget()
    private(set) lazy var signalPrototype = ScriptAbortSignal.install(in: context, events: self)
    private(set) lazy var listeners = ScriptEventListeners(context: context) {
        [weak self] listener, event, handler in
        guard let self else { return }
        let object = wrap(event)
        // DOM inner invoke preserves the previous event for listeners in a shadow tree.
        let previous = currentEvent
        if !event.currentTargetInShadowTree { currentEvent = .object(object) }
        defer {
            afterCallback()
            currentEvent = previous
        }
        do {
            let receiver = wrapTarget(event.currentTarget, of: object)
            var legacy: [JSValue]?
            if handler, event.type == "error", case .object(let target) = receiver,
                target === context.globalObject
            {
                legacy = errorFields.handlerArguments(for: object)
            }
            let result = try context.reportingExceptions(to: reportThrownValue) {
                if !handler, !listener.isCallable {
                    return try context.invokeMethod("handleEvent", on: listener, arguments: [.object(object)])
                }
                return try context.invoke(
                    context.callback(from: listener),
                    this: receiver,
                    arguments: legacy ?? [.object(object)]
                )
            }
            guard handler, try !processBeforeUnloadResult(result, of: event, object: object) else { return }
            if case .boolean(let flag) = result, flag == (legacy != nil) { event.preventDefault() }
        } catch {
            reportException(error)
        }
    }

    init(
        context: JSContext,
        clock: PerformanceClock = PerformanceClock(),
        isWindow: Bool = true,
        isSecureContext: Bool = false
    ) {
        self.context = context
        uiFields = UIEventFields(isSecureContext: isSecureContext)
        self.clock = clock
        messageFields = MessageEventFields(context: context, isWindow: isWindow)
        promiseResolve = Result {
            let constructor = context.globalObject["Promise"] ?? .undefined
            let resolve = try context.callback(from: context.property("resolve", of: constructor))
            return (constructor, resolve)
        }
        installTrusted = context.unforgeableGetter("isTrusted") { .boolean(try Self.event($0).isTrusted) }
        _ = signalPrototype
        _ = eventPrototype
        _ = customPrototype
        _ = progressPrototype
        _ = messagePrototype
        _ = closePrototype
        _ = errorPrototype
        _ = promiseRejectionPrototype
        _ = violationPrototype
        if isWindow {
            context.globalObject.defineThrowingAccessor(
                "event",
                getter: { [weak self] in self?.currentEvent ?? .undefined },
                setter: { [weak context] value in context?.setGlobal("event", value: value) }
            )
            context.defineLazyGlobals(schema: LazyWebAPIs.windowEvents.schema) { [weak self] index in
                guard let self else { return }
                let name = LazyWebAPIs.windowEvents[index]
                let prototype: JSObject?
                switch name {
                case "FormDataEvent": prototype = self.formDataPrototype
                case "SubmitEvent": prototype = self.submitPrototype
                case "HashChangeEvent": prototype = self.hashChangePrototype
                case "StorageEvent": prototype = self.storagePrototype
                case "DataTransferItem":
                    _ = self.transferPrototype
                    prototype = ScriptDataTransferItem.installedPrototype(in: self.context)
                case "DataTransferItemList":
                    _ = self.transferPrototype
                    prototype = ScriptDataTransferItemList.installedPrototype(in: self.context)
                case "DataTransfer": prototype = self.transferPrototype
                case "ClipboardEvent": prototype = self.clipboardPrototype
                case "UIEvent": prototype = self.uiPrototype
                case "FocusEvent": prototype = self.focusPrototype
                case "CompositionEvent": prototype = self.compositionPrototype
                case "KeyboardEvent": prototype = self.keyboardPrototype
                case "InputEvent": prototype = self.inputPrototype
                case "MouseEvent": prototype = self.mousePrototype
                case "DragEvent": prototype = self.dragPrototype
                case "PointerEvent": prototype = self.pointerPrototype
                case "WheelEvent": prototype = self.wheelPrototype
                case "AnimationEvent": prototype = self.animationPrototype
                case "TransitionEvent": prototype = self.transitionPrototype
                case "AnimationPlaybackEvent": prototype = self.animationPlaybackPrototype
                case "MediaQueryListEvent": prototype = self.mediaQueryListPrototype
                case "ToggleEvent": prototype = self.togglePrototype
                case "CommandEvent": prototype = self.commandPrototype
                case "WebGLContextEvent": prototype = self.webGLContextPrototype
                case "PageTransitionEvent": prototype = self.pageTransitionPrototype
                case "PageSwapEvent": prototype = self.pageSwapPrototype
                case "PageRevealEvent": prototype = self.pageRevealPrototype
                case "BeforeUnloadEvent": prototype = self.beforeUnloadPrototype
                default: prototype = nil
                }
                if let prototype { self.context.exposeLazyGlobal(name, for: prototype) }
            }
        }
    }

    func registerTarget(_ object: JSObject, for endpoint: DOMEventTarget) {
        targetWrappers.setObject(object, forKey: endpoint)
    }

    private func wrapTarget(_ endpoint: DOMEventTarget?, of object: JSObject) -> JSValue {
        guard let endpoint else { return .null }
        if case .object(let source)? = target[object], source.eventTarget === endpoint {
            return .object(source)
        }
        if let registered = targetWrappers.object(forKey: endpoint) {
            return .object(registered)
        }
        return wrapNode(endpoint)
    }

    func initializeConstructedEvent(_ object: JSObject, arguments: [JSValue]) throws -> JSValue {
        guard let first = arguments.first else { throw JSError.type("Missing event type") }
        let type = try context.string(first)
        let options = arguments.dropFirst().first ?? .undefined
        func member(_ key: String) throws -> JSValue {
            switch options {
            case .null, .undefined: return .undefined
            case .object: return try context.property(key, of: options)
            default: throw JSError.type("Expected an event options dictionary")
            }
        }
        let event = try DOMEvent(
            type: type,
            bubbles: member("bubbles").isTruthy,
            cancelable: member("cancelable").isTruthy
        )
        event.composed = try member("composed").isTruthy
        event.isTrusted = false
        bind(object, to: event)
        return options
    }

    private func bind(_ object: JSObject, to event: DOMEvent, created: ContinuousClock.Instant? = nil) {
        wrappers.setObject(object, forKey: event)
        object.hostState = event
        timeStamp[object] = .number(clock.timestamp(at: created ?? clock.now()))
        installTrusted(object)
    }

    private func nativeUIPrototype(for event: DOMEvent) -> JSObject? {
        if event.isFocusEvent { return focusPrototype }
        if event.compositionData != nil { return compositionPrototype }
        if event.keyboard != nil { return keyboardPrototype }
        if event.input != nil { return inputPrototype }
        if event.dragData != nil { return dragPrototype }
        if event.pointer != nil { return pointerPrototype }
        if event.wheel != nil { return wheelPrototype }
        if event.mouse != nil { return mousePrototype }
        return nil
    }

    func wrap(_ event: DOMEvent, prototype: JSObject? = nil) -> JSObject {
        if let cached = wrappers.object(forKey: event) { return cached }
        let ui = nativeUIPrototype(for: event)
        let intrinsic: JSObject =
            if let prototype {
                prototype
            } else if let ui {
                ui
            } else if event.animation != nil {
                animationPrototype
            } else if event.transition != nil {
                transitionPrototype
            } else if event.animationPlayback != nil {
                animationPlaybackPrototype
            } else if event.mediaQueryList != nil {
                mediaQueryListPrototype
            } else if event.toggle != nil {
                togglePrototype
            } else if event.command != nil {
                commandPrototype
            } else if event.clipboardData != nil {
                clipboardPrototype
            } else {
                eventPrototype
            }
        let object = context.makeHostObject(prototype: intrinsic)
        if let store = event.clipboardData {
            let transfer = context.makeHostObject(prototype: transferPrototype)
            transfer.hostState = store
            clipboardData.slot[object] = .object(transfer)
        }
        if let store = event.dragData {
            let transfer = context.makeHostObject(prototype: transferPrototype)
            transfer.hostState = store
            uiFields.setDragDataTransfer(.object(transfer), on: object)
        }
        if ui != nil {
            let window = (event.target as? Node)?.nodeDocument?.documentWindow
            uiFields.initializeNative(
                object,
                event: event,
                view: wrapNode(window)
            )
        }
        bind(object, to: event, created: event.created)
        event.retainDuringDispatch(object)
        return object
    }

    func deliverMessage(
        _ clone: JSStructuredClone,
        on receiver: JSObject,
        origin: String = "",
        source: JSValue = .null
    ) throws {
        let message: (data: JSValue, ports: [JSValue])
        let type: String
        do {
            message = try ports.deserialize(clone)
            type = "message"
        } catch is JSStructuredCloneError {
            message = (.null, [])
            type = "messageerror"
        }
        try dispatchMessage(
            type,
            on: receiver,
            data: message.data,
            origin: origin,
            source: source,
            ports: message.ports
        )
    }

    func dispatchMessage(
        _ type: String,
        on receiver: JSObject,
        data: JSValue,
        origin: String,
        lastEventID: String = "",
        source: JSValue = .null,
        ports: [JSValue] = []
    ) throws {
        try dispatch(DOMEvent(type: type), on: receiver, prototype: messagePrototype) { object in
            try messageFields.initialize(
                object,
                in: context,
                data: data,
                origin: origin,
                lastEventID: lastEventID,
                source: source,
                ports: ports
            )
        }
    }

    func dispatchClose(on receiver: JSObject, code: Int, reason: String, clean: Bool) throws {
        try dispatch(DOMEvent(type: "close"), on: receiver, prototype: closePrototype) { object in
            closeCode.slot[object] = .number(Double(code))
            closeReason.slot[object] = .string(reason)
            wasClean.slot[object] = .boolean(clean)
        }
    }

    func dispatchError(_ info: ScriptErrorInfo, on receiver: JSObject, error: JSValue = .null) throws -> Bool
    {
        let event = DOMEvent(type: "error", cancelable: true)
        try dispatch(event, on: receiver, prototype: errorPrototype) { object in
            errorFields.initialize(object, info: info, error: error)
        }
        return !event.defaultPrevented
    }

    func dispatchPromiseRejection(
        _ type: String,
        on receiver: JSObject,
        promise: JSObject,
        reason: JSValue,
        cancelable: Bool
    ) throws -> Bool {
        let event = DOMEvent(type: type, cancelable: cancelable)
        try dispatch(event, on: receiver, prototype: promiseRejectionPrototype) { object in
            rejectionPromise.slot[object] = .object(promise)
            rejectionReason.slot[object] = reason
        }
        return !event.defaultPrevented
    }

    func dispatchHashChange(on receiver: JSObject, from old: URL, to new: URL) throws {
        let event = DOMEvent(type: "hashchange", bubbles: true)
        try dispatch(event, on: receiver, prototype: hashChangePrototype) { object in
            oldURL.slot[object] = .string(old.absoluteString)
            newURL.slot[object] = .string(new.absoluteString)
        }
    }

    func dispatchFormData(_ data: JSValue, on receiver: JSObject) throws {
        let event = DOMEvent(type: "formdata", bubbles: true)
        try dispatch(event, on: receiver, prototype: formDataPrototype) { object in
            formData.slot[object] = data
        }
    }

    func dispatchSubmit(_ event: DOMEvent, on receiver: JSObject, submitter value: JSValue) throws {
        try dispatch(event, on: receiver, prototype: submitPrototype) { object in
            submitter.slot[object] = value
        }
    }

    func dispatchStorage(
        on receiver: JSObject,
        area: JSObject,
        key: String?,
        old: String?,
        new: String?,
        url: String
    ) throws {
        try dispatch(DOMEvent(type: "storage"), on: receiver, prototype: storagePrototype) { object in
            storageFields.initialize(object, area: .object(area), key: key, old: old, new: new, url: url)
        }
    }

    func dispatchProgress(
        _ type: String,
        on receiver: JSObject,
        loaded: Int,
        total: Int,
        lengthComputable: Bool? = nil
    ) throws {
        try dispatch(DOMEvent(type: type), on: receiver, prototype: progressPrototype) { object in
            initializeProgress(
                object,
                computable: lengthComputable ?? (total > 0),
                loaded: Double(loaded),
                total: Double(total)
            )
        }
    }

    func dispatchAnimation(
        _ type: String,
        on endpoint: DOMEventTarget,
        animationName: String,
        elapsedTime: Double,
        pseudoElement: String = ""
    ) throws {
        let event = DOMEvent(type: type, bubbles: true, cancelable: false)
        event.animation = AnimationEventDetails(
            animationName: animationName,
            elapsedTime: elapsedTime,
            pseudoElement: pseudoElement
        )
        _ = try endpoint.dispatchEvent(event)
    }

    func dispatchTransition(
        _ type: String,
        on endpoint: DOMEventTarget,
        propertyName: String,
        elapsedTime: Double,
        pseudoElement: String = ""
    ) throws {
        let event = DOMEvent(type: type, bubbles: true, cancelable: false)
        event.transition = TransitionEventDetails(
            propertyName: propertyName,
            elapsedTime: elapsedTime,
            pseudoElement: pseudoElement
        )
        _ = try endpoint.dispatchEvent(event)
    }

    func dispatchAnimationPlayback(
        _ type: String,
        on receiver: JSObject,
        currentTime: Double?,
        timelineTime: Double?
    ) throws {
        let event = DOMEvent(type: type, bubbles: false, cancelable: false)
        event.animationPlayback = AnimationPlaybackEventDetails(
            currentTime: currentTime,
            timelineTime: timelineTime
        )
        try dispatch(event, on: receiver, prototype: animationPlaybackPrototype)
    }

    @discardableResult
    func dispatchWebGLContextEvent(
        _ type: String,
        on receiver: JSObject,
        statusMessage: String = "",
        cancelable: Bool = false
    ) throws -> Bool {
        let event = DOMEvent(type: type, bubbles: false, cancelable: cancelable)
        try dispatch(event, on: receiver, prototype: webGLContextPrototype) { object in
            webGLStatusMessage.slot[object] = .string(statusMessage)
        }
        return !event.defaultPrevented
    }

    private func initializeProgress(_ object: JSObject, computable: Bool, loaded: Double, total: Double) {
        let values: [JSValue] = [.boolean(computable), .number(loaded), .number(total)]
        for (field, value) in zip(progressFields, values) { field.slot[object] = value }
    }

    func dispatch(
        _ event: DOMEvent,
        on receiver: JSObject,
        prototype: JSObject? = nil,
        configure: (JSObject) throws -> Void = { _ in }
    ) throws {
        let object = wrap(event, prototype: prototype)
        target[object] = .object(receiver)
        try configure(object)
        guard let endpoint = receiver.eventTarget else { return }
        try withExtendedLifetime(object) { _ = try endpoint.dispatchEvent(event) }
    }

    static func event(_ value: JSValue) throws -> DOMEvent {
        guard case .object(let object) = value, let event = object.hostState as? DOMEvent else {
            throw JSError.type("Expected an Event")
        }
        return event
    }

    private func receiver(_ value: JSValue) throws -> JSObject {
        switch value {
        case .undefined, .null: return context.globalObject
        case .object(let object): return object
        default: throw JSError.type("Expected an EventTarget")
        }
    }

    private func installTarget() -> JSObject {
        let interface = context.installHostInterface("EventTarget", length: 0) { object, _ in
            object.hostState = DOMEventTarget()
        }
        for (name, adding) in [("addEventListener", true), ("removeEventListener", false)] {
            interface.method(name, length: 2) { [weak self] value, arguments in
                guard let self else { return .undefined }
                let object = try receiver(value)
                guard let target = object.eventTarget else { throw JSError.type("Expected an EventTarget") }
                let registrations = (object.hostState as? any ScriptEventTarget)?.listeners ?? listeners
                try registrations.update(arguments, on: target, adding: adding)
                return .undefined
            }
        }
        interface.method("dispatchEvent", length: 1) { [weak self] value, arguments in
            guard let self else { return .undefined }
            let source = try receiver(value)
            guard let endpoint = source.eventTarget,
                case .object(let object) = arguments.first
            else {
                throw JSError.type("Expected an EventTarget and an Event")
            }
            let event = try Self.event(.object(object))
            guard event.initialized, !event.dispatching else {
                throw JSHostException("InvalidStateError", "Event is uninitialized or already dispatching")
            }
            event.isTrusted = false
            target[object] = .object(source)
            return try withExtendedLifetime(object) { .boolean(try endpoint.dispatchEvent(event)) }
        }
        return interface.prototype
    }

    private static func asciiLowercased(_ string: String) -> String {
        var result = String.UnicodeScalarView()
        result.reserveCapacity(string.unicodeScalars.count)
        for scalar in string.unicodeScalars {
            if scalar.value >= 0x41 && scalar.value <= 0x5A,
                let lower = Unicode.Scalar(scalar.value + 0x20)
            {
                result.append(lower)
            } else {
                result.append(scalar)
            }
        }
        return String(result)
    }

    func createEvent(_ name: String) throws -> JSValue {
        enum Interface {
            case event
            case beforeUnload
            case composition
            case custom
            case drag
            case focus
            case hashChange
            case keyboard
            case message
            case mouse
            case storage
            case ui
        }
        let interface: Interface
        switch Self.asciiLowercased(name) {
        case "event", "events", "htmlevents", "svgevents": interface = .event
        case "beforeunloadevent": interface = .beforeUnload
        case "compositionevent", "textevent": interface = .composition
        case "customevent": interface = .custom
        case "dragevent": interface = .drag
        case "focusevent": interface = .focus
        case "hashchangeevent": interface = .hashChange
        case "keyboardevent": interface = .keyboard
        case "messageevent": interface = .message
        case "mouseevent", "mouseevents": interface = .mouse
        case "storageevent": interface = .storage
        case "uievent", "uievents": interface = .ui
        default: throw JSHostException("NotSupportedError", "Unsupported event interface")
        }
        let event = DOMEvent(type: "")
        event.initialized = false
        event.isTrusted = false
        let prototype =
            switch interface {
            case .event: eventPrototype
            case .beforeUnload: beforeUnloadPrototype
            case .composition: compositionPrototype
            case .custom: customPrototype
            case .drag: dragPrototype
            case .focus: focusPrototype
            case .hashChange: hashChangePrototype
            case .keyboard: keyboardPrototype
            case .message: messagePrototype
            case .mouse: mousePrototype
            case .storage: storagePrototype
            case .ui: uiPrototype
            }
        let object = context.makeHostObject(prototype: prototype)
        switch interface {
        case .event: break
        case .beforeUnload: documentFields.returnValue[object] = .string("")
        case .composition: uiFields.initializeLegacyComposition(object, event: event)
        case .custom: detail[object] = .null
        case .drag: uiFields.initializeLegacyMouse(object, event: event, isDrag: true)
        case .focus: uiFields.initializeLegacyFocus(object, event: event)
        case .hashChange:
            oldURL.slot[object] = .string("")
            newURL.slot[object] = .string("")
        case .keyboard: uiFields.initializeLegacyKeyboard(object, event: event)
        case .message:
            try messageFields.initialize(
                object,
                in: context,
                data: .null,
                origin: "",
                lastEventID: "",
                source: .null,
                ports: []
            )
        case .mouse: uiFields.initializeLegacyMouse(object, event: event)
        case .storage:
            try storageFields.initialize(
                object,
                in: context,
                key: .null,
                new: .null,
                old: .null,
                area: .null,
                url: .string("")
            )
        case .ui: try uiFields.initializeLegacy(object, in: context, view: .null, detail: .undefined)
        }
        bind(object, to: event)
        return .object(object)
    }

    private func installEvent(_ name: String, staged: Bool = false) -> JSObject {
        let custom = name == "CustomEvent"
        let message = name == "MessageEvent"
        let storage = name == "StorageEvent"
        let inheritsUI = ["FocusEvent", "InputEvent", "MouseEvent", "CompositionEvent", "KeyboardEvent"]
            .contains(name)
        let inheritsMouse = name == "PointerEvent" || name == "WheelEvent" || name == "DragEvent"
        let ui = inheritsUI || name == "UIEvent" || inheritsMouse
        let parent =
            name == "Event"
            ? nil : inheritsMouse ? mousePrototype : inheritsUI ? uiPrototype : eventPrototype
        let length = name == "FormDataEvent" || name == "PromiseRejectionEvent" ? 2 : 1
        let initialize: (JSObject, [JSValue]) throws -> Void = {
            [weak self] object, arguments in
            guard let self, let first = arguments.first else { throw JSError.type("Missing event type") }
            let type = try context.string(first)
            let options = arguments.dropFirst().first ?? .undefined
            func member(_ key: String) throws -> JSValue {
                switch options {
                case .null, .undefined: return .undefined
                case .object: return try context.property(key, of: options)
                default: throw JSError.type("Expected an event options dictionary")
                }
            }
            let event = try DOMEvent(
                type: type,
                bubbles: member("bubbles").isTruthy,
                cancelable: member("cancelable").isTruthy
            )
            event.composed = try member("composed").isTruthy
            event.isTrusted = false
            if name == "SubmitEvent" {
                let value = try member("submitter")
                let bridge = context.hostObjectCache as? ScriptBridge
                let element = try ScriptBridge.submitter(value, in: bridge)
                event.submitter = element
                submitter.slot[object] = element == nil ? .null : value
            }
            if name == "FormDataEvent" {
                let data = try member("formData")
                _ = try ScriptFormData.require(data)
                formData.slot[object] = data
            }
            if name == "PromiseRejectionEvent" {
                guard case .object = options else {
                    throw JSError.type("PromiseRejectionEvent requires an init dictionary with a promise")
                }
                let rawPromise = try member("promise")
                if case .undefined = rawPromise {
                    throw JSError.type("PromiseRejectionEventInit.promise is required")
                }
                let resolved: JSValue
                let (constructor, resolve) = try promiseResolve.get()
                resolved = try context.invoke(resolve, this: constructor, arguments: [rawPromise])
                rejectionPromise.slot[object] = resolved
                rejectionReason.slot[object] = try member("reason")
            }
            if storage {
                try storageFields.initialize(
                    object,
                    in: context,
                    key: member("key"),
                    new: member("newValue"),
                    old: member("oldValue"),
                    area: member("storageArea"),
                    url: member("url")
                )
            }
            if name == "HashChangeEvent" {
                newURL.slot[object] = .string(try context.eventString(member("newURL")))
                oldURL.slot[object] = .string(try context.eventString(member("oldURL")))
            }
            if name == "ClipboardEvent" {
                clipboardData.slot[object] = try ScriptDataTransfer.nullable(member("clipboardData"))
            }
            if ui {
                try uiFields.initialize(object, event: event, name: name, in: context, member: member)
            }
            if custom { detail[object] = try Self.detailValue(member("detail")) }
            if message {
                let data = try Self.detailValue(member("data"))
                let lastEventID = try context.eventString(member("lastEventId"))
                let origin = try context.eventString(member("origin"))
                let ports = try messageFields.validatePorts(member("ports"), in: context)
                let source = try messageFields.validateSource(member("source"), in: context)
                try messageFields.initialize(
                    object,
                    in: context,
                    data: data,
                    origin: origin,
                    lastEventID: lastEventID,
                    source: source,
                    ports: ports
                )
            }
            if name == "CloseEvent" {
                let code = try UInt16(truncatingIfNeeded: context.int32(member("code")))
                closeCode.slot[object] = .number(Double(code))
                closeReason.slot[object] = .string(try context.eventString(member("reason")))
                wasClean.slot[object] = .boolean(try member("wasClean").isTruthy)
            }
            if name == "ErrorEvent" {
                let column = try UInt32(bitPattern: context.int32(member("colno")))
                let error = try Self.detailValue(member("error"))
                let filename = try context.eventString(member("filename"))
                let line = try UInt32(bitPattern: context.int32(member("lineno")))
                let info = try ScriptErrorInfo(
                    message: context.eventString(member("message")),
                    filename: filename,
                    line: line,
                    column: column
                )
                errorFields.initialize(object, info: info, error: error)
            }
            if name == "ProgressEvent" {
                try initializeProgress(
                    object,
                    computable: member("lengthComputable").isTruthy,
                    loaded: context.eventNumber(member("loaded")),
                    total: context.eventNumber(member("total"))
                )
            }
            if name == "AnimationEvent" {
                event.animation = try AnimationEventDetails(
                    animationName: context.eventString(member("animationName")),
                    elapsedTime: context.eventNumber(member("elapsedTime")),
                    pseudoElement: context.eventString(member("pseudoElement"))
                )
            }
            if name == "TransitionEvent" {
                let elapsedTime = try context.eventNumber(member("elapsedTime"))
                let propertyName = try context.eventString(member("propertyName"))
                let pseudoElement = try context.eventString(member("pseudoElement"))
                event.transition = TransitionEventDetails(
                    propertyName: propertyName,
                    elapsedTime: elapsedTime,
                    pseudoElement: pseudoElement
                )
            }
            if name == "AnimationPlaybackEvent" {
                func nullableTime(_ key: String) throws -> Double? {
                    let value = try member(key)
                    switch value {
                    case .undefined, .null: return nil
                    default: return try context.eventNumber(value)
                    }
                }
                event.animationPlayback = try AnimationPlaybackEventDetails(
                    currentTime: nullableTime("currentTime"),
                    timelineTime: nullableTime("timelineTime")
                )
            }
            if name == "MediaQueryListEvent" {
                event.mediaQueryList = try MediaQueryListEventDetails(
                    media: context.eventString(member("media")),
                    matches: member("matches").isTruthy
                )
            }
            if name == "ToggleEvent" {
                event.toggle = try Self.toggleDetails(in: context, member: member)
            }
            if name == "CommandEvent" {
                event.command = try Self.commandDetails(in: context, member: member)
            }
            if name == "WebGLContextEvent" {
                webGLStatusMessage.slot[object] = .string(try context.eventString(member("statusMessage")))
            }
            bind(object, to: event)
        }
        let interface =
            staged
            ? context.makeLazyHostInterface(
                name,
                length: length,
                inheriting: parent,
                initialize: initialize
            )
            : context.installHostInterface(
                name,
                length: length,
                inheriting: parent,
                initialize: initialize
            )
        if ui {
            switch name {
            case "FocusEvent":
                uiFields.installFocus(on: interface) { [weak self] in self?.wrapNode($0) ?? .null }
            case "InputEvent": uiFields.installInput(on: interface, in: context)
            case "MouseEvent":
                uiFields.installMouse(
                    on: interface,
                    in: context,
                    wrap: { [weak self] in self?.wrapNode($0) ?? .null },
                    scrollOffset: { [weak self] in self?.scrollOffset() ?? .zero },
                    targetOffset: { [weak self] in self?.targetOffset($0, $1) }
                )
                installLegacyMouseInit(on: interface)
            case "KeyboardEvent":
                uiFields.installKeyboard(on: interface, in: context)
                installLegacyKeyboardInit(on: interface)
            case "PointerEvent":
                uiFields.installPointer(
                    on: interface,
                    in: context,
                    wrap: { [weak self] event in self.map { .object($0.wrap(event)) } ?? .undefined }
                )
            case "WheelEvent": uiFields.installWheel(on: interface)
            case "DragEvent": uiFields.installDrag(on: interface)
            case "CompositionEvent":
                uiFields.installComposition(on: interface)
                installLegacyCompositionInit(on: interface)
            default:
                uiFields.install(on: interface)
                if name == "UIEvent" { installLegacyUIInit(on: interface) }
            }
            return interface.prototype
        }
        if name == "ProgressEvent" {
            for field in progressFields { field.install(on: interface) }
            return interface.prototype
        }
        if name == "AnimationEvent" {
            func details(_ receiver: JSValue) throws -> AnimationEventDetails {
                guard case .object(let object) = receiver,
                    let details = (object.hostState as? DOMEvent)?.animation
                else { throw JSError.type("Expected an AnimationEvent") }
                return details
            }
            interface.getter("animationName") { .string(try details($0).animationName) }
            interface.getter("elapsedTime") { .number(try details($0).elapsedTime) }
            interface.getter("pseudoElement") { .string(try details($0).pseudoElement) }
            return interface.prototype
        }
        if name == "TransitionEvent" {
            func details(_ receiver: JSValue) throws -> TransitionEventDetails {
                guard case .object(let object) = receiver,
                    let details = (object.hostState as? DOMEvent)?.transition
                else { throw JSError.type("Expected a TransitionEvent") }
                return details
            }
            interface.getter("propertyName") { .string(try details($0).propertyName) }
            interface.getter("elapsedTime") { .number(try details($0).elapsedTime) }
            interface.getter("pseudoElement") { .string(try details($0).pseudoElement) }
            return interface.prototype
        }
        if name == "AnimationPlaybackEvent" {
            func details(_ receiver: JSValue) throws -> AnimationPlaybackEventDetails {
                guard case .object(let object) = receiver,
                    let details = (object.hostState as? DOMEvent)?.animationPlayback
                else { throw JSError.type("Expected an AnimationPlaybackEvent") }
                return details
            }
            interface.getter("currentTime") { try details($0).currentTime.map(JSValue.number) ?? .null }
            interface.getter("timelineTime") { try details($0).timelineTime.map(JSValue.number) ?? .null }
            return interface.prototype
        }
        if name == "MediaQueryListEvent" {
            func details(_ receiver: JSValue) throws -> MediaQueryListEventDetails {
                guard case .object(let object) = receiver,
                    let details = (object.hostState as? DOMEvent)?.mediaQueryList
                else { throw JSError.type("Expected a MediaQueryListEvent") }
                return details
            }
            interface.getter("media") { .string(try details($0).media) }
            interface.getter("matches") { .boolean(try details($0).matches) }
            return interface.prototype
        }
        if name == "ToggleEvent" {
            installToggleMembers(on: interface)
            return interface.prototype
        }
        if name == "CommandEvent" {
            installCommandMembers(on: interface)
            return interface.prototype
        }
        if name == "SubmitEvent" {
            submitter.install(on: interface)
            return interface.prototype
        }
        if name == "FormDataEvent" {
            formData.install(on: interface)
            return interface.prototype
        }
        if name == "HashChangeEvent" {
            oldURL.install(on: interface)
            newURL.install(on: interface)
            return interface.prototype
        }
        if name == "ClipboardEvent" {
            clipboardData.install(on: interface)
            return interface.prototype
        }
        if name == "CloseEvent" {
            for field in [wasClean, closeCode, closeReason] { field.install(on: interface) }
            return interface.prototype
        }
        if name == "ErrorEvent" {
            errorFields.install(on: interface)
            return interface.prototype
        }
        if name == "PromiseRejectionEvent" {
            rejectionPromise.install(on: interface)
            rejectionReason.install(on: interface)
            return interface.prototype
        }
        if name == "WebGLContextEvent" {
            webGLStatusMessage.install(on: interface)
            return interface.prototype
        }
        interface.method("init" + name, length: 1) {
            [weak self] receiver, arguments in
            let event = try Self.event(receiver)
            guard let self, case .object(let object) = receiver, !custom || detail[object] != nil,
                !message || messageFields.isMessage(object),
                !storage || storageFields.isStorageEvent(object),
                let first = arguments.first
            else {
                throw JSError.type("Invalid event initialization")
            }
            let type = try context.string(first)
            guard !event.dispatching else { return .undefined }
            func argument(_ index: Int) -> JSValue { arguments.dropFirst(index).first ?? .undefined }
            if storage {
                try storageFields.initialize(
                    object,
                    in: context,
                    key: argument(3),
                    new: argument(5),
                    old: argument(4),
                    area: argument(7),
                    url: argument(6)
                )
            }
            if message {
                let origin = try context.eventString(argument(4))
                let lastEventID = try context.eventString(argument(5))
                let source = try messageFields.validateSource(argument(6), in: context)
                let ports = try messageFields.validatePorts(argument(7), in: context)
                try messageFields.initialize(
                    object,
                    in: context,
                    data: Self.detailValue(argument(3)),
                    origin: origin,
                    lastEventID: lastEventID,
                    source: source,
                    ports: ports
                )
            }
            event.initialize(
                type: type,
                bubbles: arguments.dropFirst().first?.isTruthy ?? false,
                cancelable: arguments.dropFirst(2).first?.isTruthy ?? false
            )
            target[object] = nil
            if custom { detail[object] = Self.detailValue(arguments.dropFirst(3).first ?? .undefined) }
            return .undefined
        }
        if message {
            messageFields.install(on: interface)
        } else if storage {
            storageFields.install(on: interface)
        } else if custom {
            interface.getter("detail") { [detail] value in
                guard case .object(let object) = value, let result = detail[object] else {
                    throw JSError.type("Expected a CustomEvent")
                }
                return result
            }
        } else {
            installEventMembers(interface)
        }
        return interface.prototype
    }

    /// UI Events legacy `initUIEvent(type, bubbles, cancelable, view, detail)`.
    private func installLegacyUIInit(on interface: JSHostInterface) {
        interface.method("initUIEvent", length: 1) { [weak self] receiver, arguments in
            let event = try Self.event(receiver)
            guard let self, case .object(let object) = receiver, uiFields.isUIEvent(object),
                let first = arguments.first
            else {
                throw JSError.type("Invalid event initialization")
            }
            let type = try context.string(first)
            guard !event.dispatching else { return .undefined }
            func argument(_ index: Int) -> JSValue { arguments.dropFirst(index).first ?? .undefined }
            try uiFields.initializeLegacy(object, in: context, view: argument(3), detail: argument(4))
            event.initialize(type: type, bubbles: argument(1).isTruthy, cancelable: argument(2).isTruthy)
            target[object] = nil
            return .undefined
        }
    }

    /// UI Events §10.2.2 legacy `initMouseEvent(...)`.
    private func installLegacyMouseInit(on interface: JSHostInterface) {
        interface.method("initMouseEvent", length: 1) { [weak self] receiver, arguments in
            let event = try Self.event(receiver)
            guard let self, case .object(let object) = receiver, event.mouse != nil else {
                throw JSError.type("Expected a MouseEvent")
            }
            guard let first = arguments.first else {
                throw JSError.type("Missing event type")
            }
            func argument(_ index: Int) -> JSValue { arguments.dropFirst(index).first ?? .undefined }
            let type = try context.string(first)
            let bubbles = argument(1).isTruthy
            let cancelable = argument(2).isTruthy
            try uiFields.applyLegacyMouseInit(
                object,
                event: event,
                in: context,
                view: argument(3),
                detail: argument(4),
                screenX: argument(5),
                screenY: argument(6),
                clientX: argument(7),
                clientY: argument(8),
                ctrlKey: argument(9),
                altKey: argument(10),
                shiftKey: argument(11),
                metaKey: argument(12),
                button: argument(13),
                relatedTarget: argument(14)
            )
            guard !event.dispatching else { return .undefined }
            event.initialize(type: type, bubbles: bubbles, cancelable: cancelable)
            target[object] = nil
            return .undefined
        }
    }

    /// UI Events §10.2.3 legacy `initKeyboardEvent(...)`.
    private func installLegacyKeyboardInit(on interface: JSHostInterface) {
        interface.method("initKeyboardEvent", length: 1) { [weak self] receiver, arguments in
            let event = try Self.event(receiver)
            guard let self, case .object(let object) = receiver, event.keyboard != nil else {
                throw JSError.type("Expected a KeyboardEvent")
            }
            guard let first = arguments.first else {
                throw JSError.type("Missing event type")
            }
            func argument(_ index: Int) -> JSValue { arguments.dropFirst(index).first ?? .undefined }
            let type = try context.string(first)
            let bubbles = argument(1).isTruthy
            let cancelable = argument(2).isTruthy
            try uiFields.applyLegacyKeyboardInit(
                object,
                event: event,
                in: context,
                view: argument(3),
                key: argument(4),
                location: argument(5),
                ctrlKey: argument(6),
                altKey: argument(7),
                shiftKey: argument(8),
                metaKey: argument(9)
            )
            guard !event.dispatching else { return .undefined }
            event.initialize(type: type, bubbles: bubbles, cancelable: cancelable)
            target[object] = nil
            return .undefined
        }
    }

    /// UI Events §10.2.1 legacy `initCompositionEvent(...)`.
    private func installLegacyCompositionInit(on interface: JSHostInterface) {
        interface.method("initCompositionEvent", length: 1) { [weak self] receiver, arguments in
            let event = try Self.event(receiver)
            guard let self, case .object(let object) = receiver, event.compositionData != nil else {
                throw JSError.type("Expected a CompositionEvent")
            }
            guard let first = arguments.first else {
                throw JSError.type("Missing event type")
            }
            func argument(_ index: Int) -> JSValue { arguments.dropFirst(index).first ?? .undefined }
            let type = try context.string(first)
            let bubbles = argument(1).isTruthy
            let cancelable = argument(2).isTruthy
            try uiFields.applyLegacyCompositionInit(
                object,
                event: event,
                in: context,
                view: argument(3),
                data: argument(4)
            )
            guard !event.dispatching else { return .undefined }
            event.initialize(type: type, bubbles: bubbles, cancelable: cancelable)
            target[object] = nil
            return .undefined
        }
    }

    private static func detailValue(_ value: JSValue) -> JSValue {
        if case .undefined = value { return .null }
        return value
    }

    private func installEventMembers(_ interface: JSHostInterface) {
        interface.defineConstants(
            ["NONE", "CAPTURING_PHASE", "AT_TARGET", "BUBBLING_PHASE"].enumerated().map {
                ($1, .number(Double($0)))
            }
        )
        interface.getter("type") { .string(try Self.event($0).type) }
        interface.getter("timeStamp") { [timeStamp] value in
            guard case .object(let object) = value, let stamp = timeStamp[object] else {
                throw JSError.type("Expected an Event")
            }
            return stamp
        }
        interface.getter("bubbles") { .boolean(try Self.event($0).bubbles) }
        interface.getter("cancelable") { .boolean(try Self.event($0).cancelable) }
        interface.getter("composed") { .boolean(try Self.event($0).composed) }
        interface.getter("eventPhase") { .number(Double(try Self.event($0).eventPhase.rawValue)) }
        interface.getter("defaultPrevented") { .boolean(try Self.event($0).defaultPrevented) }
        for name in ["target", "srcElement"] {
            interface.getter(name) { [weak self] value in
                let event = try Self.event(value)
                guard let self, case .object(let object) = value else { return .null }
                return wrapTarget(event.target, of: object)
            }
        }
        interface.getter("currentTarget") { [weak self] value in
            let event = try Self.event(value)
            guard let self, case .object(let object) = value else { return .null }
            return wrapTarget(event.currentTarget, of: object)
        }
        interface.method("composedPath", length: 0) { [weak self] value, _ in
            let event = try Self.event(value)
            guard let self, case .object(let object) = value else { return .undefined }
            return try context.makeArray(event.composedPath().map { wrapTarget($0, of: object) })
        }
        interface.accessor(
            "cancelBubble",
            get: { .boolean(try Self.event($0).propagationStopped) },
            set: { receiver, value in
                let event = try Self.event(receiver)
                if value.isTruthy { event.stopPropagation() }
            }
        )
        interface.accessor(
            "returnValue",
            get: { .boolean(try !Self.event($0).defaultPrevented) },
            set: { receiver, value in
                let event = try Self.event(receiver)
                if !value.isTruthy { event.preventDefault() }
            }
        )
        interface.method("preventDefault", length: 0) { receiver, _ in
            try Self.event(receiver).preventDefault()
            return .undefined
        }
        interface.method("stopPropagation", length: 0) { receiver, _ in
            try Self.event(receiver).stopPropagation()
            return .undefined
        }
        interface.method("stopImmediatePropagation", length: 0) { receiver, _ in
            try Self.event(receiver).stopImmediatePropagation()
            return .undefined
        }
    }
}

extension JSHostInterface {
    /// Event handler IDL attributes for objects that own their listeners.
    func eventHandlers<T: ScriptEventTarget>(
        _ types: [String],
        _ require: @escaping (JSValue) throws -> T
    ) {
        for type in types {
            accessor(
                "on" + type,
                get: { receiver in
                    let state = try require(receiver)
                    return state.listeners.handler(type, on: state.target)
                },
                set: { receiver, value in
                    let state = try require(receiver)
                    state.listeners.setHandler(type, on: state.target, to: value)
                }
            )
        }
    }
}

extension JSObject {
    var eventTarget: DOMEventTarget? {
        hostState as? DOMEventTarget ?? (hostState as? any ScriptEventTarget)?.target
    }
}

extension JSContext {
    func eventString(_ value: JSValue) throws -> String {
        if case .undefined = value { return "" }
        return try string(value)
    }

    func eventNumber(_ value: JSValue) throws -> Double {
        if case .undefined = value { return 0 }
        let result = try number(value)
        guard result.isFinite else { throw JSError.type("Invalid event number") }
        return result
    }
}
