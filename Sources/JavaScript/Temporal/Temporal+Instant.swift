import Foundation

extension JSInterpreter {
    func makeTemporalInstant(_ epochNanoseconds: Int128, prototype: JSObject? = nil) throws -> JSObject {
        guard TemporalMath.isValidEpochNanoseconds(epochNanoseconds) else {
            throw JSError.range("Temporal.Instant epochNanoseconds out of range")
        }
        let object = makeObject(prototype: prototype ?? temporalInstantPrototype)
        object.temporal = JSTemporalRecord(.instant(epochNanoseconds))
        return object
    }

    func requireTemporalInstant(_ value: JSValue, _ operation: String) throws -> Int128 {
        guard case .object(let object) = value, let record = object.temporal,
            case .instant(let ns) = record.payload
        else {
            throw JSError.type("\(operation) requires a Temporal.Instant")
        }
        return ns
    }

    func toTemporalInstant(_ value: JSValue) throws -> Int128 {
        if case .object(let object) = value, let record = object.temporal {
            switch record.payload {
            case .instant(let ns):
                return ns
            case .zonedDateTime(let ns, _, _):
                return ns
            default:
                break
            }
        }
        let text = try temporalStringArg(value, "Temporal.Instant.from")
        let parsed = try TemporalParser.parseDateTimeString(text)
        guard let date = parsed.date,
            parsed.hasTimeZoneUTCDesignator || parsed.offsetNanoseconds != nil
        else {
            throw JSError.range("Temporal.Instant string requires a UTC designator or offset: '\(text)'")
        }
        let time = parsed.time ?? .midnight
        let localNS = TemporalMath.isoDateToEpochNanoseconds(TemporalISODateTime(date: date, time: time))
        let epochNS = localNS - Int128(parsed.offsetNanoseconds ?? 0)
        guard TemporalMath.isValidEpochNanoseconds(epochNS) else {
            throw JSError.range("Temporal.Instant epochNanoseconds out of range")
        }
        return epochNS
    }

