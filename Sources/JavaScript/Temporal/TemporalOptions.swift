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
                    return .plain(dt, calendar: cal)
                case .zonedDateTime(let ns, let tz, let cal):
                    return .zoned(epochNanoseconds: ns, timeZone: tz, calendar: cal)
                default:
                    throw JSError.type("invalid Temporal object for relativeTo")
                }
            }
            let rawTZ = try get(object, "timeZone")
            if case .undefined = rawTZ {
                let (date, cal) = try temporalDateFields(from: object, overflow: .constrain)
                let time = try temporalTimeFields(from: object, overflow: .constrain, defaultZero: true)
                return .plain(TemporalISODateTime(date: date, time: time), calendar: cal)
            }
            let tzId = try toTemporalTimeZoneIdentifier(rawTZ)
            let (date, cal) = try temporalDateFields(from: object, overflow: .constrain)
            let time = try temporalTimeFields(from: object, overflow: .constrain, defaultZero: true)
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
                offsetOption: .reject,
                disambiguation: .compatible
            )
            return .zoned(epochNanoseconds: ns, timeZone: tzId, calendar: cal)
        }
        let text = try temporalStringArg(raw, "relativeTo")
        let parsed = try TemporalParser.parseDateTimeString(text)
        guard let date = parsed.date, !parsed.isYearMonthOnly, !parsed.isMonthDayOnly else {
            throw JSError.range("invalid relativeTo string '\(text)'")
        }
        let cal = try parsed.calendar.map { try TemporalCalendar.canonicalize($0) } ?? "iso8601"
        let dt = TemporalISODateTime(date: date, time: parsed.time ?? .midnight)
        if let tzAnnotation = parsed.timeZoneAnnotation {
            let tzId = try TemporalTimeZone.canonicalize(tzAnnotation)
            let ns: Int128
            if parsed.hasTimeZoneUTCDesignator {
                ns = TemporalMath.isoDateToEpochNanoseconds(dt)
            } else {
                ns = try TemporalTimeZone.interpretOffset(
                    dateTime: dt,
                    timeZoneId: tzId,
                    offsetNanoseconds: parsed.offsetNanoseconds,
                    offsetOption: .reject,
                    disambiguation: .compatible
                )
            }
            return .zoned(epochNanoseconds: ns, timeZone: tzId, calendar: cal)
        }
        if parsed.hasTimeZoneUTCDesignator {
            throw JSError.range("relativeTo string with 'Z' requires a bracketed time zone: '\(text)'")
        }
        return .plain(dt, calendar: cal)
    }

    func temporalAddDurationToRelative(
        _ relative: TemporalRelativeTo,
        _ duration: TemporalDurationRecord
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
                overflow: .constrain
            )
            return TemporalMath.isoDateToEpochNanoseconds(TemporalISODateTime(date: newDate, time: dt.time))
                + duration.timeDurationNanoseconds
        case .zoned(let ns, let tz, let cal):
            if duration.years == 0 && duration.months == 0 && duration.weeks == 0 && duration.days == 0 {
                return ns + duration.timeDurationNanoseconds
            }
            let dt = TemporalTimeZone.isoDateTime(for: tz, at: ns)
            let newDate = try TemporalCalendar.addDate(
                dt.date,
                calendar: cal,
                years: Int64(duration.years),
                months: Int64(duration.months),
                weeks: Int64(duration.weeks),
                days: Int64(duration.days),
                overflow: .constrain
            )
            let intermediate = try TemporalTimeZone.disambiguate(
                dateTime: TemporalISODateTime(date: newDate, time: dt.time),
                timeZoneId: tz,
                disambiguation: .compatible
            )
            return intermediate + duration.timeDurationNanoseconds
        }
    }

    func temporalRelativeStartNanoseconds(_ relative: TemporalRelativeTo) -> Int128 {
        switch relative {
        case .plain(let dt, _): TemporalMath.isoDateToEpochNanoseconds(dt)
        case .zoned(let ns, _, _): ns
        }
    }

    func temporalCalendarUnitBoundary(
        _ relative: TemporalRelativeTo,
        unit: TemporalUnit,
        count: Int64
    ) throws -> Int128 {
        var d = TemporalDurationRecord()
        switch unit {
        case .year: d.years = Double(count)
        case .month: d.months = Double(count)
        case .week: d.weeks = Double(count)
        case .day: d.days = Double(count)
        default: return temporalRelativeStartNanoseconds(relative) + Int128(count) * (unit.nanoseconds ?? 1)
        }
        return try temporalAddDurationToRelative(relative, d)
    }

    /// Computes exact `(integer, numerator, denominator)` progress of `endNS` in `unit` from `relative`.
    func temporalCalendarProgress(
        from relative: TemporalRelativeTo,
        to endNS: Int128,
        unit: TemporalUnit
    ) throws -> (count: Int64, numerator: Int128, denominator: Int128) {
        let startNS = temporalRelativeStartNanoseconds(relative)
        if endNS == startNS { return (0, 0, 1) }
        let sign: Int64 = endNS > startNS ? 1 : -1

        let roughDays = Int64((endNS - startNS) / TemporalMath.nsPerDay)
        var k: Int64
        switch unit {
        case .year: k = roughDays / 365
        case .month: k = roughDays / 30
        case .week: k = roughDays / 7
        case .day: k = roughDays
        default:
            let step = unit.nanoseconds!
            let diff = endNS - startNS
            return (Int64(diff / step), diff % step, step)
        }

        var lower = try temporalCalendarUnitBoundary(relative, unit: unit, count: k)
        var upper = try temporalCalendarUnitBoundary(relative, unit: unit, count: k + sign)
        if sign > 0 {
            while lower > endNS {
                k -= 1
                upper = lower
                lower = try temporalCalendarUnitBoundary(relative, unit: unit, count: k)
            }
            while upper <= endNS {
                k += 1
                lower = upper
                upper = try temporalCalendarUnitBoundary(relative, unit: unit, count: k + 1)
            }
            let denom = max(1, upper - lower)
            return (k, endNS - lower, denom)
        } else {
            while lower < endNS {
                k += 1
                upper = lower
                lower = try temporalCalendarUnitBoundary(relative, unit: unit, count: k)
            }
            while upper >= endNS {
                k -= 1
                lower = upper
                upper = try temporalCalendarUnitBoundary(relative, unit: unit, count: k - 1)
            }
            let denom = max(1, lower - upper)
            return (k, endNS - lower, denom)
        }
    }

    func temporalRoundDateDuration(
        from start: TemporalISODate,
        to end: TemporalISODate,
        calendar: String,
        largestUnit: TemporalUnit,
        smallestUnit: TemporalUnit,
        increment: Int,
        mode: TemporalRoundingMode
    ) throws -> TemporalDurationRecord {
        if smallestUnit == .day && increment == 1 {
            return try TemporalCalendar.differenceDate(
                from: start,
                to: end,
                calendar: calendar,
                largestUnit: largestUnit
            )
        }
        let rel = TemporalRelativeTo.plain(
            TemporalISODateTime(date: start, time: .midnight),
            calendar: calendar
        )
        let endNS = TemporalMath.isoDateToEpochNanoseconds(TemporalISODateTime(date: end, time: .midnight))
        let base = try TemporalCalendar.differenceDate(
            from: start,
            to: end,
            calendar: calendar,
            largestUnit: largestUnit
        )
        if smallestUnit == .day {
            let days = Int128(Int64(base.days))
            let roundedDays = TemporalMath.roundInt128(
                days,
                increment: Int128(increment),
                mode: mode
            )
            var out = base
            out.days = roundedDays == 0 ? 0 : Double(roundedDays)
            return out
        }
        let (k, num, den) = try temporalCalendarProgress(from: rel, to: endNS, unit: smallestUnit)
        let totalNum = Int128(k) * den + num
        let step = Int128(increment) * den
        let roundedCount = Int64(TemporalMath.roundInt128(totalNum, increment: step, mode: mode) / den)
        if roundedCount == 0 { return .zero }
        let roundedEndDate = try TemporalCalendar.addDate(
            start,
            calendar: calendar,
            years: smallestUnit == .year ? roundedCount : 0,
            months: smallestUnit == .month ? roundedCount : 0,
            weeks: smallestUnit == .week ? roundedCount : 0,
            days: 0,
            overflow: .constrain
        )
        return try TemporalCalendar.differenceDate(
            from: start,
            to: roundedEndDate,
            calendar: calendar,
            largestUnit: largestUnit
        )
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

    func temporalIntegerWithTruncation(_ value: JSValue, _ name: String) throws -> Double {
        if case .symbol = value {
            throw JSError.type("cannot convert Symbol to number for \(name)")
        }
        let number = try toNumber(value)
        guard number.isFinite else {
            throw JSError.range("\(name) must be a finite number")
        }
        let truncated = number.rounded(.towardZero)
        return truncated == 0 ? 0 : truncated
    }

    func temporalPositiveIntegerWithTruncation(_ value: JSValue, _ name: String) throws -> Int {
        let truncated = try temporalIntegerWithTruncation(value, name)
        guard truncated >= 1, truncated <= Double(Int.max) else {
            throw JSError.range("\(name) must be a positive integer")
        }
        return Int(truncated)
    }

    func temporalOptionalIntegerWithTruncation(_ object: JSObject, _ name: String) throws -> Int? {
        let raw = try get(object, name)
        if case .undefined = raw { return nil }
        let truncated = try temporalIntegerWithTruncation(raw, name)
        guard truncated >= Double(Int.min), truncated <= Double(Int.max) else {
            throw JSError.range("\(name) out of range")
        }
        return Int(truncated)
    }

    func temporalBigIntFromValue(_ value: JSValue, _ name: String) throws -> Int128 {
        if case .bigInt(let bi) = value {
            guard let int = bi.toInt128() else {
                throw JSError.range("\(name) out of range")
            }
            return int
        }
        let prim = try toPrimitive(value, hint: .number)
        switch prim {
        case .bigInt(let bi):
            guard let int = bi.toInt128() else {
                throw JSError.range("\(name) out of range")
            }
            return int
        case .string(let s):
            let trimmed = s.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { return 0 }
            guard let int = Int128(trimmed) else {
                throw JSError.syntax("cannot convert '\(s.text)' to BigInt")
            }
            return int
        case .boolean(let b):
            return b ? 1 : 0
        default:
            throw JSError.type("cannot convert \(prim.description) to BigInt")
        }
    }

    func temporalStringArg(_ value: JSValue, _ name: String) throws -> String {
        guard case .string(let s) = value else {
            throw JSError.type("\(name) requires a string")
        }
        return s.text
    }

    func temporalTimeFields(
        from object: JSObject,
        overflow: TemporalOverflow,
        defaultZero: Bool = true
    ) throws -> TemporalISOTime {
        let h = try temporalOptionalIntegerWithTruncation(object, "hour")
        let m = try temporalOptionalIntegerWithTruncation(object, "minute")
        let s = try temporalOptionalIntegerWithTruncation(object, "second")
        let ms = try temporalOptionalIntegerWithTruncation(object, "millisecond")
        let us = try temporalOptionalIntegerWithTruncation(object, "microsecond")
        let ns = try temporalOptionalIntegerWithTruncation(object, "nanosecond")
        if !defaultZero && h == nil && m == nil && s == nil && ms == nil && us == nil && ns == nil {
            throw JSError.type("Temporal time object must specify at least one time field")
        }
        return try TemporalMath.regulateISOTime(
            hour: h ?? 0,
            minute: m ?? 0,
            second: s ?? 0,
            millisecond: ms ?? 0,
            microsecond: us ?? 0,
            nanosecond: ns ?? 0,
            overflow: overflow
        )
    }

    func temporalDateFields(
        from object: JSObject,
        calendarOverride: String? = nil,
        overflow: TemporalOverflow
    ) throws -> (date: TemporalISODate, calendar: String) {
        let calendar: String
        if let calendarOverride {
            calendar = calendarOverride
        } else {
            let rawCal = try get(object, "calendar")
            if case .undefined = rawCal {
                calendar = "iso8601"
            } else {
                calendar = try toTemporalCalendarIdentifier(rawCal)
            }
        }
        let year = try temporalOptionalIntegerWithTruncation(object, "year")
        let month = try temporalOptionalIntegerWithTruncation(object, "month")
        let rawMC = try get(object, "monthCode")
        let monthCode: String? =
            if case .undefined = rawMC {
                nil
            } else {
                try temporalStringArg(rawMC, "monthCode")
            }
        let day = try temporalOptionalIntegerWithTruncation(object, "day")
        let date = try TemporalCalendar.dateFromFields(
            calendar: calendar,
            year: year,
            month: month,
            monthCode: monthCode,
            day: day,
            overflow: overflow
        )
        return (date, calendar)
    }

    func toTemporalCalendarIdentifier(_ value: JSValue) throws -> String {
        if case .object(let object) = value, let record = object.temporal {
            switch record.payload {
            case .plainDate(_, let cal),
                .plainDateTime(_, let cal),
                .plainYearMonth(_, let cal),
                .plainMonthDay(_, let cal),
                .zonedDateTime(_, _, let cal):
                return cal
            default:
                break
            }
        }
        let text = try temporalStringArg(value, "calendar")
        if let parsed = try? TemporalParser.parseDateTimeString(text) {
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
        if let parsed = try? TemporalParser.parseDateTimeString(text) {
            if let tz = parsed.timeZoneAnnotation {
                return try TemporalTimeZone.canonicalize(tz)
            }
            if parsed.hasTimeZoneUTCDesignator {
                return "UTC"
            }
            if let offset = parsed.offsetNanoseconds {
                return TemporalMath.formatOffset(nanoseconds: offset)
            }
        }
        return try TemporalTimeZone.canonicalize(text)
    }

    /// Formats time-unit rounding precision options (`smallestUnit` / `fractionalSecondDigits`) for `toString`.
    func temporalStringPrecisionOptions(_ options: JSObject?) throws -> (
        digits: Int?, omitSeconds: Bool, unit: TemporalUnit
    ) {
        let (fracDigits, _) = try temporalFractionalSecondDigitsOption(options)
        let smallest = try temporalUnitOption(options, "smallestUnit", allowAuto: false, default: nil)
        if let smallest {
            switch smallest {
            case .minute:
                return (nil, true, .minute)
            case .second:
                return (0, false, .second)
            case .millisecond:
                return (3, false, .millisecond)
            case .microsecond:
                return (6, false, .microsecond)
            case .nanosecond:
                return (9, false, .nanosecond)
            default:
                throw JSError.range("invalid smallestUnit '\(smallest.singularName)' for toString")
            }
        }
        if let fracDigits {
            let unit: TemporalUnit =
                switch fracDigits {
                case 0: .second
                case 1...3: .millisecond
                case 4...6: .microsecond
                default: .nanosecond
                }
            return (fracDigits, false, unit)
        }
        return (nil, false, .nanosecond)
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
            guard increment >= 1, increment <= maxInc, maxInc % increment == 0 else {
                throw JSError.range("invalid roundingIncrement \(increment) for '\(unit.singularName)'")
            }
        } else {
            guard increment >= 1, increment < maxInc, maxInc % increment == 0 else {
                throw JSError.range("invalid roundingIncrement \(increment) for '\(unit.singularName)'")
            }
        }
    }
}
