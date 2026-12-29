import Foundation

enum TemporalRelativeTo {
    case plain(TemporalISODateTime, calendar: String)
    case zoned(epochNanoseconds: Int128, timeZone: String, calendar: String)

    var calendar: String {
        switch self {
        case .plain(_, let cal), .zoned(_, _, let cal): cal
        }
    }

    var date: TemporalISODate {
        switch self {
        case .plain(let dt, _): dt.date
        case .zoned(let ns, let tz, _): TemporalTimeZone.isoDateTime(for: tz, at: ns).date
        }
    }

    var time: TemporalISOTime {
        switch self {
        case .plain(let dt, _): dt.time
        case .zoned(let ns, let tz, _): TemporalTimeZone.isoDateTime(for: tz, at: ns).time
        }
    }
}

extension JSInterpreter {
    func temporalRelativeToOption(_ options: JSObject?) throws -> TemporalRelativeTo? {
        guard let options else { return nil }
        let raw = try get(options, "relativeTo")
        if case .undefined = raw { return nil }
        if case .object(let object) = raw {
            if let record = object.temporal {
                switch record.payload {
                case .plainDate(let date, let cal):
                    return .plain(TemporalISODateTime(date: date, time: .midnight), calendar: cal)
                case .plainDateTime(let dt, let cal):
                    return .plain(TemporalISODateTime(date: dt.date, time: .midnight), calendar: cal)
                case .zonedDateTime(let ns, let tz, let cal):
                    return .zoned(epochNanoseconds: ns, timeZone: tz, calendar: cal)
                default:
                    throw JSError.type("invalid Temporal object for relativeTo")
                }
            }
            let fields = try temporalFields(object, .zoned)
            let date = try fields.date(.constrain)
            let time = try fields.time(.constrain)
            guard let zone = fields.timeZone else {
                return .plain(TemporalISODateTime(date: date, time: .midnight), calendar: fields.calendar)
            }
            let ns = try TemporalTimeZone.interpretOffset(
                dateTime: TemporalISODateTime(date: date, time: time),
                timeZoneId: zone,
                offsetNanoseconds: fields.offset,
                offsetOption: .reject,
                disambiguation: .compatible
            )
            guard TemporalMath.isValidEpochNanoseconds(ns) else {
                throw JSError.range("relativeTo out of range")
            }
            return .zoned(epochNanoseconds: ns, timeZone: zone, calendar: fields.calendar)
        }
        let text = try temporalStringArg(raw, "relativeTo")
        let parsed = try TemporalParser.parseDateTimeString(text)
        guard let date = parsed.date, !parsed.isYearMonthOnly, !parsed.isMonthDayOnly else {
            throw JSError.range("invalid relativeTo string '\(text)'")
        }
        let cal = try parsed.calendar.map { try TemporalCalendar.canonicalize($0) } ?? "iso8601"
        if let tzAnnotation = parsed.timeZoneAnnotation {
            let tzId = try TemporalTimeZone.canonicalize(tzAnnotation)
            let ns = try TemporalTimeZone.interpretString(
                parsed,
                date: date,
                zone: tzId,
                option: .reject,
                disambiguation: .compatible
            )
            return .zoned(epochNanoseconds: ns, timeZone: tzId, calendar: cal)
        }
        if parsed.hasTimeZoneUTCDesignator {
            throw JSError.range("relativeTo string with 'Z' requires a bracketed time zone: '\(text)'")
        }
        guard TemporalMath.isoDateWithinLimits(date) else { throw JSError.range("relativeTo out of range") }
        return .plain(TemporalISODateTime(date: date, time: .midnight), calendar: cal)
    }

