import CoreGraphics
import Foundation

extension BiDiRouter {
    // MARK: - browsingContext.*

    func handleBrowsingContextGetTree(params: [String: JSONValue]) async throws -> JSONValue {
        let maxDepth = params["maxDepth"]?.intValue
        if let maxDepth, maxDepth < 0 {
            throw AutomationError.invalidParams("Parameter 'maxDepth' must be non-negative")
        }
        let rootId = params["root"]?.stringValue
        let targets = await backend.listTargets()

        if let rootId {
            for target in targets {
                if target.id == rootId {
                    let frameTree = try? await backend.frameTree(targetId: target.id)
                    let node = Self.serializeContextTarget(
                        target: target,
                        frameTree: frameTree,
                        maxDepth: maxDepth
                    )
                    return ["contexts": .array([node])]
                }
                if let frameTree = try? await backend.frameTree(targetId: target.id),
                    let found = Self.findFrame(frameTree, id: rootId)
                {
                    let node = Self.serializeFrame(
                        found,
                        parentId: found.parentId,
                        userContext: target.browserContextId,
                        originalOpener: nil,
                        depth: 0,
                        maxDepth: maxDepth
                    )
                    return ["contexts": .array([node])]
                }
            }
            throw AutomationError.targetNotFound(rootId)
        }

        var contexts: [JSONValue] = []
        contexts.reserveCapacity(targets.count)
        for target in targets {
            let frameTree = try? await backend.frameTree(targetId: target.id)
            contexts.append(
                Self.serializeContextTarget(
                    target: target,
                    frameTree: frameTree,
                    maxDepth: maxDepth
                )
            )
        }
        return ["contexts": .array(contexts)]
    }

    func handleBrowsingContextCreate(params: [String: JSONValue]) async throws -> JSONValue {
        let type = try Self.requireString(params, key: "type")
        guard type == "tab" || type == "window" else {
            throw AutomationError.invalidParams("Parameter 'type' must be 'tab' or 'window'")
        }
        let userContext = params["userContext"]?.stringValue
        let target = try await backend.createTarget(
            url: "about:blank",
            width: nil,
            height: nil,
            userContextId: userContext
        )
        return ["context": .string(target.id)]
    }

    func handleBrowsingContextClose(params: [String: JSONValue]) async throws -> JSONValue {
        let context = try Self.requireString(params, key: "context")
        try await backend.closeTarget(context)
        return [:]
    }

    func handleBrowsingContextActivate(params: [String: JSONValue]) async throws -> JSONValue {
        let context = try Self.requireString(params, key: "context")
        try await backend.activateTarget(context)
        return [:]
    }

    func handleBrowsingContextNavigate(params: [String: JSONValue]) async throws -> JSONValue {
        let context = try Self.requireString(params, key: "context")
        let url = try Self.requireString(params, key: "url")
        let waitUntil = try Self.parseWaitUntil(params["wait"])
        let (targetId, frameId) = try await resolveContext(context)
        let result = try await backend.navigate(
            targetId: targetId,
            url: url,
            frameId: frameId,
            waitUntil: waitUntil
        )
        return [
            "navigation": .string(result.loaderId),
            "url": .string(result.url),
        ]
    }

    func handleBrowsingContextReload(params: [String: JSONValue]) async throws -> JSONValue {
        let context = try Self.requireString(params, key: "context")
        let ignoreCache = params["ignoreCache"]?.boolValue ?? false
        _ = try Self.parseWaitUntil(params["wait"])
        let (targetId, _) = try await resolveContext(context)
        try await backend.reload(targetId: targetId, ignoreCache: ignoreCache)
        let url = (await backend.listTargets()).first { $0.id == targetId }?.url ?? ""
        return [
            "navigation": .string(UUID().uuidString.lowercased()),
            "url": .string(url),
        ]
    }

