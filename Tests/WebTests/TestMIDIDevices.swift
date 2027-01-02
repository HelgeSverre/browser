import Foundation
import Synchronization

@testable import Web

/// Test-owned MIDI system. A new connection sees the current endpoint list.
final class TestMIDIDevices: MIDIDeviceProvider {
    private typealias Delivery = (receive: MIDIDeviceEvent.Receiver, event: MIDIDeviceEvent)

    private struct Client {
        let receive: MIDIDeviceEvent.Receiver
        var ports: Set<String> = []
    }

    struct Transmission: Equatable, Sendable {
        let port: String
        let bytes: [UInt8]
        let time: ContinuousClock.Instant
    }

    private struct State {
        var output: [Transmission] = []
        var scheduled: [(owner: UUID, message: Transmission)] = []
        var now = ContinuousClock.now
        var busy: Set<String> = []
        var clients: [UUID: Client] = [:]
        var discoveries = 0
        var allowsSoftware = true
        var pending = TaskQueue<Delivery>()
        var delivering = false
        var paused = false
        var endpoints: [MIDIEndpoint]
        var error: MIDIDeviceEvent.StartupError?

        mutating func cancel(_ owner: UUID, port: String? = nil) {
            scheduled.removeAll { $0.owner == owner && (port == nil || $0.message.port == port) }
        }
    }

    private let state: Mutex<State>

    init(_ endpoints: [MIDIEndpoint] = []) {
        state = Mutex(State(endpoints: endpoints))
    }

    var now: ContinuousClock.Instant { state.withLock { $0.now } }

    func advance(by duration: Duration) {
        precondition(duration >= .zero)
        state.withLock { state in
            state.now += duration
            // Swift's stable sort keeps submission order for equal deadlines.
            state.scheduled.sort { $0.message.time < $1.message.time }
            let due = state.scheduled.prefix { $0.message.time <= state.now }
            state.output.append(contentsOf: due.map(\.message))
            state.scheduled.removeFirst(due.count)
        }
    }

    var output: [Transmission] { state.withLock { $0.output } }
    var discoveries: Int { state.withLock { $0.discoveries } }
    var allowsSoftwareSynthesizers: Bool {
        get { state.withLock { $0.allowsSoftware } }
        set { state.withLock { $0.allowsSoftware = newValue } }
    }
    var activeSessions: Int { state.withLock { $0.clients.count } }

    var busy: Set<String> {
        get { state.withLock { $0.busy } }
        set { state.withLock { $0.busy = newValue } }
    }

    func inject(_ bytes: [UInt8], from id: String) {
        update { state in
            guard state.endpoints.contains(where: { $0.id == id && $0.direction == .input }) else { return }
            let received = state.now
            for client in state.clients.values where client.ports.contains(id) {
                state.pending.append((client.receive, .input(id, bytes: bytes, received: received)))
            }
        }
    }

    // Keep replies in device order, even when a wake callback reenters the provider.
    // Never call the consumer while holding the state lock.
    private func update(_ change: (inout State) -> Void) {
        let shouldDeliver = state.withLock { state in
            change(&state)
            guard !state.delivering, !state.paused, !state.pending.isEmpty else { return false }
            state.delivering = true
            return true
        }
        guard shouldDeliver else { return }
        while let delivery = nextDelivery() { delivery.receive(delivery.event, now) }
    }

    private func nextDelivery() -> Delivery? {
        state.withLock { state in
            guard !state.paused, !state.pending.isEmpty else {
                state.delivering = false
                return nil
            }
            return state.pending.take()
        }
    }

    /// Suspended callbacks remain in flight, even when their session subsequently disconnects.
    var deliveryPaused: Bool {
        get { state.withLock { $0.paused } }
        set { update { $0.paused = newValue } }
    }

    var initializationError: MIDIDeviceEvent.StartupError? {
        get { state.withLock { $0.error } }
        set { state.withLock { $0.error = newValue } }
    }

    var endpoints: [MIDIEndpoint] {
        get { state.withLock { $0.endpoints } }
        set {
            update { state in
                guard state.endpoints != newValue else { return }
                state.endpoints = newValue
                let connected = Set(newValue.map(\.id))
                state.scheduled.removeAll { !connected.contains($0.message.port) }
                for id in state.clients.keys {
                    state.clients[id]?.ports.formIntersection(connected)
                }
                for client in state.clients.values {
                    state.pending.append((client.receive, .endpoints(newValue)))
                }
            }
        }
    }

    func connect(_ receive: @escaping MIDIDeviceEvent.Receiver) -> any MIDIDeviceSession {
        let id = UUID()
        update { state in
            state.discoveries += 1
            if let error = state.error {
                state.pending.append((receive, .failed(error)))
            } else {
                state.clients[id] = Client(receive: receive)
                state.pending.append((receive, .endpoints(state.endpoints)))
            }
        }
        return Session(devices: self, id: id)
    }

    private struct Session: MIDIDeviceSession {
        let devices: TestMIDIDevices
        let id: UUID

        func open(_ port: String) {
            devices.update { state in
                guard let receive = state.clients[id]?.receive else { return }
                guard state.endpoints.contains(where: { $0.id == port }) else {
                    state.pending.append((receive, .openFailed(port, .disconnected)))
                    return
                }
                if state.busy.contains(port) {
                    state.pending.append((receive, .openFailed(port, .busy)))
                    return
                }
                state.clients[id]?.ports.insert(port)
                state.pending.append((receive, .opened(port)))
            }
        }

        func close(_ port: String) {
            devices.update { state in
                guard let receive = state.clients[id]?.receive else { return }
                state.clients[id]?.ports.remove(port)
                state.cancel(id, port: port)
                state.pending.append((receive, .closed(port)))
            }
        }

        func send(_ bytes: [UInt8], to port: String, at deadline: ContinuousClock.Instant) {
            devices.state.withLock { state in
                guard state.clients[id]?.ports.contains(port) == true,
                    state.endpoints.contains(where: { $0.id == port && $0.direction == .output })
                else { return }
                let message = Transmission(port: port, bytes: bytes, time: max(deadline, state.now))
                if deadline <= state.now {
                    state.output.append(message)
                } else {
                    state.scheduled.append((id, message))
                }
            }
        }

        func clear(_ port: String) {
            devices.state.withLock { state in
                state.cancel(id, port: port)
            }
        }

        func disconnect() {
            devices.state.withLock { state in
                state.clients[id] = nil
                state.cancel(id)
            }
        }
    }
}
