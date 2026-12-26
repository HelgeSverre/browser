import DOM
import Foundation
import JavaScript

/// WebRTC 1.0 §7.2 `RTCDTMFSender` state and playout scheduler.
final class ScriptRTCDTMFSender: ScriptEventTarget {
    let target = DOMEventTarget()
    let listeners: ScriptEventListeners
    weak var sender: ScriptRTCRtpSender?
    weak var wrapperObject: JSObject?
    private weak var context: JSContext?
    private weak var events: EventInterfaces?
    private weak var timers: ScriptTimers?
    private let toneEventPrototype: JSObject
    private let toneSlot: JSHostSlot
    private(set) var toneBuffer = ""
    private(set) var lastDurationMs = 100
    private(set) var lastInterToneGapMs = 70
    private var playoutGeneration: UInt64 = 0

    init(
        sender: ScriptRTCRtpSender,
        context: JSContext,
        events: EventInterfaces,
        timers: ScriptTimers,
        toneEventPrototype: JSObject,
        toneSlot: JSHostSlot
    ) {
        self.sender = sender
        self.context = context
        self.events = events
        self.timers = timers
        self.listeners = events.listeners.forSingleTarget()
        self.toneEventPrototype = toneEventPrototype
        self.toneSlot = toneSlot
    }

    var canInsertDTMF: Bool {
        guard let sender, sender.kind == "audio",
            let transceiver = sender.transceiver,
            !transceiver.stopped,
            let direction = transceiver.currentDirection
        else { return false }
        return direction == "sendonly" || direction == "sendrecv"
    }

    func insertDTMF(_ tones: String, duration: Int = 100, interToneGap: Int = 70) throws {
        guard canInsertDTMF else {
            throw JSHostException(
                "InvalidStateError",
                "RTCDTMFSender cannot insert DTMF tones in the current state"
            )
        }
        let normalized = try Self.normalizeTones(tones)
        lastDurationMs = min(6000, max(40, duration))
        lastInterToneGapMs = max(30, interToneGap)
        playoutGeneration &+= 1
        let generation = playoutGeneration
        timers?.cancelTasks(for: self)
        toneBuffer = normalized
        guard !normalized.isEmpty else { return }
        scheduleNext(after: .zero, generation: generation)
    }

    func cancel() {
        playoutGeneration &+= 1
        timers?.cancelTasks(for: self)
        toneBuffer = ""
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        if let wrapperObject { graph.visit(.object(wrapperObject)) }
        listeners.visitReferences(&graph)
    }

    func releaseReferences() {
        cancel()
        listeners.removeAll()
        wrapperObject = nil
        sender = nil
        context = nil
        events = nil
        timers = nil
    }

    private func scheduleNext(after delay: Duration, generation: UInt64) {
        timers?.queueTask(for: self, after: delay) { [weak self] _ in
            self?.runStep(generation: generation)
        }
    }

    private func runStep(generation: UInt64) {
        guard generation == playoutGeneration else { return }
        guard canInsertDTMF else {
            toneBuffer = ""
            return
        }
        guard !toneBuffer.isEmpty else {
            dispatchToneChange("")
            return
        }
        let next = toneBuffer.removeFirst()
        if next == "," {
            // WebRTC 1.0 §7.2: `,` represents a 2-second pause with no tonechange event.
            scheduleNext(after: .milliseconds(2000), generation: generation)
            return
        }
        dispatchToneChange(String(next))
        guard generation == playoutGeneration else { return }
        scheduleNext(after: .milliseconds(lastDurationMs + lastInterToneGapMs), generation: generation)
    }

    private func dispatchToneChange(_ tone: String) {
        guard let events, let wrapperObject else { return }
        try? events.dispatch(
            DOMEvent(type: "tonechange"),
            on: wrapperObject,
            prototype: toneEventPrototype
        ) { [toneSlot] eventObject in
            toneSlot[eventObject] = .string(tone)
        }
    }

