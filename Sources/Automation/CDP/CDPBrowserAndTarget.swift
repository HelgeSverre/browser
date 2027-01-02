import Foundation
import Web

extension CDPRouter {
    // MARK: - Browser Domain

    func handleBrowserCommand(
        _ command: String,
        params: CDPParams,
        context: CDPCommandContext
    ) async throws -> JSONValue {
        switch command {
        case "getVersion":
            return .object([
                "protocolVersion": .string("1.3"),
                "product": .string("\(backend.browserName)/\(backend.browserVersion)"),
                "revision": .string(backend.browserVersion),
                "userAgent": .string(backend.userAgent),
                "jsVersion": .string("ES2024"),
            ])

        case "close":
            await backend.closeBrowser()
            return .object([:])

        case "getWindowForTarget":
            let targetId: String
            if let explicitTargetId = try params.optionalString("targetId") {
                targetId = explicitTargetId
            } else {
                targetId = try await resolveTargetId(for: context)
            }
            let bounds = try await backend.getWindowBounds(targetId: targetId)
            let id = windowId(for: targetId)
            return .object([
                "windowId": .int(id),
                "bounds": CDPSerializer.windowBounds(bounds),
            ])

        case "getWindowBounds":
            let id = try params.requireInt("windowId")
            let targetId = try await targetId(forWindowId: id)
            let bounds = try await backend.getWindowBounds(targetId: targetId)
            return .object([
                "bounds": CDPSerializer.windowBounds(bounds)
            ])

        case "setWindowBounds":
            let id = try params.requireInt("windowId")
            let boundsObject = try params.requireObject("bounds")
            let boundsParams = CDPParams(boundsObject)
            let targetId = try await targetId(forWindowId: id)
            var current = try await backend.getWindowBounds(targetId: targetId)
            if let left = try boundsParams.optionalInt("left") {
                current.left = left
            }
            if let top = try boundsParams.optionalInt("top") {
                current.top = top
            }
            if let width = try boundsParams.optionalInt("width") {
                current.width = width
            }
            if let height = try boundsParams.optionalInt("height") {
                current.height = height
            }
            if let windowState = try boundsParams.optionalString("windowState") {
                current.windowState = windowState
            }
            try await backend.setWindowBounds(targetId: targetId, bounds: current)
            return .object([:])

        case "grantPermissions":
            let origin = try params.optionalString("origin")
            let permissions = try params.requireStringArray("permissions").flatMap { type in
                AutomationPermissions.names(forProtocolType: type).map {
                    AutomationPermission($0, origin: origin, sysex: type == "midiSysex")
                }
            }
            try await permissionClients.set(permissions, to: .granted, for: context.clientId)
            return .object([:])

        case "setPermission":
            let descriptor = CDPParams(try params.requireObject("permission"))
            let name = try descriptor.requireString("name")
            guard let state = ScriptPermissionState(rawValue: try params.requireString("setting")) else {
                throw CDPError.invalidParams("Parameter 'setting' must be granted, denied or prompt")
            }
            let origin = try params.optionalString("origin")
            let permission = AutomationPermission(
                name,
                origin: origin,
                embeddedOrigin: try params.optionalString("embeddedOrigin"),
                sysex: try descriptor.optionalBool("sysex") ?? false
            )
            try await permissionClients.set([permission], to: state, for: context.clientId)
            return .object([:])

        case "resetPermissions":
            try await permissionClients.reset()
            return .object([:])

        case "setDownloadBehavior":
            // Without an ID the command means the default context.
            let browserContextId = try await browserContextId(params) ?? "default"
            try await setDownloadBehavior(params, in: browserContextId, for: context)
            let enabled = try params.optionalBool("eventsEnabled") ?? false
            if let sessionId = context.sessionId {
                connections[context.clientId]?.sessions[sessionId]?.downloadEventsEnabled = enabled
            } else {
                connections[context.clientId]?.downloadEventsEnabled = enabled
            }
            return .object([:])

        case "cancelDownload":
            _ = try await browserContextId(params)
            try await backend.cancelDownload(try params.requireString("guid"))
            return .object([:])

        default:
            throw CDPError.methodNotFound("Browser.\(command)")
        }
    }

    // MARK: Downloads

