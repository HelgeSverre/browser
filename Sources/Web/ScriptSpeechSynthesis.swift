import AVFoundation
import DOM
import Foundation
import JavaScript
import Synchronization

struct SpeechSynthesisVoiceDescriptor: Equatable, Sendable {
    let voiceURI: String
    let name: String
    let lang: String
    let localService: Bool
    let isDefault: Bool
}

struct SpeechSynthesisRequest: Sendable {
    let id: UInt64
    let text: String
    let lang: String
    let voiceURI: String?
    let volume: Float
    let rate: Float
    let pitch: Float
}

enum SpeechSynthesisBackendEvent: Sendable {
    case start
    case boundary(charIndex: Int, charLength: Int, name: String)
    case mark(charIndex: Int, name: String)
    case pause
    case resume
    case end
    case error(String)
}

protocol SpeechSynthesisBackend: AnyObject {
    func availableVoices() -> [SpeechSynthesisVoiceDescriptor]
    func speak(
        _ request: SpeechSynthesisRequest,
        onEvent: @escaping (SpeechSynthesisBackendEvent) -> Void
    )
    func drainEvents() -> [SpeechSynthesisBackendEvent]
    func pause()
    func resume()
    func cancel()
}

extension SpeechSynthesisBackend {
    func drainEvents() -> [SpeechSynthesisBackendEvent] { [] }
}

/// System-framework backend backed by `AVSpeechSynthesizer`.
/// Instantiates the synthesizer lazily on the first `speak` call so reading
/// `getVoices()` or constructing realms never initializes audio hardware.
final class AVSpeechSynthesisBackend: NSObject, SpeechSynthesisBackend, AVSpeechSynthesizerDelegate,
    @unchecked Sendable
{
    private var synthesizer: AVSpeechSynthesizer?
    private let activeUtteranceID = Mutex<ObjectIdentifier?>(nil)
    private let pendingEvents = Mutex<[SpeechSynthesisBackendEvent]>([])
    private let startTime = Mutex<ContinuousClock.Instant?>(nil)

    func availableVoices() -> [SpeechSynthesisVoiceDescriptor] {
        let defaultLanguage = Locale.current.language.languageCode?.identifier ?? "en"
        let voices = AVSpeechSynthesisVoice.speechVoices()
        var markedDefault = false
        return voices.map { voice in
            let matchesDefault =
                !markedDefault && voice.language.lowercased().hasPrefix(defaultLanguage.lowercased())
            if matchesDefault { markedDefault = true }
            return SpeechSynthesisVoiceDescriptor(
                voiceURI: voice.identifier,
                name: voice.name,
                lang: voice.language,
                localService: true,
                isDefault: matchesDefault
            )
        }
    }

    func speak(
        _ request: SpeechSynthesisRequest,
        onEvent: @escaping (SpeechSynthesisBackendEvent) -> Void
    ) {
        let synthesizer =
            self.synthesizer
            ?? {
                let created = AVSpeechSynthesizer()
                created.delegate = self
                self.synthesizer = created
                return created
            }()
        let utterance = AVSpeechUtterance(string: request.text)
        if let voiceURI = request.voiceURI {
            utterance.voice = AVSpeechSynthesisVoice(identifier: voiceURI)
        } else if !request.lang.isEmpty {
            utterance.voice = AVSpeechSynthesisVoice(language: request.lang)
        }
        utterance.volume = max(0, min(1, request.volume))
        // Map Web Speech rate (0.1...10, default 1) onto AVSpeechUtterance rate range.
        let clampedRate = max(0.1, min(10, request.rate))
        let mappedRate =
            clampedRate <= 1
            ? AVSpeechUtteranceMinimumSpeechRate
                + (AVSpeechUtteranceDefaultSpeechRate - AVSpeechUtteranceMinimumSpeechRate)
                * ((clampedRate - 0.1) / 0.9)
            : AVSpeechUtteranceDefaultSpeechRate
                + (AVSpeechUtteranceMaximumSpeechRate - AVSpeechUtteranceDefaultSpeechRate)
                * ((clampedRate - 1) / 9)
        utterance.rate = max(
            AVSpeechUtteranceMinimumSpeechRate,
            min(AVSpeechUtteranceMaximumSpeechRate, mappedRate)
        )
        utterance.pitchMultiplier = max(0.5, min(2, request.pitch))
        activeUtteranceID.withLock { $0 = ObjectIdentifier(utterance) }
        pendingEvents.withLock { $0.removeAll() }
        startTime.withLock { $0 = .now }
        synthesizer.speak(utterance)
    }

    func drainEvents() -> [SpeechSynthesisBackendEvent] {
        pendingEvents.withLock { events in
            let drained = events
            events.removeAll(keepingCapacity: true)
            return drained
        }
    }

    func pause() {
        synthesizer?.pauseSpeaking(at: .immediate)
    }

    func resume() {
        synthesizer?.continueSpeaking()
    }

    func cancel() {
        activeUtteranceID.withLock { $0 = nil }
        pendingEvents.withLock { $0.removeAll() }
        synthesizer?.stopSpeaking(at: .immediate)
    }

    private func emit(_ event: SpeechSynthesisBackendEvent, for utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        let matches = activeUtteranceID.withLock { current -> Bool in
            guard current == id else { return false }
            if case .end = event { current = nil }
            if case .error = event { current = nil }
            return true
        }
        guard matches else { return }
        pendingEvents.withLock { $0.append(event) }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        emit(.start, for: utterance)
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didPause utterance: AVSpeechUtterance) {
        emit(.pause, for: utterance)
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didContinue utterance: AVSpeechUtterance) {
        emit(.resume, for: utterance)
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        emit(.end, for: utterance)
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        emit(.error("canceled"), for: utterance)
    }

    func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer,
        willSpeakRangeOfSpeechString characterRange: NSRange,
        utterance: AVSpeechUtterance
    ) {
        guard characterRange.location != NSNotFound else { return }
        let length = characterRange.length == NSNotFound ? 0 : max(0, characterRange.length)
        emit(
            .boundary(
                charIndex: max(0, characterRange.location),
                charLength: length,
                name: "word"
            ),
            for: utterance
        )
    }
}

