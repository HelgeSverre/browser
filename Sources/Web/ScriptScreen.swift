import DOM
import Foundation
import JavaScript

/// The display in logical pixels, independent of the document's zoom and viewport.
/// For headless output the default depth is that of the RGB channels in BGRA8.
public struct ScreenMetrics: Equatable, Sendable {
    let size: CGSize
    let availableSize: CGSize
    let colorDepth: Int
    let angle: Int

    public init(
        size: CGSize,
        availableSize: CGSize? = nil,
        colorDepth: Int = 3 * UInt8.bitWidth,
        angle: Int = 0
    ) {
        func rounded(_ size: CGSize) -> CGSize {
            CGSize(width: size.width.rounded(), height: size.height.rounded())
        }
        self.size = rounded(size)
        self.availableSize = rounded(availableSize ?? size)
        self.colorDepth = colorDepth
        // Screen Orientation §2.2 measures quarter turns counterclockwise from natural.
        self.angle = ((angle % 360) + 360) % 360
    }

    var orientation: String {
        let portrait = size.height > size.width || (size.height == size.width && angle % 180 != 0)
        return (portrait ? "portrait" : "landscape") + (angle < 180 ? "-primary" : "-secondary")
    }
}

final class ScriptScreen {
    private let screen = DOMEventTarget()
    private let orientation = DOMEventTarget()
    private var metrics: ScreenMetrics
    private(set) var hasChanges = false
    private var orientationChanged = false

    init(_ metrics: ScreenMetrics) {
        self.metrics = metrics
    }

    func update(to next: ScreenMetrics) {
        guard metrics != next else { return }
        if metrics.angle != next.angle || metrics.orientation != next.orientation {
            orientationChanged = true
        }
        metrics = next
        hasChanges = true
    }

    func dispatchChanges() throws {
        hasChanges = false
        let rotated = orientationChanged
        orientationChanged = false
        try screen.dispatchEvent(DOMEvent(type: "change"))
        if rotated { try orientation.dispatchEvent(DOMEvent(type: "change")) }
    }

    func install(in bridge: ScriptBridge) {
        func object(
            _ name: String,
            target: DOMEventTarget,
            changeHandler: Bool,
            attributes: [(String, (ScreenMetrics) -> JSValue)]
        ) -> JSObject {
            func check(_ receiver: JSValue) throws {
                guard case .object(let object) = receiver, object.hostState === target else {
                    throw JSError.type("Expected a \(name)")
                }
            }
            let prototype = bridge.context.installHostInterface(
                name,
                inheriting: bridge.events.targetPrototype
            ) {
                interface in
                for (key, value) in attributes {
                    interface.getter(key) { [self] receiver in
                        try check(receiver)
                        return value(metrics)
                    }
                }
                if changeHandler {
                    interface.accessor(
                        "onchange",
                        get: { [weak bridge] receiver in
                            try check(receiver)
                            return bridge?.eventListeners.handler("change", on: target) ?? .null
                        },
                        set: { [weak bridge] receiver, value in
                            try check(receiver)
                            bridge?.eventListeners.setHandler("change", on: target, to: value)
                        }
                    )
                }
            }
            let object = bridge.context.makeHostObject(prototype: prototype)
            object.hostState = target
            bridge.register(object, for: target)
            return object
        }
        let rotation = object(
            "ScreenOrientation",
            target: orientation,
            changeHandler: true,
            attributes: [
                ("type", { .string($0.orientation) }),
                ("angle", { .number(Double($0.angle)) }),
            ]
        )
        let display = object(
            "Screen",
            target: screen,
            changeHandler: bridge.policy.isSecureContext,
            attributes: [
                ("width", { .number($0.size.width) }),
                ("height", { .number($0.size.height) }),
                ("availWidth", { .number($0.availableSize.width) }),
                ("availHeight", { .number($0.availableSize.height) }),
                ("colorDepth", { .number(Double($0.colorDepth)) }),
                ("pixelDepth", { .number(Double($0.colorDepth)) }),
                ("orientation", { [weak rotation] _ in rotation.map(JSValue.object) ?? .null }),
            ]
        )
        bridge.window.defineThrowingAccessor(
            "screen",
            getter: { .object(display) },
            setter: { [weak context = bridge.context] value in context?.setGlobal("screen", value: value) }
        )
    }
}
