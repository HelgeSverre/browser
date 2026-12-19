import Foundation
import JavaScript

extension ScriptIndexedDB {
    // MARK: - Key Conversion (W3C IndexedDB 3.0 §2.4)

    func idbKey(from value: JSValue, in context: JSContext) throws -> IDBKey {
        var seen: Set<ObjectIdentifier> = []
        return try convertKey(value, in: context, seen: &seen)
    }

    private func convertKey(
        _ value: JSValue,
        in context: JSContext,
        seen: inout Set<ObjectIdentifier>
    ) throws -> IDBKey {
        switch value {
        case .number(let number):
            do {
                return try IDBKey.makeNumber(number).normalized()
            } catch {
                throw domException(for: error)
            }
        case .string(let text):
            return .string(text.text)
        case .object(let object):
            // 1. Date check using captured intrinsic Date.prototype.getTime.
            if let dateGetTime,
                let timeResult = context.withExceptionCapture({ take in
                    defer { _ = take() }
                    return try? context.invokeCallback(dateGetTime, this: value, arguments: [])
                })
            {
                if case .number(let ms) = timeResult {
                    do {
                        return try IDBKey.makeDate(ms).normalized()
                    } catch {
                        throw domException(for: error)
                    }
                }
            }

            // 2. Binary key check (ArrayBuffer or ArrayBufferView).
            if isBufferSource(value, in: context) {
                do {
                    let bytes = try context.bufferSourceBytes(
                        value,
                        operation: "IDBKey",
                        detachedAsEmpty: false
                    )
                    return .binary(Data(bytes))
                } catch {
                    throw JSHostException("DataError", "Detached buffer is not a valid IndexedDB key")
                }
            }

            // 3. Array check using captured intrinsic Array.isArray.
            if isArray(value, in: context) {
                let id = ObjectIdentifier(object)
                guard seen.insert(id).inserted else {
                    throw JSHostException("DataError", "Cyclic arrays are not valid IndexedDB keys")
                }
                defer { seen.remove(id) }

                let rawLength = try context.property("length", of: value)
                let length = Int(try Self.toUnsignedLongLong(rawLength, in: context))
                var elements: [IDBKey] = []
                elements.reserveCapacity(length)
                for index in 0..<length {
                    let keyString = String(index)
                    guard hasOwnProperty(keyString, on: value, in: context) else {
                        throw JSHostException("DataError", "Sparse arrays are not valid IndexedDB keys")
                    }
                    let element = try context.property(keyString, of: value)
                    elements.append(try convertKey(element, in: context, seen: &seen))
                }
                return .array(elements)
            }

            throw JSHostException("DataError", "Value is not a valid IndexedDB key")
        case .undefined, .null, .boolean, .bigInt, .symbol:
            throw JSHostException("DataError", "Value is not a valid IndexedDB key")
        }
    }

    func jsValue(from key: IDBKey, in context: JSContext) throws -> JSValue {
        switch key {
        case .number(let number):
            return .number(number == 0 ? 0.0 : number)
        case .date(let ms):
            guard let dateConstructor else {
                throw JSHostException("InvalidStateError", "Date constructor unavailable")
            }
            return try context.construct(dateConstructor, arguments: [.number(ms == 0 ? 0.0 : ms)])
        case .string(let text):
            return .string(text)
        case .binary(let data):
            return try context.makeArrayBuffer(copying: Array(data))
        case .array(let elements):
            let values = try elements.map { try jsValue(from: $0, in: context) }
            return try context.makeArray(values)
        }
    }

    func idbKeyRange(from value: JSValue, in context: JSContext) throws -> IDBKeyRangeValue? {
        switch value {
        case .undefined, .null:
            return nil
        case .object(let object):
            if let box = object.hostState as? KeyRangeBox {
                return box.range
            }
            let key = try idbKey(from: value, in: context)
            do {
                return try IDBKeyRangeValue.only(key)
            } catch {
                throw domException(for: error)
            }
        default:
            let key = try idbKey(from: value, in: context)
            do {
                return try IDBKeyRangeValue.only(key)
            } catch {
                throw domException(for: error)
            }
        }
    }

    // MARK: - Key Path Conversion & Validation (W3C IndexedDB 3.0 §2.5)

    func idbKeyPath(from value: JSValue, in context: JSContext) throws -> IDBKeyPath? {
        switch value {
        case .undefined, .null:
            return nil
        case .object where isArray(value, in: context):
            let rawLength = try context.property("length", of: value)
            let count = Int(try Self.toUnsignedLongLong(rawLength, in: context))
            var paths: [String] = []
            paths.reserveCapacity(count)
            for index in 0..<count {
                let item = try context.property(String(index), of: value)
                paths.append(try context.string(item))
            }
            let keyPath = IDBKeyPath.array(paths)
            do {
                try IDBKeyPath.validate(keyPath)
            } catch {
                throw domException(for: error)
            }
            return keyPath
        default:
            let path = try context.string(value)
            let keyPath = IDBKeyPath.single(path)
            do {
                try IDBKeyPath.validate(keyPath)
            } catch {
                throw domException(for: error)
            }
            return keyPath
        }
    }

