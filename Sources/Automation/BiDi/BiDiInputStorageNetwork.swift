import CoreGraphics
import Foundation
import Web

extension BiDiRouter {
    // MARK: - input.*

    func handleInputPerformActions(params: [String: JSONValue]) async throws -> JSONValue {
        let context = try Self.requireString(params, key: "context")
        guard let sources = params["actions"]?.arrayValue else {
            throw AutomationError.invalidParams("Parameter 'actions' must be an array")
        }
        let (targetId, _) = try await resolveContext(context)

        for source in sources {
            guard case .object(let sourceObj) = source,
                let sourceType = sourceObj["type"]?.stringValue,
                let items = sourceObj["actions"]?.arrayValue
            else {
                throw AutomationError.invalidParams("Each action source requires 'type' and 'actions' array")
            }

            switch sourceType {
            case "pointer":
                for item in items {
                    try await performPointerAction(item, context: context, targetId: targetId)
                }
            case "key":
                for item in items {
                    try await performKeyAction(item, context: context, targetId: targetId)
                }
            case "wheel":
                for item in items {
                    try await performWheelAction(item, context: context, targetId: targetId)
                }
            case "none":
                continue
            default:
                throw AutomationError.invalidParams("Unsupported input action source type: \(sourceType)")
            }
        }
        return [:]
    }

    func handleInputReleaseActions(params: [String: JSONValue]) throws -> JSONValue {
        let context = try Self.requireString(params, key: "context")
        heldModifiers.removeValue(forKey: context)
        pressedButtons.removeValue(forKey: context)
        pointerPositions.removeValue(forKey: context)
        return [:]
    }

    func handleInputSetFiles(params: [String: JSONValue]) async throws -> JSONValue {
        let context = try Self.requireString(params, key: "context")
        guard let sharedId = params["element"]?["sharedId"]?.stringValue else {
            throw AutomationError.invalidParams("Parameter 'element.sharedId' is required")
        }
        guard let files = try Self.optionalStringArray(params, key: "files") else {
            throw AutomationError.invalidParams("Parameter 'files' must be an array of strings")
        }
        let (targetId, _) = try await resolveContext(context)
        try await backend.setFileInputFiles(
            targetId: targetId,
            files: files,
            nodeId: nil,
            backendNodeId: nil,
            objectId: sharedId
        )
        return [:]
    }

    private func performPointerAction(
        _ rawAction: JSONValue,
        context: String,
        targetId: String
    ) async throws {
        guard case .object(let action) = rawAction,
            let type = action["type"]?.stringValue
        else {
            throw AutomationError.invalidParams("Pointer action must be an object with 'type'")
        }

        let modifiers = heldModifiers[context] ?? []
        switch type {
        case "pause":
            return
        case "pointerMove":
            let x = action["x"]?.doubleValue ?? 0
            let y = action["y"]?.doubleValue ?? 0
            let (targetX, targetY) = try await resolveActionOrigin(
                action["origin"],
                offsetX: x,
                offsetY: y,
                context: context,
                targetId: targetId
            )
            pointerPositions[context] = (targetX, targetY)
            try await backend.dispatchMouseEvent(
                targetId: targetId,
                event: AutomationMouseEvent(
                    kind: .moved,
                    x: targetX,
                    y: targetY,
                    button: "none",
                    buttons: pressedButtons[context] ?? 0,
                    clickCount: 0,
                    modifiers: modifiers
                )
            )
        case "pointerDown":
            let buttonIndex = action["button"]?.intValue ?? 0
            let (buttonName, bit) = Self.mapPointerButton(buttonIndex)
            let updatedButtons = (pressedButtons[context] ?? 0) | bit
            pressedButtons[context] = updatedButtons
            let pos = pointerPositions[context] ?? (0, 0)
            try await backend.dispatchMouseEvent(
                targetId: targetId,
                event: AutomationMouseEvent(
                    kind: .pressed,
                    x: pos.x,
                    y: pos.y,
                    button: buttonName,
                    buttons: updatedButtons,
                    clickCount: 1,
                    modifiers: modifiers
                )
            )
        case "pointerUp":
            let buttonIndex = action["button"]?.intValue ?? 0
            let (buttonName, bit) = Self.mapPointerButton(buttonIndex)
            let updatedButtons = (pressedButtons[context] ?? 0) & ~bit
            pressedButtons[context] = updatedButtons
            let pos = pointerPositions[context] ?? (0, 0)
            try await backend.dispatchMouseEvent(
                targetId: targetId,
                event: AutomationMouseEvent(
                    kind: .released,
                    x: pos.x,
                    y: pos.y,
                    button: buttonName,
                    buttons: updatedButtons,
                    clickCount: 1,
                    modifiers: modifiers
                )
            )
        default:
            throw AutomationError.invalidParams("Unsupported pointer action type: \(type)")
        }
    }

