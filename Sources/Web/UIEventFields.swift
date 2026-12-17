import DOM
import JavaScript

struct UIEventFields {
    private let view = EventAttribute("view")
    private let detail = EventAttribute("detail")
    private let which = EventAttribute("which")
    private let relatedTarget = EventAttribute("relatedTarget")
    private let dataTransfer = EventAttribute("dataTransfer")

    private func initialize(_ object: JSObject, view: JSValue, detail: Int, which: UInt32 = 0) {
        self.view.slot[object] = view
        self.detail.slot[object] = .number(Double(detail))
        self.which.slot[object] = .number(Double(which))
    }

    func initializeNative(_ object: JSObject, event: DOMEvent, view: JSValue) {
        initialize(object, view: view, detail: event.mouse?.detail ?? 0)
        if event.input != nil { dataTransfer.slot[object] = .null }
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
        if name == "CompositionEvent" {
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
        } else if name == "MouseEvent" {
            var mouse = MouseEventDetails()
            mouse.detail = detail
            mouse.modifiers = try DOMEventModifiers(member: member)
            mouse.button = try Int(Int16(truncatingIfNeeded: context.int32(member("button"))))
            mouse.buttons = try Int(UInt16(truncatingIfNeeded: context.int32(member("buttons"))))
            mouse.clientX = try context.eventNumber(member("clientX"))
            mouse.clientY = try context.eventNumber(member("clientY"))
            switch try member("relatedTarget") {
            case .undefined, .null: relatedTarget.slot[object] = .null
            case .object(let target) where target.eventTarget != nil:
                relatedTarget.slot[object] = .object(target)
                event.relatedTarget = target.eventTarget
            default: throw JSError.type("Expected an EventTarget")
            }
            event.mouse = mouse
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
        for (location, suffix) in ["STANDARD", "LEFT", "RIGHT", "NUMPAD"].enumerated() {
            let name = "DOM_KEY_LOCATION_" + suffix
            let value = JSValue.number(Double(location))
            interface.prototype.defineConstant(name, value: value)
            if case .object(let constructor) = interface.prototype["constructor"] {
                constructor.defineConstant(name, value: value)
            }
        }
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
        wrap: @escaping (DOMEventTarget) -> JSValue
    ) {
        func mouse(_ receiver: JSValue) throws -> MouseEventDetails {
            guard case .object(let object) = receiver, let mouse = (object.hostState as? DOMEvent)?.mouse
            else { throw JSError.type("Expected a MouseEvent") }
            return mouse
        }
        interface.getter("relatedTarget") { [relatedTarget] receiver in
            guard case .object(let object) = receiver, let event = object.hostState as? DOMEvent,
                event.mouse != nil
            else { throw JSError.type("Expected a MouseEvent") }
            guard let related = event.relatedTarget else { return .null }
            if case .object(let original)? = relatedTarget.slot[object], original.eventTarget === related {
                return .object(original)
            }
            return wrap(related)
        }
        interface.getter("button") { .number(Double(try mouse($0).button)) }
        interface.getter("buttons") { .number(Double(try mouse($0).buttons)) }
        interface.getter("clientX") { .number(try mouse($0).clientX) }
        interface.getter("clientY") { .number(try mouse($0).clientY) }
        installModifiers(on: interface, in: context) { try mouse($0).modifiers }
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
