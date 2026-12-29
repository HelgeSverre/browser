import Foundation

extension JSInterpreter {
    func makeTemporalZonedDateTime(
        epochNanoseconds: Int128,
        timeZone: String,
        calendar: String = "iso8601",
        prototype: JSObject? = nil
    ) throws -> JSObject {
        guard TemporalMath.isValidEpochNanoseconds(epochNanoseconds) else {
            throw JSError.range("Temporal.ZonedDateTime epochNanoseconds out of range")
        }
        let object = makeObject(prototype: prototype ?? temporalZonedDateTimePrototype)
        object.temporal = JSTemporalRecord(
            .zonedDateTime(epochNanoseconds: epochNanoseconds, timeZone: timeZone, calendar: calendar)
        )
        return object
    }

    func requireTemporalZonedDateTime(_ value: JSValue, _ operation: String) throws -> (
        epochNanoseconds: Int128, timeZone: String, calendar: String
    ) {
        guard case .object(let object) = value, let record = object.temporal,
            case .zonedDateTime(let ns, let tz, let cal) = record.payload
        else {
            throw JSError.type("\(operation) requires a Temporal.ZonedDateTime")
        }
        return (ns, tz, cal)
    }

    func toTemporalZonedDateTime(_ value: JSValue, options optionsArg: JSValue = .undefined) throws -> (
        epochNanoseconds: Int128, timeZone: String, calendar: String
    ) {
        func settings() throws -> (TemporalDisambiguation, TemporalOffsetOption, TemporalOverflow) {
            let options = try temporalOptionsObject(optionsArg)
            return try (
                temporalDisambiguationOption(options), temporalOffsetOption(options),
                temporalOverflowOption(options)
            )
        }
        if case .object(let object) = value {
            if let record = object.temporal, case .zonedDateTime(let ns, let tz, let cal) = record.payload {
                _ = try settings()
                return (ns, tz, cal)
            }
            let fields = try temporalFields(object, .zoned)
            guard let tzId = fields.timeZone else { throw JSError.type("timeZone required") }
            let (disamb, offsetOption, overflow) = try settings()
            let date = try fields.date(overflow)
            let time = try fields.time(overflow)
            let ns = try TemporalTimeZone.interpretOffset(
                dateTime: TemporalISODateTime(date: date, time: time),
                timeZoneId: tzId,
                offsetNanoseconds: fields.offset,
                offsetOption: offsetOption,
                disambiguation: disamb
            )
            guard TemporalMath.isValidEpochNanoseconds(ns) else { throw JSError.range("epoch out of range") }
            return (ns, tzId, fields.calendar)
        }
        let text = try temporalStringArg(value, "Temporal.ZonedDateTime.from")
        let parsed = try TemporalParser.parseDateTimeString(text)
        guard let date = parsed.date, !parsed.isMonthDayOnly, !parsed.isYearMonthOnly,
            let tzAnnotation = parsed.timeZoneAnnotation
        else {
            throw JSError.range("Temporal.ZonedDateTime string requires a bracketed time zone: '\(text)'")
        }
        let tzId = try TemporalTimeZone.canonicalize(tzAnnotation)
        let cal = try parsed.calendar.map { try TemporalCalendar.canonicalize($0) } ?? "iso8601"
        let (disamb, offsetOption, _) = try settings()
        let ns = try TemporalTimeZone.interpretString(
            parsed,
            date: date,
            zone: tzId,
            option: offsetOption,
            disambiguation: disamb
        )
        return (ns, tzId, cal)
    }