    private func performKeyAction(
        _ rawAction: JSONValue,
        context: String,
        targetId: String
    ) async throws {
        guard case .object(let action) = rawAction,
            let type = action["type"]?.stringValue
        else {
            throw AutomationError.invalidParams("Key action must be an object with 'type'")
        }

        switch type {
        case "pause":
            return
        case "keyDown":
            guard let rawValue = action["value"]?.stringValue else {
                throw AutomationError.invalidParams("keyDown action requires string 'value'")
            }
            let mapped = Self.mapWebDriverKey(rawValue)
            var modifiers = heldModifiers[context] ?? []
            if let mod = mapped.modifier {
                modifiers.insert(mod)
                heldModifiers[context] = modifiers
            }
            let hasShortcutModifier =
                modifiers.contains(.control) || modifiers.contains(.meta) || modifiers.contains(.alt)
            let shouldInsertText = mapped.isPrintable && !hasShortcutModifier
            // Use rawKeyDown with empty text when following up with insertText so backends
            // that insert text on keyDown do not duplicate the character.
            let keyKind: AutomationKeyEvent.Kind = shouldInsertText ? .rawKeyDown : .keyDown
            let keyText = mapped.isEnter ? "\r" : ""

            try await backend.dispatchKeyEvent(
                targetId: targetId,
                event: AutomationKeyEvent(
                    kind: keyKind,
                    key: mapped.key,
                    code: mapped.code,
                    text: keyText,
                    windowsVirtualKeyCode: mapped.virtualKeyCode,
                    modifiers: modifiers
                )
            )
            if shouldInsertText {
                try await backend.insertText(targetId: targetId, text: mapped.key)
            }
        case "keyUp":
            guard let rawValue = action["value"]?.stringValue else {
                throw AutomationError.invalidParams("keyUp action requires string 'value'")
            }
            let mapped = Self.mapWebDriverKey(rawValue)
            var modifiers = heldModifiers[context] ?? []
            if let mod = mapped.modifier {
                modifiers.remove(mod)
                heldModifiers[context] = modifiers
            }
            try await backend.dispatchKeyEvent(
                targetId: targetId,
                event: AutomationKeyEvent(
                    kind: .keyUp,
                    key: mapped.key,
                    code: mapped.code,
                    text: "",
                    windowsVirtualKeyCode: mapped.virtualKeyCode,
                    modifiers: modifiers
                )
            )
        default:
            throw AutomationError.invalidParams("Unsupported key action type: \(type)")
        }
    }

    private func performWheelAction(
        _ rawAction: JSONValue,
        context: String,
        targetId: String
    ) async throws {
        guard case .object(let action) = rawAction,
            let type = action["type"]?.stringValue
        else {
            throw AutomationError.invalidParams("Wheel action must be an object with 'type'")
        }

        switch type {
        case "pause":
            return
        case "scroll":
            let x = action["x"]?.doubleValue ?? 0
            let y = action["y"]?.doubleValue ?? 0
            let deltaX = action["deltaX"]?.doubleValue ?? 0
            let deltaY = action["deltaY"]?.doubleValue ?? 0
            let (targetX, targetY) = try await resolveActionOrigin(
                action["origin"],
                offsetX: x,
                offsetY: y,
                context: context,
                targetId: targetId
            )
            let modifiers = heldModifiers[context] ?? []
            try await backend.dispatchMouseEvent(
                targetId: targetId,
                event: AutomationMouseEvent(
                    kind: .wheel,
                    x: targetX,
                    y: targetY,
                    button: "none",
                    buttons: pressedButtons[context] ?? 0,
                    clickCount: 0,
                    deltaX: deltaX,
                    deltaY: deltaY,
                    modifiers: modifiers
                )
            )
        default:
            throw AutomationError.invalidParams("Unsupported wheel action type: \(type)")
        }
    }

