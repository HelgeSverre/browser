import Foundation

/// A `Date`, which is the only kind of object with the kind `date`.
final class JSDate: JSObject {
    var time: Double

    init(time: Double, prototype: JSObject, shapes: JSShapeTable) {
        self.time = time
        super.init(prototype: prototype, kind: .date, shape: shapes.root(Kind.date.shapeClass))
    }
}

extension JSObject {
    var asDate: JSDate? { kind == .date ? unsafeDowncast(self, to: JSDate.self) : nil }

    /// The time value of a `Date`.
    package var dateValue: Double? { asDate?.time }
}

extension JSTime {
    /// The time of a year, month, date, hour, minute, second and millisecond, of which the first `count` are
    /// given.
    @inline(__always)
    fileprivate static func fields(_ count: Int, _ field: (Int) -> Double) -> Double {
        let day = makeDay(
            count > 0 ? fullYear(field(0)) : .nan,
            count > 1 ? field(1) : 0,
            count > 2 ? field(2) : 1
        )
        guard count > 3 else { return makeDate(day, 0) }
        let withinDay = makeTime(
            field(3),
            count > 4 ? field(4) : 0,
            count > 5 ? field(5) : 0,
            count > 6 ? field(6) : 0
        )
        return makeDate(day, withinDay)
    }
}

/// The direct bodies of the methods of a `Date`.
extension JSDirect {
    @inline(__always)
    static func areNumbers(_ arguments: UnsafeRawPointer, _ count: Int) -> Bool {
        for index in 0..<count where number(arguments, index, of: count) == nil { return false }
        return true
    }

    /// Calls `body` with the receiver if it is a date.
    @inline(__always)
    private static func withDate<Result>(_ arguments: UnsafeRawPointer, _ body: (JSDate) -> Result) -> Result?
    {
        let receiver = UnsafeMutablePointer(
            mutating: arguments.assumingMemoryBound(to: JSValue.self) - 1
        )
        guard receiver.isObject else { return nil }
        return receiver.knownObject._withUnsafeGuaranteedRef { object in object.asDate.map(body) }
    }

    @inline(__always)
    static func time(_ arguments: UnsafeRawPointer) -> Double? { withDate(arguments) { $0.time } }

    /// A part of the receiver.
    @inline(__always)
    static func date(
        _ arguments: UnsafeRawPointer,
        _ result: UnsafeMutableRawPointer,
        isUTC: Bool,
        _ read: (JSTime.Components) -> Int
    ) -> Bool {
        guard let time = time(arguments), !time.isNaN else { return false }
        let parts = JSTime.components(isUTC ? time : JSTime.local(time))
        return store(.number(Double(read(parts))), in: result)
    }

    /// Changes parts of the receiver.
    @inline(__always)
    static func setDate(
        _ arguments: UnsafeRawPointer,
        _ count: Int,
        _ result: UnsafeMutableRawPointer,
        isUTC: Bool,
        _ change: (Double, Int, Int, (Int) -> Double) -> Double,
        _ first: Int,
        _ total: Int
    ) -> Bool {
        let given = min(count, total - first)
        guard given > 0, let time = time(arguments), !time.isNaN, areNumbers(arguments, given) else {
            return false
        }
        let changed = change(isUTC ? time : JSTime.local(time), first, given) {
            number(arguments, $0, of: given) ?? .nan
        }
        let clipped = JSTime.timeClip(isUTC ? changed : JSTime.utc(fromLocal: changed))
        _ = withDate(arguments) { $0.time = clipped }
        return store(.number(clipped), in: result)
    }
}

extension JSInterpreter {
    private func timeValue(_ this: JSValue, _ name: String) throws -> Double {
        guard case .object(let object) = this, let value = object.dateValue else {
            throw JSError.type("Date.prototype.\(name) requires a Date")
        }
        return value
    }

