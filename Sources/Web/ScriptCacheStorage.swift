import Foundation
import JavaScript
import Networking
import Synchronization

/// W3C Service Workers Cache API (`CacheStorage` and `Cache`), partitioned by
/// session and storage origin via `LocalStorage.Key`.
///
/// No script callbacks or argument conversions execute while holding any lock.
final class ScriptCacheStorage: JSReferenceHolder {
    // Swift String equality folds canonically equivalent spellings.
    // Cache names must compare exact code-unit sequences instead.
    private struct ExactName: Hashable, Sendable {
        let text: String

        init(_ text: String) { self.text = text }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.text.utf8.elementsEqual(rhs.text.utf8)
        }

        func hash(into hasher: inout Hasher) {
            var copy = text
            copy.withUTF8 { hasher.combine(bytes: UnsafeRawBufferPointer($0)) }
        }
    }

    private struct QueryOptions: Sendable {
        var cacheName: String?
        var ignoreSearch = false
        var ignoreMethod = false
        var ignoreVary = false

        static let `default` = QueryOptions()

        static func parse(
            _ value: JSValue,
            includeCacheName: Bool,
            in context: JSContext
        ) throws -> QueryOptions {
            var options = QueryOptions()
            switch value {
            case .undefined, .null:
                return options
            case .object:
                break
            default:
                throw JSError.type("CacheQueryOptions must be an object")
            }
            if includeCacheName {
                let raw = try context.property("cacheName", of: value)
                if case .undefined = raw {
                    // Absent cacheName searches across all caches.
                } else {
                    options.cacheName = try context.string(raw)
                }
            }
            let ignoreMethod = try context.property("ignoreMethod", of: value)
            if case .undefined = ignoreMethod {} else { options.ignoreMethod = ignoreMethod.isTruthy }
            let ignoreSearch = try context.property("ignoreSearch", of: value)
            if case .undefined = ignoreSearch {} else { options.ignoreSearch = ignoreSearch.isTruthy }
            let ignoreVary = try context.property("ignoreVary", of: value)
            if case .undefined = ignoreVary {} else { options.ignoreVary = ignoreVary.isTruthy }
            return options
        }
    }

    private struct Entry: Sendable {
        let request: ScriptRequest.Snapshot
        let response: ScriptResponse.Snapshot
        var byteSize: Int {
            request.url.utf8.count + request.method.utf8.count
                + response.url.utf8.count + response.statusText.utf8.count
                + (response.body?.count ?? 0)
        }
    }

    private final class Bucket: Sendable {
        private let entries = Mutex<(list: [Entry], bytes: Int)>(([], 0))

        var byteCount: Int { entries.withLock { $0.bytes } }

        func put(
            request: ScriptRequest.Snapshot,
            response: ScriptResponse.Snapshot,
            otherUsage: Int,
            quota: Int
        ) throws {
            let candidate = Entry(request: request, response: response)
            try entries.withLock { state in
                let replaced = state.list.reduce(0) { sum, existing in
                    Self.matches(query: candidate.request, entry: existing, options: .default)
                        ? sum + existing.byteSize : sum
                }
                let delta = candidate.byteSize - replaced
                if delta > 0 && delta > quota - otherUsage - state.bytes {
                    throw JSHostException("QuotaExceededError", "The storage quota was exceeded")
                }
                Self.insert(candidate, into: &state)
            }
        }

        func putBatch(
            _ items: [(request: ScriptRequest.Snapshot, response: ScriptResponse.Snapshot)],
            otherUsage: Int,
            quota: Int
        ) throws {
            let batch = items.map { Entry(request: $0.request, response: $0.response) }
            try entries.withLock { state in
                var seen: [Entry] = []
                seen.reserveCapacity(batch.count)
                for candidate in batch {
                    for existing in seen {
                        if Self.matches(query: candidate.request, entry: existing, options: .default)
                            || Self.matches(query: existing.request, entry: candidate, options: .default)
                        {
                            throw JSHostException(
                                "InvalidStateError",
                                "Duplicate request in Cache.addAll"
                            )
                        }
                    }
                    seen.append(candidate)
                }
                var simulatedBytes = state.bytes
                var replaced: [Int] = []
                for candidate in batch {
                    let removed = state.list.enumerated().reduce(0) { sum, pair in
                        guard !replaced.contains(pair.offset),
                            Self.matches(query: candidate.request, entry: pair.element, options: .default)
                        else { return sum }
                        replaced.append(pair.offset)
                        return sum + pair.element.byteSize
                    }
                    simulatedBytes += candidate.byteSize - removed
                }
                if simulatedBytes - state.bytes > 0
                    && simulatedBytes - state.bytes > quota - otherUsage - state.bytes
                {
                    throw JSHostException("QuotaExceededError", "The storage quota was exceeded")
                }
                for entry in batch {
                    Self.insert(entry, into: &state)
                }
            }
        }

        func match(query: ScriptRequest.Snapshot, options: QueryOptions) -> ScriptResponse.Snapshot? {
            if !options.ignoreMethod && query.method != "GET" { return nil }
            return entries.withLock { state in
                state.list.first { Self.matches(query: query, entry: $0, options: options) }?.response
            }
        }

        func matchAll(query: ScriptRequest.Snapshot?, options: QueryOptions) -> [ScriptResponse.Snapshot] {
            guard let query else {
                return entries.withLock { state in state.list.map(\.response) }
            }
            if !options.ignoreMethod && query.method != "GET" { return [] }
            return entries.withLock { state in
                state.list.compactMap {
                    Self.matches(query: query, entry: $0, options: options) ? $0.response : nil
                }
            }
        }

        func delete(query: ScriptRequest.Snapshot, options: QueryOptions) -> Bool {
            if !options.ignoreMethod && query.method != "GET" { return false }
            return entries.withLock { state in
                let before = state.list.count
                state.list.removeAll { entry in
                    guard Self.matches(query: query, entry: entry, options: options) else { return false }
                    state.bytes -= entry.byteSize
                    return true
                }
                return state.list.count < before
            }
        }

        func keys(query: ScriptRequest.Snapshot?, options: QueryOptions) -> [ScriptRequest.Snapshot] {
            guard let query else {
                return entries.withLock { state in state.list.map(\.request) }
            }
            if !options.ignoreMethod && query.method != "GET" { return [] }
            return entries.withLock { state in
                state.list.compactMap {
                    Self.matches(query: query, entry: $0, options: options) ? $0.request : nil
                }
            }
        }

        private static func insert(_ entry: Entry, into state: inout (list: [Entry], bytes: Int)) {
            state.list.removeAll { existing in
                guard matches(query: entry.request, entry: existing, options: .default) else { return false }
                state.bytes -= existing.byteSize
                return true
            }
            state.list.append(entry)
            state.bytes += entry.byteSize
        }

        private static func matches(
            query: ScriptRequest.Snapshot,
            entry: Entry,
            options: QueryOptions
        ) -> Bool {
            if !options.ignoreMethod && query.method != "GET" { return false }
            guard
                comparableURL(query.url, ignoreSearch: options.ignoreSearch)
                    == comparableURL(entry.request.url, ignoreSearch: options.ignoreSearch)
            else {
                return false
            }
            if !options.ignoreVary {
                for name in varyFieldNames(from: entry.response.headers) {
                    if name == "*" { return false }
                    let lower = name.lowercased()
                    if query.headers.get(lower) != entry.request.headers.get(lower) {
                        return false
                    }
                }
            }
            return true
        }
    }

    private final class CacheMap: Sendable {
        private struct State {
            var order: [ExactName] = []
            var buckets: [ExactName: Bucket] = [:]
        }

        private let state = Mutex(State())

        func open(_ name: String) -> Bucket {
            let key = ExactName(name)
            return state.withLock { state in
                if let existing = state.buckets[key] { return existing }
                let bucket = Bucket()
                state.order.append(key)
                state.buckets[key] = bucket
                return bucket
            }
        }

        func has(_ name: String) -> Bool {
            let key = ExactName(name)
            return state.withLock { $0.buckets[key] != nil }
        }

        func delete(_ name: String) -> Bool {
            let key = ExactName(name)
            return state.withLock { state in
                guard state.buckets.removeValue(forKey: key) != nil else { return false }
                state.order.removeAll { $0 == key }
                return true
            }
        }

        func keys() -> [String] {
            state.withLock { $0.order.map(\.text) }
        }

        func totalBytes(excluding target: Bucket? = nil) -> Int {
            let buckets = state.withLock { Array($0.buckets.values) }
            return buckets.reduce(0) { sum, bucket in
                bucket === target ? sum : sum + bucket.byteCount
            }
        }

        func match(query: ScriptRequest.Snapshot, options: QueryOptions) -> ScriptResponse.Snapshot? {
            if !options.ignoreMethod && query.method != "GET" { return nil }
            let candidates: [Bucket] = state.withLock { state in
                if let cacheName = options.cacheName {
                    guard let bucket = state.buckets[ExactName(cacheName)] else { return [] }
                    return [bucket]
                }
                return state.order.compactMap { state.buckets[$0] }
            }
            for bucket in candidates {
                if let matched = bucket.match(query: query, options: options) {
                    return matched
                }
            }
            return nil
        }
    }

    private final class CacheHandle {
        let bucket: Bucket
        let key: LocalStorage.Key
        let store: CacheMap
        init(_ bucket: Bucket, key: LocalStorage.Key, store: CacheMap) {
            self.bucket = bucket
            self.key = key
            self.store = store
        }
    }

    private final class AddAllState: JSReferenceHolder {
        let promise: JSHostPromise
        let handle: CacheHandle
        let total: Int
        var items: [(request: ScriptRequest.Snapshot, response: ScriptResponse.Snapshot)?]
        var remaining: Int
        var settled = false

        init(promise: JSHostPromise, handle: CacheHandle, total: Int) {
            self.promise = promise
            self.handle = handle
            self.total = total
            self.items = Array(repeating: nil, count: total)
            self.remaining = total
        }

        func visitReferences(_ graph: inout JSReferenceGraph) {
            graph.visit(promise)
        }
    }

    static func usage(for key: LocalStorage.Key) -> Int {
        guard key.origin != "null" else { return 0 }
        let store = stores.withLock { $0[key] }
        return store?.totalBytes() ?? 0
    }

    private static let stores = Mutex<[LocalStorage.Key: CacheMap]>([:])
    private static let registerCleanupOnce: Void = {
        LocalStorage.registerSessionCleanup { sessionID in
            stores.withLock { map in
                map = map.filter { $0.key.sessionID != sessionID }
            }
        }
    }()

    private weak var events: EventInterfaces?

    private init(events: EventInterfaces) {
        _ = Self.registerCleanupOnce
        self.events = events
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {}

    private func requireStore() throws -> CacheMap {
        guard let events else { throw JSError.host("Context closed") }
        let key = events.ports.storageKey
        guard key.origin != "null" else {
            throw JSHostException("SecurityError", "CacheStorage is unavailable in an opaque origin")
        }
        return Self.stores.withLock { map in
            if let existing = map[key] { return existing }
            let created = CacheMap()
            map[key] = created
            return created
        }
    }

    private static func requireStorage(_ receiver: JSValue) throws -> ScriptCacheStorage {
        guard case .object(let object) = receiver,
            let storage = object.hostState as? ScriptCacheStorage
        else {
            throw JSError.type("Illegal invocation: expected a CacheStorage receiver")
        }
        return storage
    }

    private static func requireCache(_ receiver: JSValue) throws -> CacheHandle {
        guard case .object(let object) = receiver, let handle = object.hostState as? CacheHandle else {
            throw JSError.type("Illegal invocation: expected a Cache receiver")
        }
        return handle
    }

    private static func comparableURL(_ href: String, ignoreSearch: Bool) -> Substring {
        let withoutFragment = href.prefix { $0 != "#" }
        guard ignoreSearch else { return withoutFragment }
        return withoutFragment.prefix { $0 != "?" }
    }

    private static func varyFieldNames(from headers: ScriptHeaders.Snapshot) -> [String] {
        guard let values = headers.fields["vary"] else { return [] }
        return values.flatMap { value in
            value.split(separator: ",", omittingEmptySubsequences: true).compactMap { part in
                let trimmed = part.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
                return trimmed.isEmpty ? nil : trimmed
            }
        }
    }

    private static func isHTTPScheme(_ url: String) -> Bool {
        let lower = url.prefix(8).lowercased()
        return lower.hasPrefix("http://") || lower.hasPrefix("https://")
    }

    private static func validateRequestForPut(_ request: ScriptRequest) throws {
        guard isHTTPScheme(request.requestURL) else {
            throw JSError.type("Request scheme must be http or https")
        }
        guard request.requestMethod == "GET" else {
            throw JSError.type("Request method must be GET")
        }
    }

    private static func validateResponseForPut(_ response: ScriptResponse.State) throws {
        guard response.status != 206 else {
            throw JSError.type("Partial response (status 206) cannot be cached")
        }
        if varyFieldNames(from: response.headerSnapshot).contains("*") {
            throw JSError.type("Response with Vary: * cannot be cached")
        }
        guard !response.isUsed, !response.isLocked else {
            throw JSError.type("Response body is already used or locked")
        }
    }

    private static func performAddAll(
        _ inputs: [JSValue],
        into handle: CacheHandle,
        promise: JSHostPromise,
        fetches: ScriptFetches,
        in context: JSContext
    ) {
        do {
            var requests: [ScriptRequest] = []
            requests.reserveCapacity(inputs.count)
            for input in inputs {
                let request = try fetches.convertRequest(input, in: context)
                try validateRequestForPut(request)
                requests.append(request)
            }
            if requests.isEmpty {
                try context.resolve(promise, with: .undefined)
                return
            }

            let state = AddAllState(promise: promise, handle: handle, total: requests.count)
            for (index, request) in requests.enumerated() {
                let requestSnapshot = request.snapshot
                let fetchPromise = try context.makePromise(handled: true)
                try fetches.startRequest(request, promise: fetchPromise, in: context)
                try context.observeNativePromise(fetchPromise.value, retaining: state) {
                    [weak context, weak state] result in
                    guard let context, let state, !state.settled else { return }
                    do {
                        let responseValue = try result.get()
                        let responseState = try ScriptResponse.require(responseValue)
                        guard responseState.ok else {
                            throw JSError.type("Response status \(responseState.status) is not ok")
                        }
                        try validateResponseForPut(responseState)
                        let hasBody = responseState.hasBody
                        try responseState.consume { [weak context, state] bodyResult in
                            guard let context, !state.settled else { return }
                            do {
                                let bytes = try bodyResult.get()
                                let snapshot = responseState.snapshot(body: hasBody ? bytes : nil)
                                state.items[index] = (request: requestSnapshot, response: snapshot)
                                state.remaining -= 1
                                if state.remaining == 0 {
                                    let resolved = state.items.compactMap { $0 }
                                    let other =
                                        ScriptFileSystem.usage(for: state.handle.key)
                                        + IDBStorageRegistry.shared.usage(for: state.handle.key)
                                        + state.handle.store.totalBytes(excluding: state.handle.bucket)
                                    let quota = ScriptStorageManager.quota(for: state.handle.key)
                                    try state.handle.bucket.putBatch(
                                        resolved,
                                        otherUsage: other,
                                        quota: quota
                                    )
                                    state.settled = true
                                    try context.resolve(state.promise, with: .undefined)
                                }
                            } catch {
                                state.settled = true
                                try context.reject(state.promise, because: error)
                            }
                        }
                    } catch {
                        state.settled = true
                        try context.reject(state.promise, because: error)
                    }
                }
            }
        } catch {
            try? context.reject(promise, because: error)
        }
    }

    static func install(in context: JSContext, events: EventInterfaces, fetches: ScriptFetches) {
        let cachePrototype = context.installHostInterface("Cache") { cacheInterface in

            cacheInterface.method("match", length: 1) { [weak context, weak fetches] receiver, arguments in
                guard let context else { return .undefined }
                let promise = try context.makePromise()
                do {
                    let handle = try requireCache(receiver)
                    guard let fetches else { throw JSError.host("Context closed") }
                    guard let input = arguments.first else {
                        throw JSError.type("Cache.match requires a request argument")
                    }
                    let request = try fetches.resolveRequest(input, in: context)
                    let options = try QueryOptions.parse(
                        arguments.dropFirst().first ?? .undefined,
                        includeCacheName: false,
                        in: context
                    )
                    if let matched = handle.bucket.match(query: request.snapshot, options: options) {
                        try context.resolve(
                            promise,
                            with: fetches.makeResponseValue(for: matched, in: context)
                        )
                    } else {
                        try context.resolve(promise, with: .undefined)
                    }
                } catch {
                    try context.reject(promise, because: error)
                }
                return promise.value
            }

            cacheInterface.method("matchAll", length: 0) { [weak context, weak fetches] receiver, arguments in
                guard let context else { return .undefined }
                let promise = try context.makePromise()
                do {
                    let handle = try requireCache(receiver)
                    guard let fetches else { throw JSError.host("Context closed") }
                    let requestArg = arguments.first ?? .undefined
                    let query: ScriptRequest.Snapshot?
                    if case .undefined = requestArg {
                        query = nil
                    } else {
                        query = try fetches.resolveRequest(requestArg, in: context).snapshot
                    }
                    let options = try QueryOptions.parse(
                        arguments.dropFirst().first ?? .undefined,
                        includeCacheName: false,
                        in: context
                    )
                    let matches = handle.bucket.matchAll(query: query, options: options)
                    let values = try matches.map { try fetches.makeResponseValue(for: $0, in: context) }
                    try context.resolve(promise, with: context.makeArray(values))
                } catch {
                    try context.reject(promise, because: error)
                }
                return promise.value
            }

            cacheInterface.method("add", length: 1) { [weak context, weak fetches] receiver, arguments in
                guard let context else { return .undefined }
                let promise = try context.makePromise()
                do {
                    let handle = try requireCache(receiver)
                    guard let fetches else { throw JSError.host("Context closed") }
                    guard let input = arguments.first else {
                        throw JSError.type("Cache.add requires a request argument")
                    }
                    performAddAll(
                        [input],
                        into: handle,
                        promise: promise,
                        fetches: fetches,
                        in: context
                    )
                } catch {
                    try context.reject(promise, because: error)
                }
                return promise.value
            }

            cacheInterface.method("addAll", length: 1) { [weak context, weak fetches] receiver, arguments in
                guard let context else { return .undefined }
                let promise = try context.makePromise()
                do {
                    let handle = try requireCache(receiver)
                    guard let fetches else { throw JSError.host("Context closed") }
                    guard let list = arguments.first else {
                        throw JSError.type("Cache.addAll requires a requests argument")
                    }
                    let inputs = try context.iterate(list)
                    performAddAll(
                        inputs,
                        into: handle,
                        promise: promise,
                        fetches: fetches,
                        in: context
                    )
                } catch {
                    try context.reject(promise, because: error)
                }
                return promise.value
            }

            cacheInterface.method("put", length: 2) { [weak context, weak fetches] receiver, arguments in
                guard let context else { return .undefined }
                let promise = try context.makePromise()
                do {
                    let handle = try requireCache(receiver)
                    guard let fetches else { throw JSError.host("Context closed") }
                    guard arguments.count >= 2 else {
                        throw JSError.type("Cache.put requires request and response arguments")
                    }
                    let request = try fetches.resolveRequest(arguments[0], in: context)
                    let responseState = try ScriptResponse.require(arguments[1])
                    try validateRequestForPut(request)
                    try validateResponseForPut(responseState)
                    let requestSnapshot = request.snapshot
                    let hasBody = responseState.hasBody
                    var settled = false
                    try responseState.consume { [weak context] result in
                        guard let context, !settled else { return }
                        settled = true
                        do {
                            let bytes = try result.get()
                            let responseSnapshot = responseState.snapshot(body: hasBody ? bytes : nil)
                            let other =
                                ScriptFileSystem.usage(for: handle.key)
                                + IDBStorageRegistry.shared.usage(for: handle.key)
                                + handle.store.totalBytes(excluding: handle.bucket)
                            let quota = ScriptStorageManager.quota(for: handle.key)
                            try handle.bucket.put(
                                request: requestSnapshot,
                                response: responseSnapshot,
                                otherUsage: other,
                                quota: quota
                            )
                            try context.resolve(promise, with: .undefined)
                        } catch {
                            try context.reject(promise, because: error)
                        }
                    }
                } catch {
                    try context.reject(promise, because: error)
                }
                return promise.value
            }

            cacheInterface.method("delete", length: 1) { [weak context, weak fetches] receiver, arguments in
                guard let context else { return .undefined }
                let promise = try context.makePromise()
                do {
                    let handle = try requireCache(receiver)
                    guard let fetches else { throw JSError.host("Context closed") }
                    guard let input = arguments.first else {
                        throw JSError.type("Cache.delete requires a request argument")
                    }
                    let request = try fetches.resolveRequest(input, in: context)
                    let options = try QueryOptions.parse(
                        arguments.dropFirst().first ?? .undefined,
                        includeCacheName: false,
                        in: context
                    )
                    try context.resolve(
                        promise,
                        with: .boolean(handle.bucket.delete(query: request.snapshot, options: options))
                    )
                } catch {
                    try context.reject(promise, because: error)
                }
                return promise.value
            }

            cacheInterface.method("keys", length: 0) { [weak context, weak fetches] receiver, arguments in
                guard let context else { return .undefined }
                let promise = try context.makePromise()
                do {
                    let handle = try requireCache(receiver)
                    guard let fetches else { throw JSError.host("Context closed") }
                    let requestArg = arguments.first ?? .undefined
                    let query: ScriptRequest.Snapshot?
                    if case .undefined = requestArg {
                        query = nil
                    } else {
                        query = try fetches.resolveRequest(requestArg, in: context).snapshot
                    }
                    let options = try QueryOptions.parse(
                        arguments.dropFirst().first ?? .undefined,
                        includeCacheName: false,
                        in: context
                    )
                    let keys = handle.bucket.keys(query: query, options: options)
                    let values = try keys.map { try fetches.makeRequestValue(for: $0, in: context) }
                    try context.resolve(promise, with: context.makeArray(values))
                } catch {
                    try context.reject(promise, because: error)
                }
                return promise.value
            }

        }

        let storagePrototype = context.installHostInterface("CacheStorage") { storageInterface in
            storageInterface.method("open", length: 1) {
                [weak context, weak cachePrototype] receiver, arguments in
                guard let context else { return .undefined }
                let promise = try context.makePromise()
                do {
                    let storage = try requireStorage(receiver)
                    let store = try storage.requireStore()
                    guard let nameArg = arguments.first else {
                        throw JSError.type("CacheStorage.open requires a cacheName argument")
                    }
                    let name = try context.string(nameArg)
                    guard let cachePrototype else { throw JSError.host("Context closed") }
                    let cacheObject = context.makeHostObject(prototype: cachePrototype)
                    guard let events = storage.events else { throw JSError.host("Context closed") }
                    cacheObject.hostState = CacheHandle(
                        store.open(name),
                        key: events.ports.storageKey,
                        store: store
                    )
                    try context.resolve(promise, with: .object(cacheObject))
                } catch {
                    try context.reject(promise, because: error)
                }
                return promise.value
            }

            storageInterface.method("has", length: 1) { [weak context] receiver, arguments in
                guard let context else { return .undefined }
                let promise = try context.makePromise()
                do {
                    let storage = try requireStorage(receiver)
                    let store = try storage.requireStore()
                    guard let nameArg = arguments.first else {
                        throw JSError.type("CacheStorage.has requires a cacheName argument")
                    }
                    let name = try context.string(nameArg)
                    try context.resolve(promise, with: .boolean(store.has(name)))
                } catch {
                    try context.reject(promise, because: error)
                }
                return promise.value
            }

            storageInterface.method("delete", length: 1) { [weak context] receiver, arguments in
                guard let context else { return .undefined }
                let promise = try context.makePromise()
                do {
                    let storage = try requireStorage(receiver)
                    let store = try storage.requireStore()
                    guard let nameArg = arguments.first else {
                        throw JSError.type("CacheStorage.delete requires a cacheName argument")
                    }
                    let name = try context.string(nameArg)
                    try context.resolve(promise, with: .boolean(store.delete(name)))
                } catch {
                    try context.reject(promise, because: error)
                }
                return promise.value
            }

            storageInterface.method("keys", length: 0) { [weak context] receiver, _ in
                guard let context else { return .undefined }
                let promise = try context.makePromise()
                do {
                    let storage = try requireStorage(receiver)
                    let store = try storage.requireStore()
                    let names = store.keys().map(JSValue.string)
                    try context.resolve(promise, with: context.makeArray(names))
                } catch {
                    try context.reject(promise, because: error)
                }
                return promise.value
            }

            storageInterface.method("match", length: 1) { [weak context, weak fetches] receiver, arguments in
                guard let context else { return .undefined }
                let promise = try context.makePromise()
                do {
                    let storage = try requireStorage(receiver)
                    let store = try storage.requireStore()
                    guard let fetches else { throw JSError.host("Context closed") }
                    guard let input = arguments.first else {
                        throw JSError.type("CacheStorage.match requires a request argument")
                    }
                    let request = try fetches.resolveRequest(input, in: context)
                    let options = try QueryOptions.parse(
                        arguments.dropFirst().first ?? .undefined,
                        includeCacheName: true,
                        in: context
                    )
                    if let matched = store.match(query: request.snapshot, options: options) {
                        try context.resolve(
                            promise,
                            with: fetches.makeResponseValue(for: matched, in: context)
                        )
                    } else {
                        try context.resolve(promise, with: .undefined)
                    }
                } catch {
                    try context.reject(promise, because: error)
                }
                return promise.value
            }
        }
        let storageObject = context.makeHostObject(prototype: storagePrototype)
        storageObject.hostState = ScriptCacheStorage(events: events)
        context.globalObject.defineThrowingAccessor("caches") { .object(storageObject) }
    }
}
