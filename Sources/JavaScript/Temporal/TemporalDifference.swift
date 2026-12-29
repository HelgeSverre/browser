// Temporal calendar arithmetic works in two spaces: local dates for calendar
// units, and exact elapsed nanoseconds for time. Keep the two separate until
// the requested smallest unit determines which boundaries to round against.
extension TemporalRelativeTo {
    var isZoned: Bool {
        if case .zoned = self { return true }
        return false
    }

    func localTime(at epoch: Int128) -> TemporalISODateTime {
        switch self {
        case .plain: TemporalMath.epochNanosecondsToISODateTime(epoch)
        case .zoned(_, let zone, _): TemporalTimeZone.isoDateTime(for: zone, at: epoch)
        }
    }

    func epoch(on date: TemporalISODate) throws -> Int128 {
        let local = TemporalISODateTime(date: date, time: time)
        switch self {
        case .plain: return TemporalMath.isoDateToEpochNanoseconds(local)
        case .zoned(_, let zone, _):
            return try TemporalTimeZone.checkedEpoch(
                TemporalTimeZone.disambiguate(
                    dateTime: local,
                    timeZoneId: zone,
                    disambiguation: .compatible
                )
            )
        }
    }
}

extension JSInterpreter {
    /// Find the last whole calendar date in the direction of travel. Crossing
    /// a gap can put the starting wall time past the destination a second time.
    private func temporalDifferenceParts(
        from start: TemporalRelativeTo,
        to end: Int128,
        largest: TemporalUnit
    ) throws -> (date: TemporalDurationRecord, remainder: Int128) {
        let origin = temporalRelativeStartNanoseconds(start)
        let target = start.localTime(at: end)
        if start.date == target.date { return (.zero, end - origin) }
        let direction: Int64 = end < origin ? -1 : 1
        var date = target.date
        if direction > 0 ? target.time < start.time : target.time > start.time {
            date = TemporalMath.addDays(date, -direction)
        }
        var anchor = try start.epoch(on: date)
        while direction > 0 ? anchor > end : anchor < end {
            date = TemporalMath.addDays(date, -direction)
            anchor = try start.epoch(on: date)
        }
        let parts = try TemporalCalendar.differenceDate(
            from: start.date,
            to: date,
            calendar: start.calendar,
            largestUnit: largest
        )
        return (parts, end - anchor)
    }

    /// ComputeNudgeWindow preserves units larger than the one being rounded.
    /// Both bounds must be representable, even when truncation selects the first.
    private func temporalCalendarWindow(
        from start: TemporalRelativeTo,
        to end: Int128,
        parts: TemporalDurationRecord,
        unit: TemporalUnit,
        increment: Int
    ) throws -> (
        lower: TemporalDurationRecord, upper: TemporalDurationRecord, numerator: Int128, span: Int128
    ) {
        let sign: Int128 = end < temporalRelativeStartNanoseconds(start) ? -1 : 1
        let step = Int128(increment)
        var lower = parts
        if unit == .week { lower.weeks += (lower.days / 7).rounded(.towardZero) }
        for smaller in [TemporalUnit.day, .week, .month] where smaller < unit {
            lower.set(0, for: smaller)
        }
        var count = Int128(lower.value(for: unit)) / step * step
        lower.set(Double(count), for: unit)
        var a = try temporalAddDurationToRelative(start, lower)
        var upper = lower
        count += sign * step
        upper.set(Double(count), for: unit)
        var b = try temporalAddDurationToRelative(start, upper)
        // Constraining a month at its last day can move the window by one.
        if sign > 0 ? end > b : end < b {
            lower = upper
            a = b
            count += sign * step
            upper.set(Double(count), for: unit)
            b = try temporalAddDurationToRelative(start, upper)
        }
        let width = abs(b - a)
        guard width > 0 else { throw JSError.range("empty calendar interval") }
        let numerator = Int128(lower.value(for: unit)) * width + (end - a) * step
        return (lower, upper, numerator, width)
    }