    func handleBrowsingContextTraverseHistory(params: [String: JSONValue]) async throws -> JSONValue {
        let context = try Self.requireString(params, key: "context")
        let delta = try Self.requireInt(params, key: "delta")
        let (targetId, _) = try await resolveContext(context)
        try await backend.traverseHistory(targetId: targetId, delta: delta)
        return [:]
    }

    func handleBrowsingContextCaptureScreenshot(params: [String: JSONValue]) async throws -> JSONValue {
        let context = try Self.requireString(params, key: "context")
        let (targetId, _) = try await resolveContext(context)

        let origin = params["origin"]?.stringValue ?? "viewport"
        guard origin == "viewport" || origin == "document" else {
            throw AutomationError.invalidParams("Parameter 'origin' must be 'viewport' or 'document'")
        }

        var format: AutomationScreenshotOptions.Format = .png
        var quality: Int?
        if let formatObj = params["format"]?.objectValue {
            if let type = formatObj["type"]?.stringValue {
                switch type {
                case "image/png", "png": format = .png
                case "image/jpeg", "jpeg": format = .jpeg
                default:
                    throw AutomationError.invalidParams("Unsupported screenshot format: \(type)")
                }
            }
            if let rawQuality = formatObj["quality"]?.doubleValue {
                guard (0...1).contains(rawQuality) else {
                    throw AutomationError.invalidParams("quality must be from 0 to 1")
                }
                quality = Int((rawQuality * 100.0).rounded())
            }
        }

        var clipRect: CGRect?
        if let clipObj = params["clip"]?.objectValue {
            let clipType = clipObj["type"]?.stringValue
            switch clipType {
            case "box":
                guard let x = clipObj["x"]?.doubleValue,
                    let y = clipObj["y"]?.doubleValue,
                    let width = clipObj["width"]?.doubleValue,
                    let height = clipObj["height"]?.doubleValue,
                    width > 0, height > 0
                else {
                    throw AutomationError.invalidParams(
                        "Screenshot box clip requires x, y, positive width, and positive height"
                    )
                }
                clipRect = CGRect(x: x, y: y, width: width, height: height)
            case "element":
                guard let sharedId = clipObj["element"]?["sharedId"]?.stringValue else {
                    throw AutomationError.invalidParams(
                        "Screenshot element clip requires element.sharedId"
                    )
                }
                let box = try await backend.getBoxModel(
                    targetId: targetId,
                    nodeId: nil,
                    backendNodeId: nil,
                    objectId: sharedId
                )
                clipRect = Self.boundingRect(from: box)
            default:
                throw AutomationError.invalidParams("Unsupported screenshot clip type")
            }
        }

        let options = AutomationScreenshotOptions(
            format: format,
            quality: quality,
            fullPage: origin == "document",
            clip: clipRect
        )
        let data = try await backend.captureScreenshot(targetId: targetId, options: options)
        return ["data": .string(data.base64EncodedString())]
    }