    private func resolveActionOrigin(
        _ origin: JSONValue?,
        offsetX: Double,
        offsetY: Double,
        context: String,
        targetId: String
    ) async throws -> (Double, Double) {
        guard let origin, !origin.isNull else {
            return (offsetX, offsetY)
        }
        if let originString = origin.stringValue {
            switch originString {
            case "viewport":
                return (offsetX, offsetY)
            case "pointer":
                let current = pointerPositions[context] ?? (0, 0)
                return (current.x + offsetX, current.y + offsetY)
            default:
                throw AutomationError.invalidParams("Unsupported action origin: \(originString)")
            }
        }
        if let originObj = origin.objectValue,
            originObj["type"]?.stringValue == "element",
            let sharedId = originObj["element"]?["sharedId"]?.stringValue
        {
            let box = try await backend.getBoxModel(
                targetId: targetId,
                nodeId: nil,
                backendNodeId: nil,
                objectId: sharedId
            )
            let rect = Self.boundingRect(from: box)
            return (Double(rect.midX) + offsetX, Double(rect.midY) + offsetY)
        }
        throw AutomationError.invalidParams("Invalid action origin")
    }

    // MARK: - storage.*

    func handleStorageGetCookies(params: [String: JSONValue]) async throws -> JSONValue {
        let targetId = Self.partitionTargetID(params["partition"])
        let filter = params["filter"]?.objectValue
        let cookies = try await backend.getCookies(targetId: targetId, urls: nil)
        let matching = cookies.filter { Self.cookieMatchesFilter($0, filter: filter) }
        return [
            "cookies": .array(matching.map(Self.serializeCookie)),
            "partitionKey": [:],
        ]
    }

    func handleStorageSetCookie(params: [String: JSONValue]) async throws -> JSONValue {
        guard let cookieObj = params["cookie"]?.objectValue else {
            throw AutomationError.invalidParams("Parameter 'cookie' is required")
        }
        let name = try Self.requireString(cookieObj, key: "name")
        let domain = try Self.requireString(cookieObj, key: "domain")
        guard let valueObj = cookieObj["value"]?.objectValue,
            let valueType = valueObj["type"]?.stringValue,
            let rawValue = valueObj["value"]?.stringValue
        else {
            throw AutomationError.invalidParams("cookie.value requires { type, value }")
        }

        let cookieValue: String
        switch valueType {
        case "string":
            cookieValue = rawValue
        case "base64":
            guard let data = Data(base64Encoded: rawValue) else {
                throw AutomationError.invalidParams("Invalid base64 cookie value")
            }
            cookieValue = String(decoding: data, as: UTF8.self)
        default:
            throw AutomationError.invalidParams("Unsupported cookie value type: \(valueType)")
        }

        let path = cookieObj["path"]?.stringValue ?? "/"
        let httpOnly = cookieObj["httpOnly"]?.boolValue ?? false
        let secure = cookieObj["secure"]?.boolValue ?? false
        let sameSite = cookieObj["sameSite"]?.stringValue
        let expiry = cookieObj["expiry"]?.doubleValue

        let cookie = AutomationCookie(
            name: name,
            value: cookieValue,
            domain: domain,
            path: path,
            expires: expiry ?? -1,
            httpOnly: httpOnly,
            secure: secure,
            session: expiry == nil,
            sameSite: sameSite
        )
        let targetId = Self.partitionTargetID(params["partition"])
        try await backend.setCookie(targetId: targetId, cookie: cookie, url: nil)
        return ["partitionKey": [:]]
    }