/// Web Speech API (`SpeechSynthesis`, `SpeechSynthesisUtterance`, `SpeechSynthesisVoice`,
/// `SpeechSynthesisEvent`, `SpeechSynthesisErrorEvent`).
/// Window-only per specification.
enum ScriptSpeechSynthesis {
    private static let errorCodes: Set<String> = [
        "canceled", "interrupted", "audio-busy", "audio-hardware", "network",
        "synthesis-unavailable", "synthesis-failed", "language-unavailable",
        "voice-unavailable", "text-too-long", "invalid-argument", "not-allowed",
    ]
    private static let utteranceEventHandlers = [
        "start", "end", "error", "pause", "resume", "mark", "boundary",
    ]
    private static let utteranceSlot = JSHostSlot("speechSynthesisEventUtterance")
    private static let charIndexSlot = JSHostSlot("speechSynthesisEventCharIndex")
    private static let charLengthSlot = JSHostSlot("speechSynthesisEventCharLength")
    private static let elapsedTimeSlot = JSHostSlot("speechSynthesisEventElapsedTime")
    private static let nameSlot = JSHostSlot("speechSynthesisEventName")
    private static let errorSlot = JSHostSlot("speechSynthesisErrorEventError")

    private final class VoiceState {
        let descriptor: SpeechSynthesisVoiceDescriptor

        init(_ descriptor: SpeechSynthesisVoiceDescriptor) {
            self.descriptor = descriptor
        }
    }

    private final class UtteranceState: ScriptEventTarget {
        var text: String
        var lang = ""
        var voice: JSObject?
        var volume = 1.0
        var rate = 1.0
        var pitch = 1.0
        let target = DOMEventTarget()
        let listeners: ScriptEventListeners

        init(text: String, events: EventInterfaces) {
            self.text = text
            self.listeners = events.listeners.forSingleTarget()
        }

        func visitReferences(_ graph: inout JSReferenceGraph) {
            listeners.visitReferences(&graph)
            if let voice { graph.visit(.object(voice)) }
        }
    }

    private struct ActiveUtterance {
        let id: UInt64
        let object: JSObject
        let state: UtteranceState
        let startedAt: ContinuousClock.Instant
    }

    private final class SynthesizerState: ScriptEventTarget {
        let backend: any SpeechSynthesisBackend
        let timers: ScriptTimers
        let events: EventInterfaces
        let eventPrototype: JSObject
        let errorEventPrototype: JSObject
        let voicePrototype: JSObject
        let target = DOMEventTarget()
        let listeners: ScriptEventListeners

