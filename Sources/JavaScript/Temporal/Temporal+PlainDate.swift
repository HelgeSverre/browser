import Foundation

extension JSInterpreter {
    func makeTemporalPlainDate(
        _ date: TemporalISODate,
        calendar: String = "iso8601",
        prototype: JSObject? = nil
    ) throws -> JSObject {
        guard TemporalMath.isoDateWithinLimits(date) else {
            throw JSError.range("Temporal.PlainDate out of valid range")
        }
        let object = makeObject(prototype: prototype ?? temporalPlainDatePrototype)
        object.temporal = JSTemporalRecord(.plainDate(date, calendar: calendar))
        return object
    }

    func requireTemporalPlainDate(_ value: JSValue, _ operation: String) throws -> (
        date: TemporalISODate, calendar: String
    ) {
        guard case .object(let object) = value, let record = object.temporal,
            case .plainDate(let date, let calendar) = record.payload
        else {
            throw JSError.type("\(operation) requires a Temporal.PlainDate")
        }
        return (date, calendar)
    }

    func toTemporalPlainDate(_ value: JSValue, options optionsArg: JSValue = .undefined) throws -> (
        date: TemporalISODate, calendar: String
    ) {
        func overflow() throws -> TemporalOverflow {
            try temporalOverflowOption(temporalOptionsObject(optionsArg))
        }
        if case .object(let object) = value {
            if let record = object.temporal {
                switch record.payload {
                case .plainDate(let date, let cal):
                    _ = try overflow()
                    return (date, cal)
                case .plainDateTime(let dt, let cal):
                    _ = try overflow()
                    return (dt.date, cal)
                case .zonedDateTime(let ns, let tz, let cal):
                    _ = try overflow()
                    return (TemporalTimeZone.isoDateTime(for: tz, at: ns).date, cal)
                default:
                    break
                }
            }
            let fields = try temporalFields(object, .date)
            let policy = try overflow()
            return (try fields.date(policy, kind: .date), fields.calendar)
        }
        let text = try temporalStringArg(value, "Temporal.PlainDate.from")
        let parsed = try TemporalParser.parseDateTimeString(text)
        guard let date = parsed.date, !parsed.isYearMonthOnly, !parsed.isMonthDayOnly,
            !parsed.hasTimeZoneUTCDesignator
        else {
            throw JSError.range("invalid Temporal.PlainDate string '\(text)'")
        }
        let calendar = try parsed.calendar.map { try TemporalCalendar.canonicalize($0) } ?? "iso8601"
        guard TemporalMath.isoDateWithinLimits(date) else {
            throw JSError.range("Temporal.PlainDate out of valid range")
        }
        _ = try overflow()
        return (date, calendar)
    }

    func installTemporalDateGetters(
        on prototype: JSObject,
        read: @escaping (JSInterpreter, JSValue, String) throws -> (date: TemporalISODate, calendar: String)
    ) {
        defineTemporalGetter(prototype, "calendarId") { interpreter, this in
            .string(try read(interpreter, this, "calendarId").calendar)
        }
        defineTemporalGetter(prototype, "era") { interpreter, this in
            let (date, cal) = try read(interpreter, this, "era")
            return try TemporalCalendar.isoToCalendarDate(date, calendar: cal).era.map { .string($0) }
                ?? .undefined
        }
        defineTemporalGetter(prototype, "eraYear") { interpreter, this in
            let (date, cal) = try read(interpreter, this, "eraYear")
            return try TemporalCalendar.isoToCalendarDate(date, calendar: cal).eraYear.map {
                .number(Double($0))
            }
                ?? .undefined
        }
        let intGetters: [(String, (TemporalCalendarDate) -> Int)] = [
            ("year", \.year), ("month", \.month), ("day", \.day),
            ("dayOfWeek", \.dayOfWeek), ("dayOfYear", \.dayOfYear),
            ("daysInWeek", \.daysInWeek), ("daysInMonth", \.daysInMonth),
            ("daysInYear", \.daysInYear), ("monthsInYear", \.monthsInYear),
        ]
        for (name, field) in intGetters {
            defineTemporalGetter(prototype, name) { interpreter, this in
                let (date, cal) = try read(interpreter, this, name)
                return .number(Double(field(try TemporalCalendar.isoToCalendarDate(date, calendar: cal))))
            }
        }
        defineTemporalGetter(prototype, "monthCode") { interpreter, this in
            let (date, cal) = try read(interpreter, this, "monthCode")
            return .string(try TemporalCalendar.isoToCalendarDate(date, calendar: cal).monthCode)
        }
        defineTemporalGetter(prototype, "weekOfYear") { interpreter, this in
            let (date, cal) = try read(interpreter, this, "weekOfYear")
            return try TemporalCalendar.isoToCalendarDate(date, calendar: cal).weekOfYear.map {
                .number(Double($0))
            } ?? .undefined
        }
        defineTemporalGetter(prototype, "yearOfWeek") { interpreter, this in
            let (date, cal) = try read(interpreter, this, "yearOfWeek")
            return try TemporalCalendar.isoToCalendarDate(date, calendar: cal).yearOfWeek.map {
                .number(Double($0))
            } ?? .undefined
        }
        defineTemporalGetter(prototype, "inLeapYear") { interpreter, this in
            let (date, cal) = try read(interpreter, this, "inLeapYear")
            return .boolean(try TemporalCalendar.isoToCalendarDate(date, calendar: cal).inLeapYear)
        }
    }

