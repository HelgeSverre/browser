import Foundation
import JavaScript
import Synchronization

extension ScriptMIDI {
    /// The document and its same-origin dedicated workers share an authority.
    /// A transfer carries no JS references or document executor.
    final class Grant: Sendable {
        let scope: UUID
        let client: MIDIDeviceClient?
        let options: Options
        private let provider: any ScriptPermissionProvider
        private let key: ScriptPermissionKey
        private let state = Mutex<
            (revoked: ContinuousClock.Instant?, wake: (@Sendable () -> Void)?, token: UUID?)
        >((nil, nil, nil))

        init(
            scope: UUID,
            options: Options,
            gate: ScriptPermissionGate,
            provider: any ScriptPermissionProvider,
            client: MIDIDeviceClient?
        ) {
            self.scope = scope
            self.client = client
            self.options = options
            self.provider = provider
            key = gate.key(for: "midi", sysex: options.sysex)
            let token = provider.addPermissionObserver { [weak self] in
                guard let self, !self.allowed else { return }
                self.revoke()
            }
            state.withLock { $0.token = token }
        }

        var allowed: Bool {
            revoked == nil
                && ScriptPermissionState.midi(sysex: options.sysex) {
                    provider.permissionState(for: key.midi(sysex: $0))
                } == .granted
        }

        var revoked: ContinuousClock.Instant? { state.withLock { $0.revoked } }

        func observe(_ wake: @escaping @Sendable () -> Void) {
            state.withLock { $0.wake = wake }
            client?.observe(wake)
        }

        func revoke() {
            let wake = state.withLock { state -> (@Sendable () -> Void)? in
                guard state.revoked == nil else { return nil }
                state.revoked = .now
                return state.wake
            }
            client?.close()
            wake?()
        }

        deinit {
            if let token = state.withLock({ $0.token }) { provider.removePermissionObserver(token) }
            client?.close()
        }
    }

    final class Transfer: Sendable {
        struct Contents: Sendable {
            let grant: Grant
            let ports: [Port.Snapshot]
            let remainder: Access.Remainder?
        }
        private let pending: Mutex<Contents?>
        init(_ contents: Contents) { pending = Mutex(contents) }

        func take(in scope: UUID) throws -> Contents {
            try pending.withLock { value in
                guard let contents = value, contents.grant.scope == scope, contents.grant.allowed else {
                    throw JSStructuredCloneError.unsupportedValue
                }
                value = nil
                return contents
            }
        }
    }
}

extension ScriptMIDI.Access: JSHostTransferable {
    func prepareTransfer() throws -> JSHostTransfer {
        guard !ended, let grant, allowed, midi?.isCurrent == true else {
            throw JSStructuredCloneError.unsupportedValue
        }
        return JSHostTransfer(
            ScriptMIDI.Transfer(.init(grant: grant, ports: snapshots(), remainder: remainder))
        )
    }

    func commitTransfer() {
        // The accepted payload owns the client. Abort only sender-side promises.
        grant = nil
        end(revoked: false)
    }
}
