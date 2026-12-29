import Foundation

extension JSInterpreter {
    func makeTemporalPlainYearMonth(
        _ date: TemporalISODate,
        calendar: String = "iso8601",
        prototype: JSObject? = nil
    ) throws -> JSObject {
        guard TemporalMath.isoYearMonthWithinLimits(year: date.year, month: date.month) else {
            throw JSError.range("Temporal.PlainYearMonth out of valid range")
        }
        let object = makeObject(prototype: prototype ?? temporalPlainYearMonthPrototype)
        object.temporal = JSTemporalRecord(.plainYearMonth(date, calendar: calendar))
        return object
    }

    func requireTemporalPlainYearMonth(_ value: JSValue, _ operation: String) throws -> (
        date: TemporalISODate, calendar: String
    ) {
        guard case .object(let object) = value, let record = object.temporal,
            case .plainYearMonth(let date, let calendar) = record.payload
        else {
            throw JSError.type("\(operation) requires a Temporal.PlainYearMonth")
        }
        return (date, calendar)
    }

    func toTemporalPlainYearMonth(_ value: JSValue, options optionsArg: JSValue = .undefined) throws -> (
        date: TemporalISODate, calendar: String
    ) {
        func overflow() throws -> TemporalOverflow {
            try temporalOverflowOption(temporalOptionsObject(optionsArg))
        }
        if case .object(let object) = value {
            if let record = object.temporal, case .plainYearMonth(let date, let cal) = record.payload {
                _ = try overflow()
                return (date, cal)
            }
            let fields = try temporalFields(object, .yearMonth)
            let policy = try overflow()
            return (try fields.date(policy, kind: .yearMonth), fields.calendar)
        }
        let text = try temporalStringArg(value, "Temporal.PlainYearMonth.from")
        let parsed = try TemporalParser.parseDateTimeString(text)
        guard let date = parsed.date, !parsed.isMonthDayOnly, !parsed.hasTimeZoneUTCDesignator else {
            throw JSError.range("invalid Temporal.PlainYearMonth string '\(text)'")
        }
        let cal = try parsed.calendar.map { try TemporalCalendar.canonicalize($0) } ?? "iso8601"
        _ = try overflow()
        guard TemporalMath.isoYearMonthWithinLimits(year: date.year, month: date.month) else {
            throw JSError.range("year-month out of range")
        }
        if parsed.isYearMonthOnly && cal != "iso8601" {
            throw JSError.range("short date requires the ISO calendar")
        }
        let reference = try TemporalCalendar.firstOfMonth(date, calendar: cal)
        return (reference, cal)
    }