    func handleStorageDeleteCookies(params: [String: JSONValue]) async throws -> JSONValue {
        let targetId = Self.partitionTargetID(params["partition"])
        guard let filter = params["filter"]?.objectValue, !filter.isEmpty else {
            try await backend.clearCookies(targetId: targetId)
            return ["partitionKey": [:]]
        }

        if let name = filter["name"]?.stringValue,
            filter["value"] == nil,
            filter["httpOnly"] == nil,
            filter["secure"] == nil,
            filter["sameSite"] == nil
        {
            try await backend.deleteCookies(
                targetId: targetId,
                name: name,
                url: nil,
                domain: filter["domain"]?.stringValue,
                path: filter["path"]?.stringValue
            )
            return ["partitionKey": [:]]
        }

        let cookies = try await backend.getCookies(targetId: targetId, urls: nil)
        let matching = cookies.filter { Self.cookieMatchesFilter($0, filter: filter) }
        for cookie in matching {
            try await backend.deleteCookies(
                targetId: targetId,
                name: cookie.name,
                url: nil,
                domain: cookie.domain,
                path: cookie.path
            )
        }
        return ["partitionKey": [:]]
    }

    // MARK: - network.*

    func handleNetworkSetCacheBehavior(
        params: [String: JSONValue],
        owner: AutomationOverrideClients.Owner
    ) async throws -> JSONValue {
        let behavior = try Self.requireString(params, key: "cacheBehavior")
        guard behavior == "default" || behavior == "bypass" else {
            throw AutomationError.invalidParams("Parameter 'cacheBehavior' must be 'default' or 'bypass'")
        }
        let disabled = behavior == "bypass"
        let contexts = try Self.optionalStringArray(params, key: "contexts")
        let targetIDs = try await resolveTargetIDs(for: contexts)
        for targetId in targetIDs {
            try await overrideClients.set(.cache, on: targetId, for: owner) { [backend] in
                try await backend.setCacheDisabled(targetId: targetId, disabled: disabled)
            }
        }
        return [:]
    }

    func handleNetworkAddDataCollector(params: [String: JSONValue]) throws -> JSONValue {
        guard let dataTypes = try Self.optionalStringArray(params, key: "dataTypes"), !dataTypes.isEmpty
        else {
            throw AutomationError.invalidParams("Parameter 'dataTypes' must be a non-empty array")
        }
        let maxEncodedDataSize = try Self.requireInt(params, key: "maxEncodedDataSize")
        let contexts = try Self.optionalStringArray(params, key: "contexts")
        let collectorId = UUID().uuidString.lowercased()
        dataCollectors[collectorId] = DataCollector(
            id: collectorId,
            dataTypes: Set(dataTypes),
            maxEncodedDataSize: maxEncodedDataSize,
            contexts: contexts.map(Set.init)
        )
        return ["collector": .string(collectorId)]
    }

    func handleNetworkRemoveDataCollector(params: [String: JSONValue]) throws -> JSONValue {
        let collectorId = try Self.requireString(params, key: "collector")
        guard dataCollectors.removeValue(forKey: collectorId) != nil else {
            throw AutomationError.invalidParams("Unknown network data collector: \(collectorId)")
        }
        return [:]
    }

    func handleNetworkGetData(params: [String: JSONValue]) async throws -> JSONValue {
        _ = try Self.requireString(params, key: "dataType")
        let requestId = try Self.requireString(params, key: "request")

        let targetId: String
        if let mapped = networkRequestTargets[requestId] {
            targetId = mapped
        } else if let firstTarget = await backend.listTargets().first?.id {
            targetId = firstTarget
        } else {
            throw AutomationError.targetNotFound(requestId)
        }

        let (body, base64Encoded) = try await backend.getResponseBody(
            targetId: targetId,
            requestId: requestId
        )
        if base64Encoded {
            return [
                "bytes": [
                    "type": "base64",
                    "value": .string(body.base64EncodedString()),
                ]
            ]
        }
        return [
            "bytes": [
                "type": "string",
                "value": .string(String(decoding: body, as: UTF8.self)),
            ]
        ]
    }

    // MARK: - permissions.*

    /// W3C Permissions, automation extension: `permissions.setPermission`.
    func handlePermissionsSetPermission(
        params: [String: JSONValue],
        client: any WebSocketClient
    ) async throws -> JSONValue {
        guard case .object(let descriptor)? = params["descriptor"], let name = descriptor["name"]?.stringValue
        else {
            throw AutomationError.invalidParams("Parameter 'descriptor' requires a name")
        }
        guard let state = params["state"]?.stringValue.flatMap(ScriptPermissionState.init(rawValue:)) else {
            throw AutomationError.invalidParams("Parameter 'state' must be granted, denied or prompt")
        }
        guard let origin = params["origin"]?.stringValue else {
            throw AutomationError.invalidParams("Parameter 'origin' is required")
        }
        if name == "midi", let sysex = descriptor["sysex"], sysex.boolValue == nil {
            throw AutomationError.invalidParams("Parameter 'sysex' must be a boolean")
        }
        if let embedded = params["embeddedOrigin"], embedded.stringValue == nil {
            throw AutomationError.invalidParams("Parameter 'embeddedOrigin' must be a string")
        }
        let permission = AutomationPermission(
            name,
            origin: origin,
            embeddedOrigin: params["embeddedOrigin"]?.stringValue,
            sysex: descriptor["sysex"]?.boolValue ?? false
        )
        try await permissionClients.set([permission], to: state, for: client.id)
        return [:]
    }