    /// The year, month, date, hours, minutes, seconds and milliseconds arguments of `Date` and `Date.UTC`.
    private func dateFields(_ arguments: UnsafeBufferPointer<JSValue>) throws -> Double {
        var numbers: [Double] = []
        for argument in arguments.prefix(7) { numbers.append(try toNumber(argument)) }
        return JSTime.fields(numbers.count) { numbers[$0] }
    }

    func makeDate(time: Double, prototype: JSObject? = nil) -> JSObject {
        let date = JSDate(time: time, prototype: prototype ?? datePrototype, shapes: realm.shapes)
        realm.add(date)
        return date
    }

    func installDate() {
        let prototype = datePrototype
        let constructor = constructor("Date", 7, prototype: prototype) {
            interpreter,
            _,
            arguments,
            newTarget in
            guard let newTarget else { return .string(JSTime.string(JSTime.now())) }
            let time: Double
            if arguments.isEmpty {
                time = JSTime.now()
            } else if arguments.count == 1 {
                if case .object(let object) = arguments[0], let existing = object.dateValue {
                    time = existing
                } else {
                    let primitive = try interpreter.toPrimitive(arguments[0])
                    if case .string(let text) = primitive {
                        time = JSTime.parse(text)
                    } else {
                        time = JSTime.timeClip(try interpreter.toNumber(primitive))
                    }
                }
            } else {
                time = JSTime.timeClip(JSTime.utc(fromLocal: try interpreter.dateFields(arguments)))
            }
            let instancePrototype = try interpreter.prototype(forNew: newTarget, default: prototype)
            return .object(interpreter.makeDate(time: time, prototype: instancePrototype))
        }
        constructor.asFunction?.native?.directConstruct = { arguments, count, result, interpreter in
            let time: Double
            if count == 0 {
                time = JSTime.now()
            } else if count == 1, let text = JSDirect.string(arguments, 0, of: count) {
                time = JSTime.parse(text)
            } else if JSDirect.areNumbers(arguments, min(count, 7)) {
                func number(_ index: Int) -> Double { JSDirect.number(arguments, index, of: count) ?? .nan }
                time = JSTime.timeClip(
                    count == 1 ? number(0) : JSTime.utc(fromLocal: JSTime.fields(min(count, 7), number))
                )
            } else {
                return false
            }
            let function = arguments.assumingMemoryBound(to: JSValue.self) + JSBytecode.functionRegister
            return Unmanaged<JSInterpreter>.fromOpaque(interpreter)._withUnsafeGuaranteedRef { interpreter in
                // The property is read-only data, and the function is its own `new.target`.
                guard case .object(let function) = function.pointee,
                    case .object(let prototype)? = interpreter.data(
                        of: function,
                        .string("prototype"),
                        &interpreter.executionState.pointee.constructorPrototype
                    )
                else { return false }
                let date = interpreter.makeDate(time: time, prototype: prototype)
                return JSDirect.store(.object(date), in: result)
            }
        }
        let now: JSDirectBody = { _, _, result, _ in JSDirect.store(.number(JSTime.now()), in: result) }
        method(constructor, "now", 0, direct: now) { _, _, _, _ in .number(JSTime.now()) }
        let parse: JSDirectBody = { arguments, count, result, _ in
            guard let text = JSDirect.string(arguments, 0, of: count) else { return false }
            return JSDirect.store(.number(JSTime.parse(text)), in: result)
        }
        method(constructor, "parse", 1, direct: parse) { interpreter, _, arguments, _ in
            .number(JSTime.parse(try interpreter.toJSString(arguments.at(0))))
        }
        let utc: JSDirectBody = { arguments, count, result, _ in
            guard JSDirect.areNumbers(arguments, min(count, 7)) else { return false }
            let time = JSTime.fields(min(count, 7)) { JSDirect.number(arguments, $0, of: count) ?? .nan }
            return JSDirect.store(.number(JSTime.timeClip(time)), in: result)
        }
        method(constructor, "UTC", 7, direct: utc) { interpreter, _, arguments, _ in
            .number(JSTime.timeClip(try interpreter.dateFields(arguments)))
        }

        installDateReaders(prototype)
        installDateSetters(prototype)
        installDateConversions(prototype)
    }

