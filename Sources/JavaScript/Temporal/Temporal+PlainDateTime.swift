import Foundation

extension JSInterpreter {
    func makeTemporalPlainDateTime(
        _ dateTime: TemporalISODateTime,
        calendar: String = "iso8601",
        prototype: JSObject? = nil
    ) throws -> JSObject {
        guard TemporalMath.isoDateTimeWithinLimits(dateTime) else {
            throw JSError.range("Temporal.PlainDateTime out of valid range")
        }
        let object = makeObject(prototype: prototype ?? temporalPlainDateTimePrototype)
        object.temporal = JSTemporalRecord(.plainDateTime(dateTime, calendar: calendar))
        return object
    }

    func requireTemporalPlainDateTime(_ value: JSValue, _ operation: String) throws -> (
        dateTime: TemporalISODateTime, calendar: String
    ) {
        guard case .object(let object) = value, let record = object.temporal,
            case .plainDateTime(let dt, let calendar) = record.payload
        else {
            throw JSError.type("\(operation) requires a Temporal.PlainDateTime")
        }
        return (dt, calendar)
    }

    func toTemporalPlainDateTime(_ value: JSValue, options optionsArg: JSValue? = .undefined) throws -> (
        dateTime: TemporalISODateTime, calendar: String
    ) {
        let options = try optionsArg.flatMap { try temporalOptionsObject($0) }
        let overflow = try temporalOverflowOption(options)
        if case .object(let object) = value {
            if let record = object.temporal {
                switch record.payload {
                case .plainDateTime(let dt, let cal):
                    return (dt, cal)
                case .plainDate(let date, let cal):
                    return (TemporalISODateTime(date: date, time: .midnight), cal)
                case .zonedDateTime(let ns, let tz, let cal):
                    return (TemporalTimeZone.isoDateTime(for: tz, at: ns), cal)
                default:
                    break
                }
            }
            let (date, cal) = try temporalDateFields(from: object, overflow: overflow)
            let time = try temporalTimeFields(from: object, overflow: overflow, defaultZero: true)
            return (TemporalISODateTime(date: date, time: time), cal)
        }
        let text = try temporalStringArg(value, "Temporal.PlainDateTime.from")
        let parsed = try TemporalParser.parseDateTimeString(text)
        guard let date = parsed.date, !parsed.isYearMonthOnly, !parsed.isMonthDayOnly,
            !parsed.hasTimeZoneUTCDesignator
        else {
            throw JSError.range("invalid Temporal.PlainDateTime string '\(text)'")
        }
        let calendar = try parsed.calendar.map { try TemporalCalendar.canonicalize($0) } ?? "iso8601"
        let dt = TemporalISODateTime(date: date, time: parsed.time ?? .midnight)
        guard TemporalMath.isoDateTimeWithinLimits(dt) else {
            throw JSError.range("Temporal.PlainDateTime out of valid range")
        }
        return (dt, calendar)
    }

