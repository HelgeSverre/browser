import CoreGraphics
import DOM
import JavaScript

struct UIEventFields {
    let isSecureContext: Bool
    private let view = EventAttribute("view")
    private let detail = EventAttribute("detail")
    private let which = EventAttribute("which")
    private let relatedTarget = EventAttribute("relatedTarget")
    private let dataTransfer = EventAttribute("dataTransfer")
    private let dragDataTransfer = EventAttribute("dataTransfer")

    private func initialize(_ object: JSObject, view: JSValue, detail: Int, which: UInt32 = 0) {
        self.view.slot[object] = view
        self.detail.slot[object] = .number(Double(detail))
        self.which.slot[object] = .number(Double(which))
    }

    func isUIEvent(_ object: JSObject) -> Bool {
        view.slot[object] != nil
    }

    private func validatedWindow(_ view: JSValue, in context: JSContext) throws -> JSValue {
        switch view {
        case .undefined, .null: return .null
        case .object(let candidate) where candidate === context.globalObject: return view
        default: throw JSError.type("Expected a Window")
        }
    }

    /// Legacy `createEvent("UIEvent")` and `initUIEvent()` state: a nullable Window view and detail.
    func initializeLegacy(_ object: JSObject, in context: JSContext, view: JSValue, detail: JSValue) throws {
        let window = try validatedWindow(view, in: context)
        initialize(object, view: window, detail: Int(try context.int32(detail)))
    }

    func initializeLegacyFocus(_ object: JSObject, event: DOMEvent) {
        initialize(object, view: .null, detail: 0)
        event.isFocusEvent = true
        event.relatedTarget = nil
        relatedTarget.slot[object] = .null
    }

    func initializeLegacyComposition(_ object: JSObject, event: DOMEvent) {
        initialize(object, view: .null, detail: 0)
        event.compositionData = ""
    }

    func initializeLegacyKeyboard(_ object: JSObject, event: DOMEvent) {
        initialize(object, view: .null, detail: 0)
        var keyboard = KeyboardEventDetails(key: "", code: "")
        keyboard.keyCode = 0
        event.keyboard = keyboard
    }

    func initializeLegacyMouse(_ object: JSObject, event: DOMEvent, isDrag: Bool = false) {
        initialize(object, view: .null, detail: 0)
        event.mouse = MouseEventDetails()
        event.relatedTarget = nil
        relatedTarget.slot[object] = .null
        if isDrag {
            dragDataTransfer.slot[object] = .null
        }
    }

    /// UI Events §10.2.2 `MouseEvent.prototype.initMouseEvent`.
    func applyLegacyMouseInit(
        _ object: JSObject,
        event: DOMEvent,
        in context: JSContext,
        view: JSValue,
        detail: JSValue,
        screenX: JSValue,
        screenY: JSValue,
        clientX: JSValue,
        clientY: JSValue,
        ctrlKey: JSValue,
        altKey: JSValue,
        shiftKey: JSValue,
        metaKey: JSValue,
        button: JSValue,
        relatedTarget relatedValue: JSValue
    ) throws {
        let window = try validatedWindow(view, in: context)
        let detailValue = Int(try context.int32(detail))
        let screenXValue = Double(try context.int32(screenX))
        let screenYValue = Double(try context.int32(screenY))
        let clientXValue = Double(try context.int32(clientX))
        let clientYValue = Double(try context.int32(clientY))
        var modifiers = DOMEventModifiers()
        modifiers.ctrlKey = ctrlKey.isTruthy
        modifiers.altKey = altKey.isTruthy
        modifiers.shiftKey = shiftKey.isTruthy
        modifiers.metaKey = metaKey.isTruthy
        let buttonValue = Int(Int16(truncatingIfNeeded: try context.int32(button)))
        let related: (slot: JSValue, target: DOMEventTarget?)
        switch relatedValue {
        case .undefined, .null:
            related = (.null, nil)
        case .object(let candidate) where candidate.eventTarget != nil:
            related = (.object(candidate), candidate.eventTarget)
        default:
            throw JSError.type("Expected an EventTarget")
        }
        guard !event.dispatching else { return }

        initialize(object, view: window, detail: detailValue)
        var mouse = event.mouse ?? MouseEventDetails()
        mouse.detail = detailValue
        mouse.screenX = screenXValue
        mouse.screenY = screenYValue
        mouse.clientX = clientXValue
        mouse.clientY = clientYValue
        mouse.modifiers = modifiers
        mouse.button = buttonValue
        event.mouse = mouse
        relatedTarget.slot[object] = related.slot
        event.relatedTarget = related.target
    }

