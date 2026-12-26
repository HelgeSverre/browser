import Foundation

/// The time arithmetic of the ECMAScript `Date` object. A time value is a count of milliseconds from
/// 1 January 1970 UTC, or NaN.
enum JSTime {
    static let msPerDay = 86_400_000.0
    static let maximum = 8.64e15

    struct Components {
        var year: Double
        /// 0 for January.
        var month: Double
        var date: Double
        /// 0 for Sunday.
        var weekday: Int
        var hour: Double
        var minute: Double
        var second: Double
        var millisecond: Double
    }

    private static let dayNames = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]
    private static let monthNames = [
        "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
    ]

    static func day(_ time: Double) -> Double { (time / msPerDay).rounded(.down) }

    static func timeWithinDay(_ time: Double) -> Double {
        let remainder = time.truncatingRemainder(dividingBy: msPerDay)
        return remainder < 0 ? remainder + msPerDay : remainder
    }

    /// The day number of a date in the proleptic Gregorian calendar. `month` is 1 for January.
    private static func days(year: Double, month: Double, date: Double) -> Double {
        let adjusted = month <= 2 ? year - 1 : year
        let era = (adjusted / 400).rounded(.down)
        let yearOfEra = adjusted - era * 400
        let dayOfYear = ((153 * (month > 2 ? month - 3 : month + 9) + 2) / 5).rounded(.down) + date - 1
        let dayOfEra =
            yearOfEra * 365 + (yearOfEra / 4).rounded(.down) - (yearOfEra / 100).rounded(.down) + dayOfYear
        return era * 146_097 + dayOfEra - 719_468
    }

    static func components(_ time: Double) -> Components {
        let dayNumber = day(time)
        let shifted = dayNumber + 719_468
        let era = (shifted / 146_097).rounded(.down)
        let dayOfEra = shifted - era * 146_097
        let yearOfEra =
            ((dayOfEra - (dayOfEra / 1460).rounded(.down) + (dayOfEra / 36_524).rounded(.down)
            - (dayOfEra / 146_096).rounded(.down)) / 365).rounded(.down)
        let dayOfYear =
            dayOfEra - (365 * yearOfEra + (yearOfEra / 4).rounded(.down) - (yearOfEra / 100).rounded(.down))
        let shiftedMonth = ((5 * dayOfYear + 2) / 153).rounded(.down)
        let date = dayOfYear - ((153 * shiftedMonth + 2) / 5).rounded(.down) + 1
        let month = shiftedMonth < 10 ? shiftedMonth + 3 : shiftedMonth - 9
        let year = yearOfEra + era * 400 + (month <= 2 ? 1 : 0)
        let weekday = (dayNumber + 4).truncatingRemainder(dividingBy: 7)
        let withinDay = timeWithinDay(time)
        return Components(
            year: year,
            month: month - 1,
            date: date,
            weekday: Int(weekday < 0 ? weekday + 7 : weekday),
            hour: (withinDay / 3_600_000).rounded(.down),
            minute: (withinDay / 60_000).rounded(.down).truncatingRemainder(dividingBy: 60),
            second: (withinDay / 1000).rounded(.down).truncatingRemainder(dividingBy: 60),
            millisecond: withinDay.truncatingRemainder(dividingBy: 1000)
        )
    }

    static func makeTime(_ hour: Double, _ minute: Double, _ second: Double, _ millisecond: Double) -> Double
    {
        guard hour.isFinite, minute.isFinite, second.isFinite, millisecond.isFinite else { return .nan }
        return JSNumber.toIntegerOrInfinity(hour) * 3_600_000 + JSNumber.toIntegerOrInfinity(minute) * 60_000
            + JSNumber.toIntegerOrInfinity(second) * 1000 + JSNumber.toIntegerOrInfinity(millisecond)
    }

    static func makeDay(_ year: Double, _ month: Double, _ date: Double) -> Double {
        guard year.isFinite, month.isFinite, date.isFinite else { return .nan }
        let wholeMonth = JSNumber.toIntegerOrInfinity(month)
        let adjustedYear = JSNumber.toIntegerOrInfinity(year) + (wholeMonth / 12).rounded(.down)
        guard adjustedYear.isFinite else { return .nan }
        var monthInYear = wholeMonth.truncatingRemainder(dividingBy: 12)
        if monthInYear < 0 { monthInYear += 12 }
        let first = days(year: adjustedYear, month: monthInYear + 1, date: 1)
        let midnight = first * msPerDay
        guard midnight.isFinite else { return .nan }
        // MakeDay can balance an outlying month back into range. For dates beyond
        // TimeClip's exact millisecond range verify that its first day is representable.
        if abs(midnight) > maximum {
            let start = components(midnight)
            guard start.year == adjustedYear, start.month == monthInYear, start.date == 1 else { return .nan }
        }
        return first + JSNumber.toIntegerOrInfinity(date) - 1
    }

    static func makeDate(_ day: Double, _ time: Double) -> Double {
        guard day.isFinite, time.isFinite else { return .nan }
        let value = day * msPerDay + time
        return value.isFinite ? value : .nan
    }

    static func timeClip(_ time: Double) -> Double {
        guard time.isFinite, abs(time) <= maximum else { return .nan }
        return JSNumber.toIntegerOrInfinity(time) + 0
    }

    /// A two-digit year counts from 1900.
    static func fullYear(_ year: Double) -> Double {
        guard !year.isNaN else { return .nan }
        let whole = JSNumber.toIntegerOrInfinity(year)
        return (0...99).contains(whole) ? 1900 + whole : year
    }

    // MARK: Local time

    private static func offset(atUTC time: Double) -> Double {
        guard time.isFinite, abs(time) <= maximum + msPerDay else { return 0 }
        return Double(TimeZone.current.secondsFromGMT(for: Date(timeIntervalSince1970: time / 1000))) * 1000
    }

    static func local(_ time: Double) -> Double { time + offset(atUTC: time) }

    static func utc(fromLocal time: Double) -> Double {
        guard time.isFinite else { return .nan }
        return time - offset(atUTC: time - offset(atUTC: time))
    }

    static func now() -> Double { (Date().timeIntervalSince1970 * 1000).rounded(.down) }

    // MARK: Formatting

    private static func pad(_ value: Double, _ width: Int) -> String {
        let digits = String(Int(abs(value)))
        return String(repeating: "0", count: max(0, width - digits.count)) + digits
    }

    private static func dateString(_ parts: Components) -> String {
        "\(dayNames[parts.weekday]) \(monthNames[Int(parts.month)]) \(pad(parts.date, 2)) "
            + (parts.year < 0 ? "-" : "") + pad(parts.year, 4)
    }

    private static func clockString(_ parts: Components) -> String {
        "\(pad(parts.hour, 2)):\(pad(parts.minute, 2)):\(pad(parts.second, 2)) GMT"
    }

    private static func zoneString(_ time: Double) -> String {
        let minutes = offset(atUTC: time) / 60_000
        var text = (minutes < 0 ? "-" : "+") + pad((abs(minutes) / 60).rounded(.down), 2)
        text += pad(abs(minutes).truncatingRemainder(dividingBy: 60), 2)
        let zone = TimeZone.current
        let isDaylight = zone.isDaylightSavingTime(for: Date(timeIntervalSince1970: time / 1000))
        if let name = zone.localizedName(
            for: isDaylight ? .daylightSaving : .standard,
            locale: Locale(identifier: "en_US")
        ) {
            text += " (\(name))"
        }
        return text
    }

    enum Style {
        case full
        case date
        case time
    }

    static func string(_ time: Double, _ style: Style = .full) -> String {
        guard !time.isNaN else { return "Invalid Date" }
        let parts = components(local(time))
        switch style {
        case .full: return "\(dateString(parts)) \(clockString(parts))\(zoneString(time))"
        case .date: return dateString(parts)
        case .time: return clockString(parts) + zoneString(time)
        }
    }

    static func utcString(_ time: Double) -> String {
        guard !time.isNaN else { return "Invalid Date" }
        let parts = components(time)
        return "\(dayNames[parts.weekday]), \(pad(parts.date, 2)) \(monthNames[Int(parts.month)]) "
            + (parts.year < 0 ? "-" : "") + "\(pad(parts.year, 4)) \(clockString(parts))"
    }

    static func isoString(_ time: Double) -> String {
        let parts = components(time)
        let year =
            (0...9999).contains(parts.year)
            ? pad(parts.year, 4) : (parts.year < 0 ? "-" : "+") + pad(parts.year, 6)
        return "\(year)-\(pad(parts.month + 1, 2))-\(pad(parts.date, 2))T\(pad(parts.hour, 2)):"
            + "\(pad(parts.minute, 2)):\(pad(parts.second, 2)).\(pad(parts.millisecond, 3))Z"
    }

    // MARK: Parsing

    /// Parses the date-time string format, the formats of `toString` and `toUTCString`, and the
    /// numeric dates that every browser accepts (`month/day/year` and `year/month/day`).
    static func parse(_ text: String) -> Double {
        let bytes = Array(text.utf8)
        return parseInterchange(bytes) ?? parseDisplay(text) ?? .nan
    }

    private static func daysInMonth(year: Double, month: Double) -> Double {
        makeDay(year, month, 1) - makeDay(year, month - 1, 1)
    }

    private static func parseInterchange(_ bytes: [UInt8]) -> Double? {
        var index = 0
        func peek() -> UInt8? { index < bytes.count ? bytes[index] : nil }
        func digits(_ count: Int) -> Double? {
            guard index + count <= bytes.count else { return nil }
            var value = 0.0
            for byte in bytes[index..<index + count] {
                guard (48...57).contains(byte) else { return nil }
                value = value * 10 + Double(byte - 48)
            }
            index += count
            return value
        }
        func consume(_ character: Character) -> Bool {
            guard peek() == character.asciiValue else { return false }
            index += 1
            return true
        }

        var year: Double
        if peek() == 43 || peek() == 45 {
            let isNegative = peek() == 45
            index += 1
            guard let value = digits(6), !(isNegative && value == 0) else { return nil }
            year = isNegative ? -value : value
        } else {
            guard let value = digits(4) else { return nil }
            year = value
        }
        var month = 1.0
        var date = 1.0
        if consume("-") {
            guard let value = digits(2) else { return nil }
            month = value
            if consume("-") {
                guard let value = digits(2) else { return nil }
                date = value
            }
        }
        var hour = 0.0
        var minute = 0.0
        var second = 0.0
        var millisecond = 0.0
        var hasTime = false
        var zone: Double?
        if consume("T") {
            hasTime = true
            guard let hours = digits(2), consume(":"), let minutes = digits(2) else { return nil }
            (hour, minute) = (hours, minutes)
            if consume(":") {
                guard let seconds = digits(2) else { return nil }
                second = seconds
                if consume(".") {
                    var scale = 100.0
                    var count = 0
                    while let byte = peek(), (48...57).contains(byte) {
                        millisecond += Double(byte - 48) * scale
                        scale = (scale / 10).rounded(.down)
                        count += 1
                        index += 1
                    }
                    guard count > 0 else { return nil }
                }
            }
            if consume("Z") {
                zone = 0
            } else if peek() == 43 || peek() == 45 {
                let sign = peek() == 45 ? -1.0 : 1.0
                index += 1
                guard let hours = digits(2), consume(":"), let minutes = digits(2), hours < 24, minutes < 60
                else { return nil }
                zone = sign * (hours * 60 + minutes) * 60_000
            }
        }
        guard index == bytes.count, (1...12).contains(month), date >= 1,
            date <= daysInMonth(year: year, month: month), minute < 60, second < 60,
            hour < 24 || (hour == 24 && minute == 0 && second == 0 && millisecond == 0)
        else { return nil }
        let time = makeDate(makeDay(year, month - 1, date), makeTime(hour, minute, second, millisecond))
        if let zone { return timeClip(time - zone) }
        return timeClip(hasTime ? utc(fromLocal: time) : time)
    }

    /// The month name, date and year of `1/31/2024`, `1/31/24` or `2024/1/31`.
    private static func numericDate(_ word: String) -> [String]? {
        let parts = word.split(separator: "/", omittingEmptySubsequences: false)
        let numbers = parts.compactMap { $0.utf8.allSatisfy { (48...57).contains($0) } ? Int($0) : nil }
        guard numbers.count == 3, parts.count == 3 else { return nil }
        let yearFirst = parts[0].count > 2
        let (month, date) = yearFirst ? (numbers[1], numbers[2]) : (numbers[0], numbers[1])
        var year = yearFirst ? numbers[0] : numbers[2]
        guard (1...12).contains(month) else { return nil }
        if !yearFirst, parts[2].count <= 2 { year += year < 50 ? 2000 : 1900 }
        return [monthNames[month - 1], String(date), String(year)]
    }

    private static func parseDisplay(_ text: String) -> Double? {
        var source = text
        if let start = source.firstIndex(of: "(") { source = String(source[..<start]) }
        var words = source.split(whereSeparator: { $0 == " " || $0 == "," }).map(String.init)
        if let first = words.first, dayNames.contains(first) { words.removeFirst() }
        if let first = words.first, let numeric = numericDate(first) {
            words.replaceSubrange(0..<1, with: numeric)
        }
        guard words.count >= 3 else { return nil }
        let month: Int
        let date: Double
        if let index = monthNames.firstIndex(of: words[0]), let value = Double(words[1]) {
            (month, date) = (index, value)
        } else if let index = monthNames.firstIndex(of: words[1]), let value = Double(words[0]) {
            (month, date) = (index, value)
        } else {
            return nil
        }
        guard let year = Double(words[2]), year == year.rounded(), date == date.rounded(), date >= 1,
            date <= daysInMonth(year: year, month: Double(month) + 1)
        else { return nil }
        var clock = [0.0, 0.0, 0.0]
        var zone: Double?
        for word in words.dropFirst(3) {
            if word.contains(":") {
                let fields = word.split(separator: ":", omittingEmptySubsequences: false).map { Double($0) }
                guard (2...3).contains(fields.count), !fields.contains(nil) else { return nil }
                for (position, field) in fields.enumerated() { clock[position] = field ?? 0 }
            } else if word.hasPrefix("GMT") || word.hasPrefix("UTC") || word == "Z" {
                let suffix = word == "Z" ? "" : String(word.dropFirst(3))
                if suffix.isEmpty {
                    zone = 0
                } else {
                    let digits = suffix.dropFirst()
                    guard suffix.hasPrefix("+") || suffix.hasPrefix("-"), digits.count == 4,
                        let value = Double(digits)
                    else { return nil }
                    let minutes =
                        (value / 100).rounded(.down) * 60 + value.truncatingRemainder(dividingBy: 100)
                    zone = (suffix.hasPrefix("-") ? -1 : 1) * minutes * 60_000
                }
            } else if word == "AM" || word == "PM", (1...12).contains(clock[0]) {
                clock[0] = clock[0].truncatingRemainder(dividingBy: 12) + (word == "PM" ? 12 : 0)
            } else {
                return nil
            }
        }
        guard clock[0] < 24, clock[1] < 60, clock[2] < 60,
            !clock.contains(where: { $0 < 0 || $0 != $0.rounded() })
        else { return nil }
        let time = makeDate(makeDay(year, Double(month), date), makeTime(clock[0], clock[1], clock[2], 0))
        if let zone { return timeClip(time - zone) }
        return timeClip(utc(fromLocal: time))
    }
}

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

