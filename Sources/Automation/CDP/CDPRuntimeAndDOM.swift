import Foundation

extension CDPRouter {
    // MARK: - Runtime Domain

    /// The execution context that the command names, which must still exist in the page.
    private func executionContext(_ key: String, _ params: CDPParams, of targetId: String) throws -> Int? {
        var id = try params.optionalInt(key)
        if id == nil, let unique = try params.optionalString("uniqueContextId") {
            id = unique.hasPrefix("\(targetId)-") ? Int(unique.dropFirst(targetId.count + 1)) : nil
            guard id != nil else { throw AutomationError.evaluationFailed("uniqueContextId not found") }
        }
        guard let id else { return nil }
        if contextFrames[targetId]?[id] == nil, id != defaultContextId(for: targetId) {
            throw AutomationError.evaluationFailed("Cannot find context with specified id")
        }
        return id
    }

    func handleRuntimeCommand(
        _ command: String,
        params: CDPParams,
        context: CDPCommandContext
    ) async throws -> JSONValue {
        switch command {
        case "enable":
            let targetId = try await resolveTargetId(for: context)
            setDomainEnabled(.runtime, enabled: true, for: context)
            let contextId = defaultContextId(for: targetId)
            let frame = try? await backend.frameTree(targetId: targetId)
            let frameId = frame?.id ?? targetId
            let origin = frame?.securityOrigin ?? "null"
            contextFrames[targetId, default: [:]][contextId] = frameId
            let contextJSON = CDPSerializer.executionContextDescription(
                id: contextId,
                targetId: targetId,
                frameId: frameId,
                origin: origin,
                name: "",
                isDefault: true
            )
            await sendEvent(
                to: context.client,
                method: "Runtime.executionContextCreated",
                params: .object(["context": contextJSON]),
                sessionId: context.sessionId
            )
            return .object([:])

        case "disable":
            setDomainEnabled(.runtime, enabled: false, for: context)
            return .object([:])

        case "evaluate":
            let targetId = try await resolveTargetId(for: context)
            let expression = try params.requireString("expression")
            let returnByValue = try params.optionalBool("returnByValue") ?? false
            let awaitPromise = try params.optionalBool("awaitPromise") ?? false
            let objectGroup = try params.optionalString("objectGroup")
            let contextId = try executionContext("contextId", params, of: targetId)
            _ = try params.optionalBool("userGesture")
            let frameId = contextId.flatMap { contextFrames[targetId]?[$0] }
            let eval = try await backend.evaluate(
                targetId: targetId,
                frameId: frameId,
                expression: expression,
                awaitPromise: awaitPromise,
                returnByValue: returnByValue,
                objectGroup: objectGroup
            )
            return CDPSerializer.evalResult(
                eval,
                exceptionId: allocateExceptionId(),
                executionContextId: contextId ?? defaultContextId(for: targetId)
            )

        case "callFunctionOn":
            let targetId = try await resolveTargetId(for: context)
            let functionDeclaration = try params.requireString("functionDeclaration")
            let objectId = try params.optionalString("objectId")
            let arguments = try CDPSerializer.parseCallArguments(
                try params.optionalArray("arguments")
            )
            let returnByValue = try params.optionalBool("returnByValue") ?? false
            let awaitPromise = try params.optionalBool("awaitPromise") ?? false
            let objectGroup = try params.optionalString("objectGroup")
            let executionContextId = try executionContext("executionContextId", params, of: targetId)
            let frameId = executionContextId.flatMap { contextFrames[targetId]?[$0] }
            let eval = try await backend.callFunctionOn(
                targetId: targetId,
                frameId: frameId,
                functionDeclaration: functionDeclaration,
                objectId: objectId,
                arguments: arguments,
                awaitPromise: awaitPromise,
                returnByValue: returnByValue,
                objectGroup: objectGroup
            )
            return CDPSerializer.evalResult(
                eval,
                exceptionId: allocateExceptionId(),
                executionContextId: executionContextId ?? defaultContextId(for: targetId)
            )

        case "getProperties":
            let targetId = try await resolveTargetId(for: context)
            let objectId = try params.requireString("objectId")
            let ownProperties = try params.optionalBool("ownProperties") ?? false
            let properties = try await backend.getProperties(
                targetId: targetId,
                objectId: objectId,
                ownProperties: ownProperties
            )
            return .object([
                "result": .array(properties.map(CDPSerializer.propertyDescriptor))
            ])

        case "releaseObject":
            let targetId = try await resolveTargetId(for: context)
            let objectId = try params.requireString("objectId")
            try await backend.releaseObject(targetId: targetId, objectId: objectId)
            return .object([:])

        case "releaseObjectGroup":
            let targetId = try await resolveTargetId(for: context)
            let objectGroup = try params.requireString("objectGroup")
            try await backend.releaseObjectGroup(targetId: targetId, objectGroup: objectGroup)
            return .object([:])

        case "runIfWaitingForDebugger":
            return .object([:])

        case "discardConsoleEntries":
            return .object([:])

        case "addBinding", "removeBinding":
            _ = try params.requireString("name")
            return .object([:])

        default:
            throw CDPError.methodNotFound("Runtime.\(command)")
        }
    }