    func temporalTotal(from start: TemporalRelativeTo, to end: Int128, unit: TemporalUnit) throws -> Double {
        let origin = temporalRelativeStartNanoseconds(start)
        if let size = unit.nanoseconds, unit.isTimeUnit || !start.isZoned {
            return TemporalMath.divide(end - origin, by: size)
        }
        let parts = try temporalDifferenceParts(from: start, to: end, largest: unit)
        let window = try temporalCalendarWindow(
            from: start,
            to: end,
            parts: parts.date,
            unit: unit,
            increment: 1
        )
        return TemporalMath.divide(window.numerator, by: window.span)
    }

    func temporalDifference(
        from start: TemporalRelativeTo,
        to end: Int128,
        largest: TemporalUnit,
        smallest: TemporalUnit,
        increment: Int,
        mode: TemporalRoundingMode
    ) throws -> TemporalDurationRecord {
        let origin = temporalRelativeStartNanoseconds(start)
        if largest.isTimeUnit || (largest == .day && !start.isZoned) {
            guard let size = smallest.nanoseconds else { throw JSError.range("invalid time unit") }
            let ns = TemporalMath.roundInt128(end - origin, increment: size * Int128(increment), mode: mode)
            return temporalDurationFromNanoseconds(ns, largestUnit: largest)
        }
        let direction: Int64 = end < origin ? -1 : 1
        let (date, remainder) = try temporalDifferenceParts(from: start, to: end, largest: largest)
        var result = date
        var expanded = false
        var roundedEnd = end
        if smallest > .day || (start.isZoned && smallest == .day) {
            let window = try temporalCalendarWindow(
                from: start,
                to: end,
                parts: date,
                unit: smallest,
                increment: increment
            )
            let count =
                TemporalMath.roundInt128(
                    window.numerator,
                    increment: window.span * Int128(increment),
                    mode: mode
                ) / window.span
            expanded = count == Int128(window.upper.value(for: smallest))
            result = expanded ? window.upper : window.lower
            if expanded { roundedEnd = try temporalAddDurationToRelative(start, result) }
        } else {
            guard let size = smallest.nanoseconds else { throw JSError.range("invalid time unit") }
            let step = size * Int128(increment)
            var time: Int128
            if start.isZoned {
                time = remainder
                if step != 1 {
                    let anchor = end - remainder
                    let nextDate = TemporalMath.addDays(start.localTime(at: anchor).date, direction)
                    let next = try start.epoch(on: nextDate)
                    time = TemporalMath.roundInt128(time, increment: step, mode: mode)
                    let excess = time - (next - anchor)
                    if direction > 0 ? excess >= 0 : excess <= 0 {
                        expanded = true
                        result.days += Double(direction)
                        time = TemporalMath.roundInt128(excess, increment: step, mode: mode)
                        roundedEnd = next + time
                    }
                }
            } else {
                let unrounded = Int128(date.days) * TemporalMath.nsPerDay + remainder
                let rounded = TemporalMath.roundInt128(unrounded, increment: step, mode: mode)
                roundedEnd += rounded - unrounded
                result.days = Double(rounded / TemporalMath.nsPerDay)
                time = rounded % TemporalMath.nsPerDay
                expanded = abs(result.days) > abs(date.days)
            }
            let clock = temporalDurationFromNanoseconds(time, largestUnit: .hour)
            for unit in TemporalUnit.allCases where unit.isTimeUnit {
                result.set(clock.value(for: unit), for: unit)
            }
        }

        // Carry only on expansion, and never turn a rounded week into months.
        if expanded && smallest != .week {
            for unit in [TemporalUnit.week, .month, .year] where unit > smallest && unit <= largest {
                if unit == .week && largest != .week { continue }
                var candidate = result
                for smaller in TemporalUnit.allCases where smaller < unit { candidate.set(0, for: smaller) }
                candidate.set(candidate.value(for: unit) + Double(direction), for: unit)
                let boundary = try temporalAddDurationToRelative(start, candidate)
                if direction > 0 ? boundary > roundedEnd : boundary < roundedEnd { break }
                result = candidate
            }
        }
        return result
    }
}
