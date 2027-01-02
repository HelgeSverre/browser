import JavaScript

extension ScriptMIDI.Port {
    /// Output submitted during an implicit open belongs to that particular attempt.
    struct Send: Sendable {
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
        guard let access, access.allowed, let midi = access.midi else {
            throw ScriptMIDI.denied
        }
        guard connected, let clock = midi.realm?.events.clock else {
            throw JSHostException("InvalidStateError", "MIDI output disconnected")
        }
        try Self.validate(bytes, sysex: access.options.sysex)
        let now = clock.now()
        // A ContinuousClock duration stores whole seconds in Int64.
        guard timestamp / 1000 < Double(Int64.max) else {
            throw JSError.range("MIDI timestamp is out of range")
        }
        // Anchor every send to the same instant. Rounding performance.now() separately
        // for each call could otherwise reorder two sends with the same timestamp.
        let deadline = timestamp <= clock.timestamp(at: now) ? now : clock.origin + .milliseconds(timestamp)
        try request(open: true, output: Send(bytes: bytes, deadline: deadline))
    }

    private static func validate(_ bytes: [UInt8], sysex: Bool) throws {
        var remaining = 0
        var exclusive = false
        let invalid = JSError.type("Expected complete MIDI messages")
        for byte in bytes {
            switch MIDIByte(byte) {
            case .realTime: continue
            case .data:
                if exclusive { continue }
                guard remaining > 0 else { throw invalid }
                remaining -= 1
            case .endExclusive where exclusive: exclusive = false
            case .message(let length):
                guard !exclusive, remaining == 0 else { throw invalid }
                remaining = length - 1
            case .startExclusive:
                guard !exclusive, remaining == 0 else { throw invalid }
                guard sysex else { throw ScriptMIDI.denied }
                exclusive = true
            case .reserved, .endExclusive: throw invalid
            }
        }
        guard remaining == 0, !exclusive else { throw invalid }
    }
}