    // MARK: - DOM Domain

    func handleDOMCommand(
        _ command: String,
        params: CDPParams,
        context: CDPCommandContext
    ) async throws -> JSONValue {
        switch command {
        case "enable":
            setDomainEnabled(.dom, enabled: true, for: context)
            return .object([:])

        case "disable":
            setDomainEnabled(.dom, enabled: false, for: context)
            return .object([:])

        case "getDocument":
            let targetId = try await resolveTargetId(for: context)
            let depth = try params.optionalInt("depth") ?? 1
            let pierce = try params.optionalBool("pierce") ?? false
            let root = try await backend.getDocument(
                targetId: targetId,
                depth: depth,
                pierce: pierce
            )
            return .object(["root": CDPSerializer.domNode(root)])

        case "describeNode":
            let targetId = try await resolveTargetId(for: context)
            let (nodeId, backendNodeId, objectId) = try parseNodeReference(params, required: true)
            let depth = try params.optionalInt("depth") ?? 1
            let pierce = try params.optionalBool("pierce") ?? false
            let node = try await backend.describeNode(
                targetId: targetId,
                nodeId: nodeId,
                backendNodeId: backendNodeId,
                objectId: objectId,
                depth: depth,
                pierce: pierce
            )
            return .object(["node": CDPSerializer.domNode(node)])

        case "querySelector":
            let targetId = try await resolveTargetId(for: context)
            let nodeId = try params.requireInt("nodeId")
            let selector = try params.requireString("selector")
            let matched = try await backend.querySelector(
                targetId: targetId,
                nodeId: nodeId,
                selector: selector
            )
            return .object(["nodeId": .int(matched ?? 0)])

        case "querySelectorAll":
            let targetId = try await resolveTargetId(for: context)
            let nodeId = try params.requireInt("nodeId")
            let selector = try params.requireString("selector")
            let matched = try await backend.querySelectorAll(
                targetId: targetId,
                nodeId: nodeId,
                selector: selector
            )
            return .object(["nodeIds": .array(matched.map { .int($0) })])

        case "getOuterHTML":
            let targetId = try await resolveTargetId(for: context)
            let (nodeId, backendNodeId, objectId) = try parseNodeReference(params, required: false)
            let html = try await backend.getOuterHTML(
                targetId: targetId,
                nodeId: nodeId,
                backendNodeId: backendNodeId,
                objectId: objectId
            )
            return .object(["outerHTML": .string(html)])

        case "setOuterHTML":
            let targetId = try await resolveTargetId(for: context)
            let nodeId = try params.requireInt("nodeId")
            let outerHTML = try params.requireString("outerHTML")
            try await backend.setOuterHTML(
                targetId: targetId,
                nodeId: nodeId,
                outerHTML: outerHTML
            )
            return .object([:])

        case "getAttributes":
            let targetId = try await resolveTargetId(for: context)
            let nodeId = try params.requireInt("nodeId")
            let attributes = try await backend.getAttributes(targetId: targetId, nodeId: nodeId)
            return .object(["attributes": .array(attributes.map { .string($0) })])

        case "setAttributeValue":
            let targetId = try await resolveTargetId(for: context)
            let nodeId = try params.requireInt("nodeId")
            let name = try params.requireString("name")
            let value = try params.requireString("value")
            try await backend.setAttributeValue(
                targetId: targetId,
                nodeId: nodeId,
                name: name,
                value: value
            )
            return .object([:])

        case "removeAttribute":
            let targetId = try await resolveTargetId(for: context)
            let nodeId = try params.requireInt("nodeId")
            let name = try params.requireString("name")
            try await backend.removeAttribute(targetId: targetId, nodeId: nodeId, name: name)
            return .object([:])

        case "getBoxModel":
            let targetId = try await resolveTargetId(for: context)
            let (nodeId, backendNodeId, objectId) = try parseNodeReference(params, required: true)
            let model = try await backend.getBoxModel(
                targetId: targetId,
                nodeId: nodeId,
                backendNodeId: backendNodeId,
                objectId: objectId
            )
            return .object(["model": CDPSerializer.boxModel(model)])

        case "getContentQuads":
            let targetId = try await resolveTargetId(for: context)
            let (nodeId, backendNodeId, objectId) = try parseNodeReference(params, required: true)
            let quads = try await backend.getContentQuads(
                targetId: targetId,
                nodeId: nodeId,
                backendNodeId: backendNodeId,
                objectId: objectId
            )
            return .object([
                "quads": .array(quads.map { .array($0.map { .double($0) }) })
            ])

        case "resolveNode":
            let targetId = try await resolveTargetId(for: context)
            let nodeId = try params.optionalInt("nodeId")
            let backendNodeId = try params.optionalInt("backendNodeId")
            guard nodeId != nil || backendNodeId != nil else {
                throw CDPError.invalidParams("Either 'nodeId' or 'backendNodeId' must be provided")
            }
            let objectGroup = try params.optionalString("objectGroup")
            let object = try await backend.resolveNode(
                targetId: targetId,
                nodeId: nodeId,
                backendNodeId: backendNodeId,
                objectGroup: objectGroup
            )
            return .object(["object": CDPSerializer.remoteObject(object)])

        case "requestNode":
            let targetId = try await resolveTargetId(for: context)
            let objectId = try params.requireString("objectId")
            let nodeId = try await backend.requestNode(targetId: targetId, objectId: objectId)
            return .object(["nodeId": .int(nodeId)])

        case "focus":
            let targetId = try await resolveTargetId(for: context)
            let (nodeId, backendNodeId, objectId) = try parseNodeReference(params, required: true)
            try await backend.focusNode(
                targetId: targetId,
                nodeId: nodeId,
                backendNodeId: backendNodeId,
                objectId: objectId
            )
            return .object([:])

        case "scrollIntoViewIfNeeded":
            let targetId = try await resolveTargetId(for: context)
            let (nodeId, backendNodeId, objectId) = try parseNodeReference(params, required: true)
            try await backend.scrollIntoViewIfNeeded(
                targetId: targetId,
                nodeId: nodeId,
                backendNodeId: backendNodeId,
                objectId: objectId
            )
            return .object([:])

        case "setFileInputFiles":
            let targetId = try await resolveTargetId(for: context)
            let files = try params.requireStringArray("files")
            let (nodeId, backendNodeId, objectId) = try parseNodeReference(params, required: true)
            try await backend.setFileInputFiles(
                targetId: targetId,
                files: files,
                nodeId: nodeId,
                backendNodeId: backendNodeId,
                objectId: objectId
            )
            return .object([:])

        case "getNodeForLocation":
            let targetId = try await resolveTargetId(for: context)
            let x = try params.requireInt("x")
            let y = try params.requireInt("y")
            guard let hit = try await backend.nodeForLocation(targetId: targetId, x: x, y: y) else {
                throw AutomationError.nodeNotFound(0)
            }
            var response: [String: JSONValue] = [
                "backendNodeId": .int(hit.backendNodeId),
                "frameId": .string(hit.frameId),
            ]
            if let nodeId = hit.nodeId {
                response["nodeId"] = .int(nodeId)
            }
            return .object(response)

        case "requestChildNodes":
            let targetId = try await resolveTargetId(for: context)
            let nodeId = try params.requireInt("nodeId")
            let depth = try params.optionalInt("depth") ?? 1
            let pierce = try params.optionalBool("pierce") ?? false
            let node = try await backend.describeNode(
                targetId: targetId,
                nodeId: nodeId,
                backendNodeId: nil,
                objectId: nil,
                depth: depth,
                pierce: pierce
            )
            if isDomainEnabled(.dom, for: context) {
                let children = (node.children ?? []).map(CDPSerializer.domNode)
                await sendEvent(
                    to: context.client,
                    method: "DOM.setChildNodes",
                    params: .object([
                        "parentId": .int(nodeId),
                        "nodes": .array(children),
                    ]),
                    sessionId: context.sessionId
                )
            }
            return .object([:])

        default:
            throw CDPError.methodNotFound("DOM.\(command)")
        }
    }

    private func parseNodeReference(
        _ params: CDPParams,
        required: Bool
    ) throws -> (nodeId: Int?, backendNodeId: Int?, objectId: String?) {
        let nodeId = try params.optionalInt("nodeId")
        let backendNodeId = try params.optionalInt("backendNodeId")
        let objectId = try params.optionalString("objectId")
        if required && nodeId == nil && backendNodeId == nil && objectId == nil {
            throw CDPError.invalidParams(
                "One of 'nodeId', 'backendNodeId', or 'objectId' must be provided"
            )
        }
        return (nodeId, backendNodeId, objectId)
    }
}
