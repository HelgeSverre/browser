import CoreGraphics
import Foundation

extension CDPRouter {
    // MARK: - Page Domain

    func handlePageCommand(
        _ command: String,
        params: CDPParams,
        context: CDPCommandContext
    ) async throws -> JSONValue {
        switch command {
        case "enable":
            setDomainEnabled(.page, enabled: true, for: context)
            return .object([:])

        case "disable":
            setDomainEnabled(.page, enabled: false, for: context)
            return .object([:])

        case "navigate":
            let targetId = try await resolveTargetId(for: context)
            let url = try params.requireString("url")
            let frameId = try params.optionalString("frameId")
            let result = try await backend.navigate(
                targetId: targetId,
                url: url,
                frameId: frameId,
                waitUntil: .complete
            )
            var response: [String: JSONValue] = [
                "frameId": .string(result.frameId),
                "loaderId": .string(result.loaderId),
            ]
            if let errorText = result.errorText {
                response["errorText"] = .string(errorText)
            }
            if result.isDownload { response["isDownload"] = .bool(true) }
            return .object(response)

        case "reload":
            let targetId = try await resolveTargetId(for: context)
            let ignoreCache = try params.optionalBool("ignoreCache") ?? false
            try await backend.reload(targetId: targetId, ignoreCache: ignoreCache)
            return .object([:])

        case "stopLoading":
            let targetId = try await resolveTargetId(for: context)
            try await backend.stopLoading(targetId: targetId)
            return .object([:])

        case "getNavigationHistory":
            let targetId = try await resolveTargetId(for: context)
            let history = try await backend.navigationHistory(targetId: targetId)
            return CDPSerializer.navigationHistory(history)

        case "navigateToHistoryEntry":
            let targetId = try await resolveTargetId(for: context)
            let entryId = try params.requireInt("entryId")
            try await backend.navigateToHistoryEntry(targetId: targetId, entryId: entryId)
            return .object([:])

        case "getFrameTree":
            let targetId = try await resolveTargetId(for: context)
            let tree = try await backend.frameTree(targetId: targetId)
            return .object(["frameTree": CDPSerializer.frameTree(tree)])

        case "getResourceTree":
            let targetId = try await resolveTargetId(for: context)
            let tree = try await backend.frameTree(targetId: targetId)
            return .object(["frameTree": CDPSerializer.frameResourceTree(tree)])

        case "getLayoutMetrics":
            let targetId = try await resolveTargetId(for: context)
            let metrics = try await backend.layoutMetrics(targetId: targetId)
            return CDPSerializer.layoutMetrics(metrics)

        case "captureScreenshot":
            let targetId = try await resolveTargetId(for: context)
            let formatString = (try params.optionalString("format") ?? "png").lowercased()
            let format: AutomationScreenshotOptions.Format
            switch formatString {
            case "png":
                format = .png
            case "jpeg", "jpg":
                format = .jpeg
            default:
                throw CDPError.invalidParams("Unsupported screenshot format '\(formatString)'")
            }
            let quality = try params.optionalInt("quality")
            let fullPage = try params.optionalBool("captureBeyondViewport") ?? false
            var clipRect: CGRect?
            var scale: Double?
            if let clipObject = try params.optionalObject("clip") {
                let clipParams = CDPParams(clipObject)
                let x = try clipParams.requireDouble("x")
                let y = try clipParams.requireDouble("y")
                let width = try clipParams.requireDouble("width")
                let height = try clipParams.requireDouble("height")
                clipRect = CGRect(x: x, y: y, width: width, height: height)
                scale = try clipParams.optionalDouble("scale")
            }
            let options = AutomationScreenshotOptions(
                format: format,
                quality: quality,
                fullPage: fullPage,
                clip: clipRect,
                scale: scale
            )
            let data = try await backend.captureScreenshot(targetId: targetId, options: options)
            return .object(["data": .string(data.base64EncodedString())])

        case "addScriptToEvaluateOnNewDocument":
            let targetId = try await resolveTargetId(for: context)
            let source = try params.requireString("source")
            let world = try params.optionalString("worldName").flatMap { $0.isEmpty ? nil : $0 }
            let identifier = try await overrideClients.addScript(
                source,
                to: targetId,
                world: world,
                for: context.owner
            )
            return .object(["identifier": .string(identifier)])

        case "removeScriptToEvaluateOnNewDocument":
            let identifier = try params.requireString("identifier")
            try await overrideClients.removeScript(identifier)
            return .object([:])

        case "handleJavaScriptDialog":
            let targetId = try await resolveTargetId(for: context)
            let accept = try params.requireBool("accept")
            let promptText = try params.optionalString("promptText")
            try await backend.handleDialog(
                targetId: targetId,
                accept: accept,
                promptText: promptText
            )
            return .object([:])

        case "bringToFront":
            let targetId = try await resolveTargetId(for: context)
            try await backend.activateTarget(targetId)
            return .object([:])

        case "setLifecycleEventsEnabled":
            let enabled = try params.requireBool("enabled")
            setLifecycleEventsEnabled(enabled, for: context)
            return .object([:])

        case "createIsolatedWorld":
            let targetId = try await resolveTargetId(for: context)
            let frameId = try params.requireString("frameId")
            let worldName = try params.optionalString("worldName") ?? ""
            let contextId = allocateContextId()
            contextFrames[targetId, default: [:]][contextId] = frameId
            if isDomainEnabled(.runtime, for: context) {
                let origin = (try? await backend.frameTree(targetId: targetId).securityOrigin) ?? "null"
                let contextJSON = CDPSerializer.executionContextDescription(
                    id: contextId,
                    targetId: targetId,
                    frameId: frameId,
                    origin: origin,
                    name: worldName,
                    isDefault: false
                )
                await sendEvent(
                    to: context.client,
                    method: "Runtime.executionContextCreated",
                    params: .object(["context": contextJSON]),
                    sessionId: context.sessionId
                )
            }
            return .object(["executionContextId": .int(contextId)])

        case "setDownloadBehavior":
            // The older form of the Browser command, without events. It means the page's context.
            let targetId = try await resolveTargetId(for: context)
            guard let target = await backend.listTargets().first(where: { $0.id == targetId }) else {
                throw AutomationError.targetNotFound(targetId)
            }
            try await setDownloadBehavior(params, in: target.browserContextId, for: context)
            return .object([:])

        case "setAdBlockingEnabled":
            try await backend.setAdBlockingEnabled(params.requireBool("enabled"))
            return .object([:])

        case "setInterceptFileChooserDialog", "setBypassCSP",
            "setFontFamilies", "setFontSizes",
            "setWebLifecycleState", "stopScreencast", "produceCompilationCache":
            return .object([:])

        default:
            throw CDPError.methodNotFound("Page.\(command)")
        }
    }

