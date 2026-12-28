import Foundation

extension JSInterpreter {
    func makeTemporalDuration(_ record: TemporalDurationRecord, prototype: JSObject? = nil) throws -> JSObject
    {
        guard TemporalMath.isValidDuration(record) else {
            throw JSError.range("invalid Temporal.Duration")
        }
        let object = makeObject(prototype: prototype ?? temporalDurationPrototype)
        object.temporal = JSTemporalRecord(.duration(record))
        return object
    }

    func requireTemporalDuration(_ value: JSValue, _ operation: String) throws -> TemporalDurationRecord {
        guard case .object(let object) = value, let record = object.temporal,
            case .duration(let duration) = record.payload
        else {
            throw JSError.type("\(operation) requires a Temporal.Duration")
        }
        return duration
    }

    func toTemporalDuration(_ value: JSValue) throws -> TemporalDurationRecord {
        if case .object(let object) = value {
            if let record = object.temporal, case .duration(let duration) = record.payload {
                return duration
            }
            var d = TemporalDurationRecord()
            let names: [(String, TemporalUnit)] = [
                ("years", .year), ("months", .month), ("weeks", .week), ("days", .day),
                ("hours", .hour), ("minutes", .minute), ("seconds", .second),
                ("milliseconds", .millisecond), ("microseconds", .microsecond),
                ("nanoseconds", .nanosecond),
            ]
            var anyDefined = false
            for (key, unit) in names {
                let raw = try get(object, key)
                if case .undefined = raw { continue }
                anyDefined = true
                d.set(try temporalIntegerWithTruncation(raw, key), for: unit)
            }
            guard anyDefined else {
                throw JSError.type("Temporal.Duration-like object must define at least one unit property")
            }
            guard TemporalMath.isValidDuration(d) else {
                throw JSError.range("invalid Temporal.Duration")
            }
            return d
        }
        let text = try temporalStringArg(value, "Temporal.Duration.from")
        return try TemporalParser.parseDurationString(text)
    }