    func temporalAddDurationToRelative(
        _ relative: TemporalRelativeTo,
        _ duration: TemporalDurationRecord,
        overflow: TemporalOverflow = .constrain
    ) throws -> Int128 {
        switch relative {
        case .plain(let dt, let cal):
            let newDate = try TemporalCalendar.addDate(
                dt.date,
                calendar: cal,
                years: Int64(duration.years),
                months: Int64(duration.months),
                weeks: Int64(duration.weeks),
                days: Int64(duration.days),
                overflow: overflow
            )
            let result =
                TemporalMath.isoDateToEpochNanoseconds(TemporalISODateTime(date: newDate, time: dt.time))
                + duration.timeDurationNanoseconds
            guard
                abs(result - TemporalMath.isoDateToEpochNanoseconds(dt))
                    <= TemporalMath.maxTimeDurationNanoseconds
            else {
                throw JSError.range("duration with calendar days exceeds the time duration range")
            }
            return result
        case .zoned(let ns, let tz, let cal):
            if duration.years == 0 && duration.months == 0 && duration.weeks == 0 && duration.days == 0 {
                return try TemporalTimeZone.checkedEpoch(ns + duration.timeDurationNanoseconds)
            }
            let dt = TemporalTimeZone.isoDateTime(for: tz, at: ns)
            let newDate = try TemporalCalendar.addDate(
                dt.date,
                calendar: cal,
                years: Int64(duration.years),
                months: Int64(duration.months),
                weeks: Int64(duration.weeks),
                days: Int64(duration.days),
                overflow: overflow
            )
            let intermediate = try TemporalTimeZone.disambiguate(
                dateTime: TemporalISODateTime(date: newDate, time: dt.time),
                timeZoneId: tz,
                disambiguation: .compatible
            )
            return try TemporalTimeZone.checkedEpoch(
                TemporalTimeZone.checkedEpoch(intermediate) + duration.timeDurationNanoseconds
            )
        }
    }

    func temporalDurationEnd(_ start: TemporalRelativeTo, _ duration: TemporalDurationRecord) throws -> Int128
    {
        let end = try temporalAddDurationToRelative(start, duration)
        if case .plain(let dt, _) = start, !duration.isBlank {
            guard TemporalMath.isoDateTimeWithinLimits(dt),
                TemporalMath.isoDateTimeWithinLimits(TemporalMath.epochNanosecondsToISODateTime(end))
            else { throw JSError.range("relative date-time out of range") }
        }
        return end
    }

    func temporalRelativeStartNanoseconds(_ relative: TemporalRelativeTo) -> Int128 {
        switch relative {
        case .plain(let dt, _): TemporalMath.isoDateToEpochNanoseconds(dt)
        case .zoned(let ns, _, _): ns
        }
    }

    func temporalOptionsObject(_ value: JSValue) throws -> JSObject? {
        if case .undefined = value { return nil }
        guard case .object(let object) = value else {
            throw JSError.type("Temporal options must be an object or undefined")
        }
        return object
    }

    func temporalStringOption(
        _ options: JSObject?,
        _ name: String,
        allowed: [String],
        default fallback: String
    ) throws -> String {
        guard let options else { return fallback }
        let raw = try get(options, name)
        if case .undefined = raw { return fallback }
        let text = try toJSString(raw).text
        guard allowed.contains(text) else {
            throw JSError.range("invalid value '\(text)' for option '\(name)'")
        }
        return text
    }

    func temporalOverflowOption(_ options: JSObject?) throws -> TemporalOverflow {
        let name = try temporalStringOption(
            options,
            "overflow",
            allowed: ["constrain", "reject"],
            default: "constrain"
        )
        return TemporalOverflow(rawValue: name) ?? .constrain
    }

    func temporalDisambiguationOption(_ options: JSObject?) throws -> TemporalDisambiguation {
        let name = try temporalStringOption(
            options,
            "disambiguation",
            allowed: ["compatible", "earlier", "later", "reject"],
            default: "compatible"
        )
        return TemporalDisambiguation(rawValue: name) ?? .compatible
    }

    func temporalOffsetOption(_ options: JSObject?, default fallback: TemporalOffsetOption = .reject) throws
        -> TemporalOffsetOption
    {
        let name = try temporalStringOption(
            options,
            "offset",
            allowed: ["reject", "use", "prefer", "ignore"],
            default: fallback.rawValue
        )
        return TemporalOffsetOption(rawValue: name) ?? fallback
    }

    func temporalShowCalendarOption(_ options: JSObject?) throws -> TemporalShowCalendar {
        let name = try temporalStringOption(
            options,
            "calendarName",
            allowed: ["auto", "always", "never", "critical"],
            default: "auto"
        )
        return TemporalShowCalendar(rawValue: name) ?? .auto
    }

    func temporalShowTimeZoneOption(_ options: JSObject?) throws -> TemporalShowTimeZone {
        let name = try temporalStringOption(
            options,
            "timeZoneName",
            allowed: ["auto", "never", "critical"],
            default: "auto"
        )
        return TemporalShowTimeZone(rawValue: name) ?? .auto
    }