    // MARK: - emulation.*

    func handleEmulationSetGeolocationOverride(
        params: [String: JSONValue],
        owner: AutomationOverrideClients.Owner
    ) async throws -> JSONValue {
        let geolocation: AutomationGeolocation?
        if let rawCoords = params["coordinates"], !rawCoords.isNull {
            guard case .object(let coords) = rawCoords,
                let latitude = coords["latitude"]?.doubleValue,
                let longitude = coords["longitude"]?.doubleValue
            else {
                throw AutomationError.invalidParams(
                    "Parameter 'coordinates' requires numeric latitude and longitude"
                )
            }
            let accuracy = coords["accuracy"]?.doubleValue ?? 1
            geolocation = AutomationGeolocation(latitude: latitude, longitude: longitude, accuracy: accuracy)
        } else {
            geolocation = nil
        }

        let contexts = try Self.optionalStringArray(params, key: "contexts")
        let targetIDs = try await resolveTargetIDs(for: contexts)
        for targetId in targetIDs {
            try await overrideClients.set(.geolocation, on: targetId, for: owner) { [backend] in
                try await backend.setGeolocation(targetId: targetId, geolocation: geolocation)
            }
        }
        return [:]
    }

    func handleEmulationSetMediaFeaturesOverride(
        params: [String: JSONValue],
        owner: AutomationOverrideClients.Owner
    ) async throws -> JSONValue {
        let contexts = try Self.optionalStringArray(params, key: "contexts")
        let targetIDs = try await resolveTargetIDs(for: contexts)
        let mediaType = params["media"]?.stringValue

        var featureUpdates: [String: String] = [:]
        if let featuresArray = params["features"]?.arrayValue {
            for item in featuresArray {
                if let name = item["name"]?.stringValue, let value = item["value"]?.stringValue {
                    featureUpdates[name] = value
                }
            }
        } else if let featuresObject = params["features"]?.objectValue {
            for (name, value) in featuresObject {
                if let stringValue = value.stringValue {
                    featureUpdates[name] = stringValue
                }
            }
        }

        let updates = featureUpdates
        for targetId in targetIDs {
            try await changeMedia(of: targetId, owner: owner) {
                if let mediaType { $0.media = mediaType }
                $0.features.merge(updates) { $1 }
            }
        }
        return [:]
    }

    func handleEmulationSetColorSchemeOverride(
        params: [String: JSONValue],
        owner: AutomationOverrideClients.Owner
    ) async throws -> JSONValue {
        let value = params["colorScheme"]?.stringValue
        try await updateMediaFeature(
            name: "prefers-color-scheme",
            value: value,
            contexts: try Self.optionalStringArray(params, key: "contexts"),
            owner: owner
        )
        return [:]
    }

    func handleEmulationSetReducedMotionOverride(
        params: [String: JSONValue],
        owner: AutomationOverrideClients.Owner
    ) async throws -> JSONValue {
        let value = params["reducedMotion"]?.stringValue
        try await updateMediaFeature(
            name: "prefers-reduced-motion",
            value: value,
            contexts: try Self.optionalStringArray(params, key: "contexts"),
            owner: owner
        )
        return [:]
    }

    func handleEmulationSetNetworkConditions(
        params: [String: JSONValue],
        owner: AutomationOverrideClients.Owner
    ) async throws -> JSONValue {
        let offline: Bool
        if let conditions = params["networkConditions"], !conditions.isNull {
            offline = conditions["type"]?.stringValue == "offline"
        } else {
            offline = false
        }
        let contexts = try Self.optionalStringArray(params, key: "contexts")
        let targetIDs = try await resolveTargetIDs(for: contexts)
        for targetId in targetIDs {
            try await overrideClients.set(.offline, on: targetId, for: owner) { [backend] in
                try await backend.setOffline(targetId: targetId, offline: offline)
            }
        }
        return [:]
    }

