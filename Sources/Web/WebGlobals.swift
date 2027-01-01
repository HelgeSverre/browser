import Foundation
import JavaScript
import Security
import WebAssemblyBindings

/// Retains a realm's WebAssembly host while deferring its initialization until
/// script first accesses `globalThis.WebAssembly`.
final class LazyWebAssembly {
    var host: WebAssemblyHost?

    init(
        in context: JSContext,
        allowsCompilation: Bool = true,
        interruptionCheck: (() -> Bool)? = nil
    ) {
        context.defineLazyGlobals(schema: LazyWebAPIs.webAssembly) { [weak context, weak self] _ in
            guard let context, let self, host == nil else { return }
            host = WebAssemblyHost(
                context: context,
                allowsCompilation: allowsCompilation,
                interruptionCheck: interruptionCheck,
                consumeResponse: ScriptResponse.consumeWebAssembly
            )
        }
    }
}

/// HTML's WindowOrWorkerGlobalScope operations shared by both kinds of realm.
enum WebGlobals {
    struct SharedSubsystems {
        let domException: JSHostExceptionType?
        let matrixPrototype: () -> JSObject
        let textEncoding: TextEncodingInstaller
        let webAssembly: LazyWebAssembly
        let performance: PerformanceTimeline
        let navigator: Navigator.Installed
        let trustedTypes: ScriptTrustedTypes
        let stringLists: DOMStringLists
        let objectFreeze: Result<JSCallback, Error>
    }

