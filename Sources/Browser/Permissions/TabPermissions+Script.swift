import Foundation
import Web

/// The engine asks here for the capabilities that have no provider of their own: location,
/// notifications, MIDI and clipboard reads. Camera and microphone come through media capture.
extension TabPermissions: ScriptPermissionProvider {
    func permissionState(for name: String, site: String) -> ScriptPermissionState? {
        guard let capability = Self.capability(named: name) else { return nil }
        return state(of: capability, origin: site)
    }

    func permissionState(for key: ScriptPermissionKey) -> ScriptPermissionState? {
        guard key.name == "midi" else { return permissionState(for: key.name, site: key.site) }
        return exactState(
            of: key.sysex ? .midiSysex : .midi,
            scope: .init(key.site, embeddedOrigin: key.origin)
        )
    }

    func requestPermission(
        _ request: ScriptPermissionRequest,
        completion: @escaping @Sendable (ScriptPermissionState) -> Void
    ) {
        guard let capability = Self.capability(named: request.name, sysex: request.key.sysex) else {
            completion(.prompt)
            return
        }
        self.request(
            [capability],
            origin: request.site,
            embeddedOrigin: capability.isMIDI ? request.key.origin : nil,
            hasActivation: request.hasTransientActivation,
            completion: completion
        )
    }

    func addPermissionObserver(_ handler: @escaping @Sendable () -> Void) -> UUID {
        addObserver(handler)
    }

    func removePermissionObserver(_ token: UUID) {
        removeObserver(token)
    }

    private static func capability(named name: String, sysex: Bool = false) -> SiteCapability? {
        guard let capability = SiteCapability(permissionName: name, sysex: sysex),
            capability != .camera, capability != .microphone
        else { return nil }
        return capability
    }
}