    func handleEmulationSetUserAgentOverride(
        params: [String: JSONValue],
        owner: AutomationOverrideClients.Owner
    ) async throws -> JSONValue {
        let userAgent = params["userAgent"]?.stringValue ?? backend.userAgent
        let contexts = try Self.optionalStringArray(params, key: "contexts")
        let targetIDs = try await resolveTargetIDs(for: contexts)
        for targetId in targetIDs {
            try await overrideClients.set(.userAgent, on: targetId, for: owner) { [backend] in
                try await backend.setUserAgent(
                    targetId: targetId,
                    userAgent: userAgent,
                    acceptLanguage: nil,
                    platform: nil
                )
            }
        }
        return [:]
    }

    private func updateMediaFeature(
        name: String,
        value: String?,
        contexts: [String]?,
        owner: AutomationOverrideClients.Owner
    ) async throws {
        let targetIDs = try await resolveTargetIDs(for: contexts)
        for targetId in targetIDs {
            try await changeMedia(of: targetId, owner: owner) { $0.features[name] = value }
        }
    }

    /// Changes the media that one client emulates on a page. The page gets what all clients chose, and
    /// of two choices for one feature the later one.
    private func changeMedia(
        of targetId: String,
        owner: AutomationOverrideClients.Owner,
        _ change: (inout AutomationEmulatedMedia) -> Void
    ) async throws {
        try Task.checkCancellation()
        var all = emulatedMedia[targetId] ?? []
        let own = all.firstIndex { $0.client == owner.client }.map { all.remove(at: $0).media }
        var media = own ?? AutomationEmulatedMedia()
        change(&media)
        all.append((owner.client, media))
        emulatedMedia[targetId] = all
        try await applyMedia(to: targetId, for: owner)
    }

    private func applyMedia(to targetId: String, for owner: AutomationOverrideClients.Owner) async throws {
        var merged = AutomationEmulatedMedia()
        for (_, media) in emulatedMedia[targetId] ?? [] {
            merged.media = media.media ?? merged.media
            merged.features.merge(media.features) { $1 }
        }
        try await overrideClients.set(.media, on: targetId, for: owner) { [backend, merged] in
            try await backend.setEmulatedMedia(targetId: targetId, media: merged)
        }
    }

    /// Ends the media of a client that left and keeps what the others chose.
    func releaseMedia(of client: UUID) async {
        let targets = emulatedMedia.filter { $0.value.contains { $0.client == client } }.keys
        for targetId in targets {
            emulatedMedia[targetId]?.removeAll { $0.client == client }
            guard let last = emulatedMedia[targetId]?.last else {
                emulatedMedia[targetId] = nil
                continue
            }
            try? await applyMedia(to: targetId, for: .init(client: last.client))
        }
    }

    // MARK: - Input & Storage Helpers

    private struct MappedKey {
        let key: String
        let code: String
        let virtualKeyCode: Int
        let modifier: AutomationModifiers?
        let isPrintable: Bool
        let isEnter: Bool
    }

    private static func mapPointerButton(_ button: Int) -> (name: String, bit: Int) {
        switch button {
        case 0: ("left", 1)
        case 1: ("middle", 4)
        case 2: ("right", 2)
        default: ("left", 1)
        }
    }

