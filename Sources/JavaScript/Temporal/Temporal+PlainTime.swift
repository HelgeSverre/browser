import Foundation

extension JSInterpreter {
    func makeTemporalPlainTime(_ time: TemporalISOTime, prototype: JSObject? = nil) -> JSObject {
        let object = makeObject(prototype: prototype ?? temporalPlainTimePrototype)
        object.temporal = JSTemporalRecord(.plainTime(time))
        return object
    }

    func requireTemporalPlainTime(_ value: JSValue, _ operation: String) throws -> TemporalISOTime {
        guard case .object(let object) = value, let record = object.temporal,
            case .plainTime(let time) = record.payload
        else {
            throw JSError.type("\(operation) requires a Temporal.PlainTime")
        }
        return time
    }

    func toTemporalPlainTime(_ value: JSValue, options optionsArg: JSValue = .undefined) throws
        -> TemporalISOTime
    {
        func overflow() throws -> TemporalOverflow {
            try temporalOverflowOption(temporalOptionsObject(optionsArg))
        }
        if case .object(let object) = value {
            if let record = object.temporal {
                switch record.payload {
                case .plainTime(let time):
                    _ = try overflow()
                    return time
                case .plainDateTime(let dt, _):
                    _ = try overflow()
                    return dt.time
                case .zonedDateTime(let ns, let tz, _):
                    _ = try overflow()
                    return TemporalTimeZone.isoDateTime(for: tz, at: ns).time
                default:
                    break
                }
            }
            let fields = try temporalFields(object, .time)
            let policy = try overflow()
            return try fields.time(policy)
        }
        let text = try temporalStringArg(value, "Temporal.PlainTime.from")
        let parsed = try TemporalParser.parseTimeString(text)
        guard let time = parsed.time else {
            throw JSError.range("invalid Temporal.PlainTime string '\(text)'")
        }
        _ = try overflow()
        return time
    }

