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

    private func temporalDurationInteger(_ value: JSValue, _ name: String) throws -> Double {
        let number = try toNumber(value)
        guard number.isFinite, number.rounded(.towardZero) == number else {
            throw JSError.range("\(name) must be an integer")
        }
        return number == 0 ? 0 : number
    }

    private static let temporalDurationFields: [(String, TemporalUnit)] = [
        ("days", .day), ("hours", .hour), ("microseconds", .microsecond),
        ("milliseconds", .millisecond), ("minutes", .minute), ("months", .month),
        ("nanoseconds", .nanosecond), ("seconds", .second), ("weeks", .week), ("years", .year),
    ]

    func toTemporalDuration(_ value: JSValue) throws -> TemporalDurationRecord {
        if case .object(let object) = value {
            if let record = object.temporal, case .duration(let duration) = record.payload {
                return duration
            }
            var d = TemporalDurationRecord()
            var anyDefined = false
            for (key, unit) in Self.temporalDurationFields {
                let raw = try get(object, key)
                if case .undefined = raw { continue }
                anyDefined = true
                d.set(try temporalDurationInteger(raw, key), for: unit)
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
                return try interpreter.temporalDurationInteger(raw, name)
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
            let relativeTo = try interpreter.temporalRelativeToOption(options)
            if a == b { return .number(0) }
            let useDays = relativeTo?.isZoned == true && (a.days != 0 || b.days != 0)
            guard let relativeTo, useDays || a.largestUnit > .day || b.largestUnit > .day else {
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
            let totalA = try interpreter.temporalAddDurationToRelative(relativeTo, a)
            let totalB = try interpreter.temporalAddDurationToRelative(relativeTo, b)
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
            var anyDefined = false
            for (key, unit) in Self.temporalDurationFields {
                let raw = try interpreter.get(like, key)
                if case .undefined = raw { continue }
                anyDefined = true
                d.set(try interpreter.temporalDurationInteger(raw, key), for: unit)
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
        for operation in ["add", "subtract"] {
            method(prototype, operation, 1) { interpreter, this, arguments, _ in
                let a = try interpreter.requireTemporalDuration(
                    this,
                    "Temporal.Duration.prototype.\(operation)"
                )
                let duration = try interpreter.toTemporalDuration(arguments.at(0))
                let b = operation == "add" ? duration : duration.negated()
                guard
                    a.years == 0 && a.months == 0 && a.weeks == 0 && b.years == 0 && b.months == 0
                        && b.weeks == 0
                else {
                    throw JSError.range(
                        "Temporal.Duration.\(operation) does not support years, months, or weeks"
                    )
                }
                let largest = max(a.largestUnit, b.largestUnit)
                let totalNS = a.totalDayAndTimeNanoseconds + b.totalDayAndTimeNanoseconds
                return .object(
                    try interpreter.makeTemporalDuration(
                        interpreter.temporalDurationFromNanoseconds(totalNS, largestUnit: largest)
                    )
                )
            }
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
                options = try interpreter.requireObject(arguments.at(0), "Temporal.Duration.round")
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
            if smallest.isTimeUnit {
                try interpreter.temporalValidateTimeRoundingIncrement(increment, for: smallest)
            } else if increment > 1 && largest != smallest {
                throw JSError.range("calendar rounding increments require matching units")
            }
            let hasCalendarUnits =
                d.years != 0 || d.months != 0 || d.weeks != 0 || largest > .day || smallest > .day
            if let relativeTo {
                let end = try interpreter.temporalDurationEnd(relativeTo, d)
                let rounded = try interpreter.temporalDifference(
                    from: relativeTo,
                    to: end,
                    largest: largest,
                    smallest: smallest,
                    increment: increment,
                    mode: mode
                )
                return .object(try interpreter.makeTemporalDuration(rounded))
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
                let options = try interpreter.requireObject(arguments.at(0), "Temporal.Duration.total")
                // Spec alphabetical read order: relativeTo, unit.
                relativeTo = try interpreter.temporalRelativeToOption(options)
                guard let parsed = try interpreter.temporalUnitOption(options, "unit") else {
                    throw JSError.range("unit option is required for Temporal.Duration.prototype.total")
                }
                unit = parsed
            }
            if let relativeTo {
                let end = try interpreter.temporalDurationEnd(relativeTo, d)
                return .number(try interpreter.temporalTotal(from: relativeTo, to: end, unit: unit))
            }
            guard d.years == 0 && d.months == 0 && d.weeks == 0, let unitNS = unit.nanoseconds else {
                throw JSError.range("relativeTo is required to compute total for calendar units")
            }
            let result = TemporalMath.divide(d.totalDayAndTimeNanoseconds, by: unitNS)
            return .number(result == 0 ? 0 : result)
        }
        method(prototype, "toString", 0) { interpreter, this, arguments, _ in
            let d = try interpreter.requireTemporalDuration(this, "Temporal.Duration.prototype.toString")
            let options = try interpreter.temporalOptionsObject(arguments.at(0))
            let fraction = try interpreter.temporalFractionalSecondDigitsOption(options).digits
            let mode = try interpreter.temporalRoundingModeOption(options, default: .trunc)
            let unit = try interpreter.temporalUnitOption(options, "smallestUnit")
            let (digits, _, step) = try interpreter.temporalStringPrecision(fraction, unit)
            guard unit != .minute else {
                throw JSError.range("smallestUnit 'minute' is not valid for Temporal.Duration.toString")
            }
            if step != 1 {
                let rounded = TemporalMath.roundInt128(d.timeDurationNanoseconds, increment: step, mode: mode)
                guard abs(rounded) <= TemporalMath.maxTimeDurationNanoseconds else {
                    throw JSError.range("rounded duration out of range")
                }
                var combined = interpreter.temporalDurationFromNanoseconds(
                    rounded,
                    largestUnit: max(d.largestUnit, .second)
                )
                combined.years = d.years
                combined.months = d.months
                combined.weeks = d.weeks
                combined.days += d.days
                guard TemporalMath.isValidDuration(combined) else {
                    throw JSError.range("rounded duration out of range")
                }
                return .string(TemporalParser.formatDuration(combined, fractionalSecondDigits: digits))
            }
            return .string(TemporalParser.formatDuration(d, fractionalSecondDigits: digits))
        }
        method(prototype, "toJSON", 0) { interpreter, this, _, _ in
            let d = try interpreter.requireTemporalDuration(this, "Temporal.Duration.prototype.toJSON")
            return .string(TemporalParser.formatDuration(d))
        }
        method(prototype, "toLocaleString", 0) { interpreter, this, arguments, _ in
            let d = try interpreter.requireTemporalDuration(
                this,
                "Temporal.Duration.prototype.toLocaleString"
            )
            return try interpreter.localizedDuration(d, arguments)
        }
        method(prototype, "valueOf", 0) { _, _, _, _ in
            throw JSError.type("cannot convert Temporal.Duration to a primitive value")
        }
    }
}