    func handleBrowsingContextSetViewport(
        params: [String: JSONValue],
        owner: AutomationOverrideClients.Owner
    ) async throws -> JSONValue {
        let context = try Self.requireString(params, key: "context")
        let (targetId, _) = try await resolveContext(context)

        let rawViewport = params["viewport"]
        let rawDPR = params["devicePixelRatio"]
        let dpr: Double?
        if let rawDPR, !rawDPR.isNull {
            guard let value = rawDPR.doubleValue, value > 0 else {
                throw AutomationError.invalidParams("Parameter 'devicePixelRatio' must be a positive number")
            }
            dpr = value
        } else {
            dpr = nil
        }

        if let rawViewport, rawViewport.isNull {
            if let dpr {
                let metrics = try await backend.layoutMetrics(targetId: targetId)
                try await overrideClients.set(.viewport, on: targetId, for: owner) { [backend] in
                    try await backend.setViewport(
                        targetId: targetId,
                        override: AutomationViewportOverride(
                            width: Int(metrics.viewportWidth.rounded()),
                            height: Int(metrics.viewportHeight.rounded()),
                            deviceScaleFactor: dpr
                        )
                    )
                }
            } else {
                try await overrideClients.set(.viewport, on: targetId, for: owner) { [backend] in
                    try await backend.setViewport(targetId: targetId, override: nil)
                }
            }
            return [:]
        }

        if let viewportObj = rawViewport?.objectValue {
            guard let width = viewportObj["width"]?.intValue,
                let height = viewportObj["height"]?.intValue,
                width > 0, height > 0
            else {
                throw AutomationError.invalidParams("Viewport requires positive integer width and height")
            }
            try await overrideClients.set(.viewport, on: targetId, for: owner) { [backend] in
                try await backend.setViewport(
                    targetId: targetId,
                    override: AutomationViewportOverride(
                        width: width,
                        height: height,
                        deviceScaleFactor: dpr ?? 1
                    )
                )
            }
            return [:]
        }

        if let dpr {
            let metrics = try await backend.layoutMetrics(targetId: targetId)
            try await overrideClients.set(.viewport, on: targetId, for: owner) { [backend] in
                try await backend.setViewport(
                    targetId: targetId,
                    override: AutomationViewportOverride(
                        width: Int(metrics.viewportWidth.rounded()),
                        height: Int(metrics.viewportHeight.rounded()),
                        deviceScaleFactor: dpr
                    )
                )
            }
            return [:]
        }

        try await overrideClients.set(.viewport, on: targetId, for: owner) { [backend] in
            try await backend.setViewport(targetId: targetId, override: nil)
        }
        return [:]
    }

    func handleBrowsingContextHandleUserPrompt(params: [String: JSONValue]) async throws -> JSONValue {
        let context = try Self.requireString(params, key: "context")
        let accept = params["accept"]?.boolValue ?? true
        let userText = params["userText"]?.stringValue
        // Deliver directly first so top-level contexts do not await listTargets()/targetInfo()
        // on a target whose executor is synchronously blocked waiting for this dialog response.
        do {
            try await backend.handleDialog(targetId: context, accept: accept, promptText: userText)
        } catch AutomationError.targetNotFound, AutomationError.dialogNotOpen {
            let (targetId, _) = try await resolveContext(context)
            try await backend.handleDialog(targetId: targetId, accept: accept, promptText: userText)
        }
        return [:]
    }

    func handleBrowsingContextLocateNodes(params: [String: JSONValue]) async throws -> JSONValue {
        let context = try Self.requireString(params, key: "context")
        guard let locatorObj = params["locator"]?.objectValue,
            let locatorType = locatorObj["type"]?.stringValue
        else {
            throw AutomationError.invalidParams("Parameter 'locator' requires object with 'type'")
        }

        let locator: AutomationNodeLocator
        switch locatorType {
        case "css":
            guard let value = locatorObj["value"]?.stringValue else {
                throw AutomationError.invalidParams("CSS locator requires string 'value'")
            }
            locator = .css(value)
        case "xpath":
            guard let value = locatorObj["value"]?.stringValue else {
                throw AutomationError.invalidParams("XPath locator requires string 'value'")
            }
            locator = .xpath(value)
        case "innerText":
            guard let value = locatorObj["value"]?.stringValue else {
                throw AutomationError.invalidParams("innerText locator requires string 'value'")
            }
            let ignoreCase = locatorObj["ignoreCase"]?.boolValue ?? false
            let matchType = locatorObj["matchType"]?.stringValue ?? "full"
            locator = .innerText(value, ignoreCase: ignoreCase, matchType: matchType)
        case "accessibility":
            guard let valueObj = locatorObj["value"]?.objectValue else {
                throw AutomationError.invalidParams("accessibility locator requires object 'value'")
            }
            locator = .accessibility(
                name: valueObj["name"]?.stringValue,
                role: valueObj["role"]?.stringValue
            )
        default:
            throw AutomationError.invalidParams("Unsupported locator type: \(locatorType)")
        }

        let maxNodeCount = params["maxNodeCount"]?.intValue
        if let maxNodeCount, maxNodeCount < 1 {
            throw AutomationError.invalidParams("Parameter 'maxNodeCount' must be at least 1")
        }

        let (targetId, frameId) = try await resolveContext(context)
        var startNodeIds: [Int]?
        if let startNodes = params["startNodes"]?.arrayValue {
            var resolved: [Int] = []
            resolved.reserveCapacity(startNodes.count)
            for nodeRef in startNodes {
                guard let sharedId = nodeRef["sharedId"]?.stringValue else {
                    throw AutomationError.invalidParams("Each startNode must contain string 'sharedId'")
                }
                let nodeId = try await backend.requestNode(targetId: targetId, objectId: sharedId)
                resolved.append(nodeId)
            }
            startNodeIds = resolved
        }

        let objects = try await backend.locateNodes(
            targetId: targetId,
            frameId: frameId,
            locator: locator,
            maxNodeCount: maxNodeCount,
            startNodeIds: startNodeIds
        )
        let serialized = objects.map {
            BiDiSerializer.serializeRemoteObject($0, resultOwnership: "none", forceNodeType: true)
        }
        return ["nodes": .array(serialized)]
    }