    func jsValue(from keyPath: IDBKeyPath?, in context: JSContext) throws -> JSValue {
        guard let keyPath else { return .null }
        switch keyPath {
        case .single(let path):
            return .string(path)
        case .array(let paths):
            return try context.makeArray(paths.map(JSValue.string))
        }
    }

    // MARK: - Key Path Evaluation (W3C IndexedDB 3.0 §2.5)

    private enum KeyEvalResult {
        case missing
        case value(JSValue)
    }

    private func evaluateSingleKeyPath(_ path: String, on root: JSValue, in context: JSContext)
        -> KeyEvalResult
    {
        if path.isEmpty {
            return .value(root)
        }
        let segments = path.split(separator: ".", omittingEmptySubsequences: false)
        var current = root
        for segment in segments {
            let name = String(segment)
            switch current {
            case .string(let text):
                guard name == "length" else { return .missing }
                current = .number(Double(text.utf16.count))
            case .object(let object):
                if let blob = object.hostState as? ScriptBlob {
                    if name == "size" {
                        current = .number(Double(blob.bytes.count))
                        continue
                    }
                    if name == "type" {
                        current = .string(blob.type)
                        continue
                    }
                    if let fileName = blob.name {
                        if name == "name" {
                            current = .string(fileName)
                            continue
                        }
                        if name == "lastModified",
                            let lm = try? context.property("lastModified", of: current)
                        {
                            current = lm
                            continue
                        }
                    }
                }
                if isArray(current, in: context), name == "length" {
                    guard let len = try? context.property("length", of: current) else { return .missing }
                    current = len
                    continue
                }
                guard hasOwnProperty(name, on: current, in: context),
                    let prop = try? context.property(name, of: current)
                else {
                    return .missing
                }
                current = prop
            default:
                return .missing
            }
        }
        return .value(current)
    }

    /// Extracts a primary key from a value using `keyPath`. Returns `nil` when missing
    /// (allowing `autoIncrement` to generate a key), or throws `DataError` when a present
    /// value is not a valid IndexedDB key.
    func extractPrimaryKey(at keyPath: IDBKeyPath, from value: JSValue, in context: JSContext) throws
        -> IDBKey?
    {
        switch keyPath {
        case .single(let path):
            guard case .value(let target) = evaluateSingleKeyPath(path, on: value, in: context) else {
                return nil
            }
            return try idbKey(from: target, in: context)
        case .array(let paths):
            var keys: [IDBKey] = []
            keys.reserveCapacity(paths.count)
            for path in paths {
                guard case .value(let target) = evaluateSingleKeyPath(path, on: value, in: context) else {
                    throw JSHostException("DataError", "Failed to evaluate compound keyPath '\(path)'")
                }
                keys.append(try idbKey(from: target, in: context))
            }
            return .array(keys)
        }
    }

    /// Extracts index keys for a value per W3C IndexedDB 3.0 §2.5.
    /// Returns an empty array when the keyPath yields no value or an invalid non-multiEntry key.
    func extractIndexKeys(metadata: IDBIndexMetadata, from value: JSValue, in context: JSContext) -> [IDBKey]
    {
        switch metadata.keyPath {
        case .single(let path):
            guard case .value(let target) = evaluateSingleKeyPath(path, on: value, in: context) else {
                return []
            }
            if metadata.multiEntry, isArray(target, in: context) {
                guard let rawLength = try? context.property("length", of: target),
                    let count = try? Self.toUnsignedLongLong(rawLength, in: context)
                else {
                    return []
                }
                var collected: [IDBKey] = []
                for idx in 0..<Int(count) {
                    let keyName = String(idx)
                    guard hasOwnProperty(keyName, on: target, in: context),
                        let element = try? context.property(keyName, of: target),
                        let key = try? idbKey(from: element, in: context)
                    else {
                        continue
                    }
                    collected.append(key)
                }
                return IDBKey.deduplicateAndSort(collected)
            }
            guard let key = try? idbKey(from: target, in: context) else {
                return []
            }
            return [key]
        case .array(let paths):
            var keys: [IDBKey] = []
            keys.reserveCapacity(paths.count)
            for path in paths {
                guard case .value(let target) = evaluateSingleKeyPath(path, on: value, in: context),
                    let key = try? idbKey(from: target, in: context)
                else {
                    return []
                }
                keys.append(key)
            }
            return [.array(keys)]
        }
    }