    static func installShared(
        in context: JSContext,
        rectanglePrototype: JSObject,
        events: EventInterfaces,
        clock: PerformanceClock,
        fetches: ScriptFetches,
        timers: ScriptTimers,
        fileReading: ScriptTimers? = nil,
        isWindow: Bool,
        mediaSources: ScriptMediaSource? = nil,
        activation: WindowActivation? = nil,
        isSecureContext: Bool,
        allowsHighEntropyValues: Bool = true,
        navigatorOverrides: NavigatorOverrides? = nil,
        policyAllows: @escaping (String) -> Bool = { _ in true },
        permissionStateOverride: @escaping (String) -> String? = { _ in nil },
        permissions: ScriptPermissionGate? = nil
    ) -> SharedSubsystems {
        let objectFreeze = context.objectFreeze()
        let domException = DOMException.install(in: context)
        let point = DOMPoint.install(in: context, isWindow: isWindow)
        DOMQuad.install(in: context, pointPrototype: point, rectanglePrototype: rectanglePrototype)
        let ensureMatrix = DOMMatrix.installLazy(
            in: context,
            isWindow: isWindow,
            pointPrototype: point
        )
        let matrixPrototype: () -> JSObject = { ensureMatrix().mutable }
        let textEncoding = TextEncodingInstaller(context: context)
        let webAssembly = LazyWebAssembly(in: context)
        let performance = PerformanceTimeline(
            context: context,
            events: events,
            timers: timers,
            clock: clock,
            isWindow: isWindow
        )
        fetches.performance = performance
        let reporting = ReportingQueue(context: context, events: events, timers: timers)
        fetches.reporting = reporting
        let trustedTypes = ScriptTrustedTypes.install(in: context, reporting: reporting)
        install(in: context, isSecureContext: isSecureContext)
        let navigator = (isWindow ? Navigator.window : Navigator.worker).install(
            in: context,
            events: events,
            timers: timers,
            activation: activation,
            isSecureContext: isSecureContext,
            allowsHighEntropyValues: allowsHighEntropyValues,
            overrides: navigatorOverrides,
            policyAllows: policyAllows,
            permissionStateOverride: permissionStateOverride,
            permissions: permissions,
            objectFreeze: objectFreeze
        )
        URLBindings.install(in: context, fetches: fetches, mediaSources: mediaSources)
        fetches.now = timers.now
        fetches.installStreams(in: context, events: events)
        if isSecureContext {
            var cachesInstalled = false
            context.defineLazyGlobals(schema: LazyWebAPIs.cacheStorage) {
                [weak context, weak events, weak fetches] _ in
                guard !cachesInstalled, let context, let events, let fetches else { return }
                cachesInstalled = true
                ScriptCacheStorage.install(in: context, events: events, fetches: fetches)
            }
        }
        var textEncodingStreamsInstalled = false
        context.defineLazyGlobals(schema: LazyWebAPIs.textEncodingStreams) {
            [weak context, weak fetches] _ in
            guard !textEncodingStreamsInstalled, let context else { return }
            textEncodingStreamsInstalled = true
            _ = fetches?.ensureStreams()
            TextEncodingStreams.install(in: context)
        }
        ScriptAbortSignal.installTimeout(in: context, events: events, timers: timers)
        var schedulerInstalled = false
        context.defineLazyGlobals(schema: LazyWebAPIs.scheduler) {
            [weak context, weak events, weak timers] _ in
            guard !schedulerInstalled, let context, let events, let timers else { return }
            schedulerInstalled = true
            ScriptScheduler.install(in: context, events: events, timers: timers)
        }
        var fileReaderInstalled = false
        context.defineLazyGlobals(
            schema: isWindow ? LazyWebAPIs.fileReader : LazyWebAPIs.fileReaderWorker
        ) { [weak context, weak events, weak timers = fileReading ?? timers] _ in
            guard !fileReaderInstalled, let context, let events, let timers else { return }
            fileReaderInstalled = true
            ScriptFileReader.install(in: context, events: events, timers: timers, isWindow: isWindow)
        }
        let stringLists = DOMStringLists(context)
        var indexedDBInstalled = false
        context.defineLazyGlobals(schema: LazyWebAPIs.indexedDB) {
            [weak context, weak events, weak timers] _ in
            guard !indexedDBInstalled, let context, let events, let timers else { return }
            indexedDBInstalled = true
            ScriptIndexedDB.install(in: context, events: events, timers: timers, stringLists: stringLists)
        }
        var notificationsInstalled = false
        context.defineLazyGlobals(schema: LazyWebAPIs.notifications) {
            [weak context, weak events, weak fetches, weak timers, weak permissions] _ in
            guard !notificationsInstalled, let context, let events, let timers else { return }
            notificationsInstalled = true
            ScriptNotifications.install(
                in: context,
                events: events,
                fetches: fetches,
                timers: timers,
                isWindow: isWindow,
                permissions: permissions,
                objectFreeze: objectFreeze
            )
        }
        if isWindow {
            var speechInstalled = false
            context.defineLazyGlobals(schema: LazyWebAPIs.speechSynthesis) {
                [weak context, weak events, weak timers] _ in
                guard !speechInstalled, let context, let events, let timers else { return }
                speechInstalled = true
                ScriptSpeechSynthesis.install(
                    in: context,
                    events: events,
                    timers: timers,
                    isWindow: isWindow
                )
            }
        }
        ImageBitmap.install(in: context)
        timers.install(in: context)
        return SharedSubsystems(
            domException: domException,
            matrixPrototype: matrixPrototype,
            textEncoding: textEncoding,
            webAssembly: webAssembly,
            performance: performance,
            navigator: navigator,
            trustedTypes: trustedTypes,
            stringLists: stringLists,
            objectFreeze: objectFreeze
        )
    }

    static func install(in context: JSContext, isSecureContext: Bool) {
        context.globalObject.defineThrowingAccessor("isSecureContext") { .boolean(isSecureContext) }
        // No agent cluster is cross-origin isolated: it never gets SharedArrayBuffer or finer timers.
        context.globalObject.defineThrowingAccessor("crossOriginIsolated") { .boolean(false) }
        installBase64(in: context)
        var ensureSubtle: (() -> JSObject)?
        var cryptoInstalled = false
        let ensureCrypto: () -> Void = { [weak context] in
            guard !cryptoInstalled, let context else { return }
            cryptoInstalled = true
            ensureSubtle = installCrypto(in: context, isSecureContext: isSecureContext)
        }
        context.defineLazyGlobals(schema: LazyWebAPIs.crypto) { _ in ensureCrypto() }
        if isSecureContext {
            context.defineLazyGlobals(schema: LazyWebAPIs.subtleCrypto) { _ in
                ensureCrypto()
                _ = ensureSubtle?()
            }
        }
    }