    func installTemporalZonedDateTime(on namespace: JSObject) {
        let prototype = temporalZonedDateTimePrototype
        defineTag(prototype, "Temporal.ZonedDateTime")
        let ctor = constructor("ZonedDateTime", 2, prototype: prototype, on: namespace) {
            interpreter,
            _,
            arguments,
            newTarget in
            guard let newTarget else {
                throw JSError.type("Temporal.ZonedDateTime must be called with new")
            }
            let ns = try interpreter.temporalBigIntFromValue(arguments.at(0), "epochNanoseconds")
            let tzId = try TemporalTimeZone.canonicalize(
                try interpreter.temporalStringArg(arguments.at(1), "timeZone")
            )
            let calArg = arguments.at(2)
            let cal =
                if case .undefined = calArg {
                    "iso8601"
                } else {
                    try TemporalCalendar.canonicalize(try interpreter.temporalStringArg(calArg, "calendar"))
                }
            let instanceProto = try interpreter.prototype(forNew: newTarget, default: prototype)
            return .object(
                try interpreter.makeTemporalZonedDateTime(
                    epochNanoseconds: ns,
                    timeZone: tzId,
                    calendar: cal,
                    prototype: instanceProto
                )
            )
        }

        method(ctor, "from", 1) { interpreter, _, arguments, _ in
            let (ns, tz, cal) = try interpreter.toTemporalZonedDateTime(
                arguments.at(0),
                options: arguments.at(1)
            )
            return .object(
                try interpreter.makeTemporalZonedDateTime(epochNanoseconds: ns, timeZone: tz, calendar: cal)
            )
        }
        method(ctor, "compare", 2) { interpreter, _, arguments, _ in
            let a = try interpreter.toTemporalZonedDateTime(arguments.at(0)).epochNanoseconds
            let b = try interpreter.toTemporalZonedDateTime(arguments.at(1)).epochNanoseconds
            return .number(a < b ? -1 : a > b ? 1 : 0)
        }

        defineTemporalGetter(prototype, "timeZoneId") { interpreter, this in
            .string(try interpreter.requireTemporalZonedDateTime(this, "timeZoneId").timeZone)
        }
        defineTemporalGetter(prototype, "epochMilliseconds") { interpreter, this in
            let ns = try interpreter.requireTemporalZonedDateTime(this, "epochMilliseconds").epochNanoseconds
            var ms = ns / TemporalMath.nsPerMillisecond
            if ns < 0 && ns % TemporalMath.nsPerMillisecond != 0 { ms -= 1 }
            return .number(Double(ms))
        }
        defineTemporalGetter(prototype, "epochNanoseconds") { interpreter, this in
            let ns = try interpreter.requireTemporalZonedDateTime(this, "epochNanoseconds").epochNanoseconds
            return .bigInt(JSBigInt.fromInt128(ns))
        }
        defineTemporalGetter(prototype, "offsetNanoseconds") { interpreter, this in
            let (ns, tz, _) = try interpreter.requireTemporalZonedDateTime(this, "offsetNanoseconds")
            return .number(Double(TemporalTimeZone.offsetNanoseconds(for: tz, at: ns)))
        }
        defineTemporalGetter(prototype, "offset") { interpreter, this in
            let (ns, tz, _) = try interpreter.requireTemporalZonedDateTime(this, "offset")
            return .string(
                TemporalMath.formatOffset(nanoseconds: TemporalTimeZone.offsetNanoseconds(for: tz, at: ns))
            )
        }
        defineTemporalGetter(prototype, "hoursInDay") { interpreter, this in
            let (ns, tz, _) = try interpreter.requireTemporalZonedDateTime(this, "hoursInDay")
            let date = TemporalTimeZone.isoDateTime(for: tz, at: ns).date
            let start = try TemporalTimeZone.startOfDay(date: date, timeZoneId: tz)
            let next = try TemporalTimeZone.startOfDay(date: TemporalMath.addDays(date, 1), timeZoneId: tz)
            return .number(Double(next - start) / Double(TemporalMath.nsPerHour))
        }

        installTemporalDateGetters(on: prototype) { interpreter, this, name in
            let (ns, tz, cal) = try interpreter.requireTemporalZonedDateTime(this, name)
            return (TemporalTimeZone.isoDateTime(for: tz, at: ns).date, cal)
        }
        for (name, read): (String, (TemporalISOTime) -> Int) in [
            ("hour", \.hour), ("minute", \.minute), ("second", \.second),
            ("millisecond", \.millisecond), ("microsecond", \.microsecond), ("nanosecond", \.nanosecond),
        ] {
            defineTemporalGetter(prototype, name) { interpreter, this in
                let (ns, tz, _) = try interpreter.requireTemporalZonedDateTime(this, name)
                return .number(Double(read(TemporalTimeZone.isoDateTime(for: tz, at: ns).time)))
            }
        }

        method(prototype, "with", 1) { interpreter, this, arguments, _ in
            let (ns, tz, cal) = try interpreter.requireTemporalZonedDateTime(
                this,
                "Temporal.ZonedDateTime.prototype.with"
            )
            let like = try interpreter.requireObject(arguments.at(0), "Temporal.ZonedDateTime.prototype.with")
            let fields = try interpreter.temporalFields(like, .zoned, replacing: cal)
            let options = try interpreter.temporalOptionsObject(arguments.at(1))
            let disamb = try interpreter.temporalDisambiguationOption(options)
            let offsetOpt = try interpreter.temporalOffsetOption(options, default: .prefer)
            let overflow = try interpreter.temporalOverflowOption(options)
            let dt = TemporalTimeZone.isoDateTime(for: tz, at: ns)
            let date = try fields.date(overflow, base: dt.date)
            let time = try fields.time(overflow, base: dt.time)
            let offsetNS = fields.offset ?? TemporalTimeZone.offsetNanoseconds(for: tz, at: ns)
            let resultNS = try TemporalTimeZone.interpretOffset(
                dateTime: TemporalISODateTime(date: date, time: time),
                timeZoneId: tz,
                offsetNanoseconds: offsetNS,
                offsetOption: offsetOpt,
                disambiguation: disamb
            )
            return .object(
                try interpreter.makeTemporalZonedDateTime(
                    epochNanoseconds: resultNS,
                    timeZone: tz,
                    calendar: cal
                )
            )
        }
        method(prototype, "withPlainTime", 0) { interpreter, this, arguments, _ in
            let (ns, tz, cal) = try interpreter.requireTemporalZonedDateTime(
                this,
                "Temporal.ZonedDateTime.prototype.withPlainTime"
            )
            let date = TemporalTimeZone.isoDateTime(for: tz, at: ns).date
            let resultNS: Int128
            if case .undefined = arguments.at(0) {
                resultNS = try TemporalTimeZone.startOfDay(date: date, timeZoneId: tz)
            } else {
                let time = try interpreter.toTemporalPlainTime(arguments.at(0))
                resultNS = try TemporalTimeZone.disambiguate(
                    dateTime: TemporalISODateTime(date: date, time: time),
                    timeZoneId: tz,
                    disambiguation: .compatible
                )
            }
            return .object(
                try interpreter.makeTemporalZonedDateTime(
                    epochNanoseconds: resultNS,
                    timeZone: tz,
                    calendar: cal
                )
            )
        }
        method(prototype, "withTimeZone", 1) { interpreter, this, arguments, _ in
            let (ns, _, cal) = try interpreter.requireTemporalZonedDateTime(
                this,
                "Temporal.ZonedDateTime.prototype.withTimeZone"
            )
            let tz = try interpreter.toTemporalTimeZoneIdentifier(arguments.at(0))
            return .object(
                try interpreter.makeTemporalZonedDateTime(epochNanoseconds: ns, timeZone: tz, calendar: cal)
            )
        }
        method(prototype, "withCalendar", 1) { interpreter, this, arguments, _ in
            let (ns, tz, _) = try interpreter.requireTemporalZonedDateTime(
                this,
                "Temporal.ZonedDateTime.prototype.withCalendar"
            )
            let cal = try interpreter.toTemporalCalendarIdentifier(arguments.at(0))
            return .object(
                try interpreter.makeTemporalZonedDateTime(epochNanoseconds: ns, timeZone: tz, calendar: cal)
            )
        }
        for operation in ["add", "subtract"] {
            method(prototype, operation, 1) { interpreter, this, arguments, _ in
                let (ns, tz, cal) = try interpreter.requireTemporalZonedDateTime(
                    this,
                    "Temporal.ZonedDateTime.prototype.\(operation)"
                )
                let duration = try interpreter.toTemporalDuration(arguments.at(0))
                let d = operation == "add" ? duration : duration.negated()
                let overflow = try interpreter.temporalOverflowOption(
                    try interpreter.temporalOptionsObject(arguments.at(1))
                )
                let resultNS = try interpreter.temporalAddDurationToRelative(
                    .zoned(epochNanoseconds: ns, timeZone: tz, calendar: cal),
                    d,
                    overflow: overflow
                )
                return .object(
                    try interpreter.makeTemporalZonedDateTime(
                        epochNanoseconds: resultNS,
                        timeZone: tz,
                        calendar: cal
                    )
                )
            }
        }
        method(prototype, "until", 1) { interpreter, this, arguments, _ in
            try interpreter.differenceTemporalZonedDateTime(false, this, arguments.at(0), arguments.at(1))
        }
        method(prototype, "since", 1) { interpreter, this, arguments, _ in
            try interpreter.differenceTemporalZonedDateTime(true, this, arguments.at(0), arguments.at(1))
        }
        method(prototype, "round", 1) { interpreter, this, arguments, _ in
            let (ns, tz, cal) = try interpreter.requireTemporalZonedDateTime(
                this,
                "Temporal.ZonedDateTime.prototype.round"
            )
            let (unit, step, mode) = try interpreter.temporalRoundOptions(arguments.at(0), allowDay: true)
            let local = TemporalTimeZone.isoDateTime(for: tz, at: ns)
            let rounded: Int128
            if unit == .day {
                let start = try TemporalTimeZone.startOfDay(date: local.date, timeZoneId: tz)
                let end = try TemporalTimeZone.startOfDay(
                    date: TemporalMath.addDays(local.date, 1),
                    timeZoneId: tz
                )
                rounded = start + TemporalMath.roundInt128(ns - start, increment: end - start, mode: mode)
            } else {
                let wallTime = TemporalMath.isoDateToEpochNanoseconds(local)
                let roundedLocal = TemporalMath.epochNanosecondsToISODateTime(
                    TemporalMath.roundInt128AsIfPositive(wallTime, increment: step, mode: mode)
                )
                rounded = try TemporalTimeZone.interpretOffset(
                    dateTime: roundedLocal,
                    timeZoneId: tz,
                    offsetNanoseconds: TemporalTimeZone.offsetNanoseconds(for: tz, at: ns),
                    offsetOption: .prefer,
                    disambiguation: .compatible
                )
            }
            return .object(
                try interpreter.makeTemporalZonedDateTime(
                    epochNanoseconds: rounded,
                    timeZone: tz,
                    calendar: cal
                )
            )
        }
        method(prototype, "equals", 1) { interpreter, this, arguments, _ in
            let (ns1, tz1, cal1) = try interpreter.requireTemporalZonedDateTime(
                this,
                "Temporal.ZonedDateTime.prototype.equals"
            )
            let (ns2, tz2, cal2) = try interpreter.toTemporalZonedDateTime(arguments.at(0))
            return .boolean(ns1 == ns2 && TemporalTimeZone.equals(tz1, tz2) && cal1 == cal2)
        }
        method(prototype, "startOfDay", 0) { interpreter, this, _, _ in
            let (ns, tz, cal) = try interpreter.requireTemporalZonedDateTime(
                this,
                "Temporal.ZonedDateTime.prototype.startOfDay"
            )
            let date = TemporalTimeZone.isoDateTime(for: tz, at: ns).date
            return .object(
                try interpreter.makeTemporalZonedDateTime(
                    epochNanoseconds: TemporalTimeZone.startOfDay(date: date, timeZoneId: tz),
                    timeZone: tz,
                    calendar: cal
                )
            )
        }
        method(prototype, "getTimeZoneTransition", 1) { interpreter, this, arguments, _ in
            let (ns, tz, cal) = try interpreter.requireTemporalZonedDateTime(
                this,
                "Temporal.ZonedDateTime.prototype.getTimeZoneTransition"
            )
            let direction: String
            if case .string = arguments.at(0) {
                direction = try interpreter.toJSString(arguments.at(0)).text
            } else {
                let options = try interpreter.requireObject(arguments.at(0), "getTimeZoneTransition")
                direction = try interpreter.temporalStringOption(
                    options,
                    "direction",
                    allowed: ["next", "previous"],
                    default: ""
                )
            }
            guard direction == "next" || direction == "previous" else {
                throw JSError.range("direction must be 'next' or 'previous'")
            }
            let next =
                direction == "next"
                ? TemporalTimeZone.nextTransition(for: tz, after: ns)
                : TemporalTimeZone.previousTransition(for: tz, before: ns)
            if let next {
                return .object(
                    try interpreter.makeTemporalZonedDateTime(
                        epochNanoseconds: next,
                        timeZone: tz,
                        calendar: cal
                    )
                )
            }
            return .null
        }
        method(prototype, "toInstant", 0) { interpreter, this, _, _ in
            let (ns, _, _) = try interpreter.requireTemporalZonedDateTime(
                this,
                "Temporal.ZonedDateTime.prototype.toInstant"
            )
            return .object(try interpreter.makeTemporalInstant(ns))
        }
        method(prototype, "toPlainDate", 0) { interpreter, this, _, _ in
            let (ns, tz, cal) = try interpreter.requireTemporalZonedDateTime(
                this,
                "Temporal.ZonedDateTime.prototype.toPlainDate"
            )
            return .object(
                try interpreter.makeTemporalPlainDate(
                    TemporalTimeZone.isoDateTime(for: tz, at: ns).date,
                    calendar: cal
                )
            )
        }
        method(prototype, "toPlainTime", 0) { interpreter, this, _, _ in
            let (ns, tz, _) = try interpreter.requireTemporalZonedDateTime(
                this,
                "Temporal.ZonedDateTime.prototype.toPlainTime"
            )
            return .object(
                interpreter.makeTemporalPlainTime(TemporalTimeZone.isoDateTime(for: tz, at: ns).time)
            )
        }
        method(prototype, "toPlainDateTime", 0) { interpreter, this, _, _ in
            let (ns, tz, cal) = try interpreter.requireTemporalZonedDateTime(
                this,
                "Temporal.ZonedDateTime.prototype.toPlainDateTime"
            )
            return .object(
                try interpreter.makeTemporalPlainDateTime(
                    TemporalTimeZone.isoDateTime(for: tz, at: ns),
                    calendar: cal
                )
            )
        }
        method(prototype, "toString", 0) { interpreter, this, arguments, _ in
            let (ns, tz, cal) = try interpreter.requireTemporalZonedDateTime(
                this,
                "Temporal.ZonedDateTime.prototype.toString"
            )
            let options = try interpreter.temporalOptionsObject(arguments.at(0))
            let showCal = try interpreter.temporalShowCalendarOption(options)
            let fraction = try interpreter.temporalFractionalSecondDigitsOption(options).digits
            let showOffset = try interpreter.temporalShowOffsetOption(options)
            let mode = try interpreter.temporalRoundingModeOption(options, default: .trunc)
            let unit = try interpreter.temporalUnitOption(options, "smallestUnit")
            let showTZ = try interpreter.temporalShowTimeZoneOption(options)
            let (digits, omitSeconds, step) = try interpreter.temporalStringPrecision(fraction, unit)
            let rounded = TemporalMath.roundInt128AsIfPositive(ns, increment: step, mode: mode)
            guard TemporalMath.isValidEpochNanoseconds(rounded) else {
                throw JSError.range("rounded instant out of range")
            }
            let dt = TemporalTimeZone.isoDateTime(for: tz, at: rounded)
            let offsetStr =
                showOffset == .never
                ? ""
                : TemporalMath.formatOffset(
                    nanoseconds: TemporalTimeZone.roundedOffset(
                        TemporalTimeZone.offsetNanoseconds(for: tz, at: rounded)
                    )
                )
            let tzStr =
                switch showTZ {
                case .never: ""
                case .auto: "[\(tz)]"
                case .critical: "[!\(tz)]"
                }
            let dateStr =
                "\(TemporalMath.formatYear(dt.date.year))-\(TemporalMath.pad(dt.date.month, width: 2))-\(TemporalMath.pad(dt.date.day, width: 2))"
            let timeStr = TemporalMath.formatTime(
                dt.time,
                fractionalSecondDigits: digits,
                omitSeconds: omitSeconds
            )
            return .string(
                "\(dateStr)T\(timeStr)\(offsetStr)\(tzStr)"
                    + TemporalCalendar.formatCalendarAnnotation(cal, show: showCal)
            )
        }
        method(prototype, "toJSON", 0) { interpreter, this, _, _ in
            let (ns, tz, cal) = try interpreter.requireTemporalZonedDateTime(
                this,
                "Temporal.ZonedDateTime.prototype.toJSON"
            )
            let dt = TemporalTimeZone.isoDateTime(for: tz, at: ns)
            let offsetStr = TemporalMath.formatOffset(
                nanoseconds: TemporalTimeZone.roundedOffset(
                    TemporalTimeZone.offsetNanoseconds(for: tz, at: ns)
                )
            )
            let dateStr =
                "\(TemporalMath.formatYear(dt.date.year))-\(TemporalMath.pad(dt.date.month, width: 2))-\(TemporalMath.pad(dt.date.day, width: 2))"
            return .string(
                "\(dateStr)T\(TemporalMath.formatTime(dt.time))\(offsetStr)[\(tz)]"
                    + TemporalCalendar.formatCalendarAnnotation(cal, show: .auto)
            )
        }
        method(prototype, "toLocaleString", 0) { interpreter, this, arguments, _ in
            let (_, zone, _) = try interpreter.requireTemporalZonedDateTime(
                this,
                "Temporal.ZonedDateTime.prototype.toLocaleString"
            )
            return try interpreter.localizedTemporalDate(this, arguments, defaults: .all, zone: zone)
        }
        method(prototype, "valueOf", 0) { _, _, _, _ in
            throw JSError.type("cannot convert Temporal.ZonedDateTime to a primitive value")
        }
    }

