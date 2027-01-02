import JavaScript

extension ScriptMIDI.Port {
    /// Output submitted during an implicit open belongs to that particular attempt.
    struct Send {
        let bytes: [UInt8]
        let deadline: ContinuousClock.Instant
    }

    func send(_ arguments: [JSValue], in context: JSContext) throws {
        var bytes: [UInt8] = []
        let iterable = try context.forEachIterable(arguments.first ?? .undefined) { value in
            bytes.append(UInt8(truncatingIfNeeded: try context.int32(value)))
        }
        guard iterable else { throw JSError.type("MIDI data must be a sequence of octets") }
        var timestamp = 0.0
        if let time = arguments.dropFirst().first, !time.isUndefined {
            timestamp = try context.number(time)
            guard timestamp.isFinite else { throw JSError.type("Expected a finite MIDI timestamp") }
        }
        guard let access, !access.ended, let midi = access.midi, midi.allowed(access.options) else {
            throw ScriptMIDI.denied
        }
        guard connected, let clock = midi.bridge?.events.clock else {
            throw JSHostException("InvalidStateError", "MIDI output disconnected")
        }
        try Self.validate(bytes, sysex: access.options.sysex)
        let now = clock.now()
        let delay = max(0, timestamp - clock.timestamp(at: now))
        // A ContinuousClock duration stores whole seconds in Int64.
        guard delay / 1000 < Double(Int64.max) else { throw JSError.range("MIDI timestamp is out of range") }
        try request(open: true, output: Send(bytes: bytes, deadline: now + .milliseconds(delay)))
    }

    private static func validate(_ bytes: [UInt8], sysex: Bool) throws {
        var remaining = 0
        var exclusive = false
        let invalid = JSError.type("Expected complete MIDI messages")
        for byte in bytes {
            switch byte {
            case 0xF8, 0xFA...0xFC, 0xFE, 0xFF: continue
            case 0...0x7F:
                if exclusive { continue }
                guard remaining > 0 else { throw invalid }
                remaining -= 1
            case 0xF7 where exclusive: exclusive = false
            default:
                guard !exclusive, remaining == 0 else { throw invalid }
                switch byte {
                case 0x80...0xBF, 0xE0...0xEF, 0xF2: remaining = 2
                case 0xC0...0xDF, 0xF1, 0xF3: remaining = 1
                case 0xF0:
                    guard sysex else { throw ScriptMIDI.denied }
                    exclusive = true
                case 0xF6: break
                default: throw invalid
                }
            }
        }
        guard remaining == 0, !exclusive else { throw invalid }
    }
}