    private static func mapWebDriverKey(_ raw: String) -> MappedKey {
        if raw.count == 1, let scalar = raw.unicodeScalars.first {
            switch scalar.value {
            case 0xE000:
                return MappedKey(
                    key: "Unidentified",
                    code: "",
                    virtualKeyCode: 0,
                    modifier: nil,
                    isPrintable: false,
                    isEnter: false
                )
            case 0xE003:
                return MappedKey(
                    key: "Backspace",
                    code: "Backspace",
                    virtualKeyCode: 8,
                    modifier: nil,
                    isPrintable: false,
                    isEnter: false
                )
            case 0xE004:
                return MappedKey(
                    key: "Tab",
                    code: "Tab",
                    virtualKeyCode: 9,
                    modifier: nil,
                    isPrintable: false,
                    isEnter: false
                )
            case 0xE006, 0xE007:
                return MappedKey(
                    key: "Enter",
                    code: "Enter",
                    virtualKeyCode: 13,
                    modifier: nil,
                    isPrintable: false,
                    isEnter: true
                )
            case 0xE008:
                return MappedKey(
                    key: "Shift",
                    code: "ShiftLeft",
                    virtualKeyCode: 16,
                    modifier: .shift,
                    isPrintable: false,
                    isEnter: false
                )
            case 0xE050:
                return MappedKey(
                    key: "Shift",
                    code: "ShiftRight",
                    virtualKeyCode: 16,
                    modifier: .shift,
                    isPrintable: false,
                    isEnter: false
                )
            case 0xE009:
                return MappedKey(
                    key: "Control",
                    code: "ControlLeft",
                    virtualKeyCode: 17,
                    modifier: .control,
                    isPrintable: false,
                    isEnter: false
                )
            case 0xE051:
                return MappedKey(
                    key: "Control",
                    code: "ControlRight",
                    virtualKeyCode: 17,
                    modifier: .control,
                    isPrintable: false,
                    isEnter: false
                )
            case 0xE00A:
                return MappedKey(
                    key: "Alt",
                    code: "AltLeft",
                    virtualKeyCode: 18,
                    modifier: .alt,
                    isPrintable: false,
                    isEnter: false
                )
            case 0xE052:
                return MappedKey(
                    key: "Alt",
                    code: "AltRight",
                    virtualKeyCode: 18,
                    modifier: .alt,
                    isPrintable: false,
                    isEnter: false
                )
            case 0xE00C:
                return MappedKey(
                    key: "Escape",
                    code: "Escape",
                    virtualKeyCode: 27,
                    modifier: nil,
                    isPrintable: false,
                    isEnter: false
                )
            case 0xE00D:
                return MappedKey(
                    key: " ",
                    code: "Space",
                    virtualKeyCode: 32,
                    modifier: nil,
                    isPrintable: true,
                    isEnter: false
                )
            case 0xE00E:
                return MappedKey(
                    key: "PageUp",
                    code: "PageUp",
                    virtualKeyCode: 33,
                    modifier: nil,
                    isPrintable: false,
                    isEnter: false
                )
            case 0xE00F:
                return MappedKey(
                    key: "PageDown",
                    code: "PageDown",
                    virtualKeyCode: 34,
                    modifier: nil,
                    isPrintable: false,
                    isEnter: false
                )
            case 0xE010:
                return MappedKey(
                    key: "End",
                    code: "End",
                    virtualKeyCode: 35,
                    modifier: nil,
                    isPrintable: false,
                    isEnter: false
                )
            case 0xE011:
                return MappedKey(
                    key: "Home",
                    code: "Home",
                    virtualKeyCode: 36,
                    modifier: nil,
                    isPrintable: false,
                    isEnter: false
                )
            case 0xE012:
                return MappedKey(
                    key: "ArrowLeft",
                    code: "ArrowLeft",
                    virtualKeyCode: 37,
                    modifier: nil,
                    isPrintable: false,
                    isEnter: false
                )
            case 0xE013:
                return MappedKey(
                    key: "ArrowUp",
                    code: "ArrowUp",
                    virtualKeyCode: 38,
                    modifier: nil,
                    isPrintable: false,
                    isEnter: false
                )
            case 0xE014:
                return MappedKey(
                    key: "ArrowRight",
                    code: "ArrowRight",
                    virtualKeyCode: 39,
                    modifier: nil,
                    isPrintable: false,
                    isEnter: false
                )
            case 0xE015:
                return MappedKey(
                    key: "ArrowDown",
                    code: "ArrowDown",
                    virtualKeyCode: 40,
                    modifier: nil,
                    isPrintable: false,
                    isEnter: false
                )
            case 0xE016:
                return MappedKey(
                    key: "Insert",
                    code: "Insert",
                    virtualKeyCode: 45,
                    modifier: nil,
                    isPrintable: false,
                    isEnter: false
                )
            case 0xE017:
                return MappedKey(
                    key: "Delete",
                    code: "Delete",
                    virtualKeyCode: 46,
                    modifier: nil,
                    isPrintable: false,
                    isEnter: false
                )
            case 0xE031...0xE03C:
                let number = Int(scalar.value - 0xE030)
                return MappedKey(
                    key: "F\(number)",
                    code: "F\(number)",
                    virtualKeyCode: 111 + number,
                    modifier: nil,
                    isPrintable: false,
                    isEnter: false
                )
            case 0xE03D:
                return MappedKey(
                    key: "Meta",
                    code: "MetaLeft",
                    virtualKeyCode: 91,
                    modifier: .meta,
                    isPrintable: false,
                    isEnter: false
                )
            case 0xE053:
                return MappedKey(
                    key: "Meta",
                    code: "MetaRight",
                    virtualKeyCode: 91,
                    modifier: .meta,
                    isPrintable: false,
                    isEnter: false
                )
            default:
                break
            }
        }

        let code = codeForPrintable(raw)
        let vk = virtualKeyCodeForPrintable(raw)
        return MappedKey(
            key: raw,
            code: code,
            virtualKeyCode: vk,
            modifier: nil,
            isPrintable: !raw.isEmpty,
            isEnter: false
        )
    }

