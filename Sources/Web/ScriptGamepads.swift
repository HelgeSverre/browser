import DOM
import Foundation
import JavaScript
import Synchronization

/// The Gamepad API of one window: `navigator.getGamepads()`, `Gamepad`, `GamepadButton`,
/// `GamepadEvent` and the connection events.
final class ScriptGamepads: ScriptMediaRequestQueue {
    private final class ButtonState {
        var reading: GamepadReading.Button

        init(_ reading: GamepadReading.Button) { self.reading = reading }

        static func from(_ receiver: JSValue) throws -> ButtonState {
            guard case .object(let object) = receiver, let state = object.hostState as? ButtonState else {
                throw JSError.type("Expected a GamepadButton receiver")
            }
            return state
        }
    }

    private final class GamepadState: JSReferenceHolder {
        let index: Int
        var reading: GamepadReading
        var isConnected = true
        var timestamp: Double
        /// A script received the gamepad or its connection event.
        var isExposed = false
        let buttonStates: [ButtonState]
        let buttons: JSValue
        /// The frozen array of the current axes, created on the first read.
        var axes: JSValue?

        init(
            index: Int,
            reading: GamepadReading,
            timestamp: Double,
            buttonStates: [ButtonState],
            buttons: JSValue
        ) {
            self.index = index
            self.reading = reading
            self.timestamp = timestamp
            self.buttonStates = buttonStates
            self.buttons = buttons
        }

        func update(_ new: GamepadReading, at timestamp: Double) {
            guard new != reading else { return }
            if new.axes != reading.axes { axes = nil }
            for (state, button) in zip(buttonStates, new.buttons) { state.reading = button }
            reading = new
            self.timestamp = timestamp
        }

        func visitReferences(_ graph: inout JSReferenceGraph) {
            graph.visit(buttons)
            graph.visit(axes)
        }

        static func from(_ receiver: JSValue) throws -> GamepadState {
            guard case .object(let object) = receiver, let state = object.hostState as? GamepadState else {
                throw JSError.type("Expected a Gamepad receiver")
            }
            return state
        }
    }

    private enum Notice {
        case input
        case event
    }

    /// Posts at most one pending input notice, however often a controller reports.
    private final class InputSignal: Sendable {
        let isPending = Atomic(false)
        let notices: DocumentInbox<Notice>
        let now: @Sendable () -> ContinuousClock.Instant

        init(_ notices: DocumentInbox<Notice>, now: @escaping @Sendable () -> ContinuousClock.Instant) {
            self.notices = notices
            self.now = now
        }

        func post() {
            guard !isPending.exchange(true, ordering: .acquiringAndReleasing) else { return }
            notices.post(.input, at: now())
        }
    }

    private static let eventGamepad = JSHostSlot("gamepad")
    private static let connected = "gamepadconnected"
    private static let disconnected = "gamepaddisconnected"

    /// The page replaces this before the first script runs.
    var devices = GamepadDevices.system
    private weak var bridge: ScriptBridge?
    private let notices = DocumentInbox<Notice>()
    private var signal: InputSignal?
    private var observation: (devices: GamepadDevices, id: UUID)?
    /// Gamepads by index. A disconnected gamepad leaves its index to the next one.
    private var gamepads: [(object: JSObject, state: GamepadState)?] = []
    private var events: [(type: String, gamepad: JSObject)] = []
    /// The user pressed a button while this document was visible. Before that, a page cannot
    /// tell that a controller is connected.
    private var hasGesture = false
    private var gamepadPrototype: JSObject?
    private var buttonPrototype: JSObject?
    private var eventPrototype: JSObject?

    deinit { stop() }

    // MARK: Task queue

    var nextDeadline: ContinuousClock.Instant? { notices.nextDeadline }

    func observe(_ wake: @escaping @Sendable () -> Void) { notices.observe(wake) }

    func deliver(before deadline: ContinuousClock.Instant?) {
        guard let notice = notices.take(before: deadline)?.message else { return }
        do {
            switch notice {
            case .input:
                signal?.isPending.store(false, ordering: .releasing)
                try synchronize()
            case .event:
                guard !events.isEmpty else { return }
                let (type, gamepad) = events.removeFirst()
                guard let bridge, isActive(bridge) else { return }
                try bridge.events.dispatch(
                    DOMEvent(type: type),
                    on: bridge.window,
                    prototype: eventPrototype
                ) { Self.eventGamepad[$0] = .object(gamepad) }
            }
        } catch {
            bridge?.reportException(error)
        }
    }

    func cancelAll() {
        stop()
        bridge = nil
        notices.removeAll { _ in true }
        events = []
        gamepads = []
        gamepadPrototype = nil
        buttonPrototype = nil
        eventPrototype = nil
    }