    func installTemporalPlainTime(on namespace: JSObject) {
        let prototype = temporalPlainTimePrototype
        defineTag(prototype, "Temporal.PlainTime")
        let ctor = constructor("PlainTime", 0, prototype: prototype, on: namespace) {
            interpreter,
            _,
            arguments,
            newTarget in
            guard let newTarget else {
                throw JSError.type("Temporal.PlainTime must be called with new")
            }
            func field(_ index: Int, _ name: String) throws -> Int {
                let raw = arguments.at(index)
                if case .undefined = raw { return 0 }
                return try interpreter.temporalIntegerWithTruncation(raw, name)
            }
            let time = try TemporalMath.regulateISOTime(
                hour: try field(0, "hour"),
                minute: try field(1, "minute"),
                second: try field(2, "second"),
                millisecond: try field(3, "millisecond"),
                microsecond: try field(4, "microsecond"),
                nanosecond: try field(5, "nanosecond"),
                overflow: .reject
            )
            let instanceProto = try interpreter.prototype(forNew: newTarget, default: prototype)
            return .object(interpreter.makeTemporalPlainTime(time, prototype: instanceProto))
        }

        method(ctor, "from", 1) { interpreter, _, arguments, _ in
            .object(
                interpreter.makeTemporalPlainTime(
                    try interpreter.toTemporalPlainTime(arguments.at(0), options: arguments.at(1))
                )
            )
        }
        method(ctor, "compare", 2) { interpreter, _, arguments, _ in
            let a = try interpreter.toTemporalPlainTime(arguments.at(0))
            let b = try interpreter.toTemporalPlainTime(arguments.at(1))
            return .number(a < b ? -1 : a > b ? 1 : 0)
        }

        let getters: [(String, (TemporalISOTime) -> Int)] = [
            ("hour", \.hour), ("minute", \.minute), ("second", \.second),
            ("millisecond", \.millisecond), ("microsecond", \.microsecond), ("nanosecond", \.nanosecond),
        ]
        for (name, read) in getters {
            defineTemporalGetter(prototype, name) { interpreter, this in
                .number(Double(read(try interpreter.requireTemporalPlainTime(this, name))))
            }
        }

        for operation in ["add", "subtract"] {
            method(prototype, operation, 1) { interpreter, this, arguments, _ in
                let t = try interpreter.requireTemporalPlainTime(
                    this,
                    "Temporal.PlainTime.prototype.\(operation)"
                )
                let duration = try interpreter.toTemporalDuration(arguments.at(0))
                let d = operation == "add" ? duration : duration.negated()
                let (_, result) = TemporalMath.balanceISOTime(
                    hour: Int128(t.hour) + Int128(d.hours),
                    minute: Int128(t.minute) + Int128(d.minutes),
                    second: Int128(t.second) + Int128(d.seconds),
                    millisecond: Int128(t.millisecond) + Int128(d.milliseconds),
                    microsecond: Int128(t.microsecond) + Int128(d.microseconds),
                    nanosecond: Int128(t.nanosecond) + Int128(d.nanoseconds)
                )
                return .object(interpreter.makeTemporalPlainTime(result))
            }
        }
        method(prototype, "with", 1) { interpreter, this, arguments, _ in
            let t = try interpreter.requireTemporalPlainTime(this, "Temporal.PlainTime.prototype.with")
            let like = try interpreter.requireObject(arguments.at(0), "Temporal.PlainTime.prototype.with")
            let fields = try interpreter.temporalFields(like, .time, replacing: "iso8601")
            let overflow = try interpreter.temporalOverflowOption(
                interpreter.temporalOptionsObject(arguments.at(1))
            )
            let result = try fields.time(overflow, base: t)
            return .object(interpreter.makeTemporalPlainTime(result))
        }

        method(prototype, "until", 1) { interpreter, this, arguments, _ in
            try interpreter.differenceTemporalPlainTime(false, this, arguments.at(0), arguments.at(1))
        }
        method(prototype, "since", 1) { interpreter, this, arguments, _ in
            try interpreter.differenceTemporalPlainTime(true, this, arguments.at(0), arguments.at(1))
        }
        method(prototype, "round", 1) { interpreter, this, arguments, _ in
            let t = try interpreter.requireTemporalPlainTime(this, "Temporal.PlainTime.prototype.round")
            let (_, step, mode) = try interpreter.temporalRoundOptions(arguments.at(0))
            let rounded = TemporalMath.roundInt128AsIfPositive(
                t.totalNanoseconds,
                increment: step,
                mode: mode
            )
            let (_, result) = TemporalMath.balanceISOTime(
                hour: 0,
                minute: 0,
                second: 0,
                millisecond: 0,
                microsecond: 0,
                nanosecond: rounded
            )
            return .object(interpreter.makeTemporalPlainTime(result))
        }
        method(prototype, "equals", 1) { interpreter, this, arguments, _ in
            let a = try interpreter.requireTemporalPlainTime(this, "Temporal.PlainTime.prototype.equals")
            let b = try interpreter.toTemporalPlainTime(arguments.at(0))
            return .boolean(a == b)
        }
        method(prototype, "toString", 0) { interpreter, this, arguments, _ in
            let t = try interpreter.requireTemporalPlainTime(this, "Temporal.PlainTime.prototype.toString")
            let options = try interpreter.temporalOptionsObject(arguments.at(0))
            let fraction = try interpreter.temporalFractionalSecondDigitsOption(options).digits
            let mode = try interpreter.temporalRoundingModeOption(options, default: .trunc)
            let unit = try interpreter.temporalUnitOption(options, "smallestUnit")
            let (digits, omitSeconds, step) = try interpreter.temporalStringPrecision(fraction, unit)
            let rounded = TemporalMath.roundInt128AsIfPositive(
                t.totalNanoseconds,
                increment: step,
                mode: mode
            )
            let (_, balanced) = TemporalMath.balanceISOTime(
                hour: 0,
                minute: 0,
                second: 0,
                millisecond: 0,
                microsecond: 0,
                nanosecond: rounded
            )
            return .string(
                TemporalMath.formatTime(balanced, fractionalSecondDigits: digits, omitSeconds: omitSeconds)
            )
        }
        method(prototype, "toJSON", 0) { interpreter, this, _, _ in
            let t = try interpreter.requireTemporalPlainTime(this, "Temporal.PlainTime.prototype.toJSON")
            return .string(TemporalMath.formatTime(t))
        }
        method(prototype, "toLocaleString", 0) { interpreter, this, arguments, _ in
            let _ = try interpreter.requireTemporalPlainTime(
                this,
                "Temporal.PlainTime.prototype.toLocaleString"
            )
            return try interpreter.localizedTemporalDate(this, arguments, defaults: .time)
        }
        method(prototype, "valueOf", 0) { _, _, _, _ in
            throw JSError.type("cannot convert Temporal.PlainTime to a primitive value")
        }
    }

    private func differenceTemporalPlainTime(
        _ isSince: Bool,
        _ this: JSValue,
        _ otherArg: JSValue,
        _ optionsArg: JSValue
    ) throws
        -> JSValue
    {
        let name = "Temporal.PlainTime.prototype.\(isSince ? "since" : "until")"
        let t1 = try requireTemporalPlainTime(this, name)
        let t2 = try toTemporalPlainTime(otherArg)
        let options = try temporalOptionsObject(optionsArg)
        let largest =
            try temporalUnitOption(options, "largestUnit", allowAuto: true, default: .auto) ?? .auto
        let increment = try temporalRoundingIncrementOption(options)
        let mode = try temporalRoundingModeOption(options, default: .trunc)
        let smallest =
            try temporalUnitOption(options, "smallestUnit", allowAuto: false, default: .nanosecond)
            ?? .nanosecond
        guard smallest.isTimeUnit else {
            throw JSError.range("smallestUnit must be a time unit for PlainTime difference")
        }
        let resolvedLargest = largest == .auto ? max(.hour, smallest) : largest
        guard resolvedLargest.isTimeUnit, resolvedLargest >= smallest else {
            throw JSError.range("invalid largestUnit for PlainTime difference")
        }
        try temporalValidateTimeRoundingIncrement(increment, for: smallest)
        let raw =
            isSince
            ? t1.totalNanoseconds - t2.totalNanoseconds : t2.totalNanoseconds - t1.totalNanoseconds
        let rounded = TemporalMath.roundInt128(
            raw,
            increment: smallest.nanoseconds! * Int128(increment),
            mode: mode
        )
        return .object(
            try makeTemporalDuration(
                temporalDurationFromNanoseconds(rounded, largestUnit: resolvedLargest)
            )
        )
    }
}