    private func installDateReaders(_ prototype: JSObject) {
        func reader(
            _ suffix: String,
            _ local: @escaping JSDirectBody,
            _ utc: @escaping JSDirectBody,
            _ read: @escaping (JSTime.Components) -> Int
        ) {
            for isUTC in [false, true] {
                let name = "get" + (isUTC ? "UTC" : "") + suffix
                method(prototype, name, 0, direct: isUTC ? utc : local) { interpreter, this, _, _ in
                    let time = try interpreter.timeValue(this, name)
                    guard !time.isNaN else { return .number(.nan) }
                    return .number(Double(read(JSTime.components(isUTC ? time : JSTime.local(time)))))
                }
            }
        }
        reader("FullYear") { arguments, _, result, _ in
            JSDirect.date(arguments, result, isUTC: false) { $0.year }
        } _: { arguments, _, result, _ in
            JSDirect.date(arguments, result, isUTC: true) { $0.year }
        } _: {
            $0.year
        }
        reader("Month") { arguments, _, result, _ in
            JSDirect.date(arguments, result, isUTC: false) { $0.month }
        } _: { arguments, _, result, _ in
            JSDirect.date(arguments, result, isUTC: true) { $0.month }
        } _: {
            $0.month
        }
        reader("Date") { arguments, _, result, _ in
            JSDirect.date(arguments, result, isUTC: false) { $0.date }
        } _: { arguments, _, result, _ in
            JSDirect.date(arguments, result, isUTC: true) { $0.date }
        } _: {
            $0.date
        }
        reader("Day") { arguments, _, result, _ in
            JSDirect.date(arguments, result, isUTC: false) { $0.weekday }
        } _: { arguments, _, result, _ in
            JSDirect.date(arguments, result, isUTC: true) { $0.weekday }
        } _: {
            $0.weekday
        }
        reader("Hours") { arguments, _, result, _ in
            JSDirect.date(arguments, result, isUTC: false) { $0.hour }
        } _: { arguments, _, result, _ in
            JSDirect.date(arguments, result, isUTC: true) { $0.hour }
        } _: {
            $0.hour
        }
        reader("Minutes") { arguments, _, result, _ in
            JSDirect.date(arguments, result, isUTC: false) { $0.minute }
        } _: { arguments, _, result, _ in
            JSDirect.date(arguments, result, isUTC: true) { $0.minute }
        } _: {
            $0.minute
        }
        reader("Seconds") { arguments, _, result, _ in
            JSDirect.date(arguments, result, isUTC: false) { $0.second }
        } _: { arguments, _, result, _ in
            JSDirect.date(arguments, result, isUTC: true) { $0.second }
        } _: {
            $0.second
        }
        reader("Milliseconds") { arguments, _, result, _ in
            JSDirect.date(arguments, result, isUTC: false) { $0.millisecond }
        } _: { arguments, _, result, _ in
            JSDirect.date(arguments, result, isUTC: true) { $0.millisecond }
        } _: {
            $0.millisecond
        }
        let value: JSDirectBody = { arguments, _, result, _ in
            guard let time = JSDirect.time(arguments) else { return false }
            return JSDirect.store(.number(time), in: result)
        }
        for name in ["getTime", "valueOf"] {
            method(prototype, name, 0, direct: value) { interpreter, this, _, _ in
                .number(try interpreter.timeValue(this, name))
            }
        }
        method(prototype, "getTimezoneOffset", 0) { interpreter, this, _, _ in
            let time = try interpreter.timeValue(this, "getTimezoneOffset")
            return .number(time.isNaN ? .nan : (time - JSTime.local(time)) / 60_000)
        }
        method(prototype, "getYear", 0) { interpreter, this, _, _ in
            let time = try interpreter.timeValue(this, "getYear")
            return .number(time.isNaN ? .nan : Double(JSTime.components(JSTime.local(time)).year - 1900))
        }
    }