    private func differenceTemporalZonedDateTime(
        _ isSince: Bool,
        _ this: JSValue,
        _ otherArg: JSValue,
        _ optionsArg: JSValue
    ) throws -> JSValue {
        let name = "Temporal.ZonedDateTime.prototype.\(isSince ? "since" : "until")"
        let (ns1, tz1, cal1) = try requireTemporalZonedDateTime(this, name)
        let (ns2, tz2, cal2) = try toTemporalZonedDateTime(otherArg)
        guard cal1 == cal2 else {
            throw JSError.range(
                "cannot compute difference between zoned date-times with different calendars"
            )
        }
        let options = try temporalOptionsObject(optionsArg)
        let largest =
            try temporalUnitOption(options, "largestUnit", allowAuto: true, default: .auto) ?? .auto
        let increment = try temporalRoundingIncrementOption(options)
        let mode = try temporalRoundingModeOption(options, default: .trunc)
        let smallest =
            try temporalUnitOption(options, "smallestUnit", allowAuto: false, default: .nanosecond)
            ?? .nanosecond
        let resolvedLargest = largest == .auto ? max(.hour, smallest) : largest
        guard resolvedLargest >= smallest else {
            throw JSError.range("largestUnit must not be smaller than smallestUnit")
        }
        if smallest.isTimeUnit { try temporalValidateTimeRoundingIncrement(increment, for: smallest) }
        if resolvedLargest.isDateUnit && !TemporalTimeZone.equals(tz1, tz2) {
            throw JSError.range("date units require the same time zone")
        }
        let relative = TemporalRelativeTo.zoned(epochNanoseconds: ns1, timeZone: tz1, calendar: cal1)
        let destination = ns2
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