    /// UI Events §10.2.3 `KeyboardEvent.prototype.initKeyboardEvent`.
    func applyLegacyKeyboardInit(
        _ object: JSObject,
        event: DOMEvent,
        in context: JSContext,
        view: JSValue,
        key: JSValue,
        location: JSValue,
        ctrlKey: JSValue,
        altKey: JSValue,
        shiftKey: JSValue,
        metaKey: JSValue
    ) throws {
        let window = try validatedWindow(view, in: context)
        let keyValue = try context.eventString(key)
        let locationValue = UInt32(bitPattern: try context.int32(location))
        var modifiers = DOMEventModifiers()
        modifiers.ctrlKey = ctrlKey.isTruthy
        modifiers.altKey = altKey.isTruthy
        modifiers.shiftKey = shiftKey.isTruthy
        modifiers.metaKey = metaKey.isTruthy
        guard !event.dispatching else { return }

        initialize(object, view: window, detail: 0)
        var keyboard = KeyboardEventDetails(key: keyValue, code: "")
        keyboard.keyCode = 0
        keyboard.charCode = 0
        keyboard.location = locationValue
        keyboard.modifiers = modifiers
        event.keyboard = keyboard
    }

    /// UI Events §10.2.1 `CompositionEvent.prototype.initCompositionEvent`.
    func applyLegacyCompositionInit(
        _ object: JSObject,
        event: DOMEvent,
        in context: JSContext,
        view: JSValue,
        data: JSValue
    ) throws {
        let window = try validatedWindow(view, in: context)
        let dataValue = try context.eventString(data)
        guard !event.dispatching else { return }

        initialize(object, view: window, detail: 0)
        event.compositionData = dataValue
    }

    func initializeNative(_ object: JSObject, event: DOMEvent, view: JSValue) {
        let legacyWhich: UInt32
        if let keyboard = event.keyboard {
            legacyWhich = keyboard.keyCode
        } else if let mouse = event.mouse {
            if ["mousedown", "mouseup", "click", "dblclick", "auxclick", "contextmenu"].contains(event.type)
                || mouse.buttons != 0
            {
                legacyWhich = UInt32(max(0, mouse.button + 1))
            } else {
                legacyWhich = 0
            }
        } else {
            legacyWhich = 0
        }
        initialize(object, view: view, detail: event.mouse?.detail ?? 0, which: legacyWhich)
        if event.input != nil { dataTransfer.slot[object] = .null }
    }

    private func setRelatedTarget(_ value: JSValue, on object: JSObject, event: DOMEvent) throws {
        switch value {
        case .undefined, .null:
            relatedTarget.slot[object] = .null
            event.relatedTarget = nil
        case .object(let target) where target.eventTarget != nil:
            relatedTarget.slot[object] = .object(target)
            event.relatedTarget = target.eventTarget
        default: throw JSError.type("Expected an EventTarget")
        }
    }

    private func installRelatedTarget(
        on interface: JSHostInterface,
        expected: String,
        matches: @escaping (DOMEvent) -> Bool,
        wrap: @escaping (DOMEventTarget) -> JSValue
    ) {
        interface.getter("relatedTarget") { [relatedTarget] receiver in
            guard case .object(let object) = receiver, let event = object.hostState as? DOMEvent,
                matches(event)
            else { throw JSError.type("Expected a \(expected)") }
            guard let related = event.relatedTarget else { return .null }
            if case .object(let original)? = relatedTarget.slot[object], original.eventTarget === related {
                return .object(original)
            }
            return wrap(related)
        }
    }

