import Foundation

extension JSInterpreter {
    func makeTemporalPlainMonthDay(
        _ date: TemporalISODate,
        calendar: String = "iso8601",
        prototype: JSObject? = nil
    ) throws -> JSObject {
        let ref = calendar == "iso8601" ? TemporalISODate(year: 1972, month: date.month, day: date.day) : date
        guard TemporalMath.isValidISODate(year: ref.year, month: ref.month, day: ref.day) else {
            throw JSError.range("invalid Temporal.PlainMonthDay")
        }
        let object = makeObject(prototype: prototype ?? temporalPlainMonthDayPrototype)
        object.temporal = JSTemporalRecord(.plainMonthDay(ref, calendar: calendar))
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

    func toTemporalPlainMonthDay(_ value: JSValue, options optionsArg: JSValue? = .undefined) throws -> (
        date: TemporalISODate, calendar: String
    ) {
        let options = try optionsArg.flatMap { try temporalOptionsObject($0) }
        let overflow = try temporalOverflowOption(options)
        if case .object(let object) = value {
            if let record = object.temporal, case .plainMonthDay(let date, let cal) = record.payload {
                return (date, cal)
            }
            let rawCal = try get(object, "calendar")
            let cal =
                if case .undefined = rawCal {
                    "iso8601"
                } else {
                    try toTemporalCalendarIdentifier(rawCal)
                }
            let year = try temporalOptionalIntegerWithTruncation(object, "year") ?? 1972
            let month = try temporalOptionalIntegerWithTruncation(object, "month")
            let rawMC = try get(object, "monthCode")
            let mc: String? =
                if case .undefined = rawMC {
                    nil
                } else {
                    try temporalStringArg(rawMC, "monthCode")
                }
            let day = try temporalOptionalIntegerWithTruncation(object, "day")
            let date = try TemporalCalendar.dateFromFields(
                calendar: cal,
                year: year,
                month: month,
                monthCode: mc,
                day: day,
                overflow: overflow
            )
            return (date, cal)
        }
        let text = try temporalStringArg(value, "Temporal.PlainMonthDay.from")
        let parsed = try TemporalParser.parseDateTimeString(text)
        guard let date = parsed.date, !parsed.isYearMonthOnly, !parsed.hasTimeZoneUTCDesignator else {
            throw JSError.range("invalid Temporal.PlainMonthDay string '\(text)'")
        }
        let cal = try parsed.calendar.map { try TemporalCalendar.canonicalize($0) } ?? "iso8601"
        return (date, cal)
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
            let month = Int(try interpreter.temporalIntegerWithTruncation(arguments.at(0), "month"))
            let day = Int(try interpreter.temporalIntegerWithTruncation(arguments.at(1), "day"))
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
                refYear = Int(
                    try interpreter.temporalIntegerWithTruncation(arguments.at(3), "referenceISOYear")
                )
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
            return .string(TemporalCalendar.isoToCalendarDate(date, calendar: cal).monthCode)
        }
        defineTemporalGetter(prototype, "day") { interpreter, this in
            let (date, cal) = try interpreter.requireTemporalPlainMonthDay(this, "day")
            return .number(Double(TemporalCalendar.isoToCalendarDate(date, calendar: cal).day))
        }

        method(prototype, "with", 1) { interpreter, this, arguments, _ in
            let (date, cal) = try interpreter.requireTemporalPlainMonthDay(
                this,
                "Temporal.PlainMonthDay.prototype.with"
            )
            let like = try interpreter.requireObject(arguments.at(0), "Temporal.PlainMonthDay.prototype.with")
            let overflow = try interpreter.temporalOverflowOption(
                try interpreter.temporalOptionsObject(arguments.at(1))
            )
            let cur = TemporalCalendar.isoToCalendarDate(date, calendar: cal)
            let month = try interpreter.temporalOptionalIntegerWithTruncation(like, "month")
            let rawMC = try interpreter.get(like, "monthCode")
            let mc: String? =
                if case .undefined = rawMC {
                    nil
                } else {
                    try interpreter.temporalStringArg(rawMC, "monthCode")
                }
            let day = try interpreter.temporalOptionalIntegerWithTruncation(like, "day") ?? cur.day
            let result = try TemporalCalendar.dateFromFields(
                calendar: cal,
                year: 1972,
                month: month ?? (mc == nil ? cur.month : nil),
                monthCode: mc,
                day: day,
                overflow: overflow
            )
            return .object(try interpreter.makeTemporalPlainMonthDay(result, calendar: cal))
        }
        method(prototype, "equals", 1) { interpreter, this, arguments, _ in
            let (d1, cal1) = try interpreter.requireTemporalPlainMonthDay(
                this,
                "Temporal.PlainMonthDay.prototype.equals"
            )
            let (d2, cal2) = try interpreter.toTemporalPlainMonthDay(arguments.at(0))
            return .boolean(d1.month == d2.month && d1.day == d2.day && cal1 == cal2)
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
            guard let year = try interpreter.temporalOptionalIntegerWithTruncation(fields, "year") else {
                throw JSError.type("toPlainDate requires a year field")
            }
            let cur = TemporalCalendar.isoToCalendarDate(date, calendar: cal)
            let resolved = try TemporalCalendar.dateFromFields(
                calendar: cal,
                year: year,
                month: cur.month,
                monthCode: nil,
                day: cur.day,
                overflow: .constrain
            )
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
            if cal == "iso8601" && showCal == .auto || showCal == .never {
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
        method(prototype, "toLocaleString", 0) { interpreter, this, _, _ in
            let (date, _) = try interpreter.requireTemporalPlainMonthDay(
                this,
                "Temporal.PlainMonthDay.prototype.toLocaleString"
            )
            return .string(
                "\(TemporalMath.pad(date.month, width: 2))-\(TemporalMath.pad(date.day, width: 2))"
            )
        }
        method(prototype, "valueOf", 0) { _, _, _, _ in
            throw JSError.type("cannot convert Temporal.PlainMonthDay to a primitive value")
        }
    }
}