    // MARK: - Helpers

    private static func parseWaitUntil(_ value: JSONValue?) throws -> AutomationWaitUntil {
        guard let value, !value.isNull else { return .none }
        guard let raw = value.stringValue, let waitUntil = AutomationWaitUntil(rawValue: raw) else {
            throw AutomationError.invalidParams(
                "Parameter 'wait' must be 'none', 'interactive', or 'complete'"
            )
        }
        return waitUntil
    }

    private static func serializeContextTarget(
        target: AutomationTargetInfo,
        frameTree: AutomationFrameInfo?,
        maxDepth: Int?
    ) -> JSONValue {
        let children: JSONValue
        if let maxDepth, maxDepth == 0 {
            children = .null
        } else if let frameTree {
            children = .array(
                frameTree.children.map {
                    serializeFrame(
                        $0,
                        parentId: target.id,
                        userContext: target.browserContextId,
                        originalOpener: nil,
                        depth: 1,
                        maxDepth: maxDepth
                    )
                }
            )
        } else {
            children = .array([])
        }

        return [
            "context": .string(target.id),
            "url": .string(frameTree?.url ?? target.url),
            "parent": .null,
            "userContext": .string(target.browserContextId),
            "children": children,
            "originalOpener": target.openerId.map(JSONValue.string) ?? .null,
        ]
    }

    private static func serializeFrame(
        _ frame: AutomationFrameInfo,
        parentId: String?,
        userContext: String,
        originalOpener: String?,
        depth: Int,
        maxDepth: Int?
    ) -> JSONValue {
        let children: JSONValue
        if let maxDepth, depth >= maxDepth {
            children = .null
        } else {
            children = .array(
                frame.children.map {
                    serializeFrame(
                        $0,
                        parentId: frame.id,
                        userContext: userContext,
                        originalOpener: nil,
                        depth: depth + 1,
                        maxDepth: maxDepth
                    )
                }
            )
        }

        return [
            "context": .string(frame.id),
            "url": .string(frame.url),
            "parent": parentId.map(JSONValue.string) ?? .null,
            "userContext": .string(userContext),
            "children": children,
            "originalOpener": originalOpener.map(JSONValue.string) ?? .null,
        ]
    }

    private static func findFrame(_ frame: AutomationFrameInfo, id: String) -> AutomationFrameInfo? {
        if frame.id == id { return frame }
        for child in frame.children {
            if let found = findFrame(child, id: id) { return found }
        }
        return nil
    }
}