    // MARK: Devices

    private func isActive(_ bridge: ScriptBridge) -> Bool {
        !bridge.isClosed && bridge.windowDocument.window.active === bridge.windowDocument
    }

    private func startIfNeeded() throws {
        guard observation == nil, let bridge else { return }
        let signal = InputSignal(notices, now: bridge.timers.now)
        self.signal = signal
        observation = (devices, devices.observe { signal.post() })
        try synchronize()
    }

    private func stop() {
        guard let observation else { return }
        self.observation = nil
        observation.devices.stopObserving(observation.id)
    }

    /// Applies what the controllers reported since the last call. A hidden document learns only
    /// about disconnections.
    private func synchronize() throws {
        guard let bridge, isActive(bridge) else { return }
        let readings = devices.readings
        for case (let object, let state)? in gamepads
        where !readings.contains(where: { $0.device == state.reading.device }) {
            state.isConnected = false
            gamepads[state.index] = nil
            if state.isExposed { queue(Self.disconnected, object) }
        }
        while case .some(.none) = gamepads.last { gamepads.removeLast() }

        guard !bridge.documentHidden else { return }
        let timestamp = bridge.animationFrames.timestamp(at: bridge.timers.now())
        for reading in readings {
            let known = gamepads.first { $0?.state.reading.device == reading.device } ?? nil
            if let known {
                known.state.update(reading, at: timestamp)
            } else {
                let index = gamepads.firstIndex { $0 == nil } ?? gamepads.count
                let gamepad = try makeGamepad(reading, index: index, timestamp: timestamp, in: bridge.context)
                if index == gamepads.count { gamepads.append(gamepad) } else { gamepads[index] = gamepad }
                if hasGesture { announce(gamepad, at: timestamp) }
            }
        }
        guard !hasGesture, readings.contains(where: { $0.buttons.contains(where: \.isPressed) }) else {
            return
        }
        hasGesture = true
        for case let gamepad? in gamepads { announce(gamepad, at: timestamp) }
    }

    private func announce(_ gamepad: (object: JSObject, state: GamepadState), at timestamp: Double) {
        gamepad.state.isExposed = true
        gamepad.state.timestamp = timestamp
        queue(Self.connected, gamepad.object)
    }

    private func queue(_ type: String, _ gamepad: JSObject) {
        guard let bridge else { return }
        events.append((type, gamepad))
        notices.post(.event, at: bridge.timers.now())
    }

    private func makeGamepad(
        _ reading: GamepadReading,
        index: Int,
        timestamp: Double,
        in context: JSContext
    ) throws -> (object: JSObject, state: GamepadState) {
        guard let gamepadPrototype, let buttonPrototype else {
            throw JSError.host("Gamepad interfaces are unavailable")
        }
        let states = reading.buttons.map(ButtonState.init)
        let buttons = states.map { state in
            let button = context.makeHostObject(prototype: buttonPrototype)
            button.hostState = state
            return JSValue.object(button)
        }
        let state = GamepadState(
            index: index,
            reading: reading,
            timestamp: timestamp,
            buttonStates: states,
            buttons: try Self.frozenArray(buttons, in: context)
        )
        let object = context.makeHostObject(prototype: gamepadPrototype)
        object.hostState = state
        return (object, state)
    }

    private static func frozenArray(_ values: [JSValue], in context: JSContext) throws -> JSValue {
        try context.invoke(
            try context.objectFreeze().get(),
            arguments: [try context.makeArray(values)]
        )
    }

    // MARK: Installation

    private var isInstalled = false

    func installLazy(on navigator: Navigator.Installed, in bridge: ScriptBridge) {
        self.bridge = bridge
        let context = bridge.context
        context.defineLazyGlobals(schema: LazyWebAPIs.gamepads) { [weak self, weak bridge] _ in
            guard let self, let bridge else { return }
            self.ensureInstalled(in: bridge)
        }
        let navigatorObject = navigator.object
        navigator.interface.method("getGamepads", length: 0) {
            [weak self, weak bridge, weak context, weak navigatorObject] receiver, _ in
            guard case .object(let target) = receiver, target === navigatorObject else {
                throw JSError.type("Navigator.getGamepads requires a Navigator receiver")
            }
            guard let self, let bridge, let context else { return .undefined }
            self.ensureInstalled(in: bridge)
            return try context.makeArray(try self.currentGamepads())
        }
        for type in [Self.connected, Self.disconnected] {
            bridge.eventListeners.installHandler(type, on: bridge.window, target: bridge.windowTarget)
        }
        // A page can wait for the event without ever asking for the gamepads.
        let previous = bridge.eventListeners.didChange
        bridge.eventListeners.didChange = { [weak self, weak bridge] in
            previous?()
            guard let self, observation == nil, let bridge, bridge.eventListeners.observes(Self.connected),
                allowsGamepads(bridge)
            else { return }
            self.ensureInstalled(in: bridge)
            do { try startIfNeeded() } catch { bridge.reportException(error) }
        }
    }