    func installTemporalInstant(on namespace: JSObject) {
        let prototype = temporalInstantPrototype
        defineTag(prototype, "Temporal.Instant")
        let ctor = constructor("Instant", 1, prototype: prototype, on: namespace) {
            interpreter,
            _,
            arguments,
            newTarget in
            guard let newTarget else {
                throw JSError.type("Temporal.Instant must be called with new")
            }
            let ns = try interpreter.temporalBigIntFromValue(arguments.at(0), "epochNanoseconds")
            let instanceProto = try interpreter.prototype(forNew: newTarget, default: prototype)
            return .object(try interpreter.makeTemporalInstant(ns, prototype: instanceProto))
        }

        method(ctor, "from", 1) { interpreter, _, arguments, _ in
            .object(try interpreter.makeTemporalInstant(try interpreter.toTemporalInstant(arguments.at(0))))
        }
        method(ctor, "fromEpochMilliseconds", 1) { interpreter, _, arguments, _ in
            let ms = try interpreter.temporalIntegerWithTruncation(arguments.at(0), "epochMilliseconds")
            guard abs(ms) <= 8.64e15 else {
                throw JSError.range("epochMilliseconds out of range")
            }
            let ns = Int128(Int64(ms)) * TemporalMath.nsPerMillisecond
            return .object(try interpreter.makeTemporalInstant(ns))
        }
        method(ctor, "fromEpochNanoseconds", 1) { interpreter, _, arguments, _ in
            let ns = try interpreter.temporalBigIntFromValue(arguments.at(0), "epochNanoseconds")
            return .object(try interpreter.makeTemporalInstant(ns))
        }
        method(ctor, "compare", 2) { interpreter, _, arguments, _ in
            let a = try interpreter.toTemporalInstant(arguments.at(0))
            let b = try interpreter.toTemporalInstant(arguments.at(1))
            return .number(a < b ? -1 : a > b ? 1 : 0)
        }

        defineTemporalGetter(prototype, "epochMilliseconds") { interpreter, this in
            let ns = try interpreter.requireTemporalInstant(this, "epochMilliseconds")
            var ms = ns / TemporalMath.nsPerMillisecond
            if ns < 0 && ns % TemporalMath.nsPerMillisecond != 0 {
                ms -= 1
            }
            return .number(Double(ms))
        }
        defineTemporalGetter(prototype, "epochNanoseconds") { interpreter, this in
            let ns = try interpreter.requireTemporalInstant(this, "epochNanoseconds")
            return .bigInt(JSBigInt.from(int128: ns))
        }

        method(prototype, "add", 1) { interpreter, this, arguments, _ in
            let ns = try interpreter.requireTemporalInstant(this, "Temporal.Instant.prototype.add")
            let d = try interpreter.toTemporalDuration(arguments.at(0))
            guard d.years == 0 && d.months == 0 && d.weeks == 0 && d.days == 0 else {
                throw JSError.range("Temporal.Instant.add does not accept years, months, weeks, or days")
            }
            let result = ns + d.timeDurationNanoseconds
            return .object(try interpreter.makeTemporalInstant(result))
        }
        method(prototype, "subtract", 1) { interpreter, this, arguments, _ in
            let ns = try interpreter.requireTemporalInstant(this, "Temporal.Instant.prototype.subtract")
            let d = try interpreter.toTemporalDuration(arguments.at(0))
            guard d.years == 0 && d.months == 0 && d.weeks == 0 && d.days == 0 else {
                throw JSError.range("Temporal.Instant.subtract does not accept years, months, weeks, or days")
            }
            let result = ns - d.timeDurationNanoseconds
            return .object(try interpreter.makeTemporalInstant(result))
        }

        func difference(_ isSince: Bool, _ this: JSValue, _ otherArg: JSValue, _ optionsArg: JSValue) throws
            -> JSValue
        {
            let name = "Temporal.Instant.prototype.\(isSince ? "since" : "until")"
            let ns1 = try requireTemporalInstant(this, name)
            let ns2 = try toTemporalInstant(otherArg)
            let options = try temporalOptionsObject(optionsArg)
            let largest =
                try temporalUnitOption(options, "largestUnit", allowAuto: true, default: .auto) ?? .auto
            let increment = try temporalRoundingIncrementOption(options)
            let mode = try temporalRoundingModeOption(options, default: .trunc)
            let smallest =
                try temporalUnitOption(options, "smallestUnit", allowAuto: false, default: .nanosecond)
                ?? .nanosecond

            guard smallest.isTimeUnit else {
                throw JSError.range("smallestUnit must be a time unit for Instant difference")
            }
            let resolvedLargest: TemporalUnit
            if largest == .auto {
                resolvedLargest = max(.second, smallest)
            } else {
                guard largest.isTimeUnit else {
                    throw JSError.range("largestUnit must be a time unit for Instant difference")
                }
                guard largest >= smallest else {
                    throw JSError.range("largestUnit must not be smaller than smallestUnit")
                }
                resolvedLargest = largest
            }
            try temporalValidateTimeRoundingIncrement(increment, for: smallest, isInstant: true)
            let rawDiff = isSince ? ns1 - ns2 : ns2 - ns1
            let unitNS = smallest.nanoseconds!
            let effectiveMode = isSince ? mode.negated : mode
            let rounded = TemporalMath.roundInt128(
                rawDiff,
                increment: unitNS * Int128(increment),
                mode: effectiveMode
            )
            let dur = temporalDurationFromNanoseconds(rounded, largestUnit: resolvedLargest)
            return .object(try makeTemporalDuration(dur))
        }

        method(prototype, "until", 1) { interpreter, this, arguments, _ in
            try difference(false, this, arguments.at(0), arguments.at(1))
        }
        method(prototype, "since", 1) { interpreter, this, arguments, _ in
            try difference(true, this, arguments.at(0), arguments.at(1))
        }
        method(prototype, "round", 1) { interpreter, this, arguments, _ in
            let ns = try interpreter.requireTemporalInstant(this, "Temporal.Instant.prototype.round")
            let options: JSObject?
            let unit: TemporalUnit
            if case .string = arguments.at(0) {
                options = nil
                guard let parsed = TemporalUnit.parse(try interpreter.toJSString(arguments.at(0)).text) else {
                    throw JSError.range("invalid unit for Temporal.Instant.prototype.round")
                }
                unit = parsed
            } else {
                options = try interpreter.temporalOptionsObject(arguments.at(0))
                guard let parsed = try interpreter.temporalUnitOption(options, "smallestUnit") else {
                    throw JSError.range("smallestUnit is required for Temporal.Instant.prototype.round")
                }
                unit = parsed
            }
            guard unit.isTimeUnit else {
                throw JSError.range("Temporal.Instant.round only supports time units")
            }
            let mode = try interpreter.temporalRoundingModeOption(options, default: .halfExpand)
            let increment = try interpreter.temporalRoundingIncrementOption(options)
            let maxPerDay = TemporalMath.nsPerDay / unit.nanoseconds!
            let step = unit.nanoseconds! * Int128(increment)
            guard Int128(increment) <= maxPerDay, TemporalMath.nsPerDay % step == 0 else {
                throw JSError.range("roundingIncrement must divide 24 hours evenly")
            }
            let rounded = TemporalMath.roundInt128AsIfPositive(ns, increment: step, mode: mode)
            return .object(try interpreter.makeTemporalInstant(rounded))
        }
        method(prototype, "equals", 1) { interpreter, this, arguments, _ in
            let a = try interpreter.requireTemporalInstant(this, "Temporal.Instant.prototype.equals")
            let b = try interpreter.toTemporalInstant(arguments.at(0))
            return .boolean(a == b)
        }
        method(prototype, "toString", 0) { interpreter, this, arguments, _ in
            let ns = try interpreter.requireTemporalInstant(this, "Temporal.Instant.prototype.toString")
            let options = try interpreter.temporalOptionsObject(arguments.at(0))
            let (digits, omitSeconds, unit) = try interpreter.temporalStringPrecisionOptions(options)
            let mode = try interpreter.temporalRoundingModeOption(options, default: .trunc)
            let tzRaw: JSValue =
                if let options {
                    try interpreter.get(options, "timeZone")
                } else {
                    .undefined
                }
            let tzId: String? =
                if case .undefined = tzRaw {
                    nil
                } else {
                    try interpreter.toTemporalTimeZoneIdentifier(tzRaw)
                }
            let rounded = TemporalMath.roundInt128AsIfPositive(ns, increment: unit.nanoseconds!, mode: mode)
            let effectiveTZ = tzId ?? "UTC"
            let dt = TemporalTimeZone.isoDateTime(for: effectiveTZ, at: rounded)
            let suffix: String
            if let tzId {
                let offset = TemporalTimeZone.offsetNanoseconds(for: tzId, at: rounded)
                suffix = TemporalMath.formatOffset(nanoseconds: offset)
            } else {
                suffix = "Z"
            }
            let dateStr =
                "\(TemporalMath.formatYear(dt.date.year))-\(TemporalMath.pad(dt.date.month, width: 2))-\(TemporalMath.pad(dt.date.day, width: 2))"
            let timeStr = TemporalMath.formatTime(
                dt.time,
                fractionalSecondDigits: digits,
                omitSeconds: omitSeconds
            )
            return .string("\(dateStr)T\(timeStr)\(suffix)")
        }
        method(prototype, "toJSON", 0) { interpreter, this, _, _ in
            let ns = try interpreter.requireTemporalInstant(this, "Temporal.Instant.prototype.toJSON")
            let dt = TemporalMath.epochNanosecondsToISODateTime(ns)
            let dateStr =
                "\(TemporalMath.formatYear(dt.date.year))-\(TemporalMath.pad(dt.date.month, width: 2))-\(TemporalMath.pad(dt.date.day, width: 2))"
            let timeStr = TemporalMath.formatTime(dt.time)
            return .string("\(dateStr)T\(timeStr)Z")
        }
        method(prototype, "toLocaleString", 0) { interpreter, this, arguments, _ in
            let ns = try interpreter.requireTemporalInstant(this, "Temporal.Instant.prototype.toLocaleString")
            let fmt = try interpreter.makeTemporalDateTimeFormat(
                locales: arguments.at(0),
                options: arguments.at(1)
            )
            let date = Date(timeIntervalSince1970: Double(ns / TemporalMath.nsPerSecond))
            return .string(fmt.formatter().string(from: date))
        }
        method(prototype, "valueOf", 0) { _, _, _, _ in
            throw JSError.type("cannot convert Temporal.Instant to a primitive value")
        }
        method(prototype, "toZonedDateTimeISO", 1) { interpreter, this, arguments, _ in
            let ns = try interpreter.requireTemporalInstant(
                this,
                "Temporal.Instant.prototype.toZonedDateTimeISO"
            )
            let tzId = try interpreter.toTemporalTimeZoneIdentifier(arguments.at(0))
            return .object(
                try interpreter.makeTemporalZonedDateTime(
                    epochNanoseconds: ns,
                    timeZone: tzId,
                    calendar: "iso8601"
                )
            )
        }
    }
}