    func temporalShowOffsetOption(_ options: JSObject?) throws -> TemporalShowOffset {
        let name = try temporalStringOption(
            options,
            "offset",
            allowed: ["auto", "never"],
            default: "auto"
        )
        return TemporalShowOffset(rawValue: name) ?? .auto
    }

    func temporalRoundingModeOption(
        _ options: JSObject?,
        default fallback: TemporalRoundingMode = .trunc
    ) throws -> TemporalRoundingMode {
        let raw = try temporalStringOption(
            options,
            "roundingMode",
            allowed: [
                "ceil", "floor", "expand", "trunc",
                "halfCeil", "halfFloor", "halfExpand", "halfTrunc", "halfEven",
            ],
            default: fallback.rawValue
        )
        return TemporalRoundingMode(rawValue: raw) ?? fallback
    }

    func temporalRoundingIncrementOption(_ options: JSObject?) throws -> Int {
        guard let options else { return 1 }
        let raw = try get(options, "roundingIncrement")
        if case .undefined = raw { return 1 }
        let num = try toNumber(raw)
        guard num.isFinite else {
            throw JSError.range("roundingIncrement must be finite")
        }
        let truncated = num.rounded(.towardZero)
        guard truncated >= 1, truncated <= 1_000_000_000 else {
            throw JSError.range("roundingIncrement out of range")
        }
        return Int(truncated)
    }

    func temporalUnitOption(
        _ options: JSObject?,
        _ name: String,
        allowAuto: Bool = false,
        default fallback: TemporalUnit? = nil
    ) throws -> TemporalUnit? {
        guard let options else { return fallback }
        let raw = try get(options, name)
        if case .undefined = raw { return fallback }
        let text = try toJSString(raw).text
        guard let unit = TemporalUnit.parse(text, allowAuto: allowAuto) else {
            throw JSError.range("invalid unit '\(text)' for option '\(name)'")
        }
        return unit
    }

    /// Returns `(digits: Int?, omitSeconds: Bool)` where `digits == nil` represents `"auto"`.
    func temporalFractionalSecondDigitsOption(_ options: JSObject?) throws -> (
        digits: Int?, omitSeconds: Bool
    ) {
        guard let options else { return (nil, false) }
        let raw = try get(options, "fractionalSecondDigits")
        if case .undefined = raw { return (nil, false) }
        if case .number(let n) = raw {
            guard n.isFinite else {
                throw JSError.range("fractionalSecondDigits must be finite")
            }
            let d = floor(n)
            guard d >= 0, d <= 9 else {
                throw JSError.range("fractionalSecondDigits must be between 0 and 9")
            }
            return (Int(d), false)
        }
        if case .string(let s) = raw {
            if s.text == "auto" { return (nil, false) }
            throw JSError.range("invalid fractionalSecondDigits '\(s.text)'")
        }
        let text = try toJSString(raw).text
        if text == "auto" { return (nil, false) }
        throw JSError.range("invalid fractionalSecondDigits '\(text)'")
    }

    func temporalIntegerWithTruncation(_ value: JSValue, _ name: String) throws -> Int {
        if case .symbol = value {
            throw JSError.type("cannot convert Symbol to number for \(name)")
        }
        let number = try toNumber(value)
        guard number.isFinite else {
            throw JSError.range("\(name) must be a finite number")
        }
        let truncated = number.rounded(.towardZero)
        // Constrain accepts arbitrarily large finite numbers. Use the endpoints
        // for values outside Int, which are outside every supported field range.
        return Int(exactly: truncated) ?? (truncated < 0 ? Int.min : Int.max)
    }

    func temporalOptionalIntegerWithTruncation(_ object: JSObject, _ name: String) throws -> Int? {
        let raw = try get(object, name)
        if case .undefined = raw { return nil }
        let result = try temporalIntegerWithTruncation(raw, name)
        if (name == "month" || name == "day") && result <= 0 {
            throw JSError.range("\(name) must be positive")
        }
        return result
    }