    private func ensureInstalled(in bridge: ScriptBridge) {
        guard !isInstalled else { return }
        isInstalled = true
        self.bridge = bridge
        let context = bridge.context
        gamepadPrototype = context.installHostInterface("Gamepad") { interface in
            interface.getter("id") { .string(try GamepadState.from($0).reading.name) }
            interface.getter("index") { .number(Double(try GamepadState.from($0).index)) }
            interface.getter("connected") { .boolean(try GamepadState.from($0).isConnected) }
            interface.getter("timestamp") { .number(try GamepadState.from($0).timestamp) }
            interface.getter("mapping") {
                .string(try GamepadState.from($0).reading.isStandard ? "standard" : "")
            }
            interface.getter("axes") { [weak context] receiver in
                let state = try GamepadState.from(receiver)
                if let axes = state.axes { return axes }
                guard let context else { return .undefined }
                let axes = try Self.frozenArray(state.reading.axes.map(JSValue.number), in: context)
                state.axes = axes
                return axes
            }
            interface.getter("buttons") { try GamepadState.from($0).buttons }
        }
        buttonPrototype = context.installHostInterface("GamepadButton") { interface in
            interface.getter("pressed") { .boolean(try ButtonState.from($0).reading.isPressed) }
            interface.getter("touched") { .boolean(try ButtonState.from($0).reading.isTouched) }
            interface.getter("value") { .number(try ButtonState.from($0).reading.value) }
        }
        installEvent(in: context, events: bridge.events)
    }

    func install(on navigator: Navigator.Installed, in bridge: ScriptBridge) {
        ensureInstalled(in: bridge)
        let context = bridge.context

        let navigatorObject = navigator.object
        navigator.interface.method("getGamepads", length: 0) {
            [weak self, weak context, weak navigatorObject] receiver, _ in
            guard case .object(let target) = receiver, target === navigatorObject else {
                throw JSError.type("Navigator.getGamepads requires a Navigator receiver")
            }
            guard let context else { return .undefined }
            return try context.makeArray(try self?.currentGamepads() ?? [])
        }
        for type in [Self.connected, Self.disconnected] {
            bridge.eventListeners.installHandler(type, on: bridge.window, target: bridge.windowTarget)
        }
        // A page can wait for the event without ever asking for the gamepads.
        let previous = bridge.eventListeners.didChange
        bridge.eventListeners.didChange = { [weak self, weak bridge] in
            previous?()
            guard let self, observation == nil, let bridge, bridge.eventListeners.observes(Self.connected),
                allowsGamepads(bridge)
            else { return }
            do { try startIfNeeded() } catch { bridge.reportException(error) }
        }
    }

    private func allowsGamepads(_ bridge: ScriptBridge) -> Bool {
        bridge.policy.network?.clientHints.policy?.allowsFeature("gamepad") ?? true
    }

    private func currentGamepads() throws -> [JSValue] {
        guard let bridge, isActive(bridge) else { return [] }
        guard allowsGamepads(bridge) else {
            throw JSHostException("SecurityError", "Permissions Policy disallows gamepad access")
        }
        try startIfNeeded()
        try synchronize()
        guard hasGesture else { return [] }
        return gamepads.map { gamepad in
            guard let gamepad else { return .null }
            gamepad.state.isExposed = true
            return .object(gamepad.object)
        }
    }

    private func installEvent(in context: JSContext, events: EventInterfaces) {
        let interface = context.installHostInterface(
            "GamepadEvent",
            length: 2,
            inheriting: events.eventPrototype
        ) { [weak events, weak context] object, arguments in
            guard let events, let context else { throw JSError.host("Context closed") }
            guard arguments.count >= 2 else {
                throw JSError.type("GamepadEvent requires a type and a dictionary")
            }
            let options = try events.initializeConstructedEvent(object, arguments: arguments)
            guard case .object = options else { throw JSError.type("GamepadEventInit.gamepad is required") }
            let gamepad = try context.property("gamepad", of: options)
            _ = try GamepadState.from(gamepad)
            Self.eventGamepad[object] = gamepad
        }
        interface.getter("gamepad") { receiver in
            guard case .object(let object) = receiver, let gamepad = Self.eventGamepad[object] else {
                throw JSError.type("Expected a GamepadEvent receiver")
            }
            return gamepad
        }
        eventPrototype = interface.prototype
    }
}