extension JSInterpreter {
    private func timeValue(_ this: JSValue, _ name: String) throws -> Double {
        guard case .object(let object) = this, let value = object.dateValue else {
            throw JSError.type("Date.prototype.\(name) requires a Date")
        }
        return value
    }

    /// The year, month, date, hours, minutes, seconds and milliseconds arguments of `Date` and `Date.UTC`.
    private func dateFields(_ arguments: [JSValue]) throws -> Double {
        var fields = [Double.nan, 0, 1, 0, 0, 0, 0]
        for position in 0..<min(arguments.count, 7) { fields[position] = try toNumber(arguments[position]) }
        return JSTime.makeDate(
            JSTime.makeDay(JSTime.fullYear(fields[0]), fields[1], fields[2]),
            JSTime.makeTime(fields[3], fields[4], fields[5], fields[6])
        )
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
                        time = JSTime.parse(text.text)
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
        method(constructor, "now", 0) { _, _, _, _ in .number(JSTime.now()) }
        method(constructor, "parse", 1) { interpreter, _, arguments, _ in
            .number(JSTime.parse(try interpreter.toString(arguments.at(0))))
        }
        method(constructor, "UTC", 7) { interpreter, _, arguments, _ in
            .number(JSTime.timeClip(try interpreter.dateFields(arguments)))
        }

        // Accessors.
        let readers: [(String, (JSTime.Components) -> Double)] = [
            ("FullYear", { $0.year }), ("Month", { $0.month }), ("Date", { $0.date }),
            ("Day", { Double($0.weekday) }), ("Hours", { $0.hour }), ("Minutes", { $0.minute }),
            ("Seconds", { $0.second }), ("Milliseconds", { $0.millisecond }),
        ]
        for (suffix, read) in readers {
            for isUTC in [false, true] {
                let name = "get" + (isUTC ? "UTC" : "") + suffix
                method(prototype, name, 0) { interpreter, this, _, _ in
                    let time = try interpreter.timeValue(this, name)
                    guard !time.isNaN else { return .number(.nan) }
                    return .number(read(JSTime.components(isUTC ? time : JSTime.local(time))))
                }
            }
        }
        for name in ["getTime", "valueOf"] {
            method(prototype, name, 0) { interpreter, this, _, _ in
                .number(try interpreter.timeValue(this, name))
            }
        }
        method(prototype, "getTimezoneOffset", 0) { interpreter, this, _, _ in
            let time = try interpreter.timeValue(this, "getTimezoneOffset")
            return .number(time.isNaN ? .nan : (time - JSTime.local(time)) / 60_000)
        }
        method(prototype, "getYear", 0) { interpreter, this, _, _ in
            let time = try interpreter.timeValue(this, "getYear")
            return .number(time.isNaN ? .nan : JSTime.components(JSTime.local(time)).year - 1900)
        }

        // Mutators. `first` is the position of the first argument among the fields of its group.
        func store(_ this: JSValue, _ value: Double, isUTC: Bool) -> JSValue {
            let clipped = JSTime.timeClip(isUTC ? value : JSTime.utc(fromLocal: value))
            if case .object(let object) = this { object.asDate?.time = clipped }
            return .number(clipped)
        }
        let clockSetters = [("Hours", 0), ("Minutes", 1), ("Seconds", 2), ("Milliseconds", 3)]
        let calendarSetters = [("FullYear", 0), ("Month", 1), ("Date", 2)]
        for isUTC in [false, true] {
            for (suffix, first) in clockSetters {
                let name = "set" + (isUTC ? "UTC" : "") + suffix
                method(prototype, name, 4 - first) { interpreter, this, arguments, _ in
                    let time = try interpreter.timeValue(this, name)
                    var values: [Double] = []
                    for position in 0..<min(max(arguments.count, 1), 4 - first) {
                        values.append(try interpreter.toNumber(arguments.at(position)))
                    }
                    guard !time.isNaN else { return .number(.nan) }
                    let local = isUTC ? time : JSTime.local(time)
                    let parts = JSTime.components(local)
                    var fields = [parts.hour, parts.minute, parts.second, parts.millisecond]
                    for (position, value) in values.enumerated() { fields[first + position] = value }
                    let updated = JSTime.makeDate(
                        JSTime.day(local),
                        JSTime.makeTime(fields[0], fields[1], fields[2], fields[3])
                    )
                    return store(this, updated, isUTC: isUTC)
                }
            }
            for (suffix, first) in calendarSetters {
                let name = "set" + (isUTC ? "UTC" : "") + suffix
                method(prototype, name, 3 - first) { interpreter, this, arguments, _ in
                    var time = try interpreter.timeValue(this, name)
                    var values: [Double] = []
                    for position in 0..<min(max(arguments.count, 1), 3 - first) {
                        values.append(try interpreter.toNumber(arguments.at(position)))
                    }
                    if time.isNaN {
                        // Only the year can make an invalid date valid again.
                        guard first == 0 else { return .number(.nan) }
                        time = 0
                    } else if !isUTC {
                        time = JSTime.local(time)
                    }
                    let parts = JSTime.components(time)
                    var fields = [parts.year, parts.month, parts.date]
                    for (position, value) in values.enumerated() { fields[first + position] = value }
                    let updated = JSTime.makeDate(
                        JSTime.makeDay(fields[0], fields[1], fields[2]),
                        JSTime.timeWithinDay(time)
                    )
                    return store(this, updated, isUTC: isUTC)
                }
            }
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
                JSTime.makeDay(JSTime.fullYear(year), parts.month, parts.date),
                JSTime.timeWithinDay(time)
            )
            return store(this, updated, isUTC: false)
        }

        // Conversions.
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
        if let utcString = prototype.ownProperty("toUTCString") {
            prototype.defineOwn("toGMTString", utcString)
        }
        method(prototype, "toISOString", 0) { interpreter, this, _, _ in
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