    func temporalBigIntFromValue(_ value: JSValue, _ name: String) throws -> Int128 {
        // Every Temporal epoch fits in the engine's inline BigInt representation.
        guard let epoch = try toBigInt(value).small, TemporalMath.isValidEpochNanoseconds(epoch) else {
            throw JSError.range("\(name) out of range")
        }
        return epoch
    }

    func temporalStringArg(_ value: JSValue, _ name: String) throws -> String {
        guard case .string(let s) = value else {
            throw JSError.type("\(name) requires a string")
        }
        return s.text
    }

    enum TemporalFieldSet { case date, yearMonth, monthDay, time, dateTime, zoned }

    struct TemporalFields {
        var calendar: String
        var year, month, day: Int?
        var monthCode: String?
        var era: String?
        var eraYear: Int?
        var hour, minute, second, millisecond, microsecond, nanosecond: Int?
        var offset: Int64?
        var timeZone: String?

        func date(_ overflow: TemporalOverflow, base: TemporalISODate? = nil, kind: TemporalFieldSet = .date)
            throws -> TemporalISODate
        {
            let current = try base.map { try TemporalCalendar.isoToCalendarDate($0, calendar: calendar) }
            let resolvedYear = try TemporalCalendar.resolveYear(
                calendar: calendar,
                year: year,
                era: era,
                eraYear: eraYear
            )
            let code = monthCode ?? (month == nil ? current?.monthCode : nil)
            if kind == .monthDay && calendar != "iso8601" && resolvedYear == nil {
                guard let code, let day = day ?? current?.day else {
                    throw JSError.type("month-day requires day and a month code or year")
                }
                let ref = try TemporalCalendar.monthDayReference(
                    calendar: calendar,
                    code: code,
                    day: day,
                    overflow: overflow
                )
                if let month, try TemporalCalendar.isoToCalendarDate(ref, calendar: calendar).month != month {
                    throw JSError.range("inconsistent month and month code")
                }
                return ref
            }
            let value = try TemporalCalendar.dateFromFields(
                calendar: calendar,
                year: resolvedYear ?? (kind == .monthDay ? 1972 : current?.year),
                month: month,
                monthCode: code,
                day: kind == .yearMonth ? 1 : day ?? current?.day,
                overflow: overflow
            )
            if kind == .monthDay { return try TemporalCalendar.monthDayReference(value, calendar: calendar) }
            let valid =
                kind == .yearMonth
                ? TemporalMath.isoYearMonthWithinLimits(year: value.year, month: value.month)
                : TemporalMath.isoDateWithinLimits(value)
            guard valid else { throw JSError.range("date outside Temporal range") }
            return value
        }

        func time(_ overflow: TemporalOverflow, base: TemporalISOTime = .midnight) throws -> TemporalISOTime {
            try TemporalMath.regulateISOTime(
                hour: hour ?? base.hour,
                minute: minute ?? base.minute,
                second: second ?? base.second,
                millisecond: millisecond ?? base.millisecond,
                microsecond: microsecond ?? base.microsecond,
                nanosecond: nanosecond ?? base.nanosecond,
                overflow: overflow
            )
        }
    }

