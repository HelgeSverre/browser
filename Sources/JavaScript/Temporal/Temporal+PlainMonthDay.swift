import Foundation

extension JSInterpreter {
    func makeTemporalPlainMonthDay(
        _ date: TemporalISODate,
        calendar: String = "iso8601",
        prototype: JSObject? = nil
    ) throws -> JSObject {
        guard TemporalMath.isoDateWithinLimits(date),
            TemporalMath.isValidISODate(year: date.year, month: date.month, day: date.day)
        else {
            throw JSError.range("invalid Temporal.PlainMonthDay")
        }
        let object = makeObject(prototype: prototype ?? temporalPlainMonthDayPrototype)
        object.temporal = JSTemporalRecord(.plainMonthDay(date, calendar: calendar))
        return object
    }

    func requireTemporalPlainMonthDay(_ value: JSValue, _ operation: String) throws -> (
        date: TemporalISODate, calendar: String
    ) {
        guard case .object(let object) = value, let record = object.temporal,
            case .plainMonthDay(let date, let calendar) = record.payload
        else {
            throw JSError.type("\(operation) requires a Temporal.PlainMonthDay")
        }
        return (date, calendar)
    }

    func toTemporalPlainMonthDay(_ value: JSValue, options optionsArg: JSValue = .undefined) throws -> (
        date: TemporalISODate, calendar: String
    ) {
        func overflow() throws -> TemporalOverflow {
            try temporalOverflowOption(temporalOptionsObject(optionsArg))
        }
        if case .object(let object) = value {
            if let record = object.temporal, case .plainMonthDay(let date, let cal) = record.payload {
                _ = try overflow()
                return (date, cal)
            }
            let fields = try temporalFields(object, .monthDay)
            let policy = try overflow()
            return (try fields.date(policy, kind: .monthDay), fields.calendar)
        }
        let text = try temporalStringArg(value, "Temporal.PlainMonthDay.from")
        let parsed = try TemporalParser.parseDateTimeString(text)
        guard let date = parsed.date, !parsed.isYearMonthOnly, !parsed.hasTimeZoneUTCDesignator else {
            throw JSError.range("invalid Temporal.PlainMonthDay string '\(text)'")
        }
        let cal = try parsed.calendar.map { try TemporalCalendar.canonicalize($0) } ?? "iso8601"
        _ = try overflow()
        if parsed.isMonthDayOnly && cal != "iso8601" {
            throw JSError.range("short date requires the ISO calendar")
        }
        guard cal == "iso8601" || TemporalMath.isoDateWithinLimits(date) else {
            throw JSError.range("month-day outside range")
        }
        let reference = try TemporalCalendar.monthDayReference(date, calendar: cal)
        return (reference, cal)
    }

