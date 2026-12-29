import Foundation

enum TemporalMath {
    static let nsPerMicrosecond: Int128 = 1_000
    static let nsPerMillisecond: Int128 = 1_000_000
    static let nsPerSecond: Int128 = 1_000_000_000
    static let nsPerMinute: Int128 = 60_000_000_000
    static let nsPerHour: Int128 = 3_600_000_000_000
    static let nsPerDay: Int128 = 86_400_000_000_000

    static let maxEpochNanoseconds: Int128 = 8_640_000_000_000_000_000_000
    static let minEpochNanoseconds: Int128 = -8_640_000_000_000_000_000_000
    static let maxEpochDays: Int64 = 100_000_000
    static let minEpochDays: Int64 = -100_000_000

    /// Max magnitude of `Duration` date fields (`2^32 - 1`).
    static let maxDateDurationValue: Double = 4_294_967_295
    /// Max magnitude of normalized time duration in seconds (`2^53 - 1`).
    static let maxTimeDurationSeconds: Int128 = 9_007_199_254_740_991
    static let maxTimeDurationNanoseconds: Int128 = maxTimeDurationSeconds * nsPerSecond + 999_999_999

    static func isValidEpochNanoseconds(_ ns: Int128) -> Bool {
        ns >= minEpochNanoseconds && ns <= maxEpochNanoseconds
    }

    static func isLeapYear(_ year: Int) -> Bool {
        (year % 4 == 0 && year % 100 != 0) || year % 400 == 0
    }

    static func isoDaysInYear(_ year: Int) -> Int {
        isLeapYear(year) ? 366 : 365
    }