    private static func installCrypto(
        in context: JSContext,
        isSecureContext: Bool
    ) -> (() -> JSObject)? {
        var subtleInstaller: (() -> JSObject)?
        _ = context.installHostInterface("Crypto") { interface in
            let crypto = context.makeHostObject(prototype: interface.prototype)
            context.globalObject.defineThrowingAccessor("crypto") { .object(crypto) }
            interface.method("getRandomValues", length: 1) {
                [weak crypto, weak context] receiver, arguments in
                guard case .object(let object) = receiver, object === crypto else {
                    throw JSError.type("getRandomValues requires a Crypto receiver")
                }
                guard let context, let value = arguments.first else {
                    throw JSError.type("getRandomValues requires an ArrayBufferView")
                }
                let view = try context.bufferView(value)
                switch view.kind {
                case .dataView, .typedArray(.float16), .typedArray(.float32), .typedArray(.float64):
                    throw JSHostException("TypeMismatchError", "Expected an integer typed array")
                case .typedArray:
                    break
                }
                // Web Crypto §10.2.1 applies the quota to the view in bytes.
                guard view.byteLength <= 65_536 else {
                    throw JSHostException("QuotaExceededError", "The requested length exceeds 65536 bytes")
                }
                if view.byteLength > 0 {
                    var bytes = [UInt8](repeating: 0, count: view.byteLength)
                    guard SecRandomCopyBytes(kSecRandomDefault, view.byteLength, &bytes) == errSecSuccess
                    else {
                        throw JSHostException("OperationError", "Could not generate random values")
                    }
                    try view.replaceBytes(bytes)
                }
                return value
            }
            guard isSecureContext else { return }
            interface.method("randomUUID", length: 0) { [weak crypto] receiver, _ in
                guard case .object(let object) = receiver, object === crypto else {
                    throw JSError.type("randomUUID requires a Crypto receiver")
                }
                return .string(UUID().uuidString.lowercased())
            }
            subtleInstaller = ScriptSubtleCrypto.installLazy(in: context, on: interface, crypto: crypto)
        }
        return subtleInstaller
    }

    private static func installBase64(in context: JSContext) {
        for name in ["atob", "btoa"] {
            let function = context.makeHostFunction(name, length: 1) { [weak context] arguments in
                guard let context, let value = arguments.first else {
                    throw JSError.type("\(name) requires an argument")
                }
                let input = try context.string(value)
                // A binary string maps each code point to a byte, including NUL and C1 controls.
                var bytes = Data()
                for scalar in input.unicodeScalars {
                    try context.hostIterationStep()
                    guard let byte = UInt8(exactly: scalar.value) else {
                        throw JSHostException("InvalidCharacterError", "Expected a byte string")
                    }
                    bytes.append(byte)
                }
                if name == "btoa" { return .string(bytes.base64EncodedString()) }
                guard let decoded = forgivingBase64(bytes) else {
                    throw JSHostException("InvalidCharacterError", "Invalid base64 data")
                }
                return .string(String(decoding: decoded.lazy.map(UInt16.init), as: UTF16.self))
            }
            context.globalObject[name] = .object(function)
        }
    }
}

extension JSObject {
    func defineInterfaceConstants(_ entries: [(String, JSValue)]) {
        for (name, value) in entries {
            defineConstant(name, value: value)
            if case .object(let constructor) = self["constructor"] {
                constructor.defineConstant(name, value: value)
            }
        }
    }
}

extension JSHostInterface {
    func defineConstants(_ entries: [(String, JSValue)]) {
        prototype.defineInterfaceConstants(entries)
    }
}

extension JSContext {
    func objectFreeze() -> Result<JSCallback, Error> {
        Result {
            let object = globalObject["Object"] ?? .undefined
            return try callback(from: property("freeze", of: object))
        }
    }
}