    func installTemporalPlainDateTime(on namespace: JSObject) {
        let prototype = temporalPlainDateTimePrototype
        defineTag(prototype, "Temporal.PlainDateTime")
        let ctor = constructor("PlainDateTime", 3, prototype: prototype, on: namespace) {
            interpreter,
            _,
            arguments,
            newTarget in
            guard let newTarget else {
                throw JSError.type("Temporal.PlainDateTime must be called with new")
            }
            func field(_ index: Int, _ name: String) throws -> Int {
                let raw = arguments.at(index)
                if case .undefined = raw { return 0 }
                return Int(try interpreter.temporalIntegerWithTruncation(raw, name))
            }
            let year = Int(try interpreter.temporalIntegerWithTruncation(arguments.at(0), "year"))
            let month = Int(try interpreter.temporalIntegerWithTruncation(arguments.at(1), "month"))
            let day = Int(try interpreter.temporalIntegerWithTruncation(arguments.at(2), "day"))
            let date = try TemporalMath.regulateISODate(year: year, month: month, day: day, overflow: .reject)
            let time = try TemporalMath.regulateISOTime(
                hour: try field(3, "hour"),
                minute: try field(4, "minute"),
                second: try field(5, "second"),
                millisecond: try field(6, "millisecond"),
                microsecond: try field(7, "microsecond"),
                nanosecond: try field(8, "nanosecond"),
                overflow: .reject
            )
            let calArg = arguments.at(9)
            let calendar: String
            if case .undefined = calArg {
                calendar = "iso8601"
            } else {
                calendar = try TemporalCalendar.canonicalize(
                    try interpreter.temporalStringArg(calArg, "calendar")
                )
            }
            let instanceProto = try interpreter.prototype(forNew: newTarget, default: prototype)
            return .object(
                try interpreter.makeTemporalPlainDateTime(
                    TemporalISODateTime(date: date, time: time),
                    calendar: calendar,
                    prototype: instanceProto
                )
            )
        }

        method(ctor, "from", 1) { interpreter, _, arguments, _ in
            let (dt, cal) = try interpreter.toTemporalPlainDateTime(arguments.at(0), options: arguments.at(1))
            return .object(try interpreter.makeTemporalPlainDateTime(dt, calendar: cal))
        }
        method(ctor, "compare", 2) { interpreter, _, arguments, _ in
            let a = try interpreter.toTemporalPlainDateTime(arguments.at(0)).dateTime
            let b = try interpreter.toTemporalPlainDateTime(arguments.at(1)).dateTime
            return .number(a < b ? -1 : a > b ? 1 : 0)
        }

        installTemporalDateGetters(on: prototype) { interpreter, this, name in
            let (dt, cal) = try interpreter.requireTemporalPlainDateTime(this, name)
            return (dt.date, cal)
        }
        let timeGetters: [(String, (TemporalISOTime) -> Int)] = [
            ("hour", \.hour), ("minute", \.minute), ("second", \.second),
            ("millisecond", \.millisecond), ("microsecond", \.microsecond), ("nanosecond", \.nanosecond),
        ]
        for (name, read) in timeGetters {
            defineTemporalGetter(prototype, name) { interpreter, this in
                .number(Double(read(try interpreter.requireTemporalPlainDateTime(this, name).dateTime.time)))
            }
        }

        method(prototype, "with", 1) { interpreter, this, arguments, _ in
            let (dt, cal) = try interpreter.requireTemporalPlainDateTime(
                this,
                "Temporal.PlainDateTime.prototype.with"
            )
            let like = try interpreter.requireObject(arguments.at(0), "Temporal.PlainDateTime.prototype.with")
            let options = try interpreter.temporalOptionsObject(arguments.at(1))
            let overflow = try interpreter.temporalOverflowOption(options)
            let cur = TemporalCalendar.isoToCalendarDate(dt.date, calendar: cal)
            let year = try interpreter.temporalOptionalIntegerWithTruncation(like, "year") ?? cur.year
            let month = try interpreter.temporalOptionalIntegerWithTruncation(like, "month")
            let rawMC = try interpreter.get(like, "monthCode")
            let monthCode: String? =
                if case .undefined = rawMC {
                    nil
                } else {
                    try interpreter.temporalStringArg(rawMC, "monthCode")
                }
            let day = try interpreter.temporalOptionalIntegerWithTruncation(like, "day") ?? cur.day
            let date = try TemporalCalendar.dateFromFields(
                calendar: cal,
                year: year,
                month: month ?? (monthCode == nil ? cur.month : nil),
                monthCode: monthCode,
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
            return .object(
                try interpreter.makeTemporalPlainDateTime(
                    TemporalISODateTime(date: date, time: time),
                    calendar: cal
                )
            )
        }
        method(prototype, "withPlainTime", 0) { interpreter, this, arguments, _ in
            let (dt, cal) = try interpreter.requireTemporalPlainDateTime(
                this,
                "Temporal.PlainDateTime.prototype.withPlainTime"
            )
            let time: TemporalISOTime
            if case .undefined = arguments.at(0) {
                time = .midnight
            } else {
                time = try interpreter.toTemporalPlainTime(arguments.at(0))
            }
            return .object(
                try interpreter.makeTemporalPlainDateTime(
                    TemporalISODateTime(date: dt.date, time: time),
                    calendar: cal
                )
            )
        }
        method(prototype, "withCalendar", 1) { interpreter, this, arguments, _ in
            let (dt, _) = try interpreter.requireTemporalPlainDateTime(
                this,
                "Temporal.PlainDateTime.prototype.withCalendar"
            )
            let cal = try interpreter.toTemporalCalendarIdentifier(arguments.at(0))
            return .object(try interpreter.makeTemporalPlainDateTime(dt, calendar: cal))
        }
        method(prototype, "add", 1) { interpreter, this, arguments, _ in
            let (dt, cal) = try interpreter.requireTemporalPlainDateTime(
                this,
                "Temporal.PlainDateTime.prototype.add"
            )
            let d = try interpreter.toTemporalDuration(arguments.at(0))
            let options = try interpreter.temporalOptionsObject(arguments.at(1))
            let overflow = try interpreter.temporalOverflowOption(options)
            let (extraDays, newTime) = TemporalMath.balanceISOTime(
                hour: Int128(dt.time.hour) + Int128(d.hours),
                minute: Int128(dt.time.minute) + Int128(d.minutes),
                second: Int128(dt.time.second) + Int128(d.seconds),
                millisecond: Int128(dt.time.millisecond) + Int128(d.milliseconds),
                microsecond: Int128(dt.time.microsecond) + Int128(d.microseconds),
                nanosecond: Int128(dt.time.nanosecond) + Int128(d.nanoseconds)
            )
            let newDate = try TemporalCalendar.addDate(
                dt.date,
                calendar: cal,
                years: Int64(d.years),
                months: Int64(d.months),
                weeks: Int64(d.weeks),
                days: Int64(d.days) + extraDays,
                overflow: overflow
            )
            return .object(
                try interpreter.makeTemporalPlainDateTime(
                    TemporalISODateTime(date: newDate, time: newTime),
                    calendar: cal
                )
            )
        }
        method(prototype, "subtract", 1) { interpreter, this, arguments, _ in
            let (dt, cal) = try interpreter.requireTemporalPlainDateTime(
                this,
                "Temporal.PlainDateTime.prototype.subtract"
            )
            let d = try interpreter.toTemporalDuration(arguments.at(0)).negated()
            let options = try interpreter.temporalOptionsObject(arguments.at(1))
            let overflow = try interpreter.temporalOverflowOption(options)
            let (extraDays, newTime) = TemporalMath.balanceISOTime(
                hour: Int128(dt.time.hour) + Int128(d.hours),
                minute: Int128(dt.time.minute) + Int128(d.minutes),
                second: Int128(dt.time.second) + Int128(d.seconds),
                millisecond: Int128(dt.time.millisecond) + Int128(d.milliseconds),
                microsecond: Int128(dt.time.microsecond) + Int128(d.microseconds),
                nanosecond: Int128(dt.time.nanosecond) + Int128(d.nanoseconds)
            )
            let newDate = try TemporalCalendar.addDate(
                dt.date,
                calendar: cal,
                years: Int64(d.years),
                months: Int64(d.months),
                weeks: Int64(d.weeks),
                days: Int64(d.days) + extraDays,
                overflow: overflow
            )
            return .object(
                try interpreter.makeTemporalPlainDateTime(
                    TemporalISODateTime(date: newDate, time: newTime),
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
            let name = "Temporal.PlainDateTime.prototype.\(isSince ? "since" : "until")"
            let (dt1, cal1) = try requireTemporalPlainDateTime(this, name)
            let (dt2, cal2) = try toTemporalPlainDateTime(otherArg)
            guard cal1 == cal2 else {
                throw JSError.range("cannot compute difference between date-times with different calendars")
            }
            let options = try temporalOptionsObject(optionsArg)
            let largest =
                try temporalUnitOption(options, "largestUnit", allowAuto: true, default: .auto) ?? .auto
            let increment = try temporalRoundingIncrementOption(options)
            let mode = try temporalRoundingModeOption(options, default: .trunc)
            let smallest =
                try temporalUnitOption(options, "smallestUnit", allowAuto: false, default: .nanosecond)
                ?? .nanosecond
            let resolvedLargest = largest == .auto ? max(.day, smallest) : largest
            guard resolvedLargest >= smallest else {
                throw JSError.range("largestUnit must not be smaller than smallestUnit")
            }
            if smallest.isTimeUnit {
                try temporalValidateTimeRoundingIncrement(increment, for: smallest, isInstant: true)
            }
            let raw =
                isSince
                ? TemporalMath.isoDateToEpochNanoseconds(dt1) - TemporalMath.isoDateToEpochNanoseconds(dt2)
                : TemporalMath.isoDateToEpochNanoseconds(dt2) - TemporalMath.isoDateToEpochNanoseconds(dt1)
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
            let dateDiff = try TemporalCalendar.differenceDate(
                from: isSince ? dt2.date : dt1.date,
                to: isSince ? dt1.date : dt2.date,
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
            let (dt, cal) = try interpreter.requireTemporalPlainDateTime(
                this,
                "Temporal.PlainDateTime.prototype.round"
            )
            let options: JSObject?
            let unit: TemporalUnit
            if case .string = arguments.at(0) {
                options = nil
                guard let parsed = TemporalUnit.parse(try interpreter.toJSString(arguments.at(0)).text) else {
                    throw JSError.range("invalid unit for Temporal.PlainDateTime.prototype.round")
                }
                unit = parsed
            } else {
                options = try interpreter.temporalOptionsObject(arguments.at(0))
                guard let parsed = try interpreter.temporalUnitOption(options, "smallestUnit") else {
                    throw JSError.range("smallestUnit is required for Temporal.PlainDateTime.prototype.round")
                }
                unit = parsed
            }
            guard unit <= .day else {
                throw JSError.range("Temporal.PlainDateTime.round only supports day or smaller units")
            }
            let mode = try interpreter.temporalRoundingModeOption(options, default: .halfExpand)
            let increment = try interpreter.temporalRoundingIncrementOption(options)
            let step = unit.nanoseconds! * Int128(increment)
            let ns = TemporalMath.isoDateToEpochNanoseconds(dt)
            let rounded = TemporalMath.roundInt128AsIfPositive(ns, increment: step, mode: mode)
            return .object(
                try interpreter.makeTemporalPlainDateTime(
                    TemporalMath.epochNanosecondsToISODateTime(rounded),
                    calendar: cal
                )
            )
        }
        method(prototype, "equals", 1) { interpreter, this, arguments, _ in
            let (dt1, cal1) = try interpreter.requireTemporalPlainDateTime(
                this,
                "Temporal.PlainDateTime.prototype.equals"
            )
            let (dt2, cal2) = try interpreter.toTemporalPlainDateTime(arguments.at(0))
            return .boolean(dt1 == dt2 && cal1 == cal2)
        }
        method(prototype, "toPlainDate", 0) { interpreter, this, _, _ in
            let (dt, cal) = try interpreter.requireTemporalPlainDateTime(
                this,
                "Temporal.PlainDateTime.prototype.toPlainDate"
            )
            return .object(try interpreter.makeTemporalPlainDate(dt.date, calendar: cal))
        }
        method(prototype, "toPlainTime", 0) { interpreter, this, _, _ in
            let (dt, _) = try interpreter.requireTemporalPlainDateTime(
                this,
                "Temporal.PlainDateTime.prototype.toPlainTime"
            )
            return .object(interpreter.makeTemporalPlainTime(dt.time))
        }
        method(prototype, "toZonedDateTime", 1) { interpreter, this, arguments, _ in
            let (dt, cal) = try interpreter.requireTemporalPlainDateTime(
                this,
                "Temporal.PlainDateTime.prototype.toZonedDateTime"
            )
            let tzId = try interpreter.toTemporalTimeZoneIdentifier(arguments.at(0))
            let options = try interpreter.temporalOptionsObject(arguments.at(1))
            let disamb = try interpreter.temporalDisambiguationOption(options)
            let ns = try TemporalTimeZone.disambiguate(dateTime: dt, timeZoneId: tzId, disambiguation: disamb)
            return .object(
                try interpreter.makeTemporalZonedDateTime(epochNanoseconds: ns, timeZone: tzId, calendar: cal)
            )
        }
        method(prototype, "toString", 0) { interpreter, this, arguments, _ in
            let (dt, cal) = try interpreter.requireTemporalPlainDateTime(
                this,
                "Temporal.PlainDateTime.prototype.toString"
            )
            let options = try interpreter.temporalOptionsObject(arguments.at(0))
            let (digits, omitSeconds, unit) = try interpreter.temporalStringPrecisionOptions(options)
            let mode = try interpreter.temporalRoundingModeOption(options, default: .trunc)
            let showCal = try interpreter.temporalShowCalendarOption(options)
            let ns = TemporalMath.isoDateToEpochNanoseconds(dt)
            let rounded = TemporalMath.roundInt128AsIfPositive(ns, increment: unit.nanoseconds!, mode: mode)
            let balanced = TemporalMath.epochNanosecondsToISODateTime(rounded)
            let dateStr =
                "\(TemporalMath.formatYear(balanced.date.year))-\(TemporalMath.pad(balanced.date.month, width: 2))-\(TemporalMath.pad(balanced.date.day, width: 2))"
            let timeStr = TemporalMath.formatTime(
                balanced.time,
                fractionalSecondDigits: digits,
                omitSeconds: omitSeconds
            )
            return .string(
                "\(dateStr)T\(timeStr)" + TemporalCalendar.formatCalendarAnnotation(cal, show: showCal)
            )
        }
        method(prototype, "toJSON", 0) { interpreter, this, _, _ in
            let (dt, cal) = try interpreter.requireTemporalPlainDateTime(
                this,
                "Temporal.PlainDateTime.prototype.toJSON"
            )
            let dateStr =
                "\(TemporalMath.formatYear(dt.date.year))-\(TemporalMath.pad(dt.date.month, width: 2))-\(TemporalMath.pad(dt.date.day, width: 2))"
            return .string(
                "\(dateStr)T\(TemporalMath.formatTime(dt.time))"
                    + TemporalCalendar.formatCalendarAnnotation(cal, show: .auto)
            )
        }
        method(prototype, "toLocaleString", 0) { interpreter, this, _, _ in
            let (dt, cal) = try interpreter.requireTemporalPlainDateTime(
                this,
                "Temporal.PlainDateTime.prototype.toLocaleString"
            )
            let dateStr =
                "\(TemporalMath.formatYear(dt.date.year))-\(TemporalMath.pad(dt.date.month, width: 2))-\(TemporalMath.pad(dt.date.day, width: 2))"
            return .string(
                "\(dateStr)T\(TemporalMath.formatTime(dt.time))"
                    + TemporalCalendar.formatCalendarAnnotation(cal, show: .auto)
            )
        }
        method(prototype, "valueOf", 0) { _, _, _, _ in
            throw JSError.type("cannot convert Temporal.PlainDateTime to a primitive value")
        }
    }
}
