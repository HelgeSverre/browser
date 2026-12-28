import Foundation

extension JSInterpreter {
    func makeTemporalZonedDateTime(
        epochNanoseconds: Int128,
        timeZone: String,
        calendar: String = "iso8601",
        prototype: JSObject? = nil
    ) throws -> JSObject {
        guard TemporalMath.isValidEpochNanoseconds(epochNanoseconds) else {
            throw JSError.range("Temporal.ZonedDateTime epochNanoseconds out of range")
        }
        let object = makeObject(prototype: prototype ?? temporalZonedDateTimePrototype)
        object.temporal = JSTemporalRecord(
            .zonedDateTime(epochNanoseconds: epochNanoseconds, timeZone: timeZone, calendar: calendar)
        )
        return object
    }

    func requireTemporalZonedDateTime(_ value: JSValue, _ operation: String) throws -> (
        epochNanoseconds: Int128, timeZone: String, calendar: String
    ) {
        guard case .object(let object) = value, let record = object.temporal,
            case .zonedDateTime(let ns, let tz, let cal) = record.payload
        else {
            throw JSError.type("\(operation) requires a Temporal.ZonedDateTime")
        }
        return (ns, tz, cal)
    }

    func toTemporalZonedDateTime(_ value: JSValue, options optionsArg: JSValue? = .undefined) throws -> (
        epochNanoseconds: Int128, timeZone: String, calendar: String
    ) {
        let options = try optionsArg.flatMap { try temporalOptionsObject($0) }
        let overflow = try temporalOverflowOption(options)
        let disamb = try temporalDisambiguationOption(options)
        let offsetOption = try temporalOffsetOption(options, default: .reject)
        if case .object(let object) = value {
            if let record = object.temporal, case .zonedDateTime(let ns, let tz, let cal) = record.payload {
                return (ns, tz, cal)
            }
            let rawTZ = try get(object, "timeZone")
            if case .undefined = rawTZ {
                throw JSError.type("Temporal.ZonedDateTime.from object requires timeZone")
            }
            let tzId = try toTemporalTimeZoneIdentifier(rawTZ)
            let (date, cal) = try temporalDateFields(from: object, overflow: overflow)
            let time = try temporalTimeFields(from: object, overflow: overflow, defaultZero: true)
            let rawOffset = try get(object, "offset")
            let offsetNS: Int64?
            if case .undefined = rawOffset {
                offsetNS = nil
            } else {
                let text = try temporalStringArg(rawOffset, "offset")
                var cursor = text.startIndex
                offsetNS = try TemporalParser.parseOffset(input: text, cursor: &cursor, allowSubMinute: true)
                guard cursor == text.endIndex else {
                    throw JSError.range("invalid offset '\(text)'")
                }
            }
            let ns = try TemporalTimeZone.interpretOffset(
                dateTime: TemporalISODateTime(date: date, time: time),
                timeZoneId: tzId,
                offsetNanoseconds: offsetNS,
                offsetOption: offsetOption,
                disambiguation: disamb
            )
            return (ns, tzId, cal)
        }
        let text = try temporalStringArg(value, "Temporal.ZonedDateTime.from")
        let parsed = try TemporalParser.parseDateTimeString(text)
        guard let date = parsed.date, let tzAnnotation = parsed.timeZoneAnnotation else {
            throw JSError.range("Temporal.ZonedDateTime string requires a bracketed time zone: '\(text)'")
        }
        let tzId = try TemporalTimeZone.canonicalize(tzAnnotation)
        let cal = try parsed.calendar.map { try TemporalCalendar.canonicalize($0) } ?? "iso8601"
        let dt = TemporalISODateTime(date: date, time: parsed.time ?? .midnight)
        let ns: Int128
        if parsed.hasTimeZoneUTCDesignator {
            ns = TemporalMath.isoDateToEpochNanoseconds(dt)
        } else {
            ns = try TemporalTimeZone.interpretOffset(
                dateTime: dt,
                timeZoneId: tzId,
                offsetNanoseconds: parsed.offsetNanoseconds,
                offsetOption: offsetOption,
                disambiguation: disamb
            )
        }
        guard TemporalMath.isValidEpochNanoseconds(ns) else {
            throw JSError.range("Temporal.ZonedDateTime epochNanoseconds out of range")
        }
        return (ns, tzId, cal)
    }