    func installTemporalPlainMonthDay(on namespace: JSObject) {
        let prototype = temporalPlainMonthDayPrototype
        defineTag(prototype, "Temporal.PlainMonthDay")
        let ctor = constructor("PlainMonthDay", 2, prototype: prototype, on: namespace) {
            interpreter,
            _,
            arguments,
            newTarget in
            guard let newTarget else {
                throw JSError.type("Temporal.PlainMonthDay must be called with new")
            }
            let month = try interpreter.temporalIntegerWithTruncation(arguments.at(0), "month")
            let day = try interpreter.temporalIntegerWithTruncation(arguments.at(1), "day")
            let calArg = arguments.at(2)
            let cal =
                if case .undefined = calArg {
                    "iso8601"
                } else {
                    try TemporalCalendar.canonicalize(try interpreter.temporalStringArg(calArg, "calendar"))
                }
            let refYear: Int
            if case .undefined = arguments.at(3) {
                refYear = 1972
            } else {
                refYear = try interpreter.temporalIntegerWithTruncation(arguments.at(3), "referenceISOYear")
            }
            let date = try TemporalMath.regulateISODate(
                year: refYear,
                month: month,
                day: day,
                overflow: .reject
            )
            let instanceProto = try interpreter.prototype(forNew: newTarget, default: prototype)
            return .object(
                try interpreter.makeTemporalPlainMonthDay(date, calendar: cal, prototype: instanceProto)
            )
        }

        method(ctor, "from", 1) { interpreter, _, arguments, _ in
            let (date, cal) = try interpreter.toTemporalPlainMonthDay(
                arguments.at(0),
                options: arguments.at(1)
            )
            return .object(try interpreter.makeTemporalPlainMonthDay(date, calendar: cal))
        }

        defineTemporalGetter(prototype, "calendarId") { interpreter, this in
            .string(try interpreter.requireTemporalPlainMonthDay(this, "calendarId").calendar)
        }
        defineTemporalGetter(prototype, "monthCode") { interpreter, this in
            let (date, cal) = try interpreter.requireTemporalPlainMonthDay(this, "monthCode")
            return .string(try TemporalCalendar.isoToCalendarDate(date, calendar: cal).monthCode)
        }
        defineTemporalGetter(prototype, "day") { interpreter, this in
            let (date, cal) = try interpreter.requireTemporalPlainMonthDay(this, "day")
            return .number(Double(try TemporalCalendar.isoToCalendarDate(date, calendar: cal).day))
        }

        method(prototype, "with", 1) { interpreter, this, arguments, _ in
            let (date, cal) = try interpreter.requireTemporalPlainMonthDay(
                this,
                "Temporal.PlainMonthDay.prototype.with"
            )
            let like = try interpreter.requireObject(arguments.at(0), "Temporal.PlainMonthDay.prototype.with")
            let fields = try interpreter.temporalFields(like, .monthDay, replacing: cal)
            let overflow = try interpreter.temporalOverflowOption(
                interpreter.temporalOptionsObject(arguments.at(1))
            )
            let result = try fields.date(overflow, base: date, kind: .monthDay)
            return .object(try interpreter.makeTemporalPlainMonthDay(result, calendar: cal))
        }
        method(prototype, "equals", 1) { interpreter, this, arguments, _ in
            let (d1, cal1) = try interpreter.requireTemporalPlainMonthDay(
                this,
                "Temporal.PlainMonthDay.prototype.equals"
            )
            let (d2, cal2) = try interpreter.toTemporalPlainMonthDay(arguments.at(0))
            return .boolean(d1 == d2 && cal1 == cal2)
        }
        method(prototype, "toPlainDate", 1) { interpreter, this, arguments, _ in
            let (date, cal) = try interpreter.requireTemporalPlainMonthDay(
                this,
                "Temporal.PlainMonthDay.prototype.toPlainDate"
            )
            let fields = try interpreter.requireObject(
                arguments.at(0),
                "Temporal.PlainMonthDay.prototype.toPlainDate"
            )
            var input = JSInterpreter.TemporalFields(calendar: cal)
            try interpreter.temporalEraFields(fields, into: &input)
            input.year = try interpreter.temporalOptionalIntegerWithTruncation(fields, "year")
            let current = try TemporalCalendar.isoToCalendarDate(date, calendar: cal)
            input.monthCode = current.monthCode
            input.day = current.day
            let resolved = try input.date(.constrain)
            return .object(try interpreter.makeTemporalPlainDate(resolved, calendar: cal))
        }
        method(prototype, "toString", 0) { interpreter, this, arguments, _ in
            let (date, cal) = try interpreter.requireTemporalPlainMonthDay(
                this,
                "Temporal.PlainMonthDay.prototype.toString"
            )
            let showCal = try interpreter.temporalShowCalendarOption(
                try interpreter.temporalOptionsObject(arguments.at(0))
            )
            let md = "\(TemporalMath.pad(date.month, width: 2))-\(TemporalMath.pad(date.day, width: 2))"
            if cal == "iso8601" && (showCal == .auto || showCal == .never) {
                return .string(md)
            }
            return .string(
                "\(TemporalMath.formatYear(date.year))-\(md)"
                    + TemporalCalendar.formatCalendarAnnotation(cal, show: showCal)
            )
        }
        method(prototype, "toJSON", 0) { interpreter, this, _, _ in
            let (date, cal) = try interpreter.requireTemporalPlainMonthDay(
                this,
                "Temporal.PlainMonthDay.prototype.toJSON"
            )
            let md = "\(TemporalMath.pad(date.month, width: 2))-\(TemporalMath.pad(date.day, width: 2))"
            return .string(cal == "iso8601" ? md : "\(TemporalMath.formatYear(date.year))-\(md)[u-ca=\(cal)]")
        }
        method(prototype, "toLocaleString", 0) { interpreter, this, arguments, _ in
            let _ = try interpreter.requireTemporalPlainMonthDay(
                this,
                "Temporal.PlainMonthDay.prototype.toLocaleString"
            )
            return try interpreter.localizedTemporalDate(this, arguments, defaults: .monthDay)
        }
        method(prototype, "valueOf", 0) { _, _, _, _ in
            throw JSError.type("cannot convert Temporal.PlainMonthDay to a primitive value")
        }
    }
}