    private func installDateSetters(_ prototype: JSObject) {
        func store(_ this: JSValue, _ value: Double, isUTC: Bool) -> JSValue {
            let clipped = JSTime.timeClip(isUTC ? value : JSTime.utc(fromLocal: value))
            if case .object(let object) = this { object.asDate?.time = clipped }
            return .number(clipped)
        }
        /// `first` is the position of the first argument among the fields of its group, which has `total`.
        func setter(
            _ suffix: String,
            first: Int,
            total: Int,
            isCalendar: Bool,
            _ local: @escaping JSDirectBody,
            _ utc: @escaping JSDirectBody
        ) {
            for isUTC in [false, true] {
                let name = "set" + (isUTC ? "UTC" : "") + suffix
                method(prototype, name, total - first, direct: isUTC ? utc : local) {
                    interpreter,
                    this,
                    arguments,
                    _ in
                    var time = try interpreter.timeValue(this, name)
                    var values: [Double] = []
                    for position in 0..<min(max(arguments.count, 1), total - first) {
                        values.append(try interpreter.toNumber(arguments.at(position)))
                    }
                    if time.isNaN {
                        // Only the year can make an invalid date valid again.
                        guard isCalendar, first == 0 else { return .number(.nan) }
                        time = 0
                    } else if !isUTC {
                        time = JSTime.local(time)
                    }
                    let change = isCalendar ? JSTime.settingCalendar : JSTime.settingClock
                    return store(this, change(time, first, values.count) { values[$0] }, isUTC: isUTC)
                }
            }
        }
        setter("Hours", first: 0, total: 4, isCalendar: false) { arguments, count, result, _ in
            JSDirect.setDate(arguments, count, result, isUTC: false, JSTime.settingClock, 0, 4)
        } _: { arguments, count, result, _ in
            JSDirect.setDate(arguments, count, result, isUTC: true, JSTime.settingClock, 0, 4)
        }
        setter("Minutes", first: 1, total: 4, isCalendar: false) { arguments, count, result, _ in
            JSDirect.setDate(arguments, count, result, isUTC: false, JSTime.settingClock, 1, 4)
        } _: { arguments, count, result, _ in
            JSDirect.setDate(arguments, count, result, isUTC: true, JSTime.settingClock, 1, 4)
        }
        setter("Seconds", first: 2, total: 4, isCalendar: false) { arguments, count, result, _ in
            JSDirect.setDate(arguments, count, result, isUTC: false, JSTime.settingClock, 2, 4)
        } _: { arguments, count, result, _ in
            JSDirect.setDate(arguments, count, result, isUTC: true, JSTime.settingClock, 2, 4)
        }
        setter("Milliseconds", first: 3, total: 4, isCalendar: false) { arguments, count, result, _ in
            JSDirect.setDate(arguments, count, result, isUTC: false, JSTime.settingClock, 3, 4)
        } _: { arguments, count, result, _ in
            JSDirect.setDate(arguments, count, result, isUTC: true, JSTime.settingClock, 3, 4)
        }
        setter("FullYear", first: 0, total: 3, isCalendar: true) { arguments, count, result, _ in
            JSDirect.setDate(arguments, count, result, isUTC: false, JSTime.settingCalendar, 0, 3)
        } _: { arguments, count, result, _ in
            JSDirect.setDate(arguments, count, result, isUTC: true, JSTime.settingCalendar, 0, 3)
        }
        setter("Month", first: 1, total: 3, isCalendar: true) { arguments, count, result, _ in
            JSDirect.setDate(arguments, count, result, isUTC: false, JSTime.settingCalendar, 1, 3)
        } _: { arguments, count, result, _ in
            JSDirect.setDate(arguments, count, result, isUTC: true, JSTime.settingCalendar, 1, 3)
        }
        setter("Date", first: 2, total: 3, isCalendar: true) { arguments, count, result, _ in
            JSDirect.setDate(arguments, count, result, isUTC: false, JSTime.settingCalendar, 2, 3)
        } _: { arguments, count, result, _ in
            JSDirect.setDate(arguments, count, result, isUTC: true, JSTime.settingCalendar, 2, 3)
        }
        method(prototype, "setTime", 1) { interpreter, this, arguments, _ in
            _ = try interpreter.timeValue(this, "setTime")
            return store(this, try interpreter.toNumber(arguments.at(0)), isUTC: true)
        }
        method(prototype, "setYear", 1) { interpreter, this, arguments, _ in
            var time = try interpreter.timeValue(this, "setYear")
            let year = try interpreter.toNumber(arguments.at(0))
            time = time.isNaN ? 0 : JSTime.local(time)
            let parts = JSTime.components(time)
            let updated = JSTime.makeDate(
                JSTime.makeDay(JSTime.fullYear(year), Double(parts.month), Double(parts.date)),
                JSTime.timeWithinDay(time)
            )
            return store(this, updated, isUTC: false)
        }
    }