    private static func codeForPrintable(_ key: String) -> String {
        guard key.count == 1, let scalar = key.unicodeScalars.first else { return "" }
        if (0x41...0x5A).contains(scalar.value) { return "Key\(key)" }
        if (0x61...0x7A).contains(scalar.value) { return "Key\(key.uppercased())" }
        if (0x30...0x39).contains(scalar.value) { return "Digit\(key)" }
        if key == " " { return "Space" }
        return ""
    }

    private static func virtualKeyCodeForPrintable(_ key: String) -> Int {
        guard key.count == 1, let scalar = key.unicodeScalars.first else { return 0 }
        if (0x41...0x5A).contains(scalar.value) { return Int(scalar.value) }
        if (0x61...0x7A).contains(scalar.value) { return Int(scalar.value - 32) }
        if (0x30...0x39).contains(scalar.value) { return Int(scalar.value) }
        if key == " " { return 32 }
        return 0
    }

    private static func partitionTargetID(_ partition: JSONValue?) -> String? {
        guard case .object(let obj) = partition else { return nil }
        if obj["type"]?.stringValue == "context" {
            return obj["context"]?.stringValue
        }
        return nil
    }

    private static func cookieMatchesFilter(
        _ cookie: AutomationCookie,
        filter: [String: JSONValue]?
    ) -> Bool {
        guard let filter else { return true }
        if let name = filter["name"]?.stringValue, cookie.name != name { return false }
        if let domain = filter["domain"]?.stringValue, cookie.domain != domain { return false }
        if let path = filter["path"]?.stringValue, cookie.path != path { return false }
        if let httpOnly = filter["httpOnly"]?.boolValue, cookie.httpOnly != httpOnly { return false }
        if let secure = filter["secure"]?.boolValue, cookie.secure != secure { return false }
        if let sameSite = filter["sameSite"]?.stringValue,
            (cookie.sameSite?.lowercased() ?? "none") != sameSite.lowercased()
        {
            return false
        }
        if let valueObj = filter["value"]?.objectValue, let expected = valueObj["value"]?.stringValue {
            if valueObj["type"]?.stringValue == "base64" {
                guard let data = Data(base64Encoded: expected),
                    cookie.value == String(decoding: data, as: UTF8.self)
                else { return false }
            } else if cookie.value != expected {
                return false
            }
        }
        return true
    }

    private static func serializeCookie(_ cookie: AutomationCookie) -> JSONValue {
        var dict: [String: JSONValue] = [
            "name": .string(cookie.name),
            "value": ["type": "string", "value": .string(cookie.value)],
            "domain": .string(cookie.domain),
            "path": .string(cookie.path),
            "size": .int(cookie.name.utf8.count + cookie.value.utf8.count),
            "httpOnly": .bool(cookie.httpOnly),
            "secure": .bool(cookie.secure),
            "sameSite": .string(cookie.sameSite?.lowercased() ?? "none"),
        ]
        if !cookie.session && cookie.expires >= 0 {
            dict["expiry"] = .int(Int(exactly: cookie.expires.rounded()) ?? .max)
        }
        return .object(dict)
    }
}
