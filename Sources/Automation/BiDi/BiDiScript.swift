import Foundation

extension BiDiRouter {
    // MARK: - script.*

    func handleScriptEvaluate(params: [String: JSONValue]) async throws -> JSONValue {
        let expression = try Self.requireString(params, key: "expression")
        let awaitPromise = params["awaitPromise"]?.boolValue ?? false
        let resultOwnership = params["resultOwnership"]?.stringValue ?? "none"
        let maxObjectDepth = params["serializationOptions"]?["maxObjectDepth"]?.intValue
        let (targetId, frameId, realmId) = try await resolveScriptTarget(params["target"])
        let returnByValue = resultOwnership != "root"

        let evalResult = try await backend.evaluate(
            targetId: targetId,
            frameId: frameId,
            expression: expression,
            awaitPromise: awaitPromise,
            returnByValue: returnByValue,
            objectGroup: nil
        )
        return Self.formatEvalResult(
            evalResult,
            realmId: realmId,
            resultOwnership: resultOwnership,
            maxObjectDepth: maxObjectDepth
        )
    }

    func handleScriptCallFunction(params: [String: JSONValue]) async throws -> JSONValue {
        let functionDeclaration = try Self.requireString(params, key: "functionDeclaration")
        let awaitPromise = params["awaitPromise"]?.boolValue ?? false
        let resultOwnership = params["resultOwnership"]?.stringValue ?? "none"
        let maxObjectDepth = params["serializationOptions"]?["maxObjectDepth"]?.intValue
        let (targetId, frameId, realmId) = try await resolveScriptTarget(params["target"])
        let returnByValue = resultOwnership != "root"

        var callArguments: [AutomationCallArgument] = []
        if let rawArgs = params["arguments"]?.arrayValue {
            callArguments.reserveCapacity(rawArgs.count)
            for item in rawArgs {
                callArguments.append(try BiDiSerializer.decodeLocalValue(item))
            }
        }

        var thisObjectId: String?
        if let rawThis = params["this"], !rawThis.isNull {
            let decoded = try BiDiSerializer.decodeLocalValue(rawThis)
            thisObjectId = decoded.objectId
        }

        let evalResult = try await backend.callFunctionOn(
            targetId: targetId,
            frameId: frameId,
            functionDeclaration: functionDeclaration,
            objectId: thisObjectId,
            arguments: callArguments,
            awaitPromise: awaitPromise,
            returnByValue: returnByValue,
            objectGroup: nil
        )
        return Self.formatEvalResult(
            evalResult,
            realmId: realmId,
            resultOwnership: resultOwnership,
            maxObjectDepth: maxObjectDepth
        )
    }

    func handleScriptAddPreloadScript(
        params: [String: JSONValue],
        owner: AutomationOverrideClients.Owner
    ) async throws -> JSONValue {
        let functionDeclaration = try Self.requireString(params, key: "functionDeclaration")
        let rawArgs = params["arguments"]?.arrayValue ?? []
        let serializedArgs = try rawArgs.map(BiDiSerializer.localValueToJSExpression).joined(separator: ", ")
        let source = "(\(functionDeclaration))(\(serializedArgs));"

        if let contexts = try Self.optionalStringArray(params, key: "contexts"), !contexts.isEmpty {
            var underlyingIDs: [String] = []
            underlyingIDs.reserveCapacity(contexts.count)
            for context in contexts {
                let (targetId, _) = try await resolveContext(context)
                let id = try await overrideClients.addScript(source, to: targetId, for: owner)
                underlyingIDs.append(id)
            }
            let scriptId = underlyingIDs[0]
            preloadScriptIDs[scriptId] = underlyingIDs
            return ["script": .string(scriptId)]
        }

        let scriptId = try await overrideClients.addScript(source, to: nil, for: owner)
        preloadScriptIDs[scriptId] = [scriptId]
        return ["script": .string(scriptId)]
    }

    func handleScriptRemovePreloadScript(params: [String: JSONValue]) async throws -> JSONValue {
        let scriptId = try Self.requireString(params, key: "script")
        let underlyingIDs = preloadScriptIDs.removeValue(forKey: scriptId) ?? [scriptId]
        for id in underlyingIDs {
            try await overrideClients.removeScript(id)
        }
        return [:]
    }

    func handleScriptDisown(params: [String: JSONValue]) async throws -> JSONValue {
        guard let handles = try Self.optionalStringArray(params, key: "handles") else {
            throw AutomationError.invalidParams("Parameter 'handles' must be an array of strings")
        }
        let (targetId, _, _) = try await resolveScriptTarget(params["target"])
        for handle in handles {
            try await backend.releaseObject(targetId: targetId, objectId: handle)
        }
        return [:]
    }

    func handleScriptGetRealms(params: [String: JSONValue]) async -> JSONValue {
        let filterContext = params["context"]?.stringValue
        let filterType = params["type"]?.stringValue

        if let filterType, filterType != "window" {
            return ["realms": .array([])]
        }

        let targets = await backend.listTargets()
        var realms: [JSONValue] = []
        var seen = Set<String>()

        for target in targets {
            if let filterContext, target.id != filterContext {
                continue
            }
            seen.insert(target.id)
            realms.append([
                "realm": .string(target.id),
                "origin": .string(Self.originFromURL(target.url)),
                "type": "window",
                "context": .string(target.id),
            ])
        }

        for info in knownRealms.values.sorted(by: { $0.realm < $1.realm }) {
            if seen.contains(info.realm) { continue }
            if let filterContext, info.context != filterContext { continue }
            if let filterType, info.type != filterType { continue }
            var dict: [String: JSONValue] = [
                "realm": .string(info.realm),
                "origin": .string(info.origin),
                "type": .string(info.type),
                "context": .string(info.context),
            ]
            if let sandbox = info.sandbox {
                dict["sandbox"] = .string(sandbox)
            }
            realms.append(.object(dict))
        }

        return ["realms": .array(realms)]
    }

    // MARK: - Helpers

    private func resolveScriptTarget(
        _ rawTarget: JSONValue?
    ) async throws -> (targetId: String, frameId: String?, realmId: String) {
        guard let targetObj = rawTarget?.objectValue else {
            throw AutomationError.invalidParams("Parameter 'target' must be an object")
        }

        if let context = targetObj["context"]?.stringValue {
            let (targetId, frameId) = try await resolveContext(context)
            return (targetId, frameId, context)
        }

        if let realm = targetObj["realm"]?.stringValue {
            if let known = knownRealms[realm] {
                let (targetId, frameId) = try await resolveContext(known.context)
                return (targetId, frameId, realm)
            }
            let baseId = realm.split(separator: ":", maxSplits: 1).first.map(String.init) ?? realm
            let (targetId, frameId) = try await resolveContext(baseId)
            return (targetId, frameId, realm)
        }

        throw AutomationError.invalidParams("Parameter 'target' must contain 'context' or 'realm'")
    }

    private static func formatEvalResult(
        _ evalResult: AutomationEvalResult,
        realmId: String,
        resultOwnership: String,
        maxObjectDepth: Int?
    ) -> JSONValue {
        if let exception = evalResult.exceptionDetails {
            return [
                "type": "exception",
                "realm": .string(realmId),
                "exceptionDetails": BiDiSerializer.serializeExceptionDetails(
                    exception,
                    resultOwnership: resultOwnership
                ),
            ]
        }
        return [
            "type": "success",
            "realm": .string(realmId),
            "result": BiDiSerializer.serializeRemoteObject(
                evalResult.result,
                resultOwnership: resultOwnership,
                maxObjectDepth: maxObjectDepth
            ),
        ]
    }
}