    func installTemporalDuration(on namespace: JSObject) {
        let prototype = temporalDurationPrototype
        defineTag(prototype, "Temporal.Duration")
        let ctor = constructor("Duration", 0, prototype: prototype, on: namespace) {
            interpreter,
            _,
            arguments,
            newTarget in
            guard let newTarget else {
                throw JSError.type("Temporal.Duration must be called with new")
            }
            func field(_ index: Int, _ name: String) throws -> Double {
                let raw = arguments.at(index)
                if case .undefined = raw { return 0 }
                return try interpreter.temporalIntegerWithTruncation(raw, name)
            }
            let record = TemporalDurationRecord(
                years: try field(0, "years"),
                months: try field(1, "months"),
                weeks: try field(2, "weeks"),
                days: try field(3, "days"),
                hours: try field(4, "hours"),
                minutes: try field(5, "minutes"),
                seconds: try field(6, "seconds"),
                milliseconds: try field(7, "milliseconds"),
                microseconds: try field(8, "microseconds"),
                nanoseconds: try field(9, "nanoseconds")
            )
            let instanceProto = try interpreter.prototype(forNew: newTarget, default: prototype)
            return .object(try interpreter.makeTemporalDuration(record, prototype: instanceProto))
        }

        method(ctor, "from", 1) { interpreter, _, arguments, _ in
            .object(try interpreter.makeTemporalDuration(try interpreter.toTemporalDuration(arguments.at(0))))
        }
        method(ctor, "compare", 2) { interpreter, _, arguments, _ in
            let a = try interpreter.toTemporalDuration(arguments.at(0))
            let b = try interpreter.toTemporalDuration(arguments.at(1))
            let options = try interpreter.temporalOptionsObject(arguments.at(2))
            if a == b { return .number(0) }
            let relativeTo: JSValue =
                if let options {
                    try interpreter.get(options, "relativeTo")
                } else {
                    .undefined
                }
            if case .undefined = relativeTo {
                guard
                    a.years == 0 && a.months == 0 && a.weeks == 0 && b.years == 0 && b.months == 0
                        && b.weeks == 0
                else {
                    throw JSError.range(
                        "relativeTo is required to compare durations with years, months, or weeks"
                    )
                }
                let nsA = a.totalDayAndTimeNanoseconds
                let nsB = b.totalDayAndTimeNanoseconds
                return .number(nsA < nsB ? -1 : nsA > nsB ? 1 : 0)
            }
            let rel = relativeTo
            let baseDate = try interpreter.toTemporalPlainDate(rel, options: nil)
            let endA = try TemporalCalendar.addDate(
                baseDate.date,
                calendar: baseDate.calendar,
                years: Int64(a.years),
                months: Int64(a.months),
                weeks: Int64(a.weeks),
                days: Int64(a.days),
                overflow: .constrain
            )
            let endB = try TemporalCalendar.addDate(
                baseDate.date,
                calendar: baseDate.calendar,
                years: Int64(b.years),
                months: Int64(b.months),
                weeks: Int64(b.weeks),
                days: Int64(b.days),
                overflow: .constrain
            )
            let totalA =
                Int128(TemporalMath.isoDateToEpochDays(endA)) * TemporalMath.nsPerDay
                + a.timeDurationNanoseconds
            let totalB =
                Int128(TemporalMath.isoDateToEpochDays(endB)) * TemporalMath.nsPerDay
                + b.timeDurationNanoseconds
            return .number(totalA < totalB ? -1 : totalA > totalB ? 1 : 0)
        }

        let getters: [(String, (TemporalDurationRecord) -> JSValue)] = [
            ("years", { .number($0.years) }),
            ("months", { .number($0.months) }),
            ("weeks", { .number($0.weeks) }),
            ("days", { .number($0.days) }),
            ("hours", { .number($0.hours) }),
            ("minutes", { .number($0.minutes) }),
            ("seconds", { .number($0.seconds) }),
            ("milliseconds", { .number($0.milliseconds) }),
            ("microseconds", { .number($0.microseconds) }),
            ("nanoseconds", { .number($0.nanoseconds) }),
            ("sign", { .number(Double($0.sign)) }),
            ("blank", { .boolean($0.isBlank) }),
        ]
        for (name, read) in getters {
            defineTemporalGetter(prototype, name) { interpreter, this in
                read(try interpreter.requireTemporalDuration(this, name))
            }
        }

        method(prototype, "with", 1) { interpreter, this, arguments, _ in
            var d = try interpreter.requireTemporalDuration(this, "Temporal.Duration.prototype.with")
            let like = try interpreter.requireObject(arguments.at(0), "Temporal.Duration.prototype.with")
            let names: [(String, TemporalUnit)] = [
                ("years", .year), ("months", .month), ("weeks", .week), ("days", .day),
                ("hours", .hour), ("minutes", .minute), ("seconds", .second),
                ("milliseconds", .millisecond), ("microseconds", .microsecond),
                ("nanoseconds", .nanosecond),
            ]
            var anyDefined = false
            for (key, unit) in names {
                let raw = try interpreter.get(like, key)
                if case .undefined = raw { continue }
                anyDefined = true
                d.set(try interpreter.temporalIntegerWithTruncation(raw, key), for: unit)
            }
            guard anyDefined else {
                throw JSError.type("Temporal.Duration.with requires at least one unit property")
            }
            return .object(try interpreter.makeTemporalDuration(d))
        }
        method(prototype, "negated", 0) { interpreter, this, _, _ in
            let d = try interpreter.requireTemporalDuration(this, "Temporal.Duration.prototype.negated")
            return .object(try interpreter.makeTemporalDuration(d.negated()))
        }
        method(prototype, "abs", 0) { interpreter, this, _, _ in
            let d = try interpreter.requireTemporalDuration(this, "Temporal.Duration.prototype.abs")
            return .object(try interpreter.makeTemporalDuration(d.abs()))
        }
        method(prototype, "add", 1) { interpreter, this, arguments, _ in
            let a = try interpreter.requireTemporalDuration(this, "Temporal.Duration.prototype.add")
            let b = try interpreter.toTemporalDuration(arguments.at(0))
            guard
                a.years == 0 && a.months == 0 && a.weeks == 0 && b.years == 0 && b.months == 0 && b.weeks == 0
            else {
                throw JSError.range("Temporal.Duration.add does not support years, months, or weeks")
            }
            let largest = max(a.largestUnit, b.largestUnit)
            let totalNS = a.totalDayAndTimeNanoseconds + b.totalDayAndTimeNanoseconds
            return .object(
                try interpreter.makeTemporalDuration(
                    interpreter.temporalDurationFromNanoseconds(totalNS, largestUnit: largest)
                )
            )
        }
        method(prototype, "subtract", 1) { interpreter, this, arguments, _ in
            let a = try interpreter.requireTemporalDuration(this, "Temporal.Duration.prototype.subtract")
            let b = try interpreter.toTemporalDuration(arguments.at(0))
            guard
                a.years == 0 && a.months == 0 && a.weeks == 0 && b.years == 0 && b.months == 0 && b.weeks == 0
            else {
                throw JSError.range("Temporal.Duration.subtract does not support years, months, or weeks")
            }
            let largest = max(a.largestUnit, b.largestUnit)
            let totalNS = a.totalDayAndTimeNanoseconds - b.totalDayAndTimeNanoseconds
            return .object(
                try interpreter.makeTemporalDuration(
                    interpreter.temporalDurationFromNanoseconds(totalNS, largestUnit: largest)
                )
            )
        }
        method(prototype, "round", 1) { interpreter, this, arguments, _ in
            let d = try interpreter.requireTemporalDuration(this, "Temporal.Duration.prototype.round")
            let options: JSObject?
            let largestOpt: TemporalUnit?
            let relativeTo: TemporalRelativeTo?
            let increment: Int
            let mode: TemporalRoundingMode
            let smallestOpt: TemporalUnit?
            if case .string = arguments.at(0) {
                options = nil
                guard let u = TemporalUnit.parse(try interpreter.toJSString(arguments.at(0)).text) else {
                    throw JSError.range("invalid unit for Temporal.Duration.prototype.round")
                }
                largestOpt = nil
                relativeTo = nil
                increment = 1
                mode = .halfExpand
                smallestOpt = u
            } else {
                options = try interpreter.temporalOptionsObject(arguments.at(0))
                // Spec alphabetical read order: largestUnit, relativeTo, roundingIncrement, roundingMode, smallestUnit.
                largestOpt = try interpreter.temporalUnitOption(options, "largestUnit", allowAuto: true)
                relativeTo = try interpreter.temporalRelativeToOption(options)
                increment = try interpreter.temporalRoundingIncrementOption(options)
                mode = try interpreter.temporalRoundingModeOption(options, default: .halfExpand)
                smallestOpt = try interpreter.temporalUnitOption(options, "smallestUnit")
            }
            guard smallestOpt != nil || largestOpt != nil else {
                throw JSError.range("smallestUnit or largestUnit is required for Duration.round")
            }
            let smallest = smallestOpt ?? .nanosecond
            let largest =
                (largestOpt == nil || largestOpt == .auto) ? max(d.largestUnit, smallest) : largestOpt!
            guard largest >= smallest else {
                throw JSError.range("largestUnit must not be smaller than smallestUnit")
            }
            let hasCalendarUnits =
                d.years != 0 || d.months != 0 || d.weeks != 0 || largest > .day || smallest > .day
            if let relativeTo {
                let startNS = interpreter.temporalRelativeStartNanoseconds(relativeTo)
                let endNS = try interpreter.temporalAddDurationToRelative(relativeTo, d)
                if smallest <= .day {
                    let roundedNS: Int128
                    if smallest == .day {
                        let (k, num, den) = try interpreter.temporalCalendarProgress(
                            from: relativeTo,
                            to: endNS,
                            unit: .day
                        )
                        let totalNum = Int128(k) * den + num
                        let roundedDays = Int64(
                            TemporalMath.roundInt128(
                                totalNum,
                                increment: Int128(increment) * den,
                                mode: mode
                            ) / den
                        )
                        roundedNS = try interpreter.temporalCalendarUnitBoundary(
                            relativeTo,
                            unit: .day,
                            count: roundedDays
                        )
                    } else {
                        let step = smallest.nanoseconds! * Int128(increment)
                        roundedNS =
                            startNS + TemporalMath.roundInt128(endNS - startNS, increment: step, mode: mode)
                    }
                    if largest <= .day {
                        return .object(
                            try interpreter.makeTemporalDuration(
                                interpreter.temporalDurationFromNanoseconds(
                                    roundedNS - startNS,
                                    largestUnit: largest
                                )
                            )
                        )
                    }
                    let endDate =
                        switch relativeTo {
                        case .plain(_, _): TemporalMath.epochNanosecondsToISODateTime(roundedNS).date
                        case .zoned(_, let tz, _): TemporalTimeZone.isoDateTime(for: tz, at: roundedNS).date
                        }
                    var dateDiff = try TemporalCalendar.differenceDate(
                        from: relativeTo.date,
                        to: endDate,
                        calendar: relativeTo.calendar,
                        largestUnit: largest
                    )
                    let dateEndNS = try interpreter.temporalAddDurationToRelative(relativeTo, dateDiff)
                    let remNS = roundedNS - dateEndNS
                    let timeSub = interpreter.temporalDurationFromNanoseconds(remNS, largestUnit: .hour)
                    dateDiff.hours = timeSub.hours
                    dateDiff.minutes = timeSub.minutes
                    dateDiff.seconds = timeSub.seconds
                    dateDiff.milliseconds = timeSub.milliseconds
                    dateDiff.microseconds = timeSub.microseconds
                    dateDiff.nanoseconds = timeSub.nanoseconds
                    return .object(try interpreter.makeTemporalDuration(dateDiff))
                }
                let (k, num, den) = try interpreter.temporalCalendarProgress(
                    from: relativeTo,
                    to: endNS,
                    unit: smallest
                )
                let totalNum = Int128(k) * den + num
                let roundedCount = Int64(
                    TemporalMath.roundInt128(
                        totalNum,
                        increment: Int128(increment) * den,
                        mode: mode
                    ) / den
                )
                if roundedCount == 0 {
                    return .object(try interpreter.makeTemporalDuration(.zero))
                }
                let roundedEndDate = try TemporalCalendar.addDate(
                    relativeTo.date,
                    calendar: relativeTo.calendar,
                    years: smallest == .year ? roundedCount : 0,
                    months: smallest == .month ? roundedCount : 0,
                    weeks: smallest == .week ? roundedCount : 0,
                    days: 0,
                    overflow: .constrain
                )
                let result = try TemporalCalendar.differenceDate(
                    from: relativeTo.date,
                    to: roundedEndDate,
                    calendar: relativeTo.calendar,
                    largestUnit: largest
                )
                return .object(try interpreter.makeTemporalDuration(result))
            }
            guard !hasCalendarUnits else {
                throw JSError.range("relativeTo is required to round calendar durations")
            }
            let step = smallest.nanoseconds! * Int128(increment)
            let rounded = TemporalMath.roundInt128(d.totalDayAndTimeNanoseconds, increment: step, mode: mode)
            return .object(
                try interpreter.makeTemporalDuration(
                    interpreter.temporalDurationFromNanoseconds(rounded, largestUnit: largest)
                )
            )
        }
        method(prototype, "total", 1) { interpreter, this, arguments, _ in
            let d = try interpreter.requireTemporalDuration(this, "Temporal.Duration.prototype.total")
            let unit: TemporalUnit
            let relativeTo: TemporalRelativeTo?
            if case .string = arguments.at(0) {
                relativeTo = nil
                guard let parsed = TemporalUnit.parse(try interpreter.toJSString(arguments.at(0)).text) else {
                    throw JSError.range("invalid unit for Temporal.Duration.prototype.total")
                }
                unit = parsed
            } else {
                let options = try interpreter.temporalOptionsObject(arguments.at(0))
                // Spec alphabetical read order: relativeTo, unit.
                relativeTo = try interpreter.temporalRelativeToOption(options)
                guard let parsed = try interpreter.temporalUnitOption(options, "unit") else {
                    throw JSError.range("unit option is required for Temporal.Duration.prototype.total")
                }
                unit = parsed
            }
            if let relativeTo {
                let startNS = interpreter.temporalRelativeStartNanoseconds(relativeTo)
                let endNS = try interpreter.temporalAddDurationToRelative(relativeTo, d)
                if unit.isTimeUnit {
                    let result = Double(endNS - startNS) / Double(unit.nanoseconds!)
                    return .number(result == 0 ? 0 : result)
                }
                let (k, num, den) = try interpreter.temporalCalendarProgress(
                    from: relativeTo,
                    to: endNS,
                    unit: unit
                )
                let result = Double(k) + Double(num) / Double(den)
                return .number(result == 0 ? 0 : result)
            }
            guard d.years == 0 && d.months == 0 && d.weeks == 0, let unitNS = unit.nanoseconds else {
                throw JSError.range("relativeTo is required to compute total for calendar units")
            }
            let result = Double(d.totalDayAndTimeNanoseconds) / Double(unitNS)
            return .number(result == 0 ? 0 : result)
        }
        method(prototype, "toString", 0) { interpreter, this, arguments, _ in
            let d = try interpreter.requireTemporalDuration(this, "Temporal.Duration.prototype.toString")
            let options = try interpreter.temporalOptionsObject(arguments.at(0))
            let (digits, _, unit) = try interpreter.temporalStringPrecisionOptions(options)
            let mode = try interpreter.temporalRoundingModeOption(options, default: .trunc)
            guard unit != .minute else {
                throw JSError.range("smallestUnit 'minute' is not valid for Temporal.Duration.toString")
            }
            if unit < .nanosecond || unit != .nanosecond {
                let timeNS = d.timeDurationNanoseconds
                let roundedTime = TemporalMath.roundInt128(
                    timeNS,
                    increment: unit.nanoseconds!,
                    mode: mode
                )
                let roundedSub = interpreter.temporalDurationFromNanoseconds(
                    roundedTime,
                    largestUnit: .hour
                )
                let combined = TemporalDurationRecord(
                    years: d.years,
                    months: d.months,
                    weeks: d.weeks,
                    days: d.days,
                    hours: roundedSub.hours,
                    minutes: roundedSub.minutes,
                    seconds: roundedSub.seconds,
                    milliseconds: roundedSub.milliseconds,
                    microseconds: roundedSub.microseconds,
                    nanoseconds: roundedSub.nanoseconds
                )
                return .string(
                    TemporalParser.formatDuration(combined, fractionalSecondDigits: digits)
                )
            }
            return .string(TemporalParser.formatDuration(d, fractionalSecondDigits: digits))
        }
        method(prototype, "toJSON", 0) { interpreter, this, _, _ in
            let d = try interpreter.requireTemporalDuration(this, "Temporal.Duration.prototype.toJSON")
            return .string(TemporalParser.formatDuration(d))
        }
        method(prototype, "toLocaleString", 0) { interpreter, this, _, _ in
            let d = try interpreter.requireTemporalDuration(
                this,
                "Temporal.Duration.prototype.toLocaleString"
            )
            return .string(TemporalParser.formatDuration(d))
        }
        method(prototype, "valueOf", 0) { _, _, _, _ in
            throw JSError.type("cannot convert Temporal.Duration to a primitive value")
        }
    }
}