    func installTemporalPlainDate(on namespace: JSObject) {
        let prototype = temporalPlainDatePrototype
        defineTag(prototype, "Temporal.PlainDate")
        let ctor = constructor("PlainDate", 3, prototype: prototype, on: namespace) {
            interpreter,
            _,
            arguments,
            newTarget in
            guard let newTarget else {
                throw JSError.type("Temporal.PlainDate must be called with new")
            }
            let year = try interpreter.temporalIntegerWithTruncation(arguments.at(0), "year")
            let month = try interpreter.temporalIntegerWithTruncation(arguments.at(1), "month")
            let day = try interpreter.temporalIntegerWithTruncation(arguments.at(2), "day")
            let calArg = arguments.at(3)
            let calendar: String
            if case .undefined = calArg {
                calendar = "iso8601"
            } else {
                calendar = try TemporalCalendar.canonicalize(
                    try interpreter.temporalStringArg(calArg, "calendar")
                )
            }
            let date = try TemporalMath.regulateISODate(year: year, month: month, day: day, overflow: .reject)
            let instanceProto = try interpreter.prototype(forNew: newTarget, default: prototype)
            return .object(
                try interpreter.makeTemporalPlainDate(date, calendar: calendar, prototype: instanceProto)
            )
        }

        method(ctor, "from", 1) { interpreter, _, arguments, _ in
            let (date, cal) = try interpreter.toTemporalPlainDate(arguments.at(0), options: arguments.at(1))
            return .object(try interpreter.makeTemporalPlainDate(date, calendar: cal))
        }
        method(ctor, "compare", 2) { interpreter, _, arguments, _ in
            let a = try interpreter.toTemporalPlainDate(arguments.at(0)).date
            let b = try interpreter.toTemporalPlainDate(arguments.at(1)).date
            return .number(a < b ? -1 : a > b ? 1 : 0)
        }

        installTemporalDateGetters(on: prototype) { interpreter, this, name in
            try interpreter.requireTemporalPlainDate(this, name)
        }

        method(prototype, "toPlainYearMonth", 0) { interpreter, this, _, _ in
            let (date, cal) = try interpreter.requireTemporalPlainDate(
                this,
                "Temporal.PlainDate.prototype.toPlainYearMonth"
            )
            return .object(
                try interpreter.makeTemporalPlainYearMonth(
                    TemporalCalendar.firstOfMonth(date, calendar: cal),
                    calendar: cal
                )
            )
        }
        method(prototype, "toPlainMonthDay", 0) { interpreter, this, _, _ in
            let (date, cal) = try interpreter.requireTemporalPlainDate(
                this,
                "Temporal.PlainDate.prototype.toPlainMonthDay"
            )
            return .object(
                try interpreter.makeTemporalPlainMonthDay(
                    TemporalCalendar.monthDayReference(date, calendar: cal),
                    calendar: cal
                )
            )
        }
        method(prototype, "with", 1) { interpreter, this, arguments, _ in
            let (date, cal) = try interpreter.requireTemporalPlainDate(
                this,
                "Temporal.PlainDate.prototype.with"
            )
            let like = try interpreter.requireObject(arguments.at(0), "Temporal.PlainDate.prototype.with")
            let fields = try interpreter.temporalFields(like, .date, replacing: cal)
            let overflow = try interpreter.temporalOverflowOption(
                interpreter.temporalOptionsObject(arguments.at(1))
            )
            let resolved = try fields.date(overflow, base: date, kind: .date)
            return .object(try interpreter.makeTemporalPlainDate(resolved, calendar: cal))
        }
        method(prototype, "withCalendar", 1) { interpreter, this, arguments, _ in
            let (date, _) = try interpreter.requireTemporalPlainDate(
                this,
                "Temporal.PlainDate.prototype.withCalendar"
            )
            let cal = try interpreter.toTemporalCalendarIdentifier(arguments.at(0))
            return .object(try interpreter.makeTemporalPlainDate(date, calendar: cal))
        }
        for operation in ["add", "subtract"] {
            method(prototype, operation, 1) { interpreter, this, arguments, _ in
                let (date, cal) = try interpreter.requireTemporalPlainDate(
                    this,
                    "Temporal.PlainDate.prototype.\(operation)"
                )
                let duration = try interpreter.toTemporalDuration(arguments.at(0))
                let d = operation == "add" ? duration : duration.negated()
                let options = try interpreter.temporalOptionsObject(arguments.at(1))
                let overflow = try interpreter.temporalOverflowOption(options)
                let extraDays = Int64(d.timeDurationNanoseconds / TemporalMath.nsPerDay)
                let result = try TemporalCalendar.addDate(
                    date,
                    calendar: cal,
                    years: Int64(d.years),
                    months: Int64(d.months),
                    weeks: Int64(d.weeks),
                    days: Int64(d.days) + extraDays,
                    overflow: overflow
                )
                return .object(try interpreter.makeTemporalPlainDate(result, calendar: cal))
            }
        }
        method(prototype, "until", 1) { interpreter, this, arguments, _ in
            try interpreter.differenceTemporalPlainDate(false, this, arguments.at(0), arguments.at(1))
        }
        method(prototype, "since", 1) { interpreter, this, arguments, _ in
            try interpreter.differenceTemporalPlainDate(true, this, arguments.at(0), arguments.at(1))
        }
        method(prototype, "equals", 1) { interpreter, this, arguments, _ in
            let (d1, cal1) = try interpreter.requireTemporalPlainDate(
                this,
                "Temporal.PlainDate.prototype.equals"
            )
            let (d2, cal2) = try interpreter.toTemporalPlainDate(arguments.at(0))
            return .boolean(d1 == d2 && cal1 == cal2)
        }
        method(prototype, "toPlainDateTime", 0) { interpreter, this, arguments, _ in
            let (date, cal) = try interpreter.requireTemporalPlainDate(
                this,
                "Temporal.PlainDate.prototype.toPlainDateTime"
            )
            let time: TemporalISOTime
            if case .undefined = arguments.at(0) {
                time = .midnight
            } else {
                time = try interpreter.toTemporalPlainTime(arguments.at(0))
            }
            return .object(
                try interpreter.makeTemporalPlainDateTime(
                    TemporalISODateTime(date: date, time: time),
                    calendar: cal
                )
            )
        }
        method(prototype, "toZonedDateTime", 1) { interpreter, this, arguments, _ in
            let (date, cal) = try interpreter.requireTemporalPlainDate(
                this,
                "Temporal.PlainDate.prototype.toZonedDateTime"
            )
            let tzId: String
            let time: TemporalISOTime?
            if case .object(let object) = arguments.at(0), object.temporal == nil {
                tzId = try interpreter.toTemporalTimeZoneIdentifier(try interpreter.get(object, "timeZone"))
                let rawTime = try interpreter.get(object, "plainTime")
                if case .undefined = rawTime {
                    time = nil
                } else {
                    time = try interpreter.toTemporalPlainTime(rawTime)
                }
            } else {
                tzId = try interpreter.toTemporalTimeZoneIdentifier(arguments.at(0))
                time = nil
            }
            let epochNS: Int128
            if let time {
                epochNS = try TemporalTimeZone.disambiguate(
                    dateTime: TemporalISODateTime(date: date, time: time),
                    timeZoneId: tzId,
                    disambiguation: .compatible
                )
            } else {
                epochNS = try TemporalTimeZone.startOfDay(date: date, timeZoneId: tzId)
            }
            return .object(
                try interpreter.makeTemporalZonedDateTime(
                    epochNanoseconds: epochNS,
                    timeZone: tzId,
                    calendar: cal
                )
            )
        }
        method(prototype, "toString", 0) { interpreter, this, arguments, _ in
            let (date, cal) = try interpreter.requireTemporalPlainDate(
                this,
                "Temporal.PlainDate.prototype.toString"
            )
            let options = try interpreter.temporalOptionsObject(arguments.at(0))
            let showCal = try interpreter.temporalShowCalendarOption(options)
            let base =
                "\(TemporalMath.formatYear(date.year))-\(TemporalMath.pad(date.month, width: 2))-\(TemporalMath.pad(date.day, width: 2))"
            return .string(base + TemporalCalendar.formatCalendarAnnotation(cal, show: showCal))
        }
        method(prototype, "toJSON", 0) { interpreter, this, _, _ in
            let (date, cal) = try interpreter.requireTemporalPlainDate(
                this,
                "Temporal.PlainDate.prototype.toJSON"
            )
            let base =
                "\(TemporalMath.formatYear(date.year))-\(TemporalMath.pad(date.month, width: 2))-\(TemporalMath.pad(date.day, width: 2))"
            return .string(base + TemporalCalendar.formatCalendarAnnotation(cal, show: .auto))
        }
        method(prototype, "toLocaleString", 0) { interpreter, this, arguments, _ in
            let _ = try interpreter.requireTemporalPlainDate(
                this,
                "Temporal.PlainDate.prototype.toLocaleString"
            )
            return try interpreter.localizedTemporalDate(this, arguments, defaults: .date)
        }
        method(prototype, "valueOf", 0) { _, _, _, _ in
            throw JSError.type("cannot convert Temporal.PlainDate to a primitive value")
        }
    }