    // MARK: - Emulation Domain

    func handleEmulationCommand(
        _ command: String,
        params: CDPParams,
        context: CDPCommandContext
    ) async throws -> JSONValue {
        switch command {
        case "setDeviceMetricsOverride":
            let targetId = try await resolveTargetId(for: context)
            let width = try params.requireInt("width")
            let height = try params.requireInt("height")
            let deviceScaleFactor = try params.requireDouble("deviceScaleFactor")
            let mobile = try params.requireBool("mobile")
            if width == 0 && height == 0 {
                try await overrideClients.set(.viewport, on: targetId, for: context.owner) { [backend] in
                    try await backend.setViewport(targetId: targetId, override: nil)
                }
            } else {
                let effectiveScale = deviceScaleFactor > 0 ? deviceScaleFactor : 1
                try await overrideClients.set(.viewport, on: targetId, for: context.owner) { [backend] in
                    try await backend.setViewport(
                        targetId: targetId,
                        override: AutomationViewportOverride(
                            width: width,
                            height: height,
                            deviceScaleFactor: effectiveScale,
                            mobile: mobile
                        )
                    )
                }
            }
            return .object([:])

        case "clearDeviceMetricsOverride":
            let targetId = try await resolveTargetId(for: context)
            try await overrideClients.set(.viewport, on: targetId, for: context.owner) { [backend] in
                try await backend.setViewport(targetId: targetId, override: nil)
            }
            return .object([:])

        case "setEmulatedMedia":
            let targetId = try await resolveTargetId(for: context)
            let media = try params.optionalString("media")
            var features: [String: String] = [:]
            if let featureItems = try params.optionalArray("features") {
                for item in featureItems {
                    guard let object = item.objectValue else {
                        throw CDPError.invalidParams("Each entry in 'features' must be an object")
                    }
                    let entry = CDPParams(object)
                    let name = try entry.requireString("name")
                    let value = try entry.requireString("value")
                    features[name] = value
                }
            }
            try await overrideClients.set(.media, on: targetId, for: context.owner) { [backend, features] in
                try await backend.setEmulatedMedia(
                    targetId: targetId,
                    media: AutomationEmulatedMedia(media: media, features: features)
                )
            }
            return .object([:])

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

        case "setTouchEmulationEnabled":
            let targetId = try await resolveTargetId(for: context)
            let enabled = try params.requireBool("enabled")
            try await overrideClients.set(.touch, on: targetId, for: context.owner) { [backend] in
                try await backend.setTouchEnabled(targetId: targetId, enabled: enabled)
            }
            return .object([:])

        case "setGeolocationOverride":
            let targetId = try await resolveTargetId(for: context)
            let latitude = try params.optionalDouble("latitude")
            let longitude = try params.optionalDouble("longitude")
            let accuracy = try params.optionalDouble("accuracy")
            if let latitude, let longitude {
                try await overrideClients.set(.geolocation, on: targetId, for: context.owner) { [backend] in
                    try await backend.setGeolocation(
                        targetId: targetId,
                        geolocation: AutomationGeolocation(
                            latitude: latitude,
                            longitude: longitude,
                            accuracy: accuracy ?? 1
                        )
                    )
                }
            } else {
                try await overrideClients.set(.geolocation, on: targetId, for: context.owner) { [backend] in
                    try await backend.setGeolocation(targetId: targetId, geolocation: nil)
                }
            }
            return .object([:])

        case "clearGeolocationOverride":
            let targetId = try await resolveTargetId(for: context)
            try await overrideClients.set(.geolocation, on: targetId, for: context.owner) { [backend] in
                try await backend.setGeolocation(targetId: targetId, geolocation: nil)
            }
            return .object([:])

        case "setLocaleOverride":
            _ = try params.optionalString("locale")
            return .object([:])

        case "setTimezoneOverride":
            _ = try params.requireString("timezoneId")
            return .object([:])

        case "setFocusEmulationEnabled":
            _ = try params.requireBool("enabled")
            return .object([:])

        case "setDefaultBackgroundColorOverride":
            _ = try params.optionalObject("color")
            return .object([:])

        case "setScriptExecutionDisabled", "setEmitTouchEventsForMouse",
            "setAutoDarkModeOverride", "setCPUThrottlingRate", "setScrollbarsHidden",
            "setDocumentCookieDisabled", "setHardwareConcurrencyOverride",
            "setIdleOverride", "clearIdleOverride", "setPageScaleFactor",
            "resetPageScaleFactor", "setVirtualTimePolicy":
            return .object([:])

        default:
            throw CDPError.methodNotFound("Emulation.\(command)")
        }
    }
}