    func installTemporalPlainYearMonth(on namespace: JSObject) {
        let prototype = temporalPlainYearMonthPrototype
        defineTag(prototype, "Temporal.PlainYearMonth")
        let ctor = constructor("PlainYearMonth", 2, prototype: prototype, on: namespace) {
            interpreter,
            _,
            arguments,
            newTarget in
            guard let newTarget else {
                throw JSError.type("Temporal.PlainYearMonth must be called with new")
            }
            let year = try interpreter.temporalIntegerWithTruncation(arguments.at(0), "year")
            let month = try interpreter.temporalIntegerWithTruncation(arguments.at(1), "month")
            let calArg = arguments.at(2)
            let cal =
                if case .undefined = calArg {
                    "iso8601"
                } else {
                    try TemporalCalendar.canonicalize(try interpreter.temporalStringArg(calArg, "calendar"))
                }
            let refDay: Int
            if case .undefined = arguments.at(3) {
                refDay = 1
            } else {
                refDay = try interpreter.temporalIntegerWithTruncation(arguments.at(3), "referenceISODay")
            }
            let date = try TemporalMath.regulateISODate(
                year: year,
                month: month,
                day: refDay,
                overflow: .reject
            )
            let instanceProto = try interpreter.prototype(forNew: newTarget, default: prototype)
            return .object(
                try interpreter.makeTemporalPlainYearMonth(date, calendar: cal, prototype: instanceProto)
            )
        }

        method(ctor, "from", 1) { interpreter, _, arguments, _ in
            let (date, cal) = try interpreter.toTemporalPlainYearMonth(
                arguments.at(0),
                options: arguments.at(1)
            )
            return .object(try interpreter.makeTemporalPlainYearMonth(date, calendar: cal))
        }
        method(ctor, "compare", 2) { interpreter, _, arguments, _ in
            let a = try interpreter.toTemporalPlainYearMonth(arguments.at(0)).date
            let b = try interpreter.toTemporalPlainYearMonth(arguments.at(1)).date
            return .number(a < b ? -1 : a > b ? 1 : 0)
        }

        defineTemporalGetter(prototype, "calendarId") { interpreter, this in
            .string(try interpreter.requireTemporalPlainYearMonth(this, "calendarId").calendar)
        }
        defineTemporalGetter(prototype, "era") { interpreter, this in
            let (date, cal) = try interpreter.requireTemporalPlainYearMonth(this, "era")
            return try TemporalCalendar.isoToCalendarDate(date, calendar: cal).era.map { .string($0) }
                ?? .undefined
        }
        defineTemporalGetter(prototype, "eraYear") { interpreter, this in
            let (date, cal) = try interpreter.requireTemporalPlainYearMonth(this, "eraYear")
            return try TemporalCalendar.isoToCalendarDate(date, calendar: cal).eraYear.map {
                .number(Double($0))
            }
                ?? .undefined
        }
        for (name, field): (String, (TemporalCalendarDate) -> Int) in [
            ("year", \.year), ("month", \.month), ("daysInMonth", \.daysInMonth),
            ("daysInYear", \.daysInYear), ("monthsInYear", \.monthsInYear),
        ] {
            defineTemporalGetter(prototype, name) { interpreter, this in
                let (date, cal) = try interpreter.requireTemporalPlainYearMonth(this, name)
                return .number(Double(field(try TemporalCalendar.isoToCalendarDate(date, calendar: cal))))
            }
        }
        defineTemporalGetter(prototype, "monthCode") { interpreter, this in
            let (date, cal) = try interpreter.requireTemporalPlainYearMonth(this, "monthCode")
            return .string(try TemporalCalendar.isoToCalendarDate(date, calendar: cal).monthCode)
        }
        defineTemporalGetter(prototype, "inLeapYear") { interpreter, this in
            let (date, cal) = try interpreter.requireTemporalPlainYearMonth(this, "inLeapYear")
            return .boolean(try TemporalCalendar.isoToCalendarDate(date, calendar: cal).inLeapYear)
        }

        method(prototype, "with", 1) { interpreter, this, arguments, _ in
            let (date, cal) = try interpreter.requireTemporalPlainYearMonth(
                this,
                "Temporal.PlainYearMonth.prototype.with"
            )
            let like = try interpreter.requireObject(
                arguments.at(0),
                "Temporal.PlainYearMonth.prototype.with"
            )
            let fields = try interpreter.temporalFields(like, .yearMonth, replacing: cal)
            let overflow = try interpreter.temporalOverflowOption(
                interpreter.temporalOptionsObject(arguments.at(1))
            )
            let result = try fields.date(overflow, base: date, kind: .yearMonth)
            return .object(try interpreter.makeTemporalPlainYearMonth(result, calendar: cal))
        }
        for operation in ["add", "subtract"] {
            method(prototype, operation, 1) { interpreter, this, arguments, _ in
                let (date, cal) = try interpreter.requireTemporalPlainYearMonth(
                    this,
                    "Temporal.PlainYearMonth.prototype.\(operation)"
                )
                let duration = try interpreter.toTemporalDuration(arguments.at(0))
                let d = operation == "add" ? duration : duration.negated()
                let overflow = try interpreter.temporalOverflowOption(
                    try interpreter.temporalOptionsObject(arguments.at(1))
                )
                guard d.weeks == 0, d.days == 0, d.timeDurationNanoseconds == 0 else {
                    throw JSError.range("year-month arithmetic requires years and months")
                }
                let first = try TemporalCalendar.firstOfMonth(date, calendar: cal)
                guard TemporalMath.isoDateWithinLimits(first) else {
                    throw JSError.range("first day out of range")
                }
                let result = try TemporalCalendar.addDate(
                    first,
                    calendar: cal,
                    years: Int64(d.years),
                    months: Int64(d.months),
                    weeks: 0,
                    days: 0,
                    overflow: overflow
                )
                return .object(try interpreter.makeTemporalPlainYearMonth(result, calendar: cal))
            }
        }
        method(prototype, "until", 1) { interpreter, this, arguments, _ in
            try interpreter.differenceTemporalPlainYearMonth(false, this, arguments.at(0), arguments.at(1))
        }
        method(prototype, "since", 1) { interpreter, this, arguments, _ in
            try interpreter.differenceTemporalPlainYearMonth(true, this, arguments.at(0), arguments.at(1))
        }
        method(prototype, "equals", 1) { interpreter, this, arguments, _ in
            let (d1, cal1) = try interpreter.requireTemporalPlainYearMonth(
                this,
                "Temporal.PlainYearMonth.prototype.equals"
            )
            let (d2, cal2) = try interpreter.toTemporalPlainYearMonth(arguments.at(0))
            return .boolean(d1 == d2 && cal1 == cal2)
        }
        method(prototype, "toPlainDate", 1) { interpreter, this, arguments, _ in
            let (date, cal) = try interpreter.requireTemporalPlainYearMonth(
                this,
                "Temporal.PlainYearMonth.prototype.toPlainDate"
            )
            let fields = try interpreter.requireObject(
                arguments.at(0),
                "Temporal.PlainYearMonth.prototype.toPlainDate"
            )
            guard let day = try interpreter.temporalOptionalIntegerWithTruncation(fields, "day") else {
                throw JSError.type("toPlainDate requires a day field")
            }
            let cur = try TemporalCalendar.isoToCalendarDate(date, calendar: cal)
            let resolved = try TemporalCalendar.dateFromFields(
                calendar: cal,
                year: cur.year,
                month: cur.month,
                monthCode: nil,
                day: day,
                overflow: .constrain
            )
            return .object(try interpreter.makeTemporalPlainDate(resolved, calendar: cal))
        }
        method(prototype, "toString", 0) { interpreter, this, arguments, _ in
            let (date, cal) = try interpreter.requireTemporalPlainYearMonth(
                this,
                "Temporal.PlainYearMonth.prototype.toString"
            )
            let showCal = try interpreter.temporalShowCalendarOption(
                try interpreter.temporalOptionsObject(arguments.at(0))
            )
            let base = "\(TemporalMath.formatYear(date.year))-\(TemporalMath.pad(date.month, width: 2))"
            if cal == "iso8601" && (showCal == .auto || showCal == .never) {
                return .string(base)
            }
            return .string(
                "\(base)-\(TemporalMath.pad(date.day, width: 2))"
                    + TemporalCalendar.formatCalendarAnnotation(cal, show: showCal)
            )
        }
        method(prototype, "toJSON", 0) { interpreter, this, _, _ in
            let (date, cal) = try interpreter.requireTemporalPlainYearMonth(
                this,
                "Temporal.PlainYearMonth.prototype.toJSON"
            )
            let base = "\(TemporalMath.formatYear(date.year))-\(TemporalMath.pad(date.month, width: 2))"
            return .string(
                cal == "iso8601" ? base : "\(base)-\(TemporalMath.pad(date.day, width: 2))[u-ca=\(cal)]"
            )
        }
        method(prototype, "toLocaleString", 0) { interpreter, this, arguments, _ in
            let _ = try interpreter.requireTemporalPlainYearMonth(
                this,
                "Temporal.PlainYearMonth.prototype.toLocaleString"
            )
            return try interpreter.localizedTemporalDate(this, arguments, defaults: .yearMonth)
        }
        method(prototype, "valueOf", 0) { _, _, _, _ in
            throw JSError.type("cannot convert Temporal.PlainYearMonth to a primitive value")
        }
    }