    static func isoDaysInMonth(year: Int, month: Int) -> Int {
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: 31
        case 4, 6, 9, 11: 30
        case 2: isLeapYear(year) ? 29 : 28
        default: 0
        }
    }

    /// Howard Hinnant's exact civil-to-days algorithm (epoch = 1970-01-01).
    static func isoDateToEpochDays(year: Int, month: Int, day: Int) -> Int64 {
        let y = Int64(year) - (month <= 2 ? 1 : 0)
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let m = Int64(month)
        let doy = (153 * (m + (m > 2 ? -3 : 9)) + 2) / 5 + Int64(day) - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }

    static func isoDateToEpochDays(_ date: TemporalISODate) -> Int64 {
        isoDateToEpochDays(year: date.year, month: date.month, day: date.day)
    }

    /// Howard Hinnant's exact days-to-civil algorithm (epoch = 1970-01-01).
    static func epochDaysToISODate(_ z: Int64) -> TemporalISODate {
        let shifted = z + 719_468
        let era = (shifted >= 0 ? shifted : shifted - 146_096) / 146_097
        let doe = shifted - era * 146_097
        let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365
        let y = yoe + era * 400
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let d = doy - (153 * mp + 2) / 5 + 1
        let m = mp + (mp < 10 ? 3 : -9)
        return TemporalISODate(year: Int(y + (m <= 2 ? 1 : 0)), month: Int(m), day: Int(d))
    }

    static func isoDateToEpochNanoseconds(_ dateTime: TemporalISODateTime) -> Int128 {
        let days = Int128(isoDateToEpochDays(dateTime.date))
        return days * nsPerDay + dateTime.time.totalNanoseconds
    }

    static func epochNanosecondsToISODateTime(_ ns: Int128) -> TemporalISODateTime {
        var days = ns / nsPerDay
        var rem = ns % nsPerDay
        if rem < 0 {
            days -= 1
            rem += nsPerDay
        }
        let date = epochDaysToISODate(Int64(days))
        let time = nanosecondsToISOTime(rem)
        return TemporalISODateTime(date: date, time: time)
    }

    static func nanosecondsToISOTime(_ nsInDay: Int128) -> TemporalISOTime {
        var r = Int64(nsInDay)
        let nanosecond = Int(r % 1_000)
        r /= 1_000
        let microsecond = Int(r % 1_000)
        r /= 1_000
        let millisecond = Int(r % 1_000)
        r /= 1_000
        let second = Int(r % 60)
        r /= 60
        let minute = Int(r % 60)
        r /= 60
        let hour = Int(r)
        return TemporalISOTime(
            hour: hour,
            minute: minute,
            second: second,
            millisecond: millisecond,
            microsecond: microsecond,
            nanosecond: nanosecond
        )
    }

    static func isValidISODate(year: Int, month: Int, day: Int) -> Bool {
        guard (1...12).contains(month), day >= 1 else { return false }
        return day <= isoDaysInMonth(year: year, month: month)
    }

    static func isValidISOTime(_ time: TemporalISOTime) -> Bool {
        (0...23).contains(time.hour)
            && (0...59).contains(time.minute)
            && (0...59).contains(time.second)
            && (0...999).contains(time.millisecond)
            && (0...999).contains(time.microsecond)
            && (0...999).contains(time.nanosecond)
    }

    static func isoDateWithinLimits(_ date: TemporalISODate) -> Bool {
        guard (-271821...275760).contains(date.year) else { return false }
        let days = isoDateToEpochDays(date)
        return days >= minEpochDays - 1 && days <= maxEpochDays
    }

    static func isoDateTimeWithinLimits(_ dt: TemporalISODateTime) -> Bool {
        guard isoDateWithinLimits(dt.date) else { return false }
        let ns = isoDateToEpochNanoseconds(dt)
        return ns > minEpochNanoseconds - nsPerDay && ns < maxEpochNanoseconds + nsPerDay
    }

    static func isoYearMonthWithinLimits(year: Int, month: Int) -> Bool {
        guard (-271821...275760).contains(year) else { return false }
        let total = Int64(year) * 12 + Int64(month - 1)
        let minYM: Int64 = -271_821 * 12 + 3
        let maxYM: Int64 = 275_760 * 12 + 8
        return total >= minYM && total <= maxYM
    }

    /// ISO 8601 day of week: 1 = Monday ... 7 = Sunday.
    static func isoDayOfWeek(_ date: TemporalISODate) -> Int {
        let days = isoDateToEpochDays(date)
        let raw = (days + 3) % 7
        return Int(raw < 0 ? raw + 7 : raw) + 1
    }

    /// ISO 8601 day of year: 1 ... 365/366.
    static func isoDayOfYear(_ date: TemporalISODate) -> Int {
        var total = date.day
        for m in 1..<date.month {
            total += isoDaysInMonth(year: date.year, month: m)
        }
        return total
    }

    /// ISO 8601 week of year (1...53) and week-numbering year.
    static func isoWeekOfYear(_ date: TemporalISODate) -> (week: Int, year: Int) {
        let doy = isoDayOfYear(date)
        let dow = isoDayOfWeek(date)
        let raw = (doy - dow + 10) / 7
        if raw < 1 {
            let prevYear = date.year - 1
            let prevLast = TemporalISODate(year: prevYear, month: 12, day: 31)
            return (isoWeekOfYear(prevLast).week, prevYear)
        }
        if raw == 53 {
            let dec31 = TemporalISODate(year: date.year, month: 12, day: 31)
            let dec31Dow = isoDayOfWeek(dec31)
            if dec31Dow < 4 {
                return (1, date.year + 1)
            }
        }
        return (raw, date.year)
    }

    static func balanceISODate(year: Int, month: Int, day: Int) -> TemporalISODate {
        var y = year
        var m = month
        if m > 12 || m < 1 {
            let zeroBased = m - 1
            var dy = zeroBased / 12
            var rem = zeroBased % 12
            if rem < 0 {
                dy -= 1
                rem += 12
            }
            y += dy
            m = rem + 1
        }
        let days = isoDateToEpochDays(year: y, month: m, day: 1) + Int64(day - 1)
        return epochDaysToISODate(days)
    }

    static func balanceISOTime(
        hour: Int128,
        minute: Int128,
        second: Int128,
        millisecond: Int128,
        microsecond: Int128,
        nanosecond: Int128
    ) -> (days: Int64, time: TemporalISOTime) {
        var total = hour * nsPerHour
        total += minute * nsPerMinute
        total += second * nsPerSecond
        total += millisecond * nsPerMillisecond
        total += microsecond * nsPerMicrosecond
        total += nanosecond
        var days = total / nsPerDay
        var rem = total % nsPerDay
        if rem < 0 {
            days -= 1
            rem += nsPerDay
        }
        return (Int64(days), nanosecondsToISOTime(rem))
    }

    static func addDays(_ date: TemporalISODate, _ days: Int64) -> TemporalISODate {
        epochDaysToISODate(isoDateToEpochDays(date) + days)
    }

    static func regulateISODate(
        year: Int,
        month: Int,
        day: Int,
        overflow: TemporalOverflow
    ) throws -> TemporalISODate {
        switch overflow {
        case .reject:
            guard isValidISODate(year: year, month: month, day: day) else {
                throw JSError.range("invalid ISO date \(year)-\(month)-\(day)")
            }
            return TemporalISODate(year: year, month: month, day: day)
        case .constrain:
            let clampedMonth = max(1, min(12, month))
            let maxDay = isoDaysInMonth(year: year, month: clampedMonth)
            let clampedDay = max(1, min(maxDay, day))
            return TemporalISODate(year: year, month: clampedMonth, day: clampedDay)
        }
    }

    static func regulateISOTime(
        hour: Int,
        minute: Int,
        second: Int,
        millisecond: Int,
        microsecond: Int,
        nanosecond: Int,
        overflow: TemporalOverflow
    ) throws -> TemporalISOTime {
        let time = TemporalISOTime(
            hour: hour,
            minute: minute,
            second: second,
            millisecond: millisecond,
            microsecond: microsecond,
            nanosecond: nanosecond
        )
        switch overflow {
        case .reject:
            guard isValidISOTime(time) else {
                throw JSError.range("invalid ISO time")
            }
            return time
        case .constrain:
            return TemporalISOTime(
                hour: max(0, min(23, hour)),
                minute: max(0, min(59, minute)),
                second: max(0, min(59, second)),
                millisecond: max(0, min(999, millisecond)),
                microsecond: max(0, min(999, microsecond)),
                nanosecond: max(0, min(999, nanosecond))
            )
        }
    }

    /// Exact rounding of an `Int128` value to a positive `increment` using `RoundNumberToIncrementAsIfPositive`
    /// (used for `Instant.round`, `ZonedDateTime.round`, `PlainTime.round`, `PlainDateTime.round`, and `toString`).
    static func roundInt128AsIfPositive(
        _ value: Int128,
        increment: Int128,
        mode: TemporalRoundingMode
    ) -> Int128 {
        let mapped: TemporalRoundingMode =
            switch mode {
            case .trunc: .floor
            case .expand: .ceil
            case .halfTrunc: .halfFloor
            case .halfExpand: .halfCeil
            default: mode
            }
        return roundInt128(value, increment: increment, mode: mapped)
    }

    /// Exact rounding of an `Int128` value to a positive `increment` using any of the 9 Temporal rounding modes.
    static func roundInt128(_ value: Int128, increment: Int128, mode: TemporalRoundingMode) -> Int128 {
        precondition(increment > 0)
        if increment == 1 { return value }
        let q = value / increment
        let r = value % increment
        if r == 0 { return value }
        let absR = r < 0 ? -r : r
        let isNegative = value < 0
        let truncated = q * increment
        let expanded = isNegative ? truncated - increment : truncated + increment
        let twice = absR * 2

        switch mode {
        case .trunc:
            return truncated
        case .expand:
            return expanded
        case .floor:
            return isNegative ? expanded : truncated
        case .ceil:
            return isNegative ? truncated : expanded
        case .halfTrunc:
            return twice > increment ? expanded : truncated
        case .halfExpand:
            return twice >= increment ? expanded : truncated
        case .halfFloor:
            if twice > increment { return expanded }
            if twice < increment { return truncated }
            return isNegative ? expanded : truncated
        case .halfCeil:
            if twice > increment { return expanded }
            if twice < increment { return truncated }
            return isNegative ? truncated : expanded
        case .halfEven:
            if twice > increment { return expanded }
            if twice < increment { return truncated }
            return q % 2 == 0 ? truncated : expanded
        }
    }

    /// Round the rational value once, to nearest binary64 with ties to even.
    /// Each operand fits in the Temporal duration range. The scaled quotient
    /// needs 53 bits and the divisor is at most a calendar year in nanoseconds.
    static func divide(_ numerator: Int128, by denominator: Int128) -> Double {
        if numerator == 0 { return 0 }
        var n = numerator.magnitude
        var d = denominator.magnitude
        var exponent = d.leadingZeroBitCount - n.leadingZeroBitCount
        if exponent >= 0 ? n < (d << exponent) : (n << -exponent) < d { exponent -= 1 }
        if exponent < 52 { n <<= 52 - exponent } else { d <<= exponent - 52 }
        var (q, r) = n.quotientAndRemainder(dividingBy: d)
        if r * 2 > d || (r * 2 == d && q % 2 == 1) { q += 1 }
        return Double(sign: numerator < 0 ? .minus : .plus, exponent: exponent - 52, significand: Double(q))
    }

    /// Checks whether a `Duration` record satisfies Temporal `IsValidDuration`.
    static func isValidDuration(_ d: TemporalDurationRecord) -> Bool {
        let fields = [
            d.years, d.months, d.weeks, d.days, d.hours, d.minutes, d.seconds, d.milliseconds,
            d.microseconds, d.nanoseconds,
        ]
        var sign = 0
        for v in fields {
            guard v.isFinite, v.rounded(.towardZero) == v else { return false }
            if v != 0 {
                let s = v < 0 ? -1 : 1
                if sign == 0 {
                    sign = s
                } else if sign != s {
                    return false
                }
            }
        }
        guard abs(d.years) <= maxDateDurationValue,
            abs(d.months) <= maxDateDurationValue,
            abs(d.weeks) <= maxDateDurationValue
        else { return false }

        // Bound individual components before converting to Int128. A valid duration
        // has one sign, so no component can exceed the total in its own unit.
        let limit = Double(maxTimeDurationNanoseconds)
        guard abs(d.days) <= limit / Double(nsPerDay), abs(d.hours) <= limit / Double(nsPerHour),
            abs(d.minutes) <= limit / Double(nsPerMinute), abs(d.seconds) <= limit / Double(nsPerSecond),
            abs(d.milliseconds) <= limit / 1_000_000, abs(d.microseconds) <= limit / 1_000,
            abs(d.nanoseconds) <= limit
        else { return false }
        return abs(d.totalDayAndTimeNanoseconds) <= maxTimeDurationNanoseconds
    }

    /// Formats a signed year in ISO 8601 / Temporal format (`YYYY` for 0...9999, `±YYYYYY` otherwise).
    static func formatYear(_ year: Int) -> String {
        if (0...9999).contains(year) {
            return pad(year, width: 4)
        }
        return (year < 0 ? "-" : "+") + pad(abs(year), width: 6)
    }

    static func pad(_ value: Int, width: Int) -> String {
        let text = String(abs(value))
        if text.count >= width { return text }
        return String(repeating: "0", count: width - text.count) + text
    }

    /// Formats subsecond digits (`millisecond`, `microsecond`, `nanosecond`) according to `fractionalSecondDigits`.
    /// `nil` means `"auto"` (trim trailing zeros); `-1` means `"minute"` (omit seconds entirely).
    static func formatTime(
        _ time: TemporalISOTime,
        fractionalSecondDigits: Int? = nil,
        omitSeconds: Bool = false
    ) -> String {
        let hm = "\(pad(time.hour, width: 2)):\(pad(time.minute, width: 2))"
        if omitSeconds { return hm }
        let base = "\(hm):\(pad(time.second, width: 2))"
        let frac =
            pad(time.millisecond, width: 3) + pad(time.microsecond, width: 3)
            + pad(time.nanosecond, width: 3)
        if let digits = fractionalSecondDigits {
            guard digits > 0 else { return base }
            return base + "." + String(frac.prefix(digits))
        }
        var trimmed = frac
        while trimmed.last == "0" { trimmed.removeLast() }
        return trimmed.isEmpty ? base : base + "." + trimmed
    }

    static func formatOffset(nanoseconds: Int64) -> String {
        let sign = nanoseconds < 0 ? "-" : "+"
        var r = abs(nanoseconds)
        let ns = r % 1_000_000_000
        r /= 1_000_000_000
        let sec = r % 60
        r /= 60
        let min = r % 60
        let hour = r / 60
        var out = "\(sign)\(pad(Int(hour), width: 2)):\(pad(Int(min), width: 2))"
        if sec != 0 || ns != 0 {
            out += ":\(pad(Int(sec), width: 2))"
            if ns != 0 {
                var frac = pad(Int(ns), width: 9)
                while frac.last == "0" { frac.removeLast() }
                out += "." + frac
            }
        }
        return out
    }
}