    // PrepareCalendarFields and ToTemporalTimeRecord convert each property immediately,
    // in observable order. Overflow is applied only after reading the options.
    func temporalFields(_ object: JSObject, _ kind: TemporalFieldSet, replacing calendar: String? = nil)
        throws -> TemporalFields
    {
        var fields = TemporalFields(calendar: calendar ?? "iso8601")
        if calendar != nil {
            guard object.temporal == nil, case .undefined = try get(object, "calendar"),
                case .undefined = try get(object, "timeZone")
            else {
                throw JSError.type("with requires a partial Temporal object")
            }
        } else if kind != .time {
            if let id = temporalCalendarSlot(object) {
                fields.calendar = id
            } else {
                let raw = try get(object, "calendar")
                if case .undefined = raw {} else { fields.calendar = try toTemporalCalendarIdentifier(raw) }
            }
        }

        let hasTime = kind == .time || kind == .dateTime || kind == .zoned
        if kind != .time && kind != .yearMonth {
            fields.day = try temporalOptionalIntegerWithTruncation(object, "day")
        }
        if kind != .time { try temporalEraFields(object, into: &fields) }
        if hasTime {
            fields.hour = try temporalOptionalIntegerWithTruncation(object, "hour")
            fields.microsecond = try temporalOptionalIntegerWithTruncation(object, "microsecond")
            fields.millisecond = try temporalOptionalIntegerWithTruncation(object, "millisecond")
            fields.minute = try temporalOptionalIntegerWithTruncation(object, "minute")
        }
        if kind != .time {
            fields.month = try temporalOptionalIntegerWithTruncation(object, "month")
            let raw = try get(object, "monthCode")
            if case .undefined = raw {
            } else {
                let code = try temporalFieldString(raw, "monthCode")
                _ = try TemporalCalendar.parseMonthCode(code)
                fields.monthCode = code
            }
        }
        if hasTime {
            fields.nanosecond = try temporalOptionalIntegerWithTruncation(object, "nanosecond")
            if kind == .zoned {
                let raw = try get(object, "offset")
                if case .undefined = raw {
                } else {
                    let text = try temporalFieldString(raw, "offset")
                    var cursor = text.startIndex
                    fields.offset = try TemporalParser.parseOffset(input: text, cursor: &cursor)
                    guard cursor == text.endIndex else { throw JSError.range("invalid UTC offset") }
                }
            }
            fields.second = try temporalOptionalIntegerWithTruncation(object, "second")
        }
        if kind == .zoned && calendar == nil {
            let raw = try get(object, "timeZone")
            if case .undefined = raw {} else { fields.timeZone = try toTemporalTimeZoneIdentifier(raw) }
        }
        if kind != .time {
            fields.year = try temporalOptionalIntegerWithTruncation(object, "year")
        }
        if calendar != nil || kind == .time {
            guard
                fields.year != nil || fields.era != nil || fields.eraYear != nil || fields.month != nil
                    || fields.monthCode != nil || fields.day != nil
                    || fields.hour != nil || fields.minute != nil || fields.second != nil
                    || fields.millisecond != nil
                    || fields.microsecond != nil || fields.nanosecond != nil || fields.offset != nil
            else { throw JSError.type("expected at least one Temporal field") }
        }
        return fields
    }

    private func temporalFieldString(_ value: JSValue, _ name: String) throws -> String {
        try temporalStringArg(toPrimitive(value, hint: .string), name)
    }

    func temporalEraFields(_ object: JSObject, into fields: inout TemporalFields) throws {
        guard TemporalCalendar.hasEras(fields.calendar) else { return }
        let era = try get(object, "era")
        if case .undefined = era {} else { fields.era = try temporalFieldString(era, "era") }
        fields.eraYear = try temporalOptionalIntegerWithTruncation(object, "eraYear")
    }

    private func temporalCalendarSlot(_ object: JSObject) -> String? {
        switch object.temporal?.payload {
        case .plainDate(_, let cal), .plainDateTime(_, let cal), .plainYearMonth(_, let cal),
            .plainMonthDay(_, let cal), .zonedDateTime(_, _, let cal):
            return cal
        default: return nil
        }
    }

    func toTemporalCalendarIdentifier(_ value: JSValue) throws -> String {
        if case .object(let object) = value, let cal = temporalCalendarSlot(object) { return cal }
        let text = try temporalStringArg(value, "calendar")
        if let parsed = (try? TemporalParser.parseDateTimeString(text))
            ?? (try? TemporalParser.parseTimeString(text))
        {
            return try TemporalCalendar.canonicalize(parsed.calendar ?? "iso8601")
        }
        return try TemporalCalendar.canonicalize(text)
    }

    func toTemporalTimeZoneIdentifier(_ value: JSValue) throws -> String {
        if case .object(let object) = value, let record = object.temporal,
            case .zonedDateTime(_, let tz, _) = record.payload
        {
            return tz
        }
        let text = try temporalStringArg(value, "timeZone")
        if let parsed = (try? TemporalParser.parseDateTimeString(text))
            ?? (try? TemporalParser.parseTimeString(text))
        {
            if let tz = parsed.timeZoneAnnotation {
                return try TemporalTimeZone.canonicalize(tz)
            }
            if parsed.hasTimeZoneUTCDesignator {
                return "UTC"
            }
            if let offset = parsed.offsetText {
                return try TemporalTimeZone.canonicalize(offset)
            }
        }
        return try TemporalTimeZone.canonicalize(text)
    }