    private func browserContextId(_ params: CDPParams) async throws -> String? {
        guard let id = try params.optionalString("browserContextId") else { return nil }
        guard await backend.listUserContexts().contains(id) else {
            throw AutomationError.userContextNotFound(id)
        }
        return id
    }

    func setDownloadBehavior(
        _ params: CDPParams,
        in browserContextId: String,
        for context: CDPCommandContext
    ) async throws {
        let name = try params.requireString("behavior")
        let behavior: AutomationDownloadBehavior
        switch name {
        case "default": behavior = .standard
        case "deny": behavior = .deny
        case "allow", "allowAndName":
            guard let folder = try params.optionalString("downloadPath"), folder.hasPrefix("/") else {
                throw CDPError.invalidParams("Parameter 'downloadPath' must be an absolute path")
            }
            behavior = .allow(folder: folder, namedByID: name == "allowAndName")
        default:
            throw CDPError.invalidParams("Unknown download behavior '\(name)'")
        }
        try await downloadClients.set(behavior, for: [browserContextId], by: context.clientId)
    }

    // MARK: - Target Domain

    func handleTargetCommand(
        _ command: String,
        params: CDPParams,
        context: CDPCommandContext
    ) async throws -> JSONValue {
        switch command {
        case "getTargets":
            let targets = await backend.listTargets()
            let filter = try params.optionalArray("filter")
            let filtered: [AutomationTargetInfo]
            if let filter, !filter.isEmpty {
                filtered = try targets.filter { target in
                    try matchesTargetFilter(target, filter: filter)
                }
            } else {
                filtered = targets
            }
            let serialized = filtered.map { info in
                CDPSerializer.targetInfo(
                    info,
                    attached: info.attached || isTargetAttached(info.id, on: context.clientId)
                )
            }
            return .object(["targetInfos": .array(serialized)])

        case "createTarget":
            let url = try params.requireString("url")
            let width = try params.optionalInt("width")
            let height = try params.optionalInt("height")
            let browserContextId = try params.optionalString("browserContextId")
            let target = try await backend.createTarget(
                url: url,
                width: width,
                height: height,
                userContextId: browserContextId
            )
            // The size is a viewport override of the client. The page keeps running when it leaves.
            if width != nil, height != nil {
                try await overrideClients.claim(.viewport, on: target.id, for: context.owner)
            }
            return .object(["targetId": .string(target.id)])

        case "closeTarget":
            let targetId = try params.requireString("targetId")
            try await backend.closeTarget(targetId)
            return .object(["success": .bool(true)])

        case "activateTarget":
            let targetId = try params.requireString("targetId")
            try await backend.activateTarget(targetId)
            return .object([:])

        case "attachToTarget":
            let targetId = try params.requireString("targetId")
            let flatten = try params.optionalBool("flatten") ?? false
            let targets = await backend.listTargets()
            guard let targetInfo = targets.first(where: { $0.id == targetId }) else {
                throw AutomationError.targetNotFound(targetId)
            }
            let session = attachSession(
                clientId: context.clientId,
                targetId: targetId,
                flatten: flatten
            )
            await sendEvent(
                to: context.client,
                method: "Target.attachedToTarget",
                params: .object([
                    "sessionId": .string(session.sessionId),
                    "targetInfo": CDPSerializer.targetInfo(targetInfo, attached: true),
                    "waitingForDebugger": .bool(false),
                ]),
                sessionId: context.sessionId
            )
            return .object(["sessionId": .string(session.sessionId)])

        case "detachFromTarget":
            let requestedSessionId = try params.optionalString("sessionId")
            let requestedTargetId = try params.optionalString("targetId")
            guard var connection = connections[context.clientId] else {
                return .object([:])
            }
            var removed: [SessionState] = []
            if let sid = requestedSessionId ?? context.sessionId {
                if let state = connection.sessions.removeValue(forKey: sid) {
                    removed.append(state)
                }
            } else if let tid = requestedTargetId {
                let matching = connection.sessions.values.filter { $0.targetId == tid }
                for state in matching {
                    connection.sessions.removeValue(forKey: state.sessionId)
                    removed.append(state)
                }
            }
            guard !removed.isEmpty else {
                throw CDPError.sessionNotFound(
                    requestedSessionId ?? context.sessionId ?? requestedTargetId ?? ""
                )
            }
            connections[context.clientId] = connection
            for state in removed {
                await overrideClients.release(context.clientId, session: state.sessionId)
            }
            for state in removed {
                await sendEvent(
                    to: context.client,
                    method: "Target.detachedFromTarget",
                    params: .object([
                        "sessionId": .string(state.sessionId),
                        "targetId": .string(state.targetId),
                    ])
                )
            }
            return .object([:])

        case "setAutoAttach":
            let autoAttach = try params.requireBool("autoAttach")
            let flatten = try params.optionalBool("flatten") ?? false
            // Accept waitForDebuggerOnStart without requiring a debugger pause.
            _ = try params.optionalBool("waitForDebuggerOnStart")

            var ownTargetId: String?
            if let sid = context.sessionId {
                connections[context.clientId]?.sessions[sid]?.autoAttach = autoAttach
                connections[context.clientId]?.sessions[sid]?.autoAttachFlatten = flatten
                ownTargetId = connections[context.clientId]?.sessions[sid]?.targetId
            } else {
                connections[context.clientId]?.autoAttach = autoAttach
                connections[context.clientId]?.autoAttachFlatten = flatten
            }

            if autoAttach {
                let targets = await backend.listTargets()
                for target in targets {
                    if target.type == "browser" { continue }
                    if let ownTargetId, target.id == ownTargetId { continue }
                    let alreadyAttached =
                        connections[context.clientId]?.sessions.values.contains {
                            $0.targetId == target.id
                        } ?? false
                    if alreadyAttached { continue }
                    let session = attachSession(
                        clientId: context.clientId,
                        targetId: target.id,
                        flatten: flatten
                    )
                    await sendEvent(
                        to: context.client,
                        method: "Target.attachedToTarget",
                        params: .object([
                            "sessionId": .string(session.sessionId),
                            "targetInfo": CDPSerializer.targetInfo(target, attached: true),
                            "waitingForDebugger": .bool(false),
                        ]),
                        sessionId: context.sessionId
                    )
                }
            }
            return .object([:])

        case "setDiscoverTargets":
            let discover = try params.requireBool("discover")
            if let sid = context.sessionId {
                connections[context.clientId]?.sessions[sid]?.discoverTargets = discover
            } else {
                connections[context.clientId]?.discoverTargets = discover
            }
            if discover {
                let targets = await backend.listTargets()
                for target in targets {
                    await sendEvent(
                        to: context.client,
                        method: "Target.targetCreated",
                        params: .object([
                            "targetInfo": CDPSerializer.targetInfo(
                                target,
                                attached: target.attached
                                    || isTargetAttached(target.id, on: context.clientId)
                            )
                        ]),
                        sessionId: context.sessionId
                    )
                }
            }
            return .object([:])

        case "createBrowserContext":
            let contextId = try await backend.createUserContext()
            return .object(["browserContextId": .string(contextId)])

        case "disposeBrowserContext":
            let contextId = try params.requireString("browserContextId")
            try await backend.removeUserContext(contextId)
            return .object([:])

        case "getBrowserContexts":
            let allContexts = await backend.listUserContexts()
            let nonDefault = allContexts.filter { $0 != "default" }
            return .object([
                "browserContextIds": .array(nonDefault.map { .string($0) }),
                "defaultBrowserContextId": .string("default"),
            ])

        case "getTargetInfo":
            let targetId: String
            if let explicit = try params.optionalString("targetId") {
                targetId = explicit
            } else {
                targetId = try await resolveTargetId(for: context)
            }
            let targets = await backend.listTargets()
            guard let info = targets.first(where: { $0.id == targetId }) else {
                throw AutomationError.targetNotFound(targetId)
            }
            return .object([
                "targetInfo": CDPSerializer.targetInfo(
                    info,
                    attached: info.attached || isTargetAttached(info.id, on: context.clientId)
                )
            ])

        default:
            throw CDPError.methodNotFound("Target.\(command)")
        }
    }

    private func matchesTargetFilter(
        _ target: AutomationTargetInfo,
        filter: [JSONValue]
    ) throws -> Bool {
        for item in filter {
            guard let object = item.objectValue else {
                throw CDPError.invalidParams("Each entry in 'filter' must be an object")
            }
            let entry = CDPParams(object)
            let filterType = try entry.optionalString("type")
            let exclude = try entry.optionalBool("exclude") ?? false
            if filterType == nil || filterType == target.type {
                return !exclude
            }
        }
        return false
    }
}