        var closed = false
        var paused = false
        var nextRequestID: UInt64 = 1
        var active: ActiveUtterance?
        var queue: [(JSObject, UtteranceState)] = []
        var cachedVoices: [(uri: String, object: JSObject)] = []

        var speaking: Bool {
            flushBackendEvents()
            return active != nil
        }
        var pending: Bool {
            flushBackendEvents()
            return !queue.isEmpty
        }

        private func flushBackendEvents() {
            guard !closed, let activeID = active?.id else { return }
            let pending = backend.drainEvents()
            guard !pending.isEmpty else { return }
            for event in pending {
                timers.queueTask(for: self) { [weak self] _ in
                    try self?.handle(event, for: activeID)
                }
            }
        }

        init(
            backend: any SpeechSynthesisBackend,
            timers: ScriptTimers,
            events: EventInterfaces,
            eventPrototype: JSObject,
            errorEventPrototype: JSObject,
            voicePrototype: JSObject
        ) {
            self.backend = backend
            self.timers = timers
            self.events = events
            self.eventPrototype = eventPrototype
            self.errorEventPrototype = errorEventPrototype
            self.voicePrototype = voicePrototype
            self.listeners = events.listeners.forSingleTarget()
        }

        func voices(in context: JSContext) throws -> JSValue {
            let descriptors = backend.availableVoices()
            var objects: [JSValue] = []
            objects.reserveCapacity(descriptors.count)
            var updated: [(uri: String, object: JSObject)] = []
            updated.reserveCapacity(descriptors.count)
            for descriptor in descriptors {
                if let cached = cachedVoices.first(where: { $0.uri == descriptor.voiceURI })?.object,
                    let voiceState = cached.hostState as? VoiceState,
                    voiceState.descriptor == descriptor
                {
                    updated.append((descriptor.voiceURI, cached))
                    objects.append(.object(cached))
                } else {
                    let object = context.makeHostObject(prototype: voicePrototype)
                    object.hostState = VoiceState(descriptor)
                    updated.append((descriptor.voiceURI, object))
                    objects.append(.object(object))
                }
            }
            cachedVoices = updated
            return try context.makeArray(objects)
        }

        func enqueue(_ object: JSObject, state: UtteranceState) {
            guard !closed else { return }
            queue.append((object, state))
            startNextIfIdle()
        }

        func pause() {
            flushBackendEvents()
            guard !closed, active != nil, !paused else { return }
            paused = true
            backend.pause()
        }

        func resume() {
            flushBackendEvents()
            guard !closed, paused else { return }
            paused = false
            backend.resume()
        }

        func cancel() {
            guard !closed else { return }
            let dropped = queue
            queue.removeAll()
            let previous = active
            active = nil
            paused = false
            if previous != nil {
                backend.cancel()
            }
            timers.queueTask(for: self) { [weak self] _ in
                guard let self, !self.closed else { return }
                if let previous {
                    let elapsed = Self.elapsedMilliseconds(since: previous.startedAt, now: self.timers.now())
                    try self.dispatchError(
                        "interrupted",
                        on: previous.object,
                        elapsedTime: elapsed
                    )
                }
                for (utteranceObject, _) in dropped {
                    try self.dispatchError("canceled", on: utteranceObject, elapsedTime: 0)
                }
            }
        }

        func shutdown() {
            guard !closed else { return }
            closed = true
            let hadActive = active != nil
            active = nil
            queue.removeAll()
            cachedVoices.removeAll()
            paused = false
            if hadActive {
                backend.cancel()
            }
        }

        private func startNextIfIdle() {
            guard !closed, active == nil, !queue.isEmpty else { return }
            let (object, state) = queue.removeFirst()
            let id = nextRequestID
            nextRequestID &+= 1
            let voiceURI = (state.voice?.hostState as? VoiceState)?.descriptor.voiceURI
            let request = SpeechSynthesisRequest(
                id: id,
                text: state.text,
                lang: state.lang,
                voiceURI: voiceURI,
                volume: Float(state.volume),
                rate: Float(state.rate),
                pitch: Float(state.pitch)
            )
            active = ActiveUtterance(
                id: id,
                object: object,
                state: state,
                startedAt: timers.now()
            )
            backend.speak(request) { [weak self] event in
                guard let self else { return }
                self.timers.queueTask(for: self) { [weak self] _ in
                    try self?.handle(event, for: id)
                }
            }
        }

