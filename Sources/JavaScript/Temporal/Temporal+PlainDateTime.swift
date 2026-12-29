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

    func toTemporalPlainDateTime(_ value: JSValue, options optionsArg: JSValue = .undefined) throws -> (
        dateTime: TemporalISODateTime, calendar: String
    ) {
        func overflow() throws -> TemporalOverflow {
            try temporalOverflowOption(temporalOptionsObject(optionsArg))
        }
        if case .object(let object) = value {
            if let record = object.temporal {
                switch record.payload {
                case .plainDateTime(let dt, let cal):
                    _ = try overflow()
                    return (dt, cal)
                case .plainDate(let date, let cal):
                    _ = try overflow()
                    return (TemporalISODateTime(date: date, time: .midnight), cal)
                case .zonedDateTime(let ns, let tz, let cal):
                    _ = try overflow()
                    return (TemporalTimeZone.isoDateTime(for: tz, at: ns), cal)
                default:
                    break
                }
            }
            let fields = try temporalFields(object, .dateTime)
            let policy = try overflow()
            let dt = try TemporalISODateTime(date: fields.date(policy), time: fields.time(policy))
            guard TemporalMath.isoDateTimeWithinLimits(dt) else {
                throw JSError.range("date-time out of range")
            }
            return (dt, fields.calendar)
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
        _ = try overflow()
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
                return try interpreter.temporalIntegerWithTruncation(raw, name)
            }
            let year = try interpreter.temporalIntegerWithTruncation(arguments.at(0), "year")
            let month = try interpreter.temporalIntegerWithTruncation(arguments.at(1), "month")
            let day = try interpreter.temporalIntegerWithTruncation(arguments.at(2), "day")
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
            let fields = try interpreter.temporalFields(like, .dateTime, replacing: cal)
            let overflow = try interpreter.temporalOverflowOption(
                interpreter.temporalOptionsObject(arguments.at(1))
            )
            let date = try fields.date(overflow, base: dt.date)
            let time = try fields.time(overflow, base: dt.time)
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
        for operation in ["add", "subtract"] {
            method(prototype, operation, 1) { interpreter, this, arguments, _ in
                let (dt, cal) = try interpreter.requireTemporalPlainDateTime(
                    this,
                    "Temporal.PlainDateTime.prototype.\(operation)"
                )
                let duration = try interpreter.toTemporalDuration(arguments.at(0))
                let d = operation == "add" ? duration : duration.negated()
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
        }
        method(prototype, "until", 1) { interpreter, this, arguments, _ in
            try interpreter.differenceTemporalPlainDateTime(false, this, arguments.at(0), arguments.at(1))
        }
        method(prototype, "since", 1) { interpreter, this, arguments, _ in
            try interpreter.differenceTemporalPlainDateTime(true, this, arguments.at(0), arguments.at(1))
        }
        method(prototype, "round", 1) { interpreter, this, arguments, _ in
            let (dt, cal) = try interpreter.requireTemporalPlainDateTime(
                this,
                "Temporal.PlainDateTime.prototype.round"
            )
            let (_, step, mode) = try interpreter.temporalRoundOptions(arguments.at(0), allowDay: true)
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
            let showCal = try interpreter.temporalShowCalendarOption(options)
            let fraction = try interpreter.temporalFractionalSecondDigitsOption(options).digits
            let mode = try interpreter.temporalRoundingModeOption(options, default: .trunc)
            let unit = try interpreter.temporalUnitOption(options, "smallestUnit")
            let (digits, omitSeconds, step) = try interpreter.temporalStringPrecision(fraction, unit)
            let ns = TemporalMath.isoDateToEpochNanoseconds(dt)
            let rounded = TemporalMath.roundInt128AsIfPositive(ns, increment: step, mode: mode)
            let balanced = TemporalMath.epochNanosecondsToISODateTime(rounded)
            guard TemporalMath.isoDateTimeWithinLimits(balanced) else {
                throw JSError.range("rounded date out of range")
            }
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
        method(prototype, "toLocaleString", 0) { interpreter, this, arguments, _ in
            let _ = try interpreter.requireTemporalPlainDateTime(
                this,
                "Temporal.PlainDateTime.prototype.toLocaleString"
            )
            return try interpreter.localizedTemporalDate(this, arguments, defaults: .all)
        }
        method(prototype, "valueOf", 0) { _, _, _, _ in
            throw JSError.type("cannot convert Temporal.PlainDateTime to a primitive value")
        }
    }

    private func differenceTemporalPlainDateTime(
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
        if smallest.isTimeUnit { try temporalValidateTimeRoundingIncrement(increment, for: smallest) }
        let relative = TemporalRelativeTo.plain(dt1, calendar: cal1)
        let destination = TemporalMath.isoDateToEpochNanoseconds(dt2)
        let result = try temporalDifference(
            from: relative,
            to: destination,
            largest: resolvedLargest,
            smallest: smallest,
            increment: increment,
            mode: isSince ? mode.negated : mode
        )
        return .object(try makeTemporalDuration(isSince ? result.negated() : result))
    }
}