    static func normalizeTones(_ raw: String) throws -> String {
        var result = ""
        result.reserveCapacity(raw.utf8.count)
        for scalar in raw.unicodeScalars {
            switch scalar.value {
            case 0x30...0x39, 0x41...0x44, 0x23, 0x2A, 0x2C:  // 0-9, A-D, #, *, ,
                result.unicodeScalars.append(scalar)
            case 0x61...0x64:  // a-d -> A-D
                result.unicodeScalars.append(Unicode.Scalar(scalar.value - 0x20)!)
            default:
                throw JSHostException(
                    "InvalidCharacterError",
                    "RTCDTMFSender.insertDTMF contains an invalid DTMF tone character"
                )
            }
        }
        return result
    }
}

enum ScriptRTCDTMFBindings {
    struct Artifacts {
        let senderPrototype: JSObject
        let toneEventPrototype: JSObject
        let toneSlot: JSHostSlot
    }

    static func install(in context: JSContext, events: EventInterfaces) -> Artifacts {
        let toneSlot = JSHostSlot("rtcDTMFToneChangeEventTone")
        let toneEventInterface = context.installHostInterface(
            "RTCDTMFToneChangeEvent",
            length: 1,
            inheriting: events.eventPrototype
        ) { [weak context, weak events] object, arguments in
            guard let context, let events else { throw JSError.host("Context closed") }
            let options = try events.initializeConstructedEvent(object, arguments: arguments)
            let tone: String
            if case .object = options {
                let raw = try context.property("tone", of: options)
                if case .undefined = raw {
                    tone = ""
                } else {
                    tone = try context.string(raw)
                }
            } else {
                tone = ""
            }
            toneSlot[object] = .string(tone)
        }
        toneEventInterface.getter("tone") { receiver in
            guard case .object(let object) = receiver, case .string(let value) = toneSlot[object] else {
                throw JSError.type("Receiver is not an RTCDTMFToneChangeEvent")
            }
            return .string(value)
        }
        let toneEventPrototype = toneEventInterface.prototype

        let senderPrototype = context.installHostInterface(
            "RTCDTMFSender",
            inheriting: events.targetPrototype
        ) { [weak context] interface in
            interface.getter("canInsertDTMF") { receiver in
                let dtmf: ScriptRTCDTMFSender = try require(receiver, expected: "RTCDTMFSender")
                return .boolean(dtmf.canInsertDTMF)
            }
            interface.getter("toneBuffer") { receiver in
                let dtmf: ScriptRTCDTMFSender = try require(receiver, expected: "RTCDTMFSender")
                return .string(dtmf.toneBuffer)
            }
            interface.accessor(
                "ontonechange",
                get: { receiver in
                    let dtmf: ScriptRTCDTMFSender = try require(receiver, expected: "RTCDTMFSender")
                    return dtmf.listeners.handler("tonechange", on: dtmf.target)
                },
                set: { receiver, value in
                    let dtmf: ScriptRTCDTMFSender = try require(receiver, expected: "RTCDTMFSender")
                    dtmf.listeners.setHandler("tonechange", on: dtmf.target, to: value)
                }
            )
            interface.method("insertDTMF", length: 1) { receiver, arguments in
                guard let context else { throw JSError.host("Context closed") }
                let dtmf: ScriptRTCDTMFSender = try require(receiver, expected: "RTCDTMFSender")
                guard let first = arguments.first else {
                    throw JSError.type("RTCDTMFSender.insertDTMF requires tones")
                }
                let tones = try context.string(first)
                func unsignedLong(_ index: Int, default defaultValue: Int) throws -> Int {
                    guard arguments.count > index else { return defaultValue }
                    if case .undefined = arguments[index] { return defaultValue }
                    let number = try context.int32(arguments[index])
                    return Int(UInt32(bitPattern: number))
                }
                let duration = try unsignedLong(1, default: 100)
                let interToneGap = try unsignedLong(2, default: 70)
                try dtmf.insertDTMF(tones, duration: duration, interToneGap: interToneGap)
                return .undefined
            }
        }
        return Artifacts(
            senderPrototype: senderPrototype,
            toneEventPrototype: toneEventPrototype,
            toneSlot: toneSlot
        )
    }

    private static func require<T: AnyObject>(_ value: JSValue, expected: String) throws -> T {
        guard case .object(let object) = value, let state = object.hostState as? T else {
            throw JSError.type("Receiver is not an \(expected)")
        }
        return state
    }
}
