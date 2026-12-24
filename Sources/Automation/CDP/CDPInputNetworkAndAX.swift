import Foundation

extension CDPRouter {
    // MARK: - Accessibility Domain

    func handleAccessibilityCommand(
        _ command: String,
        params: CDPParams,
        context: CDPCommandContext
    ) async throws -> JSONValue {
        switch command {
        case "enable":
            setDomainEnabled(.accessibility, enabled: true, for: context)
            return .object([:])

        case "disable":
            setDomainEnabled(.accessibility, enabled: false, for: context)
            return .object([:])

        case "getFullAXTree":
            let targetId = try await resolveTargetId(for: context)
            let depth = try params.optionalInt("depth")
            let frameId = try params.optionalString("frameId")
            let nodes = try await backend.getFullAXTree(
                targetId: targetId,
                depth: depth,
                frameId: frameId
            )
            return .object(["nodes": .array(nodes.map(CDPSerializer.axNode))])

        case "getPartialAXTree":
            let targetId = try await resolveTargetId(for: context)
            let nodeId = try params.optionalInt("nodeId")
            let backendNodeId = try params.optionalInt("backendNodeId")
            let objectId = try params.optionalString("objectId")
            let fetchRelatives = try params.optionalBool("fetchRelatives") ?? true
            let nodes = try await backend.getPartialAXTree(
                targetId: targetId,
                nodeId: nodeId,
                backendNodeId: backendNodeId,
                objectId: objectId,
                fetchRelatives: fetchRelatives
            )
            return .object(["nodes": .array(nodes.map(CDPSerializer.axNode))])

        case "queryAXTree":
            let targetId = try await resolveTargetId(for: context)
            let nodeId = try params.optionalInt("nodeId")
            let backendNodeId = try params.optionalInt("backendNodeId")
            let objectId = try params.optionalString("objectId")
            let accessibleName = try params.optionalString("accessibleName")
            let role = try params.optionalString("role")
            let nodes = try await backend.queryAXTree(
                targetId: targetId,
                nodeId: nodeId,
                backendNodeId: backendNodeId,
                objectId: objectId,
                accessibleName: accessibleName,
                role: role
            )
            return .object(["nodes": .array(nodes.map(CDPSerializer.axNode))])

        default:
            throw CDPError.methodNotFound("Accessibility.\(command)")
        }
    }

    // MARK: - Input Domain

    func handleInputCommand(
        _ command: String,
        params: CDPParams,
        context: CDPCommandContext
    ) async throws -> JSONValue {
        switch command {
        case "dispatchMouseEvent":
            let targetId = try await resolveTargetId(for: context)
            let typeName = try params.requireString("type")
            guard let kind = AutomationMouseEvent.Kind(rawValue: typeName) else {
                throw CDPError.invalidParams("Invalid mouse event type '\(typeName)'")
            }
            let x = try params.requireDouble("x")
            let y = try params.requireDouble("y")
            let button = try params.optionalString("button") ?? "none"
            let buttons = try params.optionalInt("buttons") ?? 0
            let defaultClicks = kind == .moved ? 0 : 1
            let clickCount = try params.optionalInt("clickCount") ?? defaultClicks
            let deltaX = try params.optionalDouble("deltaX") ?? 0
            let deltaY = try params.optionalDouble("deltaY") ?? 0
            let modifiersRaw = try params.optionalInt("modifiers") ?? 0
            let event = AutomationMouseEvent(
                kind: kind,
                x: x,
                y: y,
                button: button,
                buttons: buttons,
                clickCount: clickCount,
                deltaX: deltaX,
                deltaY: deltaY,
                modifiers: AutomationModifiers(rawValue: modifiersRaw)
            )
            try await backend.dispatchMouseEvent(targetId: targetId, event: event)
            return .object([:])

        case "dispatchKeyEvent":
            let targetId = try await resolveTargetId(for: context)
            let typeName = try params.requireString("type")
            guard let kind = AutomationKeyEvent.Kind(rawValue: typeName) else {
                throw CDPError.invalidParams("Invalid key event type '\(typeName)'")
            }
            let key = try params.optionalString("key") ?? ""
            let code = try params.optionalString("code") ?? ""
            let text = try params.optionalString("text") ?? ""
            let windowsVirtualKeyCode = try params.optionalInt("windowsVirtualKeyCode") ?? 0
            let modifiersRaw = try params.optionalInt("modifiers") ?? 0
            _ = try params.optionalBool("isKeypad")
            let autoRepeat = try params.optionalBool("autoRepeat") ?? false
            let event = AutomationKeyEvent(
                kind: kind,
                key: key,
                code: code,
                text: text,
                windowsVirtualKeyCode: windowsVirtualKeyCode,
                modifiers: AutomationModifiers(rawValue: modifiersRaw),
                isRepeat: autoRepeat
            )
            try await backend.dispatchKeyEvent(targetId: targetId, event: event)
            return .object([:])

        case "insertText":
            let targetId = try await resolveTargetId(for: context)
            let text = try params.requireString("text")
            try await backend.insertText(targetId: targetId, text: text)
            return .object([:])

        case "setIgnoreInputEvents":
            _ = try params.requireBool("ignore")
            return .object([:])

        default:
            throw CDPError.methodNotFound("Input.\(command)")
        }
    }