    func installFocus(on interface: JSHostInterface, wrap: @escaping (DOMEventTarget) -> JSValue) {
        installRelatedTarget(
            on: interface,
            expected: "FocusEvent",
            matches: { $0.isFocusEvent },
            wrap: wrap
        )
    }

    func initialize(
        _ object: JSObject,
        event: DOMEvent,
        name: String,
        in context: JSContext,
        member: (String) throws -> JSValue
    ) throws {
        let detail = try Int(context.int32(member("detail")))
        let view: JSValue
        switch try member("view") {
        case .undefined, .null: view = .null
        case .object(let window) where window === context.globalObject: view = .object(window)
        default: throw JSError.type("Expected a Window")
        }
        try initialize(
            object,
            view: view,
            detail: detail,
            which: UInt32(bitPattern: context.int32(member("which")))
        )
        if name == "FocusEvent" {
            event.isFocusEvent = true
            try setRelatedTarget(member("relatedTarget"), on: object, event: event)
        } else if name == "CompositionEvent" {
            event.compositionData = try context.eventString(member("data"))
        } else if name == "KeyboardEvent" {
            let modifiers = try DOMEventModifiers(member: member)
            let charCode = try UInt32(bitPattern: context.int32(member("charCode")))
            let code = try context.eventString(member("code"))
            let composing = try member("isComposing").isTruthy
            var keyboard = try KeyboardEventDetails(key: context.eventString(member("key")), code: code)
            keyboard.modifiers = modifiers
            keyboard.isComposing = composing
            keyboard.charCode = charCode
            keyboard.keyCode = try UInt32(bitPattern: context.int32(member("keyCode")))
            keyboard.location = try UInt32(bitPattern: context.int32(member("location")))
            keyboard.isRepeat = try member("repeat").isTruthy
            event.keyboard = keyboard
        } else if name == "InputEvent" {
            let data: String?
            switch try member("data") {
            case .undefined, .null: data = nil
            case let value: data = try context.string(value)
            }
            dataTransfer.slot[object] = try ScriptDataTransfer.nullable(member("dataTransfer"))
            event.input = try InputEventDetails(
                data: data,
                inputType: context.eventString(member("inputType")),
                isComposing: member("isComposing").isTruthy
            )
            switch try member("targetRanges") {
            case .undefined: break
            case .object(let ranges) where try context.iterate(.object(ranges)).isEmpty: break
            default: throw JSError.type("Expected a sequence of StaticRange objects")
            }
        } else if name == "MouseEvent" || name == "PointerEvent" || name == "WheelEvent"
            || name == "DragEvent"
        {
            var mouse = MouseEventDetails()
            mouse.detail = detail
            mouse.modifiers = try DOMEventModifiers(member: member)
            mouse.button = try Int(Int16(truncatingIfNeeded: context.int32(member("button"))))
            mouse.buttons = try Int(UInt16(truncatingIfNeeded: context.int32(member("buttons"))))
            mouse.clientX = try context.eventNumber(member("clientX"))
            mouse.clientY = try context.eventNumber(member("clientY"))
            mouse.screenX = try context.eventNumber(member("screenX"))
            mouse.screenY = try context.eventNumber(member("screenY"))
            mouse.movementX = try context.eventNumber(member("movementX"))
            mouse.movementY = try context.eventNumber(member("movementY"))
            try setRelatedTarget(member("relatedTarget"), on: object, event: event)
            event.mouse = mouse
            if name == "PointerEvent" { event.pointer = try PointerEventDetails(member: member, in: context) }
            if name == "WheelEvent" {
                event.wheel = WheelEventDetails(
                    deltaX: try context.eventNumber(member("deltaX")),
                    deltaY: try context.eventNumber(member("deltaY")),
                    deltaZ: try context.eventNumber(member("deltaZ")),
                    deltaMode: UInt32(bitPattern: try context.int32(member("deltaMode")))
                )
            }
            if name == "DragEvent" {
                dragDataTransfer.slot[object] = try ScriptDataTransfer.nullable(member("dataTransfer"))
            }
        }
    }

