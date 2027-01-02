import CoreMIDI
import Foundation
import Synchronization

/// Construction has no side effects. Only an approved access creates a session.
package struct CoreMIDIDevices: MIDIDeviceProvider {
    package init() {}
    package var now: ContinuousClock.Instant { .now }

    package func connect(_ receive: @escaping MIDIDeviceEvent.Receiver) -> any MIDIDeviceSession {
        let session = CoreMIDISession(receive)
        DispatchQueue.main.async { CoreMIDIHub.connect(session) }
        return session
    }
}

/// CoreMIDI recommends keeping the process client alive. Open ports and pending
/// transmissions belong to individual sessions and are released independently.
private final class CoreMIDIHub: @unchecked Sendable {
    static let queue = DispatchQueue(label: "Browser.MIDI")
    static let shared = CoreMIDIHub()
    @MainActor private static var client: MIDIClientRef = 0
    private let sessions = WeakObjectSet<CoreMIDISession>()
    private var identities: [String: String] = [:]

    struct Port: Equatable {
        let endpoint: MIDIEndpoint
        let ref: MIDIEndpointRef
    }

    // CoreMIDI delivers setup notifications through the first client's run loop.
    // Register on the app's running loop and confine discovery and I/O to the hub queue.
    @MainActor static func connect(_ session: CoreMIDISession) {
        guard !session.stopped else { return }
        if client == 0 {
            let status = MIDIClientCreateWithBlock("Browser" as CFString, &client) { @Sendable _ in
                Self.queue.async { Self.shared.refresh() }
            }
            guard status == noErr else {
                session.emit(.failed(.initializationFailed))
                return
            }
        }
        let handle = client
        queue.async {
            guard !session.stopped else { return }
            shared.sessions.add(session)
            session.start(handle, ports: shared.snapshot())
        }
    }

    private func refresh() {
        let live = sessions.allObjects.filter { !$0.stopped }
        guard !live.isEmpty else { return }
        let ports = snapshot()
        for session in live { session.update(ports) }
    }

    private func snapshot() -> [Port] {
        var result: [Port] = []
        for index in 0..<MIDIGetNumberOfSources() {
            if let port = describe(MIDIGetSource(index), .input) { result.append(port) }
        }
        for index in 0..<MIDIGetNumberOfDestinations() {
            if let port = describe(MIDIGetDestination(index), .output) { result.append(port) }
        }
        return result
    }

    private func describe(_ ref: MIDIEndpointRef, _ direction: MIDIEndpoint.Direction) -> Port? {
        guard ref != 0 else { return nil }
        func integer(_ key: CFString) -> Int32? {
            var value: Int32 = 0
            return MIDIObjectGetIntegerProperty(ref, key, &value) == noErr ? value : nil
        }
        func string(_ key: CFString) -> String? {
            var value: Unmanaged<CFString>?
            guard MIDIObjectGetStringProperty(ref, key, &value) == noErr else { return nil }
            return value?.takeRetainedValue() as String?
        }
        guard integer(kMIDIPropertyOffline) != 1, integer(kMIDIPropertyPrivate) != 1 else { return nil }
        let uid = integer(kMIDIPropertyUniqueID) ?? 0
        let key = "\(direction)-" + (uid != 0 ? "id-\(uid)" : "ref-\(ref)")
        let id = identities[key] ?? UUID().uuidString
        identities[key] = id
        var entity: MIDIEntityRef = 0
        MIDIEndpointGetEntity(ref, &entity)
        // CoreMIDI has no universal synthesizer flag. A virtual destination
        // advertising an instrument is opt-in. Unmarked virtual cables stay visible.
        let instrument =
            direction == .output
            && (integer(kMIDIPropertySupportsGeneralMIDI) == 1
                || integer(kMIDIPropertyIsSampler) == 1 || integer(kMIDIPropertyIsDrumMachine) == 1)
        let kind: MIDIEndpoint.Kind =
            entity != 0 ? .hardware : instrument ? .softwareSynthesizer : .virtualCable
        let endpoint = MIDIEndpoint(
            id: id,
            direction: direction,
            kind: kind,
            manufacturer: string(kMIDIPropertyManufacturer),
            name: string(kMIDIPropertyDisplayName) ?? string(kMIDIPropertyName),
            version: integer(kMIDIPropertyDriverVersion).map(String.init)
        )
        return Port(endpoint: endpoint, ref: ref)
    }
}

/// State is confined to the hub queue except cancellation flags used to
/// interrupt a long SysEx transmission from the document or worker executor.
private final class CoreMIDISession: MIDIDeviceSession, @unchecked Sendable {
    private final class Ticket: Sendable {
        let cancelled = Atomic(false)
    }
    private struct Output {
        let id: String
        let bytes: [UInt8]
        let deadline: ContinuousClock.Instant
        let ticket: Ticket
    }
    private struct Handle {
        let port: MIDIPortRef
        let token: UUID
    }
    private let receive: MIDIDeviceEvent.Receiver
    private let disconnected = Atomic(false)
    private let tickets = Mutex<[String: Ticket]>([:])
    private var client: MIDIClientRef = 0
    private var ports: [CoreMIDIHub.Port]?
    private var handles: [String: Handle] = [:]
    private var scheduled: [Output] = []
    private var timer: Task<Void, Never>?
    private var next: ContinuousClock.Instant?
    var stopped: Bool { disconnected.load(ordering: .acquiring) }

    init(_ receive: @escaping MIDIDeviceEvent.Receiver) { self.receive = receive }