    // MARK: - Network Domain

    func handleNetworkCommand(
        _ command: String,
        params: CDPParams,
        context: CDPCommandContext
    ) async throws -> JSONValue {
        switch command {
        case "enable":
            setDomainEnabled(.network, enabled: true, for: context)
            try await backend.observeNetwork(targetId: try await resolveTargetId(for: context))
            return .object([:])

        case "disable":
            setDomainEnabled(.network, enabled: false, for: context)
            return .object([:])

        case "getCookies":
            let targetId = try resolveOptionalTargetId(for: context)
            let urls = try params.optionalStringArray("urls")
            let cookies = try await backend.getCookies(targetId: targetId, urls: urls)
            return .object(["cookies": .array(cookies.map(CDPSerializer.cookie))])

        case "getAllCookies":
            let targetId = try resolveOptionalTargetId(for: context)
            let cookies = try await backend.getCookies(targetId: targetId, urls: nil)
            return .object(["cookies": .array(cookies.map(CDPSerializer.cookie))])

        case "setCookie":
            let targetId = try resolveOptionalTargetId(for: context)
            let parsed = try CDPSerializer.parseCookie(params.raw)
            try await backend.setCookie(
                targetId: targetId,
                cookie: parsed.cookie,
                url: parsed.url
            )
            return .object(["success": .bool(true)])

        case "setCookies":
            let targetId = try resolveOptionalTargetId(for: context)
            let items = try params.requireArray("cookies")
            for item in items {
                guard let object = item.objectValue else {
                    throw CDPError.invalidParams("Each entry in 'cookies' must be an object")
                }
                let parsed = try CDPSerializer.parseCookie(object)
                try await backend.setCookie(
                    targetId: targetId,
                    cookie: parsed.cookie,
                    url: parsed.url
                )
            }
            return .object([:])

        case "deleteCookies":
            let targetId = try resolveOptionalTargetId(for: context)
            let name = try params.requireString("name")
            let url = try params.optionalString("url")
            let domain = try params.optionalString("domain")
            let path = try params.optionalString("path")
            try await backend.deleteCookies(
                targetId: targetId,
                name: name,
                url: url,
                domain: domain,
                path: path
            )
            return .object([:])

        case "clearBrowserCookies":
            let targetId = try resolveOptionalTargetId(for: context)
            try await backend.clearCookies(targetId: targetId)
            return .object([:])

        case "setExtraHTTPHeaders":
            let targetId = try await resolveTargetId(for: context)
            let rawHeaders = try params.requireObject("headers")
            var headers: [String: String] = [:]
            for (key, value) in rawHeaders {
                guard let stringValue = value.stringValue else {
                    throw CDPError.invalidParams("Header '\(key)' must have a string value")
                }
                headers[key] = stringValue
            }
            try await overrideClients.set(.headers, on: targetId, for: context.owner) { [backend, headers] in
                try await backend.setExtraHTTPHeaders(targetId: targetId, headers: headers)
            }
            return .object([:])

        case "setCacheDisabled":
            let targetId = try await resolveTargetId(for: context)
            let cacheDisabled = try params.requireBool("cacheDisabled")
            try await overrideClients.set(.cache, on: targetId, for: context.owner) { [backend] in
                try await backend.setCacheDisabled(targetId: targetId, disabled: cacheDisabled)
            }
            return .object([:])

        case "emulateNetworkConditions":
            let targetId = try await resolveTargetId(for: context)
            let offline = try params.requireBool("offline")
            try await overrideClients.set(.offline, on: targetId, for: context.owner) { [backend] in
                try await backend.setOffline(targetId: targetId, offline: offline)
            }
            return .object([:])

        case "setBlockedURLs":
            let targetId = try await resolveTargetId(for: context)
            var patterns: [String] = []
            if let urls = try params.optionalStringArray("urls") {
                patterns.append(contentsOf: urls)
            }
            if let urlPatterns = try params.optionalArray("urlPatterns") {
                for item in urlPatterns {
                    if let pattern = item.stringValue {
                        patterns.append(pattern)
                    } else if let object = item.objectValue {
                        let entry = CDPParams(object)
                        let pattern = try entry.requireString("urlPattern")
                        let shouldBlock = try entry.optionalBool("block") ?? true
                        if shouldBlock {
                            patterns.append(pattern)
                        }
                    } else {
                        throw CDPError.invalidParams(
                            "Entries in 'urlPatterns' must be strings or objects"
                        )
                    }
                }
            }
            try await overrideClients.set(.blockedURLs, on: targetId, for: context.owner) {
                [backend, patterns] in
                try await backend.setBlockedURLs(targetId: targetId, patterns: patterns)
            }
            return .object([:])

        case "getResponseBody":
            let targetId = try await resolveTargetId(for: context)
            let requestId = try params.requireString("requestId")
            let response = try await backend.getResponseBody(
                targetId: targetId,
                requestId: requestId
            )
            let bodyString =
                response.base64Encoded
                ? response.body.base64EncodedString()
                : String(decoding: response.body, as: UTF8.self)
            return .object([
                "body": .string(bodyString),
                "base64Encoded": .bool(response.base64Encoded),
            ])

        case "setUserAgentOverride":
            let targetId = try await resolveTargetId(for: context)
            let userAgent = try params.requireString("userAgent")
            let acceptLanguage = try params.optionalString("acceptLanguage")
            let platform = try params.optionalString("platform")
            try await overrideClients.set(.userAgent, on: targetId, for: context.owner) { [backend] in
                try await backend.setUserAgent(
                    targetId: targetId,
                    userAgent: userAgent,
                    acceptLanguage: acceptLanguage,
                    platform: platform
                )
            }
            return .object([:])

        case "setBypassServiceWorker":
            return .object([:])

        default:
            throw CDPError.methodNotFound("Network.\(command)")
        }
    }