    func install(on interface: JSHostInterface) {
        view.install(on: interface)
        detail.install(on: interface)
        which.install(on: interface)
    }

    func installComposition(on interface: JSHostInterface) {
        interface.getter("data") { receiver in
            guard case .object(let object) = receiver,
                let data = (object.hostState as? DOMEvent)?.compositionData
            else { throw JSError.type("Expected a CompositionEvent") }
            return .string(data)
        }
    }

    func installKeyboard(on interface: JSHostInterface, in context: JSContext) {
        func keyboard(_ receiver: JSValue) throws -> KeyboardEventDetails {
            guard case .object(let object) = receiver,
                let keyboard = (object.hostState as? DOMEvent)?.keyboard
            else { throw JSError.type("Expected a KeyboardEvent") }
            return keyboard
        }
        interface.defineConstants(
            ["STANDARD", "LEFT", "RIGHT", "NUMPAD"].enumerated().map {
                ("DOM_KEY_LOCATION_" + $1, .number(Double($0)))
            }
        )
        interface.getter("key") { .string(try keyboard($0).key) }
        interface.getter("code") { .string(try keyboard($0).code) }
        interface.getter("location") { .number(Double(try keyboard($0).location)) }
        interface.getter("repeat") { .boolean(try keyboard($0).isRepeat) }
        interface.getter("isComposing") { .boolean(try keyboard($0).isComposing) }
        interface.getter("charCode") { .number(Double(try keyboard($0).charCode)) }
        interface.getter("keyCode") { .number(Double(try keyboard($0).keyCode)) }
        installModifiers(on: interface, in: context) { try keyboard($0).modifiers }
    }

    func installInput(on interface: JSHostInterface, in context: JSContext) {
        func input(_ receiver: JSValue) throws -> InputEventDetails {
            guard case .object(let object) = receiver, let input = (object.hostState as? DOMEvent)?.input
            else { throw JSError.type("Expected an InputEvent") }
            return input
        }
        interface.getter("data") { try input($0).data.map(JSValue.string) ?? .null }
        interface.getter("inputType") { .string(try input($0).inputType) }
        interface.getter("isComposing") { .boolean(try input($0).isComposing) }
        dataTransfer.install(on: interface)
        interface.method("getTargetRanges", length: 0) { [weak context] receiver, _ in
            _ = try input(receiver)
            return try context?.makeArray([]) ?? .undefined
        }
    }

