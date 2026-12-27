import Foundation
import Web

/// The engine asks here for the capabilities that have no provider of their own: location,
/// notifications and clipboard reads. Camera and microphone come through media capture.
extension TabPermissions: ScriptPermissionProvider {
    func permissionState(for name: String, site: String) -> ScriptPermissionState? {
        guard let capability = Self.capability(named: name) else { return nil }
        return Self.scriptState(state(of: capability, origin: site))
    }

    func requestPermission(
        _ request: ScriptPermissionRequest,
        completion: @escaping @Sendable (ScriptPermissionState) -> Void
    ) {
        guard let capability = Self.capability(named: request.name) else {
            completion(.prompt)
            return
        }
        self.request([capability], origin: request.site, hasActivation: request.hasTransientActivation) {
            completion(Self.scriptState($0))
        }
    }

    func addPermissionObserver(_ handler: @escaping @Sendable () -> Void) -> UUID {
        addObserver(handler)
    }

    func removePermissionObserver(_ token: UUID) {
        removeObserver(token)
    }

    private static func capability(named name: String) -> SiteCapability? {
        guard let capability = SiteCapability(permissionName: name),
            capability != .camera, capability != .microphone
        else { return nil }
        return capability
    }

    private static func scriptState(_ state: State) -> ScriptPermissionState {
        switch state {
        case .granted: .granted
        case .denied: .denied
        case .prompt: .prompt
        }
    }
}
