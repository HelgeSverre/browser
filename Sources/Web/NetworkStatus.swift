import DOM
import Foundation
import Network
import Synchronization

/// Whether the system has a route to any network, for `navigator.onLine` and its events.
final class NetworkStatus: Sendable {
    static let shared = NetworkStatus()

    typealias Observer = @Sendable () -> Void

    private struct State {
        var online = true
        var observers: [UUID: Observer] = [:]
    }

    private let state = Mutex(State())
    private let monitor = NWPathMonitor()

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            // A connection that starts on demand can still carry a request.
            self?.update(online: path.status != .unsatisfied)
        }
        monitor.start(queue: DispatchQueue(label: "network-status"))
    }

    var isOnline: Bool { state.withLock(\.online) }

    func observe(_ observer: @escaping Observer) -> UUID {
        let id = UUID()
        state.withLock { $0.observers[id] = observer }
        return id
    }

    func remove(_ id: UUID) {
        _ = state.withLock { $0.observers.removeValue(forKey: id) }
    }

    private func update(online: Bool) {
        let observers = state.withLock { state -> [Observer] in
            guard state.online != online else { return [] }
            state.online = online
            return Array(state.observers.values)
        }
        for observer in observers { observer() }
    }
}

/// Changes of the environment that `navigator` describes.
enum NavigatorChange: Sendable { case connectivity, languages }

extension ScriptBridge {
    func observeNetworkStatus() {
        announcedOnline = isOnline
        networkObservation = NetworkStatus.shared.observe { [weak navigatorChanges, now = timers.now] in
            navigatorChanges?.post(.connectivity, at: now())
        }
    }

    private var isOnline: Bool { navigatorOverrides?.offline != true && NetworkStatus.shared.isOnline }

    /// HTML §8.10.1.4 and §8.10.1.1. The attributes already have their new value.
    func deliverNavigatorChange(_ change: NavigatorChange) throws {
        switch change {
        case .languages:
            try windowTarget.dispatchEvent(DOMEvent(type: "languagechange"))
        case .connectivity:
            let online = isOnline
            guard online != announcedOnline else { return }
            announcedOnline = online
            try windowTarget.dispatchEvent(DOMEvent(type: online ? "online" : "offline"))
        }
    }
}