    func installMouse(
        on interface: JSHostInterface,
        in context: JSContext,
        wrap: @escaping (DOMEventTarget) -> JSValue,
        scrollOffset: @escaping () -> CGPoint,
        targetOffset: @escaping (Node, CGPoint) -> CGPoint?
    ) {
        func mouseEvent(_ receiver: JSValue) throws -> (DOMEvent, MouseEventDetails) {
            guard case .object(let object) = receiver, let event = object.hostState as? DOMEvent,
                let mouse = event.mouse
            else { throw JSError.type("Expected a MouseEvent") }
            return (event, mouse)
        }
        func mouse(_ receiver: JSValue) throws -> MouseEventDetails {
            try mouseEvent(receiver).1
        }
        func offset(_ receiver: JSValue) throws -> CGPoint {
            let (event, details) = try mouseEvent(receiver)
            let point = CGPoint(x: details.clientX, y: details.clientY)
            return (event.target as? Node).flatMap { targetOffset($0, point) } ?? point
        }
        installRelatedTarget(
            on: interface,
            expected: "MouseEvent",
            matches: { $0.mouse != nil },
            wrap: wrap
        )
        interface.getter("button") { .number(Double(try mouse($0).button)) }
        interface.getter("buttons") { .number(Double(try mouse($0).buttons)) }
        interface.getter("clientX") { .number(try mouse($0).clientX) }
        interface.getter("clientY") { .number(try mouse($0).clientY) }
        interface.getter("x") { .number(try mouse($0).clientX) }
        interface.getter("y") { .number(try mouse($0).clientY) }
        interface.getter("screenX") { .number(try mouse($0).screenX) }
        interface.getter("screenY") { .number(try mouse($0).screenY) }
        interface.getter("movementX") { .number(try mouse($0).movementX) }
        interface.getter("movementY") { .number(try mouse($0).movementY) }
        interface.getter("pageX") { .number(try mouse($0).clientX + scrollOffset().x) }
        interface.getter("pageY") { .number(try mouse($0).clientY + scrollOffset().y) }
        interface.getter("offsetX") { .number(try offset($0).x) }
        interface.getter("offsetY") { .number(try offset($0).y) }
        installModifiers(on: interface, in: context) { try mouse($0).modifiers }
    }

    func setDragDataTransfer(_ value: JSValue, on object: JSObject) {
        dragDataTransfer.slot[object] = value
    }

    func installDrag(on interface: JSHostInterface) {
        dragDataTransfer.install(on: interface)
    }

    func installWheel(on interface: JSHostInterface) {
        func wheel(_ receiver: JSValue) throws -> WheelEventDetails {
            guard case .object(let object) = receiver, let wheel = (object.hostState as? DOMEvent)?.wheel
            else { throw JSError.type("Expected a WheelEvent") }
            return wheel
        }
        interface.defineConstants([
            ("DOM_DELTA_PIXEL", .number(0)),
            ("DOM_DELTA_LINE", .number(1)),
            ("DOM_DELTA_PAGE", .number(2)),
        ])
        func legacyWheelDelta(_ delta: Double, mode: UInt32) -> Double {
            let scale: Double =
                switch mode {
                case 1: 40
                case 2: 120
                default: 1
                }
            let value = (-delta * scale).rounded()
            return value == 0 ? 0 : value
        }
        interface.getter("deltaX") { .number(try wheel($0).deltaX) }
        interface.getter("deltaY") { .number(try wheel($0).deltaY) }
        interface.getter("deltaZ") { .number(try wheel($0).deltaZ) }
        interface.getter("deltaMode") { .number(Double(try wheel($0).deltaMode)) }
        interface.getter("wheelDeltaX") {
            let details = try wheel($0)
            return .number(legacyWheelDelta(details.deltaX, mode: details.deltaMode))
        }
        interface.getter("wheelDeltaY") {
            let details = try wheel($0)
            return .number(legacyWheelDelta(details.deltaY, mode: details.deltaMode))
        }
        interface.getter("wheelDelta") {
            let details = try wheel($0)
            let y = legacyWheelDelta(details.deltaY, mode: details.deltaMode)
            return .number(y != 0 ? y : legacyWheelDelta(details.deltaX, mode: details.deltaMode))
        }
    }