    func installTemporalZonedDateTime(on namespace: JSObject) {
        let prototype = temporalZonedDateTimePrototype
        defineTag(prototype, "Temporal.ZonedDateTime")
        let ctor = constructor("ZonedDateTime", 2, prototype: prototype, on: namespace) {
            interpreter,
            _,
            arguments,
            newTarget in
            guard let newTarget else {
                throw JSError.type("Temporal.ZonedDateTime must be called with new")
            }
            let ns = try interpreter.temporalBigIntFromValue(arguments.at(0), "epochNanoseconds")
            let tzId = try TemporalTimeZone.canonicalize(
                try interpreter.temporalStringArg(arguments.at(1), "timeZone")
            )
            let calArg = arguments.at(2)
            let cal =
                if case .undefined = calArg {
                    "iso8601"
                } else {
                    try TemporalCalendar.canonicalize(try interpreter.temporalStringArg(calArg, "calendar"))
                }
            let instanceProto = try interpreter.prototype(forNew: newTarget, default: prototype)
            return .object(
                try interpreter.makeTemporalZonedDateTime(
                    epochNanoseconds: ns,
                    timeZone: tzId,
                    calendar: cal,
                    prototype: instanceProto
                )
            )
        }

        method(ctor, "from", 1) { interpreter, _, arguments, _ in
            let (ns, tz, cal) = try interpreter.toTemporalZonedDateTime(
                arguments.at(0),
                options: arguments.at(1)
            )
            return .object(
                try interpreter.makeTemporalZonedDateTime(epochNanoseconds: ns, timeZone: tz, calendar: cal)
            )
        }
        method(ctor, "compare", 2) { interpreter, _, arguments, _ in
            let a = try interpreter.toTemporalZonedDateTime(arguments.at(0)).epochNanoseconds
            let b = try interpreter.toTemporalZonedDateTime(arguments.at(1)).epochNanoseconds
            return .number(a < b ? -1 : a > b ? 1 : 0)
        }

        defineTemporalGetter(prototype, "timeZoneId") { interpreter, this in
            .string(try interpreter.requireTemporalZonedDateTime(this, "timeZoneId").timeZone)
        }
        defineTemporalGetter(prototype, "epochMilliseconds") { interpreter, this in
            let ns = try interpreter.requireTemporalZonedDateTime(this, "epochMilliseconds").epochNanoseconds
            var ms = ns / TemporalMath.nsPerMillisecond
            if ns < 0 && ns % TemporalMath.nsPerMillisecond != 0 { ms -= 1 }
            return .number(Double(ms))
        }
        defineTemporalGetter(prototype, "epochNanoseconds") { interpreter, this in
            let ns = try interpreter.requireTemporalZonedDateTime(this, "epochNanoseconds").epochNanoseconds
            return .bigInt(JSBigInt.from(int128: ns))
        }
        defineTemporalGetter(prototype, "offsetNanoseconds") { interpreter, this in
            let (ns, tz, _) = try interpreter.requireTemporalZonedDateTime(this, "offsetNanoseconds")
            return .number(Double(TemporalTimeZone.offsetNanoseconds(for: tz, at: ns)))
        }
        defineTemporalGetter(prototype, "offset") { interpreter, this in
            let (ns, tz, _) = try interpreter.requireTemporalZonedDateTime(this, "offset")
            return .string(
                TemporalMath.formatOffset(nanoseconds: TemporalTimeZone.offsetNanoseconds(for: tz, at: ns))
            )
        }
        defineTemporalGetter(prototype, "hoursInDay") { interpreter, this in
            let (ns, tz, _) = try interpreter.requireTemporalZonedDateTime(this, "hoursInDay")
            let date = TemporalTimeZone.isoDateTime(for: tz, at: ns).date
            let start = TemporalTimeZone.startOfDay(date: date, timeZoneId: tz)
            let next = TemporalTimeZone.startOfDay(date: TemporalMath.addDays(date, 1), timeZoneId: tz)
            return .number(Double(next - start) / Double(TemporalMath.nsPerHour))
        }

        installTemporalDateGetters(on: prototype) { interpreter, this, name in
            let (ns, tz, cal) = try interpreter.requireTemporalZonedDateTime(this, name)
            return (TemporalTimeZone.isoDateTime(for: tz, at: ns).date, cal)
        }
        for (name, read): (String, (TemporalISOTime) -> Int) in [
            ("hour", \.hour), ("minute", \.minute), ("second", \.second),
            ("millisecond", \.millisecond), ("microsecond", \.microsecond), ("nanosecond", \.nanosecond),
        ] {
            defineTemporalGetter(prototype, name) { interpreter, this in
                let (ns, tz, _) = try interpreter.requireTemporalZonedDateTime(this, name)
                return .number(Double(read(TemporalTimeZone.isoDateTime(for: tz, at: ns).time)))
            }
        }

        method(prototype, "with", 1) { interpreter, this, arguments, _ in
            let (ns, tz, cal) = try interpreter.requireTemporalZonedDateTime(
                this,
                "Temporal.ZonedDateTime.prototype.with"
            )
            let like = try interpreter.requireObject(arguments.at(0), "Temporal.ZonedDateTime.prototype.with")
            let options = try interpreter.temporalOptionsObject(arguments.at(1))
            let overflow = try interpreter.temporalOverflowOption(options)
            let disamb = try interpreter.temporalDisambiguationOption(options)
            let offsetOpt = try interpreter.temporalOffsetOption(options, default: .prefer)
            let dt = TemporalTimeZone.isoDateTime(for: tz, at: ns)
            let cur = TemporalCalendar.isoToCalendarDate(dt.date, calendar: cal)
            let year = try interpreter.temporalOptionalIntegerWithTruncation(like, "year") ?? cur.year
            let month = try interpreter.temporalOptionalIntegerWithTruncation(like, "month")
            let rawMC = try interpreter.get(like, "monthCode")
            let mc: String? =
                if case .undefined = rawMC {
                    nil
                } else {
                    try interpreter.temporalStringArg(rawMC, "monthCode")
                }
            let day = try interpreter.temporalOptionalIntegerWithTruncation(like, "day") ?? cur.day
            let date = try TemporalCalendar.dateFromFields(
                calendar: cal,
                year: year,
                month: month ?? (mc == nil ? cur.month : nil),
                monthCode: mc,
                day: day,
                overflow: overflow
            )
            let time = try TemporalMath.regulateISOTime(
                hour: try interpreter.temporalOptionalIntegerWithTruncation(like, "hour") ?? dt.time.hour,
                minute: try interpreter.temporalOptionalIntegerWithTruncation(like, "minute")
                    ?? dt.time.minute,
                second: try interpreter.temporalOptionalIntegerWithTruncation(like, "second")
                    ?? dt.time.second,
                millisecond: try interpreter.temporalOptionalIntegerWithTruncation(like, "millisecond")
                    ?? dt.time.millisecond,
                microsecond: try interpreter.temporalOptionalIntegerWithTruncation(like, "microsecond")
                    ?? dt.time.microsecond,
                nanosecond: try interpreter.temporalOptionalIntegerWithTruncation(like, "nanosecond")
                    ?? dt.time.nanosecond,
                overflow: overflow
            )
            let rawOffset = try interpreter.get(like, "offset")
            let offsetNS: Int64?
            if case .undefined = rawOffset {
                offsetNS = TemporalTimeZone.offsetNanoseconds(for: tz, at: ns)
            } else {
                let text = try interpreter.temporalStringArg(rawOffset, "offset")
                var cursor = text.startIndex
                offsetNS = try TemporalParser.parseOffset(input: text, cursor: &cursor, allowSubMinute: true)
                guard cursor == text.endIndex else {
                    throw JSError.range("invalid offset '\(text)'")
                }
            }
            let resultNS = try TemporalTimeZone.interpretOffset(
                dateTime: TemporalISODateTime(date: date, time: time),
                timeZoneId: tz,
                offsetNanoseconds: offsetNS,
                offsetOption: offsetOpt,
                disambiguation: disamb
            )
            return .object(
                try interpreter.makeTemporalZonedDateTime(
                    epochNanoseconds: resultNS,
                    timeZone: tz,
                    calendar: cal
                )
            )
        }
        method(prototype, "withPlainTime", 0) { interpreter, this, arguments, _ in
            let (ns, tz, cal) = try interpreter.requireTemporalZonedDateTime(
                this,
                "Temporal.ZonedDateTime.prototype.withPlainTime"
            )
            let date = TemporalTimeZone.isoDateTime(for: tz, at: ns).date
            let resultNS: Int128
            if case .undefined = arguments.at(0) {
                resultNS = TemporalTimeZone.startOfDay(date: date, timeZoneId: tz)
            } else {
                let time = try interpreter.toTemporalPlainTime(arguments.at(0))
                resultNS = try TemporalTimeZone.disambiguate(
                    dateTime: TemporalISODateTime(date: date, time: time),
                    timeZoneId: tz,
                    disambiguation: .compatible
                )
            }
            return .object(
                try interpreter.makeTemporalZonedDateTime(
                    epochNanoseconds: resultNS,
                    timeZone: tz,
                    calendar: cal
                )
            )
        }
        method(prototype, "withTimeZone", 1) { interpreter, this, arguments, _ in
            let (ns, _, cal) = try interpreter.requireTemporalZonedDateTime(
                this,
                "Temporal.ZonedDateTime.prototype.withTimeZone"
            )
            let tz = try interpreter.toTemporalTimeZoneIdentifier(arguments.at(0))
            return .object(
                try interpreter.makeTemporalZonedDateTime(epochNanoseconds: ns, timeZone: tz, calendar: cal)
            )
        }
        method(prototype, "withCalendar", 1) { interpreter, this, arguments, _ in
            let (ns, tz, _) = try interpreter.requireTemporalZonedDateTime(
                this,
                "Temporal.ZonedDateTime.prototype.withCalendar"
            )
            let cal = try interpreter.toTemporalCalendarIdentifier(arguments.at(0))
            return .object(
                try interpreter.makeTemporalZonedDateTime(epochNanoseconds: ns, timeZone: tz, calendar: cal)
            )
        }
        method(prototype, "add", 1) { interpreter, this, arguments, _ in
            let (ns, tz, cal) = try interpreter.requireTemporalZonedDateTime(
                this,
                "Temporal.ZonedDateTime.prototype.add"
            )
            let d = try interpreter.toTemporalDuration(arguments.at(0))
            let overflow = try interpreter.temporalOverflowOption(
                try interpreter.temporalOptionsObject(arguments.at(1))
            )
            let resultNS: Int128
            if d.years == 0 && d.months == 0 && d.weeks == 0 && d.days == 0 {
                resultNS = ns + d.timeDurationNanoseconds
            } else {
                let dt = TemporalTimeZone.isoDateTime(for: tz, at: ns)
                let newDate = try TemporalCalendar.addDate(
                    dt.date,
                    calendar: cal,
                    years: Int64(d.years),
                    months: Int64(d.months),
                    weeks: Int64(d.weeks),
                    days: Int64(d.days),
                    overflow: overflow
                )
                let intermediate = try TemporalTimeZone.disambiguate(
                    dateTime: TemporalISODateTime(date: newDate, time: dt.time),
                    timeZoneId: tz,
                    disambiguation: .compatible
                )
                resultNS = intermediate + d.timeDurationNanoseconds
            }
            return .object(
                try interpreter.makeTemporalZonedDateTime(
                    epochNanoseconds: resultNS,
                    timeZone: tz,
                    calendar: cal
                )
            )
        }
        method(prototype, "subtract", 1) { interpreter, this, arguments, _ in
            let (ns, tz, cal) = try interpreter.requireTemporalZonedDateTime(
                this,
                "Temporal.ZonedDateTime.prototype.subtract"
            )
            let d = try interpreter.toTemporalDuration(arguments.at(0)).negated()
            let overflow = try interpreter.temporalOverflowOption(
                try interpreter.temporalOptionsObject(arguments.at(1))
            )
            let resultNS: Int128
            if d.years == 0 && d.months == 0 && d.weeks == 0 && d.days == 0 {
                resultNS = ns + d.timeDurationNanoseconds
            } else {
                let dt = TemporalTimeZone.isoDateTime(for: tz, at: ns)
                let newDate = try TemporalCalendar.addDate(
                    dt.date,
                    calendar: cal,
                    years: Int64(d.years),
                    months: Int64(d.months),
                    weeks: Int64(d.weeks),
                    days: Int64(d.days),
                    overflow: overflow
                )
                let intermediate = try TemporalTimeZone.disambiguate(
                    dateTime: TemporalISODateTime(date: newDate, time: dt.time),
                    timeZoneId: tz,
                    disambiguation: .compatible
                )
                resultNS = intermediate + d.timeDurationNanoseconds
            }
            return .object(
                try interpreter.makeTemporalZonedDateTime(
                    epochNanoseconds: resultNS,
                    timeZone: tz,
                    calendar: cal
                )
            )
        }
        func difference(
            _ isSince: Bool,
            _ this: JSValue,
            _ otherArg: JSValue,
            _ optionsArg: JSValue
        ) throws -> JSValue {
            let name = "Temporal.ZonedDateTime.prototype.\(isSince ? "since" : "until")"
            let (ns1, tz1, cal1) = try requireTemporalZonedDateTime(this, name)
            let (ns2, tz2, cal2) = try toTemporalZonedDateTime(otherArg)
            guard cal1 == cal2 else {
                throw JSError.range(
                    "cannot compute difference between zoned date-times with different calendars"
                )
            }
            _ = tz1
            _ = tz2
            let options = try temporalOptionsObject(optionsArg)
            let largest =
                try temporalUnitOption(options, "largestUnit", allowAuto: true, default: .auto) ?? .auto
            let increment = try temporalRoundingIncrementOption(options)
            let mode = try temporalRoundingModeOption(options, default: .trunc)
            let smallest =
                try temporalUnitOption(options, "smallestUnit", allowAuto: false, default: .nanosecond)
                ?? .nanosecond
            let resolvedLargest = largest == .auto ? max(.hour, smallest) : largest
            guard resolvedLargest >= smallest else {
                throw JSError.range("largestUnit must not be smaller than smallestUnit")
            }
            if smallest.isTimeUnit {
                try temporalValidateTimeRoundingIncrement(increment, for: smallest, isInstant: true)
            }
            let raw = isSince ? ns1 - ns2 : ns2 - ns1
            let effectiveMode = isSince ? mode.negated : mode
            if resolvedLargest <= .day, let stepUnit = smallest.nanoseconds {
                let rounded = TemporalMath.roundInt128(
                    raw,
                    increment: stepUnit * Int128(increment),
                    mode: effectiveMode
                )
                return .object(
                    try makeTemporalDuration(
                        temporalDurationFromNanoseconds(rounded, largestUnit: resolvedLargest)
                    )
                )
            }
            let d1 = TemporalTimeZone.isoDateTime(for: tz1, at: ns1).date
            let d2 = TemporalTimeZone.isoDateTime(for: tz1, at: ns2).date
            let dateDiff = try TemporalCalendar.differenceDate(
                from: isSince ? d2 : d1,
                to: isSince ? d1 : d2,
                calendar: cal1,
                largestUnit: resolvedLargest
            )
            return .object(try makeTemporalDuration(dateDiff))
        }
        method(prototype, "until", 1) { interpreter, this, arguments, _ in
            try difference(false, this, arguments.at(0), arguments.at(1))
        }
        method(prototype, "since", 1) { interpreter, this, arguments, _ in
            try difference(true, this, arguments.at(0), arguments.at(1))
        }
        method(prototype, "round", 1) { interpreter, this, arguments, _ in
            let (ns, tz, cal) = try interpreter.requireTemporalZonedDateTime(
                this,
                "Temporal.ZonedDateTime.prototype.round"
            )
            let options: JSObject?
            let unit: TemporalUnit
            if case .string = arguments.at(0) {
                options = nil
                guard let parsed = TemporalUnit.parse(try interpreter.toJSString(arguments.at(0)).text) else {
                    throw JSError.range("invalid unit for Temporal.ZonedDateTime.prototype.round")
                }
                unit = parsed
            } else {
                options = try interpreter.temporalOptionsObject(arguments.at(0))
                guard let parsed = try interpreter.temporalUnitOption(options, "smallestUnit") else {
                    throw JSError.range("smallestUnit is required for Temporal.ZonedDateTime.prototype.round")
                }
                unit = parsed
            }
            guard unit <= .day else {
                throw JSError.range("Temporal.ZonedDateTime.round only supports day or smaller units")
            }
            let mode = try interpreter.temporalRoundingModeOption(options, default: .halfExpand)
            let increment = try interpreter.temporalRoundingIncrementOption(options)
            let rounded = TemporalMath.roundInt128AsIfPositive(
                ns,
                increment: unit.nanoseconds! * Int128(increment),
                mode: mode
            )
            return .object(
                try interpreter.makeTemporalZonedDateTime(
                    epochNanoseconds: rounded,
                    timeZone: tz,
                    calendar: cal
                )
            )
        }
        method(prototype, "equals", 1) { interpreter, this, arguments, _ in
            let (ns1, tz1, cal1) = try interpreter.requireTemporalZonedDateTime(
                this,
                "Temporal.ZonedDateTime.prototype.equals"
            )
            let (ns2, tz2, cal2) = try interpreter.toTemporalZonedDateTime(arguments.at(0))
            return .boolean(ns1 == ns2 && tz1 == tz2 && cal1 == cal2)
        }
        method(prototype, "startOfDay", 0) { interpreter, this, _, _ in
            let (ns, tz, cal) = try interpreter.requireTemporalZonedDateTime(
                this,
                "Temporal.ZonedDateTime.prototype.startOfDay"
            )
            let date = TemporalTimeZone.isoDateTime(for: tz, at: ns).date
            return .object(
                try interpreter.makeTemporalZonedDateTime(
                    epochNanoseconds: TemporalTimeZone.startOfDay(date: date, timeZoneId: tz),
                    timeZone: tz,
                    calendar: cal
                )
            )
        }
        method(prototype, "getTimeZoneTransition", 1) { interpreter, this, arguments, _ in
            let (ns, tz, cal) = try interpreter.requireTemporalZonedDateTime(
                this,
                "Temporal.ZonedDateTime.prototype.getTimeZoneTransition"
            )
            let direction: String
            if case .string = arguments.at(0) {
                direction = try interpreter.toJSString(arguments.at(0)).text
            } else {
                let options = try interpreter.temporalOptionsObject(arguments.at(0))
                direction = try interpreter.temporalStringOption(
                    options,
                    "direction",
                    allowed: ["next", "previous"],
                    default: ""
                )
            }
            guard direction == "next" || direction == "previous" else {
                throw JSError.range("direction must be 'next' or 'previous'")
            }
            if direction == "next", let next = TemporalTimeZone.nextTransition(for: tz, after: ns) {
                return .object(
                    try interpreter.makeTemporalZonedDateTime(
                        epochNanoseconds: next,
                        timeZone: tz,
                        calendar: cal
                    )
                )
            }
            return .null
        }
        method(prototype, "toInstant", 0) { interpreter, this, _, _ in
            let (ns, _, _) = try interpreter.requireTemporalZonedDateTime(
                this,
                "Temporal.ZonedDateTime.prototype.toInstant"
            )
            return .object(try interpreter.makeTemporalInstant(ns))
        }
        method(prototype, "toPlainDate", 0) { interpreter, this, _, _ in
            let (ns, tz, cal) = try interpreter.requireTemporalZonedDateTime(
                this,
                "Temporal.ZonedDateTime.prototype.toPlainDate"
            )
            return .object(
                try interpreter.makeTemporalPlainDate(
                    TemporalTimeZone.isoDateTime(for: tz, at: ns).date,
                    calendar: cal
                )
            )
        }
        method(prototype, "toPlainTime", 0) { interpreter, this, _, _ in
            let (ns, tz, _) = try interpreter.requireTemporalZonedDateTime(
                this,
                "Temporal.ZonedDateTime.prototype.toPlainTime"
            )
            return .object(
                interpreter.makeTemporalPlainTime(TemporalTimeZone.isoDateTime(for: tz, at: ns).time)
            )
        }
        method(prototype, "toPlainDateTime", 0) { interpreter, this, _, _ in
            let (ns, tz, cal) = try interpreter.requireTemporalZonedDateTime(
                this,
                "Temporal.ZonedDateTime.prototype.toPlainDateTime"
            )
            return .object(
                try interpreter.makeTemporalPlainDateTime(
                    TemporalTimeZone.isoDateTime(for: tz, at: ns),
                    calendar: cal
                )
            )
        }
        method(prototype, "toString", 0) { interpreter, this, arguments, _ in
            let (ns, tz, cal) = try interpreter.requireTemporalZonedDateTime(
                this,
                "Temporal.ZonedDateTime.prototype.toString"
            )
            let options = try interpreter.temporalOptionsObject(arguments.at(0))
            let (digits, omitSeconds, unit) = try interpreter.temporalStringPrecisionOptions(options)
            let mode = try interpreter.temporalRoundingModeOption(options, default: .trunc)
            let showCal = try interpreter.temporalShowCalendarOption(options)
            let showTZ = try interpreter.temporalShowTimeZoneOption(options)
            let showOffset = try interpreter.temporalShowOffsetOption(options)
            let rounded = TemporalMath.roundInt128AsIfPositive(ns, increment: unit.nanoseconds!, mode: mode)
            let dt = TemporalTimeZone.isoDateTime(for: tz, at: rounded)
            let offsetStr =
                showOffset == .never
                ? ""
                : TemporalMath.formatOffset(
                    nanoseconds: TemporalTimeZone.offsetNanoseconds(for: tz, at: rounded)
                )
            let tzStr =
                switch showTZ {
                case .never: ""
                case .auto: "[\(tz)]"
                case .critical: "[!\(tz)]"
                }
            let dateStr =
                "\(TemporalMath.formatYear(dt.date.year))-\(TemporalMath.pad(dt.date.month, width: 2))-\(TemporalMath.pad(dt.date.day, width: 2))"
            let timeStr = TemporalMath.formatTime(
                dt.time,
                fractionalSecondDigits: digits,
                omitSeconds: omitSeconds
            )
            return .string(
                "\(dateStr)T\(timeStr)\(offsetStr)\(tzStr)"
                    + TemporalCalendar.formatCalendarAnnotation(cal, show: showCal)
            )
        }
        method(prototype, "toJSON", 0) { interpreter, this, _, _ in
            let (ns, tz, cal) = try interpreter.requireTemporalZonedDateTime(
                this,
                "Temporal.ZonedDateTime.prototype.toJSON"
            )
            let dt = TemporalTimeZone.isoDateTime(for: tz, at: ns)
            let offsetStr = TemporalMath.formatOffset(
                nanoseconds: TemporalTimeZone.offsetNanoseconds(for: tz, at: ns)
            )
            let dateStr =
                "\(TemporalMath.formatYear(dt.date.year))-\(TemporalMath.pad(dt.date.month, width: 2))-\(TemporalMath.pad(dt.date.day, width: 2))"
            return .string(
                "\(dateStr)T\(TemporalMath.formatTime(dt.time))\(offsetStr)[\(tz)]"
                    + TemporalCalendar.formatCalendarAnnotation(cal, show: .auto)
            )
        }
        method(prototype, "toLocaleString", 0) { interpreter, this, arguments, _ in
            let (ns, tz, _) = try interpreter.requireTemporalZonedDateTime(
                this,
                "Temporal.ZonedDateTime.prototype.toLocaleString"
            )
            let fmt = try interpreter.makeTemporalDateTimeFormat(
                locales: arguments.at(0),
                options: arguments.at(1),
                timeZoneOverride: tz
            )
            let date = Date(timeIntervalSince1970: Double(ns / TemporalMath.nsPerSecond))
            return .string(fmt.formatter().string(from: date))
        }
        method(prototype, "valueOf", 0) { _, _, _, _ in
            throw JSError.type("cannot convert Temporal.ZonedDateTime to a primitive value")
        }
    }
}
