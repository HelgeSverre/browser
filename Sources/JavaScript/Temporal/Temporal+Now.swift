import Foundation

extension JSInterpreter {
    private static func currentEpochNanoseconds() -> Int128 {
        let now = Date().timeIntervalSince1970
        let wholeSeconds = floor(now)
        let frac = now - wholeSeconds
        return Int128(Int64(wholeSeconds)) * TemporalMath.nsPerSecond
            + Int128(Int64((frac * 1_000_000_000).rounded()))
    }

    func installTemporalNow(on namespace: JSObject) {
        let now = makeObject()
        defineTag(now, "Temporal.Now")
        method(now, "timeZoneId", 0) { _, _, _, _ in
            .string(TemporalTimeZone.systemTimeZoneIdentifier())
        }
        method(now, "instant", 0) { interpreter, _, _, _ in
            .object(try interpreter.makeTemporalInstant(JSInterpreter.currentEpochNanoseconds()))
        }
        method(now, "zonedDateTimeISO", 0) { interpreter, _, arguments, _ in
            let tzId: String
            if case .undefined = arguments.at(0) {
                tzId = TemporalTimeZone.systemTimeZoneIdentifier()
            } else {
                tzId = try interpreter.toTemporalTimeZoneIdentifier(arguments.at(0))
            }
            return .object(
                try interpreter.makeTemporalZonedDateTime(
                    epochNanoseconds: JSInterpreter.currentEpochNanoseconds(),
                    timeZone: tzId,
                    calendar: "iso8601"
                )
            )
        }
        method(now, "plainDateTimeISO", 0) { interpreter, _, arguments, _ in
            let tzId: String
            if case .undefined = arguments.at(0) {
                tzId = TemporalTimeZone.systemTimeZoneIdentifier()
            } else {
                tzId = try interpreter.toTemporalTimeZoneIdentifier(arguments.at(0))
            }
            let dt = TemporalTimeZone.isoDateTime(for: tzId, at: JSInterpreter.currentEpochNanoseconds())
            return .object(try interpreter.makeTemporalPlainDateTime(dt, calendar: "iso8601"))
        }
        method(now, "plainDateISO", 0) { interpreter, _, arguments, _ in
            let tzId: String
            if case .undefined = arguments.at(0) {
                tzId = TemporalTimeZone.systemTimeZoneIdentifier()
            } else {
                tzId = try interpreter.toTemporalTimeZoneIdentifier(arguments.at(0))
            }
            let dt = TemporalTimeZone.isoDateTime(for: tzId, at: JSInterpreter.currentEpochNanoseconds())
            return .object(try interpreter.makeTemporalPlainDate(dt.date, calendar: "iso8601"))
        }
        method(now, "plainTimeISO", 0) { interpreter, _, arguments, _ in
            let tzId: String
            if case .undefined = arguments.at(0) {
                tzId = TemporalTimeZone.systemTimeZoneIdentifier()
            } else {
                tzId = try interpreter.toTemporalTimeZoneIdentifier(arguments.at(0))
            }
            let dt = TemporalTimeZone.isoDateTime(for: tzId, at: JSInterpreter.currentEpochNanoseconds())
            return .object(interpreter.makeTemporalPlainTime(dt.time))
        }
        namespace.defineOwn("Now", .hidden(.object(now)))
    }
}