    func installPointer(
        on interface: JSHostInterface,
        in context: JSContext,
        wrap: @escaping (DOMEvent) -> JSValue
    ) {
        func pointer(_ receiver: JSValue) throws -> PointerEventDetails {
            guard case .object(let object) = receiver, let pointer = (object.hostState as? DOMEvent)?.pointer
            else { throw JSError.type("Expected a PointerEvent") }
            return pointer
        }
        interface.getter("pointerId") { .number(Double(try pointer($0).pointerId)) }
        interface.getter("width") { .number(try pointer($0).width) }
        interface.getter("height") { .number(try pointer($0).height) }
        interface.getter("pressure") { .number(try pointer($0).pressure) }
        interface.getter("tangentialPressure") { .number(try pointer($0).tangentialPressure) }
        interface.getter("tiltX") { .number(Double(try pointer($0).tiltX)) }
        interface.getter("tiltY") { .number(Double(try pointer($0).tiltY)) }
        interface.getter("twist") { .number(Double(try pointer($0).twist)) }
        interface.getter("altitudeAngle") { .number(try pointer($0).altitudeAngle) }
        interface.getter("azimuthAngle") { .number(try pointer($0).azimuthAngle) }
        interface.getter("pointerType") { .string(try pointer($0).pointerType) }
        interface.getter("isPrimary") { .boolean(try pointer($0).isPrimary) }
        if isSecureContext {
            interface.method("getCoalescedEvents", length: 0) { [weak context] receiver, _ in
                _ = try pointer(receiver)
                guard case .object(let object) = receiver, let event = object.hostState as? DOMEvent else {
                    return .undefined
                }
                return try context?.makeArray(event.coalescedEvents().map(wrap)) ?? .undefined
            }
        }
        // The host predicts no samples.
        interface.method("getPredictedEvents", length: 0) { [weak context] receiver, _ in
            _ = try pointer(receiver)
            return try context?.makeArray([]) ?? .undefined
        }
    }

    private func installModifiers(
        on interface: JSHostInterface,
        in context: JSContext,
        modifiers: @escaping (JSValue) throws -> DOMEventModifiers
    ) {
        interface.getter("metaKey") { .boolean(try modifiers($0).metaKey) }
        interface.getter("shiftKey") { .boolean(try modifiers($0).shiftKey) }
        interface.getter("ctrlKey") { .boolean(try modifiers($0).ctrlKey) }
        interface.getter("altKey") { .boolean(try modifiers($0).altKey) }
        interface.method("getModifierState", length: 1) { [weak context] receiver, arguments in
            let flags = try modifiers(receiver)
            guard let context, let key = arguments.first else {
                throw JSError.type("Expected a modifier key")
            }
            switch try context.string(key) {
            case "Alt": return .boolean(flags.altKey)
            case "Control": return .boolean(flags.ctrlKey)
            case "Meta": return .boolean(flags.metaKey)
            case "Shift": return .boolean(flags.shiftKey)
            case let name: return .boolean(flags.additional.contains(name))
            }
        }
    }
}

extension PointerEventDetails {
    fileprivate init(member: (String) throws -> JSValue, in context: JSContext) throws {
        self.init()
        func number(_ key: String, _ fallback: Double) throws -> Double {
            let value = try member(key)
            if case .undefined = value { return fallback }
            return try context.eventNumber(value)
        }
        func integer(_ key: String) throws -> Int { try Int(context.int32(member(key))) }
        pointerId = try integer("pointerId")
        width = try number("width", width)
        height = try number("height", height)
        pressure = try number("pressure", pressure)
        tangentialPressure = try number("tangentialPressure", tangentialPressure)
        tiltX = try integer("tiltX")
        tiltY = try integer("tiltY")
        twist = try integer("twist")
        altitudeAngle = try number("altitudeAngle", altitudeAngle)
        azimuthAngle = try number("azimuthAngle", azimuthAngle)
        pointerType = try context.eventString(member("pointerType"))
        isPrimary = try member("isPrimary").isTruthy
    }
}

extension DOMEventModifiers {
    fileprivate init(member: (String) throws -> JSValue) throws {
        self.init()
        altKey = try member("altKey").isTruthy
        ctrlKey = try member("ctrlKey").isTruthy
        metaKey = try member("metaKey").isTruthy
        for key in [
            "AltGraph", "CapsLock", "Fn", "FnLock", "Hyper", "NumLock", "ScrollLock", "Super", "Symbol",
            "SymbolLock",
        ] {
            if try member("modifier" + key).isTruthy { additional.insert(key) }
        }
        shiftKey = try member("shiftKey").isTruthy
    }
}