    private func differenceTemporalPlainDate(
        _ isSince: Bool,
        _ this: JSValue,
        _ otherArg: JSValue,
        _ optionsArg: JSValue
    ) throws
        -> JSValue
    {
        let name = "Temporal.PlainDate.prototype.\(isSince ? "since" : "until")"
        let (d1, cal1) = try requireTemporalPlainDate(this, name)
        let (d2, cal2) = try toTemporalPlainDate(otherArg)
        guard cal1 == cal2 else {
            throw JSError.range("cannot compute difference between dates with different calendars")
        }
        let options = try temporalOptionsObject(optionsArg)
        // Spec alphabetical read order: largestUnit, roundingIncrement, roundingMode, smallestUnit.
        let largest =
            try temporalUnitOption(options, "largestUnit", allowAuto: true, default: .auto) ?? .auto
        let increment = try temporalRoundingIncrementOption(options)
        let mode = try temporalRoundingModeOption(options, default: .trunc)
        let smallest =
            try temporalUnitOption(options, "smallestUnit", allowAuto: false, default: .day) ?? .day
        guard smallest.isDateUnit else {
            throw JSError.range("smallestUnit must be a date unit for PlainDate difference")
        }
        let resolvedLargest = largest == .auto ? max(.day, smallest) : largest
        guard resolvedLargest.isDateUnit, resolvedLargest >= smallest else {
            throw JSError.range("invalid largestUnit for PlainDate difference")
        }
        if d1 == d2 { return .object(try makeTemporalDuration(.zero)) }
        let relative = TemporalRelativeTo.plain(
            TemporalISODateTime(date: d1, time: .midnight),
            calendar: cal1
        )
        let destination = TemporalMath.isoDateToEpochNanoseconds(
            TemporalISODateTime(date: d2, time: .midnight)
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