    func extractAllIndexKeys(
        snapshot: IDBDatabaseSnapshot,
        storeName: String,
        from value: JSValue,
        in context: JSContext
    ) -> [String: [IDBKey]] {
        guard let storeMeta = snapshot.objectStoreMetadata(named: storeName) else { return [:] }
        var result: [String: [IDBKey]] = [:]
        result.reserveCapacity(storeMeta.indexNames.count)
        for indexName in storeMeta.indexNames {
            if let meta = snapshot.indexMetadata(storeName: storeName, indexName: indexName) {
                result[indexName] = extractIndexKeys(metadata: meta, from: value, in: context)
            }
        }
        return result
    }

    // MARK: - Key Injection (W3C IndexedDB 3.0 §2.5)

    func checkKeyInjectable(at keyPath: IDBKeyPath, into value: JSValue, in context: JSContext) throws {
        guard case .single(let path) = keyPath, !path.isEmpty else {
            throw JSHostException("DataError", "Cannot inject generated key into this keyPath")
        }
        let segments = path.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        var current = value
        for index in 0..<(segments.count - 1) {
            let segment = segments[index]
            guard case .object = current else {
                throw JSHostException("DataError", "Cannot inject key into non-object value")
            }
            if hasOwnProperty(segment, on: current, in: context) {
                current = try context.property(segment, of: current)
            } else {
                return  // Intermediate plain object will be created on injection.
            }
        }
        guard case .object = current else {
            throw JSHostException("DataError", "Cannot inject key into non-object value")
        }
    }

    func injectKey(_ key: IDBKey, at keyPath: IDBKeyPath, into value: JSValue, in context: JSContext) throws {
        guard case .single(let path) = keyPath, !path.isEmpty else {
            throw JSHostException("DataError", "Cannot inject generated key into this keyPath")
        }
        let segments = path.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        var current = value
        for index in 0..<(segments.count - 1) {
            let segment = segments[index]
            guard case .object(let currentObj) = current else {
                throw JSHostException("DataError", "Cannot inject key into non-object value")
            }
            if hasOwnProperty(segment, on: current, in: context) {
                let next = try context.property(segment, of: current)
                guard case .object = next else {
                    throw JSHostException(
                        "DataError",
                        "Cannot inject key through non-object property '\(segment)'"
                    )
                }
                current = next
            } else {
                let intermediate = try context.makeObject()
                _ = try context.setProperty(segment, of: currentObj, to: .object(intermediate))
                current = .object(intermediate)
            }
        }
        guard case .object(let finalObj) = current else {
            throw JSHostException("DataError", "Cannot inject key into non-object value")
        }
        let jsKey = try jsValue(from: key, in: context)
        _ = try context.setProperty(segments[segments.count - 1], of: finalObj, to: jsKey)
    }

    // MARK: - Structured Clone Helpers

    func cloneValue(_ value: JSValue, in context: JSContext) throws -> JSStructuredClone {
        do {
            return try context.withStructuredClone(value, transfer: .sequence(.undefined)) { $0 }
        } catch is JSStructuredCloneError {
            throw JSHostException("DataCloneError", "The object could not be cloned.")
        }
    }

    func deserializeValue(_ clone: JSStructuredClone, in context: JSContext) throws -> JSValue {
        try context.reconstructStructuredClone(clone)
    }

    // MARK: - Intrinsic Brand Checks

    func isArray(_ value: JSValue, in context: JSContext) -> Bool {
        guard let arrayIsArray,
            case .boolean(let flag) = try? context.invokeCallback(
                arrayIsArray,
                this: .undefined,
                arguments: [value]
            )
        else {
            return false
        }
        return flag
    }

    func hasOwnProperty(_ name: String, on value: JSValue, in context: JSContext) -> Bool {
        guard let objectHasOwn,
            case .boolean(let flag) = try? context.invokeCallback(
                objectHasOwn,
                this: value,
                arguments: [.string(name)]
            )
        else {
            return false
        }
        return flag
    }

    func isBufferSource(_ value: JSValue, in context: JSContext) -> Bool {
        guard case .object = value else { return false }
        if let arrayBufferIsView,
            case .boolean(true) = try? context.invokeCallback(
                arrayBufferIsView,
                this: .undefined,
                arguments: [value]
            )
        {
            return true
        }
        if let arrayBufferByteLength {
            let probe = context.withExceptionCapture { take in
                defer { _ = take() }
                return try? context.invokeCallback(arrayBufferByteLength, this: value, arguments: [])
            }
            if probe != nil {
                return true
            }
        }
        return false
    }
}