        private func handle(_ event: SpeechSynthesisBackendEvent, for requestID: UInt64) throws {
            guard !closed, let current = active, current.id == requestID else { return }
            let elapsed = Self.elapsedMilliseconds(since: current.startedAt, now: timers.now())
            switch event {
            case .start:
                try dispatchSpeechEvent(
                    "start",
                    on: current.object,
                    elapsedTime: elapsed
                )
            case .boundary(let charIndex, let charLength, let name):
                try dispatchSpeechEvent(
                    "boundary",
                    on: current.object,
                    charIndex: UInt32(clamping: max(0, charIndex)),
                    charLength: UInt32(clamping: max(0, charLength)),
                    elapsedTime: elapsed,
                    name: name
                )
            case .mark(let charIndex, let name):
                try dispatchSpeechEvent(
                    "mark",
                    on: current.object,
                    charIndex: UInt32(clamping: max(0, charIndex)),
                    elapsedTime: elapsed,
                    name: name
                )
            case .pause:
                paused = true
                try dispatchSpeechEvent("pause", on: current.object, elapsedTime: elapsed)
            case .resume:
                paused = false
                try dispatchSpeechEvent("resume", on: current.object, elapsedTime: elapsed)
            case .end:
                active = nil
                paused = false
                try dispatchSpeechEvent("end", on: current.object, elapsedTime: elapsed)
                startNextIfIdle()
            case .error(let code):
                active = nil
                paused = false
                let normalized = errorCodes.contains(code) ? code : "synthesis-failed"
                try dispatchError(normalized, on: current.object, elapsedTime: elapsed)
                startNextIfIdle()
            }
        }

        private func dispatchSpeechEvent(
            _ type: String,
            on targetObject: JSObject,
            charIndex: UInt32 = 0,
            charLength: UInt32 = 0,
            elapsedTime: Double = 0,
            name: String = ""
        ) throws {
            try events.dispatch(DOMEvent(type: type), on: targetObject, prototype: eventPrototype) {
                eventObject in
                utteranceSlot[eventObject] = .object(targetObject)
                charIndexSlot[eventObject] = .number(Double(charIndex))
                charLengthSlot[eventObject] = .number(Double(charLength))
                elapsedTimeSlot[eventObject] = .number(elapsedTime)
                nameSlot[eventObject] = .string(name)
            }
        }

        private func dispatchError(
            _ code: String,
            on targetObject: JSObject,
            elapsedTime: Double
        ) throws {
            try events.dispatch(DOMEvent(type: "error"), on: targetObject, prototype: errorEventPrototype) {
                eventObject in
                utteranceSlot[eventObject] = .object(targetObject)
                charIndexSlot[eventObject] = .number(0)
                charLengthSlot[eventObject] = .number(0)
                elapsedTimeSlot[eventObject] = .number(elapsedTime)
                nameSlot[eventObject] = .string("")
                errorSlot[eventObject] = .string(code)
            }
        }

        private static func elapsedMilliseconds(
            since start: ContinuousClock.Instant,
            now: ContinuousClock.Instant
        ) -> Double {
            let duration = start.duration(to: now)
            let ms =
                Double(duration.components.seconds) * 1000
                + Double(duration.components.attoseconds) / 1e15
            return max(0, ms)
        }

        func visitReferences(_ graph: inout JSReferenceGraph) {
            listeners.visitReferences(&graph)
            if let active { graph.visit(.object(active.object)) }
            queue.claimStorage()
            for (object, _) in queue { graph.visit(.object(object)) }
            cachedVoices.claimStorage()
            for (_, voice) in cachedVoices { graph.visit(.object(voice)) }
        }
    }