    private func differenceTemporalPlainYearMonth(
        _ isSince: Bool,
        _ this: JSValue,
        _ otherArg: JSValue,
        _ optionsArg: JSValue
    ) throws -> JSValue {
        let name = "Temporal.PlainYearMonth.prototype.\(isSince ? "since" : "until")"
        let (d1, cal1) = try requireTemporalPlainYearMonth(this, name)
        let (d2, cal2) = try toTemporalPlainYearMonth(otherArg)
        guard cal1 == cal2 else {
            throw JSError.range("cannot compute difference between year-months with different calendars")
        }
        let options = try temporalOptionsObject(optionsArg)
        // Spec alphabetical read order: largestUnit, roundingIncrement, roundingMode, smallestUnit.
        let largest =
            try temporalUnitOption(options, "largestUnit", allowAuto: true, default: .auto) ?? .auto
        let increment = try temporalRoundingIncrementOption(options)
        let mode = try temporalRoundingModeOption(options, default: .trunc)
        let smallest =
            try temporalUnitOption(options, "smallestUnit", allowAuto: false, default: .month) ?? .month
        guard smallest == .year || smallest == .month else {
            throw JSError.range("smallestUnit must be 'year' or 'month' for PlainYearMonth difference")
        }
        let resolvedLargest = largest == .auto ? max(.year, smallest) : largest
        guard resolvedLargest == .year || resolvedLargest == .month, resolvedLargest >= smallest else {
            throw JSError.range("invalid largestUnit for PlainYearMonth difference")
        }
        if d1 == d2 { return .object(try makeTemporalDuration(.zero)) }
        let start = try TemporalCalendar.firstOfMonth(d1, calendar: cal1)
        let end = try TemporalCalendar.firstOfMonth(d2, calendar: cal1)
        guard TemporalMath.isoDateWithinLimits(start), TemporalMath.isoDateWithinLimits(end) else {
            throw JSError.range("first day out of range")
        }
        if smallest == .month && increment == 1 {
            let difference = try TemporalCalendar.differenceDate(
                from: start,
                to: end,
                calendar: cal1,
                largestUnit: resolvedLargest
            )
            return .object(try makeTemporalDuration(isSince ? difference.negated() : difference))
        }
        let relative = TemporalRelativeTo.plain(
            TemporalISODateTime(date: start, time: .midnight),
            calendar: cal1
        )
        let destination = TemporalMath.isoDateToEpochNanoseconds(
            TemporalISODateTime(date: end, time: .midnight)
        )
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