    // MARK: - Storage Domain

    /// The browser context that the command names, else the page of its session.
    private func cookieOwner(_ params: CDPParams, _ context: CDPCommandContext) async throws -> String? {
        guard let id = try params.optionalString("browserContextId") else {
            return try resolveOptionalTargetId(for: context)
        }
        guard await backend.listUserContexts().contains(id) else {
            throw AutomationError.userContextNotFound(id)
        }
        return id == "default" ? nil : id
    }

    func handleStorageCommand(
        _ command: String,
        params: CDPParams,
        context: CDPCommandContext
    ) async throws -> JSONValue {
        switch command {
        case "getCookies":
            let targetId = try await cookieOwner(params, context)
            let cookies = try await backend.getCookies(targetId: targetId, urls: nil)
            return .object(["cookies": .array(cookies.map(CDPSerializer.cookie))])

        case "setCookies":
            let targetId = try await cookieOwner(params, context)
            let items = try params.requireArray("cookies")
            for item in items {
                guard let object = item.objectValue else {
                    throw CDPError.invalidParams("Each entry in 'cookies' must be an object")
                }
                let parsed = try CDPSerializer.parseCookie(object)
                try await backend.setCookie(
                    targetId: targetId,
                    cookie: parsed.cookie,
                    url: parsed.url
                )
            }
            return .object([:])

        case "clearCookies":
            let targetId = try await cookieOwner(params, context)
            try await backend.clearCookies(targetId: targetId)
            return .object([:])

        default:
            throw CDPError.methodNotFound("Storage.\(command)")
        }
    }

    // MARK: - Log Domain

    func handleLogCommand(
        _ command: String,
        params: CDPParams,
        context: CDPCommandContext
    ) async throws -> JSONValue {
        switch command {
        case "enable":
            setDomainEnabled(.log, enabled: true, for: context)
            return .object([:])

        case "disable":
            setDomainEnabled(.log, enabled: false, for: context)
            return .object([:])

        case "clear":
            return .object([:])

        default:
            throw CDPError.methodNotFound("Log.\(command)")
        }
    }

    // MARK: - Compatibility Stubs

    func handleCompatibilityStub(domain: String, command: String) -> JSONValue? {
        switch (domain, command) {
        case ("Security", "enable"),
            ("Security", "disable"),
            ("Security", "setIgnoreCertificateErrors"),
            ("Audits", "enable"),
            ("Audits", "disable"),
            ("Performance", "enable"),
            ("Performance", "disable"),
            ("Debugger", "enable"),
            ("Debugger", "disable"),
            ("CSS", "enable"),
            ("CSS", "disable"),
            ("Overlay", "enable"),
            ("Overlay", "disable"),
            ("Fetch", "disable"),
            ("ServiceWorker", "enable"),
            ("ServiceWorker", "disable"),
            ("Inspector", "enable"),
            ("Inspector", "disable"),
            ("Autofill", "enable"),
            ("Autofill", "disable"),
            ("BluetoothEmulation", "disable"),
            ("DeviceAccess", "enable"),
            ("DeviceAccess", "disable"),
            ("FedCm", "enable"),
            ("FedCm", "disable"):
            return .object([:])
        default:
            return nil
        }
    }
}