    static func install(
        in context: JSContext,
        events: EventInterfaces,
        timers: ScriptTimers,
        isWindow: Bool,
        backend: (any SpeechSynthesisBackend)? = nil
    ) {
        guard isWindow else { return }

        func requireVoice(_ value: JSValue?) throws -> (JSObject, VoiceState) {
            guard case .object(let object) = value, let state = object.hostState as? VoiceState else {
                throw JSError.type("Expected a SpeechSynthesisVoice")
            }
            return (object, state)
        }

        func requireUtterance(_ value: JSValue?) throws -> (JSObject, UtteranceState) {
            guard case .object(let object) = value, let state = object.hostState as? UtteranceState else {
                throw JSError.type("Expected a SpeechSynthesisUtterance")
            }
            return (object, state)
        }

        func requireSynthesizer(_ receiver: JSValue) throws -> SynthesizerState {
            guard case .object(let object) = receiver, let state = object.hostState as? SynthesizerState
            else {
                throw JSError.type("Expected a SpeechSynthesis receiver")
            }
            return state
        }

        func initializeSpeechEvent(_ object: JSObject, arguments: [JSValue]) throws -> JSValue {
            let options = try events.initializeConstructedEvent(object, arguments: arguments)
            guard case .object = options else {
                throw JSError.type("SpeechSynthesisEventInit dictionary is required")
            }
            let rawUtterance = try context.property("utterance", of: options)
            let (utteranceObject, _) = try requireUtterance(rawUtterance)
            let rawCharIndex = try context.property("charIndex", of: options)
            let rawCharLength = try context.property("charLength", of: options)
            let rawElapsed = try context.property("elapsedTime", of: options)
            let rawName = try context.property("name", of: options)
            utteranceSlot[object] = .object(utteranceObject)
            if case .undefined = rawCharIndex {
                charIndexSlot[object] = .number(0)
            } else {
                charIndexSlot[object] = .number(Double(UInt32(bitPattern: try context.int32(rawCharIndex))))
            }
            if case .undefined = rawCharLength {
                charLengthSlot[object] = .number(0)
            } else {
                charLengthSlot[object] = .number(Double(UInt32(bitPattern: try context.int32(rawCharLength))))
            }
            if case .undefined = rawElapsed {
                elapsedTimeSlot[object] = .number(0)
            } else {
                let elapsed = try context.number(rawElapsed)
                elapsedTimeSlot[object] = .number(elapsed.isFinite ? elapsed : 0)
            }
            if case .undefined = rawName {
                nameSlot[object] = .string("")
            } else {
                nameSlot[object] = .string(try context.string(rawName))
            }
            return options
        }

        let voicePrototype = context.installHostInterface("SpeechSynthesisVoice") { interface in
            interface.getter("voiceURI") { .string(try requireVoice($0).1.descriptor.voiceURI) }
            interface.getter("name") { .string(try requireVoice($0).1.descriptor.name) }
            interface.getter("lang") { .string(try requireVoice($0).1.descriptor.lang) }
            interface.getter("localService") { .boolean(try requireVoice($0).1.descriptor.localService) }
            interface.getter("default") { .boolean(try requireVoice($0).1.descriptor.isDefault) }
        }

        let eventInterface = context.installHostInterface(
            "SpeechSynthesisEvent",
            length: 2,
            inheriting: events.eventPrototype
        ) { object, arguments in
            _ = try initializeSpeechEvent(object, arguments: arguments)
        }
        func eventGetter(_ name: String, slot: JSHostSlot) {
            eventInterface.getter(name) { receiver in
                guard case .object(let object) = receiver, let value = slot[object] else {
                    throw JSError.type("Expected a SpeechSynthesisEvent")
                }
                return value
            }
        }
        eventGetter("utterance", slot: utteranceSlot)
        eventGetter("charIndex", slot: charIndexSlot)
        eventGetter("charLength", slot: charLengthSlot)
        eventGetter("elapsedTime", slot: elapsedTimeSlot)
        eventGetter("name", slot: nameSlot)
        let eventPrototype = eventInterface.prototype

        let errorEventInterface = context.installHostInterface(
            "SpeechSynthesisErrorEvent",
            length: 2,
            inheriting: eventPrototype
        ) { object, arguments in
            let options = try initializeSpeechEvent(object, arguments: arguments)
            let rawError = try context.property("error", of: options)
            guard case .undefined = rawError else {
                let code = try context.string(rawError)
                guard errorCodes.contains(code) else {
                    throw JSError.type(
                        "The provided value '\(code)' is not a valid enum value of type SpeechSynthesisErrorCode"
                    )
                }
                errorSlot[object] = .string(code)
                return
            }
            throw JSError.type("SpeechSynthesisErrorEventInit.error is required")
        }
        errorEventInterface.getter("error") { receiver in
            guard case .object(let object) = receiver, let value = errorSlot[object] else {
                throw JSError.type("Expected a SpeechSynthesisErrorEvent")
            }
            return value
        }
        let errorEventPrototype = errorEventInterface.prototype

        let utteranceInterface = context.installHostInterface(
            "SpeechSynthesisUtterance",
            length: 0,
            inheriting: events.targetPrototype
        ) { object, arguments in
            let text: String
            if let first = arguments.first, case .undefined = first {
                text = ""
            } else if let first = arguments.first {
                text = try context.string(first)
            } else {
                text = ""
            }
            object.hostState = UtteranceState(text: text, events: events)
        }
        utteranceInterface.eventHandlers(utteranceEventHandlers) { try requireUtterance($0).1 }
        utteranceInterface.accessor(
            "text",
            get: { .string(try requireUtterance($0).1.text) },
            set: { [weak context] receiver, value in
                guard let context else { return }
                try requireUtterance(receiver).1.text = try context.string(value)
            }
        )
        utteranceInterface.accessor(
            "lang",
            get: { .string(try requireUtterance($0).1.lang) },
            set: { [weak context] receiver, value in
                guard let context else { return }
                try requireUtterance(receiver).1.lang = try context.string(value)
            }
        )
        utteranceInterface.accessor(
            "voice",
            get: { try requireUtterance($0).1.voice.map(JSValue.object) ?? .null },
            set: { receiver, value in
                let (_, state) = try requireUtterance(receiver)
                switch value {
                case .null, .undefined:
                    state.voice = nil
                default:
                    let (voiceObject, _) = try requireVoice(value)
                    state.voice = voiceObject
                }
            }
        )
        func numericAccessor(
            _ name: String,
            get: @escaping (UtteranceState) -> Double,
            set: @escaping (UtteranceState, Double) -> Void
        ) {
            utteranceInterface.accessor(
                name,
                get: { .number(get(try requireUtterance($0).1)) },
                set: { [weak context] receiver, value in
                    guard let context else { return }
                    let number = try context.number(value)
                    set(try requireUtterance(receiver).1, number)
                }
            )
        }
        numericAccessor("volume", get: { $0.volume }, set: { $0.volume = max(0, min(1, $1)) })
        numericAccessor("rate", get: { $0.rate }, set: { $0.rate = max(0.1, min(10, $1)) })
        numericAccessor("pitch", get: { $0.pitch }, set: { $0.pitch = max(0, min(2, $1)) })

        let synthPrototype = context.installHostInterface(
            "SpeechSynthesis",
            inheriting: events.targetPrototype
        ) { interface in
            interface.eventHandlers(["voiceschanged"], requireSynthesizer)
            interface.getter("pending") { .boolean(try requireSynthesizer($0).pending) }
            interface.getter("speaking") { .boolean(try requireSynthesizer($0).speaking) }
            interface.getter("paused") { .boolean(try requireSynthesizer($0).paused) }
            interface.method("getVoices", length: 0) { [weak context] receiver, _ in
                guard let context else { return .undefined }
                return try requireSynthesizer(receiver).voices(in: context)
            }
            interface.method("speak", length: 1) { receiver, arguments in
                let synth = try requireSynthesizer(receiver)
                let (object, state) = try requireUtterance(arguments.first)
                synth.enqueue(object, state: state)
                return .undefined
            }
            interface.method("pause", length: 0) { receiver, _ in
                try requireSynthesizer(receiver).pause()
                return .undefined
            }
            interface.method("resume", length: 0) { receiver, _ in
                try requireSynthesizer(receiver).resume()
                return .undefined
            }
            interface.method("cancel", length: 0) { receiver, _ in
                try requireSynthesizer(receiver).cancel()
                return .undefined
            }
        }

        let synthState = SynthesizerState(
            backend: backend ?? AVSpeechSynthesisBackend(),
            timers: timers,
            events: events,
            eventPrototype: eventPrototype,
            errorEventPrototype: errorEventPrototype,
            voicePrototype: voicePrototype
        )
        let synthObject = context.makeHostObject(prototype: synthPrototype)
        synthObject.hostState = synthState
        timers.onCancelAll { [weak synthState] in synthState?.shutdown() }
        context.globalObject.defineThrowingAccessor("speechSynthesis") { .object(synthObject) }
    }
}
