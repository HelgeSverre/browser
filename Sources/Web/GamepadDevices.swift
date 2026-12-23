import Foundation
import GameController
import Synchronization

/// The input state of one connected controller.
package struct GamepadReading: Sendable, Equatable {
    package struct Button: Sendable, Equatable {
        package var isPressed: Bool
        package var isTouched: Bool
        package var value: Double

        package init(isPressed: Bool, isTouched: Bool? = nil, value: Double? = nil) {
            self.isPressed = isPressed
            self.isTouched = isTouched ?? isPressed
            self.value = value ?? (isPressed ? 1 : 0)
        }
    }

    /// Identifies one connection. A controller that reconnects gets another number.
    package let device: Int
    package var name: String
    /// The buttons and axes follow the standard gamepad layout.
    package var isStandard: Bool
    package var buttons: [Button]
    package var axes: [Double]

    package init(device: Int, name: String, isStandard: Bool, buttons: [Button], axes: [Double]) {
        self.device = device
        self.name = name
        self.isStandard = isStandard
        self.buttons = buttons
        self.axes = axes
    }
}

/// The controllers of this Mac, shared by all documents. Input arrives on the main thread,
/// while each document reads it on its own executor.
package final class GamepadDevices: Sendable {
    private struct State {
        var readings: [GamepadReading] = []
        var observers: [UUID: @Sendable () -> Void] = [:]
        var isStarted = false
    }

    /// Listens to the Game Controller framework once a document first asks for gamepads.
    package static let system = GamepadDevices { devices in
        Task { @MainActor in GameControllerMonitor.shared.start(updating: devices) }
    }

    private let state = Mutex(State())
    private let start: @Sendable (GamepadDevices) -> Void

    package init(start: @escaping @Sendable (GamepadDevices) -> Void = { _ in }) { self.start = start }

    /// The connected controllers in the order of their connection.
    package var readings: [GamepadReading] { state.withLock { $0.readings } }

    /// Connects a controller or replaces the state of a connected one.
    package func update(_ reading: GamepadReading) {
        change { readings in
            if let index = readings.firstIndex(where: { $0.device == reading.device }) {
                guard readings[index] != reading else { return false }
                readings[index] = reading
            } else {
                readings.append(reading)
            }
            return true
        }
    }

    package func disconnect(_ device: Int) {
        change { readings in
            let count = readings.count
            readings.removeAll { $0.device == device }
            return readings.count != count
        }
    }

    private func change(_ body: (inout [GamepadReading]) -> Bool) {
        let observers = state.withLock { state in
            body(&state.readings) ? Array(state.observers.values) : []
        }
        for observer in observers { observer() }
    }

    func observe(_ change: @escaping @Sendable () -> Void) -> UUID {
        let id = UUID()
        let isFirst = state.withLock { state in
            state.observers[id] = change
            defer { state.isStarted = true }
            return !state.isStarted
        }
        if isFirst { start(self) }
        return id
    }

    func stopObserving(_ id: UUID) {
        _ = state.withLock { $0.observers.removeValue(forKey: id) }
    }
}

/// Translates controllers of the Game Controller framework. The framework delivers input only
/// while the app is in front.
@MainActor
private final class GameControllerMonitor {
    static let shared = GameControllerMonitor()

    private var devices: GamepadDevices?
    private var controllers: [ObjectIdentifier: (number: Int, controller: GCController)] = [:]
    private var lastNumber = 0

    func start(updating devices: GamepadDevices) {
        guard self.devices == nil else { return }
        self.devices = devices
        let center = NotificationCenter.default
        center.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.connectAll() }
        }
        center.addObserver(forName: .GCControllerDidDisconnect, object: nil, queue: .main) {
            [weak self] notification in
            guard let id = (notification.object as? GCController).map(ObjectIdentifier.init) else { return }
            MainActor.assumeIsolated { self?.disconnect(id) }
        }
        connectAll()
    }

    private func connectAll() {
        for controller in GCController.controllers() {
            let id = ObjectIdentifier(controller)
            guard controllers[id] == nil else { continue }
            lastNumber += 1
            controllers[id] = (lastNumber, controller)
            let changed: @Sendable () -> Void = { [weak self] in
                MainActor.assumeIsolated { self?.read(id) }
            }
            // The framework calls these handlers on the main queue.
            if let gamepad = controller.extendedGamepad {
                gamepad.valueChangedHandler = { _, _ in changed() }
            } else {
                controller.physicalInputProfile.valueDidChangeHandler = { _, _ in changed() }
            }
            read(id)
        }
    }

    private func disconnect(_ id: ObjectIdentifier) {
        guard let entry = controllers.removeValue(forKey: id) else { return }
        devices?.disconnect(entry.number)
    }

    private func read(_ id: ObjectIdentifier) {
        guard let (number, controller) = controllers[id] else { return }
        let gamepad = controller.extendedGamepad
        let (buttons, axes) =
            gamepad.map(Self.standardLayout) ?? Self.genericLayout(controller.physicalInputProfile)
        devices?.update(
            GamepadReading(
                device: number,
                name: controller.vendorName ?? controller.productCategory,
                isStandard: gamepad != nil,
                buttons: buttons,
                axes: axes
            )
        )
    }

    /// The standard gamepad of the Gamepad specification, whose vertical axes point down.
    private static func standardLayout(_ gamepad: GCExtendedGamepad) -> ([GamepadReading.Button], [Double]) {
        var inputs: [GCControllerButtonInput?] = [
            gamepad.buttonA, gamepad.buttonB, gamepad.buttonX, gamepad.buttonY,
            gamepad.leftShoulder, gamepad.rightShoulder, gamepad.leftTrigger, gamepad.rightTrigger,
            gamepad.buttonOptions, gamepad.buttonMenu,
            gamepad.leftThumbstickButton, gamepad.rightThumbstickButton,
            gamepad.dpad.up, gamepad.dpad.down, gamepad.dpad.left, gamepad.dpad.right,
        ]
        if let home = gamepad.buttonHome { inputs.append(home) }
        return (inputs.map(button), axes([gamepad.leftThumbstick, gamepad.rightThumbstick]))
    }

    /// A controller without the standard layout reports its elements in the order of their names.
    private static func genericLayout(_ profile: GCPhysicalInputProfile) -> (
        [GamepadReading.Button], [Double]
    ) {
        // The framework lists an element under each of its aliases.
        func unique<Element: AnyObject>(_ elements: [String: Element]) -> [Element] {
            var seen: Set<ObjectIdentifier> = []
            return elements.sorted { $0.key < $1.key }.map(\.value)
                .filter { seen.insert(ObjectIdentifier($0)).inserted }
        }
        return (unique(profile.buttons).map(button), axes(unique(profile.dpads)))
    }

    private static func button(_ input: GCControllerButtonInput?) -> GamepadReading.Button {
        guard let input else { return GamepadReading.Button(isPressed: false) }
        return GamepadReading.Button(
            isPressed: input.isPressed,
            isTouched: input.isTouched || input.isPressed || input.value > 0,
            value: Double(input.value)
        )
    }

    private static func axes(_ pads: [GCControllerDirectionPad]) -> [Double] {
        pads.flatMap { [Double($0.xAxis.value), 0 - Double($0.yAxis.value)] }
    }
}