    func temporalRoundOptions(_ value: JSValue, allowDay: Bool = false, instant: Bool = false) throws
        -> (unit: TemporalUnit, step: Int128, mode: TemporalRoundingMode)
    {
        let increment: Int
        let mode: TemporalRoundingMode
        let smallest: TemporalUnit?
        if case .string(let text) = value {
            increment = 1
            mode = .halfExpand
            smallest = TemporalUnit.parse(text.text)
        } else {
            let options = try requireObject(value, "round")
            increment = try temporalRoundingIncrementOption(options)
            mode = try temporalRoundingModeOption(options, default: .halfExpand)
            smallest = try temporalUnitOption(options, "smallestUnit")
        }
        guard let unit = smallest, let size = unit.nanoseconds else {
            throw JSError.range("missing or invalid smallestUnit")
        }
        if unit == .day {
            guard allowDay, increment == 1 else { throw JSError.range("invalid day rounding") }
        } else {
            try temporalValidateTimeRoundingIncrement(increment, for: unit, isInstant: instant)
        }
        return (unit, size * Int128(increment), mode)
    }

    func temporalStringPrecision(_ fraction: Int?, _ unit: TemporalUnit?) throws
        -> (digits: Int?, omitSeconds: Bool, step: Int128)
    {
        if let unit {
            switch unit {
            case .minute: return (nil, true, TemporalMath.nsPerMinute)
            case .second: return (0, false, TemporalMath.nsPerSecond)
            case .millisecond: return (3, false, TemporalMath.nsPerMillisecond)
            case .microsecond: return (6, false, TemporalMath.nsPerMicrosecond)
            case .nanosecond: return (9, false, 1)
            default: throw JSError.range("invalid smallestUnit for toString")
            }
        }
        var step: Int128 = 1
        if let fraction {
            for _ in fraction..<9 { step *= 10 }
        }
        return (fraction, false, step)
    }

    func temporalDurationFromNanoseconds(
        _ totalNS: Int128,
        largestUnit: TemporalUnit
    ) -> TemporalDurationRecord {
        let sign: Double = totalNS < 0 ? -1 : 1
        func signed(_ value: Int128) -> Double {
            value == 0 ? 0 : sign * Double(value)
        }
        var rem = totalNS < 0 ? -totalNS : totalNS
        var d = TemporalDurationRecord()
        if largestUnit >= .day {
            let days = rem / TemporalMath.nsPerDay
            rem %= TemporalMath.nsPerDay
            d.days = signed(days)
        }
        if largestUnit >= .hour {
            let hours = rem / TemporalMath.nsPerHour
            rem %= TemporalMath.nsPerHour
            d.hours = signed(hours)
        }
        if largestUnit >= .minute {
            let minutes = rem / TemporalMath.nsPerMinute
            rem %= TemporalMath.nsPerMinute
            d.minutes = signed(minutes)
        }
        if largestUnit >= .second {
            let seconds = rem / TemporalMath.nsPerSecond
            rem %= TemporalMath.nsPerSecond
            d.seconds = signed(seconds)
        }
        if largestUnit >= .millisecond {
            let ms = rem / TemporalMath.nsPerMillisecond
            rem %= TemporalMath.nsPerMillisecond
            d.milliseconds = signed(ms)
        }
        if largestUnit >= .microsecond {
            let us = rem / TemporalMath.nsPerMicrosecond
            rem %= TemporalMath.nsPerMicrosecond
            d.microseconds = signed(us)
        }
        d.nanoseconds = signed(rem)
        return d
    }

    func temporalValidateTimeRoundingIncrement(
        _ increment: Int,
        for unit: TemporalUnit,
        isInstant: Bool = false
    ) throws {
        let maxInc: Int
        switch unit {
        case .hour: maxInc = 24
        case .minute, .second: maxInc = 60
        case .millisecond, .microsecond, .nanosecond: maxInc = 1_000
        default: throw JSError.range("invalid unit '\(unit.singularName)' for rounding")
        }
        if isInstant {
            guard let size = unit.nanoseconds, TemporalMath.nsPerDay % (size * Int128(increment)) == 0 else {
                throw JSError.range("invalid roundingIncrement \(increment) for '\(unit.singularName)'")
            }
        } else {
            guard increment >= 1, increment < maxInc, maxInc % increment == 0 else {
                throw JSError.range("invalid roundingIncrement \(increment) for '\(unit.singularName)'")
            }
        }
    }
}
