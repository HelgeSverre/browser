import CoreGraphics
import DOM
import Foundation
import JavaScript

/// The display in logical pixels, independent of the document's zoom and viewport.
/// For headless output the default depth is that of the RGB channels in BGRA8.
public struct ScreenMetrics: Equatable, Sendable {
    let size: CGSize
    let availableSize: CGSize
    /// The top-left corner of the available area in the web-exposed screen area.
    let availableOrigin: CGPoint
    let colorDepth: Int
    let angle: Int

    public init(
        size: CGSize,
        availableSize: CGSize? = nil,
        availableOrigin: CGPoint = .zero,
        colorDepth: Int = 3 * UInt8.bitWidth,
        angle: Int = 0
    ) {
        func rounded(_ size: CGSize) -> CGSize {
            CGSize(width: size.width.rounded(), height: size.height.rounded())
        }
        self.size = rounded(size)
        self.availableSize = rounded(availableSize ?? size)
        self.availableOrigin = CGPoint(x: availableOrigin.x.rounded(), y: availableOrigin.y.rounded())
        self.colorDepth = colorDepth
        // Screen Orientation §2.2 measures quarter turns counterclockwise from natural.
        self.angle = ((angle % 360) + 360) % 360
    }

    var orientation: String {
        let portrait = size.height > size.width || (size.height == size.width && angle % 180 != 0)
        return (portrait ? "portrait" : "landscape") + (angle < 180 ? "-primary" : "-secondary")
    }
}

/// Position and dimensions of the client window in CSS pixels.
///
/// The web-exposed screen area has a top-left origin. The native shell converts
/// AppKit's global bottom-left coordinates before supplying this value.
public struct WindowMetrics: Equatable, Sendable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public init(x: Double = 0, y: Double = 0, width: Double = 0, height: Double = 0) {
        self.x = x.isFinite ? x : 0
        self.y = y.isFinite ? y : 0
        self.width = width.isFinite ? max(0, width) : 0
        self.height = height.isFinite ? max(0, height) : 0
    }

    public init(viewport: CGSize) {
        self.init(width: viewport.width, height: viewport.height)
    }
}

final class ScriptWindowMetrics {
    private(set) var current: WindowMetrics

    init(_ current: WindowMetrics) {
        self.current = current
    }

    func update(to next: WindowMetrics) {
        current = next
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

    private var isInstalled = false

    func dispatchChanges() throws {
        hasChanges = false
        let rotated = orientationChanged
        orientationChanged = false
        guard isInstalled else { return }
        try screen.dispatchEvent(DOMEvent(type: "change"))
        if rotated { try orientation.dispatchEvent(DOMEvent(type: "change")) }
    }

    func installLazy(in bridge: ScriptBridge) {
        bridge.context.defineLazyGlobals(schema: LazyWebAPIs.screen) { [weak self, weak bridge] _ in
            guard let self, let bridge else { return }
            self.install(in: bridge)
        }
    }

    func install(in bridge: ScriptBridge) {
        guard !isInstalled else { return }
        isInstalled = true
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
                ("availLeft", { .number($0.availableOrigin.x) }),
                ("availTop", { .number($0.availableOrigin.y) }),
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