    func emit(_ event: MIDIDeviceEvent) {
        if !stopped { receive(event, .now) }
    }

    func start(_ client: MIDIClientRef, ports: [CoreMIDIHub.Port]) {
        self.client = client
        update(ports)
    }

    func update(_ snapshot: [CoreMIDIHub.Port]) {
        guard !stopped, ports != snapshot else { return }
        var replaced = Set<String>()
        for old in ports ?? [] {
            let id = old.endpoint.id
            let current = snapshot.first { $0.endpoint.id == id }
            if current?.ref != old.ref {
                dispose(id)
                if current != nil { replaced.insert(id) }
            }
        }
        ports = snapshot
        let endpoints = snapshot.map(\.endpoint)
        if !replaced.isEmpty { emit(.endpoints(endpoints.filter { !replaced.contains($0.id) })) }
        emit(.endpoints(endpoints))
    }

    func open(_ id: String) {
        CoreMIDIHub.queue.async { [self] in
            guard !stopped else { return }
            guard let device = ports?.first(where: { $0.endpoint.id == id }) else {
                return emit(.openFailed(id, .disconnected))
            }
            if handles[id] != nil { return emit(.opened(id)) }
            var port: MIDIPortRef = 0
            let token = UUID()
            var result: OSStatus
            if device.endpoint.direction == .input {
                result = MIDIInputPortCreateWithProtocol(client, "Input" as CFString, ._1_0, &port) {
                    [weak self] list, _ in
                    let clock = MIDIHostClock()
                    MIDIUniversalPackets.copy(list) { stamp, words in
                        CoreMIDIHub.queue.async { [weak self] in
                            guard let self, !self.stopped, self.handles[id]?.token == token else { return }
                            let bytes = MIDIUniversalPackets.decode(words)
                            if !bytes.isEmpty {
                                self.emit(.input(id, bytes: bytes, received: clock.instant(for: stamp)))
                            }
                        }
                    }
                }
                if result == noErr { result = MIDIPortConnectSource(port, device.ref, nil) }
            } else {
                result = MIDIOutputPortCreate(client, "Output" as CFString, &port)
            }
            guard result == noErr else {
                if port != 0 { MIDIPortDispose(port) }
                return emit(.openFailed(id, .unavailable))
            }
            handles[id] = Handle(port: port, token: token)
            emit(.opened(id))
        }
    }

    func close(_ id: String) {
        let cutoff = ContinuousClock.now
        CoreMIDIHub.queue.async { [self] in
            drain(until: cutoff)
            dispose(id)
            emit(.closed(id))
        }
    }

    private func dispose(_ id: String) {
        tickets.withLock { $0.removeValue(forKey: id)?.cancelled.store(true, ordering: .releasing) }
        scheduled.removeAll { $0.id == id }
        if let handle = handles.removeValue(forKey: id) { MIDIPortDispose(handle.port) }
        arm()
    }

    func send(_ bytes: [UInt8], to id: String, at deadline: ContinuousClock.Instant) {
        let ticket = tickets.withLock { tickets in
            if let ticket = tickets[id] { return ticket }
            let new = Ticket()
            tickets[id] = new
            return new
        }
        let output = Output(id: id, bytes: bytes, deadline: deadline, ticket: ticket)
        CoreMIDIHub.queue.async { [self] in
            guard !stopped, handles[id] != nil, !ticket.cancelled.load(ordering: .acquiring) else { return }
            // Descending order puts the earliest entry at the end. Insert before ties.
            let index = scheduled.firstIndex { $0.deadline <= deadline } ?? scheduled.endIndex
            scheduled.insert(output, at: index)
            drain(until: .now)
            arm()
        }
    }

    private func arm() {
        let deadline = scheduled.last?.deadline
        guard next != deadline else { return }
        next = deadline
        timer?.cancel()
        timer = nil
        guard let deadline, !stopped else { return }
        timer = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            CoreMIDIHub.queue.async { [weak self] in
                guard let self, self.next == deadline else { return }
                self.next = nil
                self.drain(until: .now)
                self.arm()
            }
        }
    }

    private func drain(until cutoff: ContinuousClock.Instant) {
        while let output = scheduled.last, output.deadline <= cutoff {
            scheduled.removeLast()
            guard let handle = handles[output.id],
                let destination = ports?.first(where: {
                    $0.endpoint.id == output.id && $0.endpoint.direction == .output
                })
            else { continue }
            // Never hand future messages to a shared native destination. A
            // destination-wide flush would also discard another client's sends.
            MIDIUniversalPackets.encode(
                output.bytes,
                cancelled: {
                    self.stopped || output.ticket.cancelled.load(ordering: .acquiring)
                }
            ) { words in
                let clock = MIDIHostClock()
                return MIDIUniversalPackets.write(
                    words,
                    at: clock.timestamp(for: min(clock.instant, output.deadline))
                ) {
                    MIDISendEventList(handle.port, destination.ref, $0)
                }
            }
        }
    }

    func clear(_ id: String) {
        tickets.withLock { $0.removeValue(forKey: id)?.cancelled.store(true, ordering: .releasing) }
        CoreMIDIHub.queue.async { [self] in
            scheduled.removeAll { $0.ticket.cancelled.load(ordering: .acquiring) }
            arm()
        }
    }

    func disconnect() {
        guard !disconnected.exchange(true, ordering: .acquiringAndReleasing) else { return }
        CoreMIDIHub.queue.async { [self] in
            timer?.cancel()
            timer = nil
            scheduled.removeAll()
            for id in Array(handles.keys) { dispose(id) }
            ports = nil
        }
    }
}
