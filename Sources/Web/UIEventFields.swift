import DOM
import JavaScript

struct UIEventFields {
    private let view = EventAttribute("view")
    private let detail = EventAttribute("detail")
    private let relatedTarget = EventAttribute("relatedTarget")

    private func initialize(_ object: JSObject, view: JSValue, detail: Int) {
        self.view.slot[object] = view
        self.detail.slot[object] = .number(Double(detail))
    }

    func initializeNative(_ object: JSObject, event: DOMEvent, view: JSValue, related: JSValue) {
        initialize(object, view: view, detail: event.mouse?.detail ?? 0)
        if event.mouse != nil { relatedTarget.slot[object] = related }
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
        initialize(object, view: view, detail: detail)
        if name == "InputEvent" {
            let data: String?
            switch try member("data") {
            case .undefined, .null: data = nil
            case let value: data = try context.string(value)
            }
            // Plain-text controls have no DataTransfer or StaticRange payload.
            switch try member("dataTransfer") {
            case .undefined, .null: break
            default: throw JSError.type("Expected a DataTransfer")
            }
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
            mouse.modifiers.altKey = try member("altKey").isTruthy
            mouse.modifiers.ctrlKey = try member("ctrlKey").isTruthy
            mouse.modifiers.metaKey = try member("metaKey").isTruthy
            mouse.modifiers.shiftKey = try member("shiftKey").isTruthy
            mouse.button = try Int(Int16(truncatingIfNeeded: context.int32(member("button"))))
            mouse.buttons = try Int(UInt16(truncatingIfNeeded: context.int32(member("buttons"))))
            mouse.clientX = try context.eventNumber(member("clientX"))
            mouse.clientY = try context.eventNumber(member("clientY"))
            switch try member("relatedTarget") {
            case .undefined, .null: relatedTarget.slot[object] = .null
            case .object(let target) where target.hostState is DOMEventTarget:
                relatedTarget.slot[object] = .object(target)
                event.relatedTarget = target.hostState as? DOMEventTarget
            default: throw JSError.type("Expected an EventTarget")
            }
            event.mouse = mouse
        }
    }

    func install(on interface: JSHostInterface) {
        view.install(on: interface)
        detail.install(on: interface)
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
        interface.getter("dataTransfer") {
            _ = try input($0)
            return .null
        }
        interface.method("getTargetRanges", length: 0) { [weak context] receiver, _ in
            _ = try input(receiver)
            return try context?.makeArray([]) ?? .undefined
        }
    }

    func installMouse(on interface: JSHostInterface) {
        func mouse(_ receiver: JSValue) throws -> MouseEventDetails {
            guard case .object(let object) = receiver, let mouse = (object.hostState as? DOMEvent)?.mouse
            else { throw JSError.type("Expected a MouseEvent") }
            return mouse
        }
        relatedTarget.install(on: interface)
        interface.getter("button") { .number(Double(try mouse($0).button)) }
        interface.getter("buttons") { .number(Double(try mouse($0).buttons)) }
        interface.getter("clientX") { .number(try mouse($0).clientX) }
        interface.getter("clientY") { .number(try mouse($0).clientY) }
        interface.getter("metaKey") { .boolean(try mouse($0).modifiers.metaKey) }
        interface.getter("shiftKey") { .boolean(try mouse($0).modifiers.shiftKey) }
        interface.getter("ctrlKey") { .boolean(try mouse($0).modifiers.ctrlKey) }
        interface.getter("altKey") { .boolean(try mouse($0).modifiers.altKey) }
    }
}