    private func installDateConversions(_ prototype: JSObject) {
        let styles: [(String, JSTime.Style)] = [
            ("toString", .full), ("toDateString", .date), ("toTimeString", .time),
        ]
        for (name, style) in styles {
            method(prototype, name, 0) { interpreter, this, _, _ in
                .string(JSTime.string(try interpreter.timeValue(this, name), style))
            }
        }
        let localized: [(String, JSInterpreter.DateParts, JSInterpreter.DateParts)] = [
            ("toLocaleString", .all, .all), ("toLocaleDateString", .date, .date),
            ("toLocaleTimeString", .time, .time),
        ]
        for (name, required, defaults) in localized {
            method(prototype, name, 0) { interpreter, this, arguments, _ in
                let time = try interpreter.timeValue(this, name)
                return try interpreter.localizedDate(time, arguments, required: required, defaults: defaults)
            }
        }
        method(prototype, "toUTCString", 0) { interpreter, this, _, _ in
            .string(JSTime.utcString(try interpreter.timeValue(this, "toUTCString")))
        }
        method(prototype, "toTemporalInstant", 0) { interpreter, this, _, _ in
            let time = try interpreter.timeValue(this, "toTemporalInstant")
            guard time.isFinite else {
                throw JSError.range("Date.prototype.toTemporalInstant requires a valid finite Date")
            }
            let ns = Int128(Int64(time)) * TemporalMath.nsPerMillisecond
            return .object(try interpreter.makeTemporalInstant(ns))
        }
        if let utcString = prototype.ownProperty("toUTCString") {
            prototype.defineOwn("toGMTString", utcString)
        }
        let isoString: JSDirectBody = { arguments, _, result, _ in
            guard let time = JSDirect.time(arguments), time.isFinite else { return false }
            return JSDirect.store(.string(JSTime.isoString(time)), in: result)
        }
        method(prototype, "toISOString", 0, direct: isoString) { interpreter, this, _, _ in
            let time = try interpreter.timeValue(this, "toISOString")
            guard time.isFinite else { throw JSError.range("an invalid date has no ISO representation") }
            return .string(JSTime.isoString(time))
        }
        method(prototype, "toJSON", 1) { interpreter, this, _, _ in
            let object = JSValue.object(try interpreter.toObject(this))
            if case .number(let time) = try interpreter.toPrimitive(object, hint: .number), !time.isFinite {
                return .null
            }
            return try interpreter.call(try interpreter.getValue(object, "toISOString"), this: object, [])
        }
        let toPrimitive = makeBuiltin("[Symbol.toPrimitive]", 1) { interpreter, this, arguments, _ in
            guard case .object(let object) = this else {
                throw JSError.type("Date.prototype[Symbol.toPrimitive] requires an object")
            }
            switch arguments.at(0) {
            case .string("string"), .string("default"):
                return try interpreter.ordinaryToPrimitive(object, hint: .string)
            case .string("number"): return try interpreter.ordinaryToPrimitive(object, hint: .number)
            default: throw JSError.type("invalid hint for Date.prototype[Symbol.toPrimitive]")
            }
        }
        prototype.defineOwn(
            .symbol(symbols.toPrimitive),
            JSProperty(slot: .data(.object(toPrimitive)), writable: false, enumerable: false)
        )
    }
}
