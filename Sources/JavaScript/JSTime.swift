import Foundation
import Synchronization

/// The time arithmetic of the ECMAScript `Date` object. A time value is a count of milliseconds from
/// 1 January 1970 UTC, or NaN.
enum JSTime {
    static let msPerDay = 86_400_000.0
    static let maximum = 8.64e15

    /// A date and time of the proleptic Gregorian calendar.
    struct Components {
        var year: Int
        /// 0 for January.
        var month: Int
        var date: Int
        /// 0 for Sunday.
        var weekday: Int
        var hour: Int
        var minute: Int
        var second: Int
        var millisecond: Int
    }

    @inline(__always)
    static func day(_ time: Double) -> Double { (time / msPerDay).rounded(.down) }

    @inline(__always)
    static func timeWithinDay(_ time: Double) -> Double { time - day(time) * msPerDay }

    /// The days of 400 years, after which the calendar repeats.
    private static let daysPerEra = 146_097
    /// The days from 1 March of the year 0 to 1 January 1970.
    private static let epoch = 719_468

    @inline(__always)
    private static func floorDivide(_ value: Int, _ divisor: Int) -> Int {
        (value >= 0 ? value : value - divisor + 1) / divisor
    }

    /// The day number of the first day of a month. `month` is 0 for January, and the year is less than
    /// 2^53 from 0.
    private static func firstDay(year: Int, month: Int) -> Int {
        // Years start in March, so that the day that some have more is their last one.
        let adjusted = month < 2 ? year - 1 : year
        let era = floorDivide(adjusted, 400)
        let yearOfEra = adjusted - era * 400
        let dayOfYear = (153 * (month < 2 ? month + 10 : month - 2) + 2) / 5
        let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
        return era * daysPerEra + dayOfEra - epoch
    }

    /// The calendar date of a finite time, which can be a day beyond the range of time values.
    static func components(_ time: Double) -> Components {
        let milliseconds = Int(time)
        let day = floorDivide(milliseconds, 86_400_000)
        // The numbers get divided by constants, which is faster without a sign and with 32 bits.
        let withinDay = UInt32(truncatingIfNeeded: milliseconds - day * 86_400_000)
        // The range of time values begins after the year -300,000.
        let shifted = UInt32(truncatingIfNeeded: day + epoch + 750 * daysPerEra)
        let era = shifted / 146_097
        let dayOfEra = shifted - era * 146_097
        let yearOfEra = (dayOfEra - dayOfEra / 1460 + dayOfEra / 36_524 - dayOfEra / 146_096) / 365
        let dayOfYear = dayOfEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100)
        let month = (5 * dayOfYear + 2) / 153
        let seconds = withinDay / 1000
        return Components(
            year: Int(yearOfEra) + (Int(era) - 750) * 400 + (month < 10 ? 0 : 1),
            month: Int(month < 10 ? month + 2 : month - 10),
            date: Int(dayOfYear - (153 * month + 2) / 5 + 1),
            // The first day of the shifted ones is a Wednesday.
            weekday: Int((shifted + 3) % 7),
            hour: Int(seconds / 3600),
            minute: Int(seconds / 60 % 60),
            second: Int(seconds % 60),
            millisecond: Int(withinDay - seconds * 1000)
        )
    }

    @inline(__always)
    static func makeTime(_ hour: Double, _ minute: Double, _ second: Double, _ millisecond: Double) -> Double
    {
        guard hour.isFinite, minute.isFinite, second.isFinite, millisecond.isFinite else { return .nan }
        return hour.rounded(.towardZero) * 3_600_000 + minute.rounded(.towardZero) * 60_000
            + second.rounded(.towardZero) * 1000 + millisecond.rounded(.towardZero)
    }

    static func makeDay(_ year: Double, _ month: Double, _ date: Double) -> Double {
        let exact = 9_007_199_254_740_992.0
        // The day of a year beyond this range is no exact number, so nothing can bring it back into the
        // range of time values.
        guard abs(year) < exact, abs(month) < exact, date.isFinite else { return .nan }
        let wholeMonth = Int(month)
        let years = floorDivide(wholeMonth, 12)
        let first = Double(firstDay(year: Int(year) + years, month: wholeMonth - years * 12))
        guard abs(first) < exact else { return .nan }
        return first + date.rounded(.towardZero) - 1
    }

    @inline(__always)
    static func makeDate(_ day: Double, _ time: Double) -> Double {
        let value = day * msPerDay + time
        return value.isFinite ? value : .nan
    }

    @inline(__always)
    static func timeClip(_ time: Double) -> Double {
        guard abs(time) <= maximum else { return .nan }
        // The sum turns the negative zero into the positive one.
        return time.rounded(.towardZero) + 0
    }

    /// A two-digit year counts from 1900.
    static func fullYear(_ year: Double) -> Double {
        let whole = year.rounded(.towardZero)
        return whole >= 0 && whole <= 99 ? 1900 + whole : year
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

    static func now() -> Double {
        var time = timespec()
        clock_gettime(CLOCK_REALTIME, &time)
        return Double(time.tv_sec * 1000 + time.tv_nsec / 1_000_000)
    }

    // MARK: Changing parts

    /// The time with other values for its hour, minute, second and millisecond from `first` on. The time and
    /// the result are in the same time zone.
    static func settingClock(_ time: Double, _ first: Int, _ count: Int, _ value: (Int) -> Double) -> Double {
        let parts = components(time)
        func field(_ position: Int, _ current: Int) -> Double {
            position >= first && position < first + count ? value(position - first) : Double(current)
        }
        let withinDay = makeTime(
            field(0, parts.hour),
            field(1, parts.minute),
            field(2, parts.second),
            field(3, parts.millisecond)
        )
        return makeDate(day(time), withinDay)
    }

    /// The same for the year, the month and the date.
    static func settingCalendar(_ time: Double, _ first: Int, _ count: Int, _ value: (Int) -> Double)
        -> Double
    {
        let parts = components(time)
        func field(_ position: Int, _ current: Int) -> Double {
            position >= first && position < first + count ? value(position - first) : Double(current)
        }
        let day = makeDay(field(0, parts.year), field(1, parts.month), field(2, parts.date))
        return makeDate(day, timeWithinDay(time))
    }

    // MARK: Formatting

    private static let dayNames: StaticString = "SunMonTueWedThuFriSat"
    private static let monthNames: StaticString = "JanFebMarAprMayJunJulAugSepOctNovDec"

    private static func append(_ names: StaticString, _ index: Int, to text: inout ASCIIWriter) {
        for offset in 0..<3 { text.append(names.utf8Start[index * 3 + offset]) }
    }

    private static func appendDate(_ parts: Components, to text: inout ASCIIWriter) {
        append(dayNames, parts.weekday, to: &text)
        text.append(0x20)
        append(monthNames, parts.month, to: &text)
        text.append(0x20)
        text.append(parts.date, digits: 2)
        text.append(0x20)
        appendYear(parts.year, to: &text)
    }

    private static func appendYear(_ year: Int, to text: inout ASCIIWriter) {
        if year < 0 { text.append(0x2D) }
        text.append(abs(year), digits: abs(year) > 99_999 ? 6 : abs(year) > 9999 ? 5 : 4)
    }

    private static func appendClock(_ parts: Components, to text: inout ASCIIWriter) {
        text.append(parts.hour, digits: 2)
        text.append(0x3A)
        text.append(parts.minute, digits: 2)
        text.append(0x3A)
        text.append(parts.second, digits: 2)
    }

    private static func appendZone(_ time: Double, to text: inout ASCIIWriter) {
        let minutes = Int(offset(atUTC: time) / 60_000)
        for byte in " GMT".utf8 { text.append(byte) }
        text.append(minutes < 0 ? 0x2D : 0x2B)
        text.append(abs(minutes) / 60, digits: 2)
        text.append(abs(minutes) % 60, digits: 2)
    }

    /// The name of a time zone, and which one it is.
    private struct ZoneName {
        let zone: TimeZone
        let isDaylight: Bool
        let text: JSString
    }
    private static let zoneName = Mutex<ZoneName?>(nil)

    /// The name of the time zone in brackets, which takes a search in the locale data.
    private static func zoneText(_ time: Double) -> JSString {
        let zone = TimeZone.current
        let isDaylight = zone.isDaylightSavingTime(for: Date(timeIntervalSince1970: time / 1000))
        return zoneName.withLock { known in
            if let known, known.isDaylight == isDaylight, known.zone == zone { return known.text }
            let name = zone.localizedName(
                for: isDaylight ? .daylightSaving : .standard,
                locale: Locale(identifier: "en_US")
            )
            let text = JSString(name.map { " (\($0))" } ?? "")
            known = ZoneName(zone: zone, isDaylight: isDaylight, text: text)
            return text
        }
    }

    enum Style {
        case full
        case date
        case time
    }

    static func string(_ time: Double, _ style: Style = .full) -> JSString {
        guard !time.isNaN else { return "Invalid Date" }
        let parts = components(local(time))
        let text = JSString(asciiCapacity: 48) { text in
            if style != .time { appendDate(parts, to: &text) }
            if style == .full { text.append(0x20) }
            if style != .date {
                appendClock(parts, to: &text)
                appendZone(time, to: &text)
            }
        }
        return style == .date ? text : text + zoneText(time)
    }

    static func utcString(_ time: Double) -> JSString {
        guard !time.isNaN else { return "Invalid Date" }
        let parts = components(time)
        return JSString(asciiCapacity: 40) { text in
            append(dayNames, parts.weekday, to: &text)
            text.append(0x2C)
            text.append(0x20)
            text.append(parts.date, digits: 2)
            text.append(0x20)
            append(monthNames, parts.month, to: &text)
            text.append(0x20)
            appendYear(parts.year, to: &text)
            text.append(0x20)
            appendClock(parts, to: &text)
            for byte in " GMT".utf8 { text.append(byte) }
        }
    }

    static func isoString(_ time: Double) -> JSString {
        let parts = components(time)
        return JSString(asciiCapacity: 32) { text in
            if 0...9999 ~= parts.year {
                text.append(parts.year, digits: 4)
            } else {
                text.append(parts.year < 0 ? 0x2D : 0x2B)
                text.append(abs(parts.year), digits: 6)
            }
            text.append(0x2D)
            text.append(parts.month + 1, digits: 2)
            text.append(0x2D)
            text.append(parts.date, digits: 2)
            text.append(0x54)
            appendClock(parts, to: &text)
            text.append(0x2E)
            text.append(parts.millisecond, digits: 3)
            text.append(0x5A)
        }
    }

    // MARK: Parsing

    /// Parses the date-time string format, the formats of `toString` and `toUTCString`, and the
    /// numeric dates that every browser accepts (`month/day/year` and `year/month/day`).
    static func parse(_ text: JSString) -> Double {
        text.withView { view in
            if let time = parseInterchange(view) { return time }
            // The name of the time zone in brackets says nothing new.
            let end = view.firstIndex(of: 0x28, from: 0)
            var words = Words(view: view, end: end)
            return parseDisplay(&words) ?? .nan
        }
    }

    private static func daysInMonth(year: Int, month: Int) -> Int {
        month == 11 ? 31 : firstDay(year: year, month: month + 1) - firstDay(year: year, month: month)
    }

    private struct Cursor {
        let view: JSTextView
        var index = 0

        @inline(__always)
        func next(is character: UInt32) -> Bool { index < view.count && view[index] == character }

        @inline(__always)
        mutating func consume(_ character: UInt32) -> Bool {
            guard next(is: character) else { return false }
            index += 1
            return true
        }

        /// The value of exactly `count` digits.
        @inline(__always)
        mutating func digits(_ count: Int) -> Int? {
            guard index + count <= view.count else { return nil }
            var value = 0
            for position in index..<index + count {
                let digit = view[position] &- 0x30
                guard digit < 10 else { return nil }
                value = value * 10 + Int(digit)
            }
            index += count
            return value
        }
    }

    private static func parseInterchange(_ view: JSTextView) -> Double? {
        var text = Cursor(view: view)
        var year: Int
        if text.next(is: 0x2B) || text.next(is: 0x2D) {
            let isNegative = text.next(is: 0x2D)
            text.index += 1
            guard let value = text.digits(6), !(isNegative && value == 0) else { return nil }
            year = isNegative ? -value : value
        } else {
            guard let value = text.digits(4) else { return nil }
            year = value
        }
        var month = 1
        var date = 1
        if text.consume(0x2D) {
            guard let value = text.digits(2) else { return nil }
            month = value
            if text.consume(0x2D) {
                guard let value = text.digits(2) else { return nil }
                date = value
            }
        }
        var (hour, minute, second, millisecond) = (0, 0, 0, 0)
        var hasTime = false
        /// In minutes.
        var zone: Int?
        if text.consume(0x54) {
            hasTime = true
            guard let hours = text.digits(2), text.consume(0x3A), let minutes = text.digits(2) else {
                return nil
            }
            (hour, minute) = (hours, minutes)
            if text.consume(0x3A) {
                guard let seconds = text.digits(2) else { return nil }
                second = seconds
                if text.consume(0x2E) {
                    guard let first = text.digits(1) else { return nil }
                    millisecond = first * 100
                    var scale = 10
                    while let digit = text.digits(1) {
                        millisecond += digit * scale
                        scale /= 10
                    }
                }
            }
            if text.consume(0x5A) {
                zone = 0
            } else if text.next(is: 0x2B) || text.next(is: 0x2D) {
                let sign = text.next(is: 0x2D) ? -1 : 1
                text.index += 1
                guard let hours = text.digits(2), text.consume(0x3A), let minutes = text.digits(2),
                    hours < 24, minutes < 60
                else { return nil }
                zone = sign * (hours * 60 + minutes)
            }
        }
        guard text.index == view.count, 1...12 ~= month, date >= 1,
            date <= 28 || date <= daysInMonth(year: year, month: month - 1), minute < 60, second < 60,
            hour < 24 || (hour == 24 && minute == 0 && second == 0 && millisecond == 0)
        else { return nil }
        let day = firstDay(year: year, month: month - 1) + date - 1
        let withinDay = ((hour * 60 + minute) * 60 + second) * 1000 + millisecond
        let time = Double(day * 86_400_000 + withinDay)
        if let zone { return timeClip(time - Double(zone * 60_000)) }
        return timeClip(hasTime ? utc(fromLocal: time) : time)
    }

    /// The parts of a text between spaces and commas.
    private struct Words {
        let view: JSTextView
        let end: Int
        /// The current word.
        private(set) var word = 0..<0

        init(view: JSTextView, end: Int) {
            self.view = view
            self.end = end
        }

        /// Moves to the next word. False if there is none.
        mutating func advance() -> Bool {
            var start = word.upperBound
            while start < end, view[start] == 0x20 || view[start] == 0x2C { start += 1 }
            var stop = start
            while stop < end, view[stop] != 0x20, view[stop] != 0x2C { stop += 1 }
            word = start..<stop
            return start < stop
        }

        func contains(_ character: UInt32) -> Bool { word.contains { view[$0] == character } }

        func hasPrefix(_ text: StaticString) -> Bool {
            word.count >= text.utf8CodeUnitCount
                && (0..<text.utf8CodeUnitCount).allSatisfy {
                    view[word.lowerBound + $0] == UInt32(text.utf8Start[$0])
                }
        }

        func isEqual(to text: StaticString) -> Bool {
            word.count == text.utf8CodeUnitCount && hasPrefix(text)
        }

        /// Which of some names with three letters each the word is.
        func index(in names: StaticString) -> Int? {
            guard word.count == 3 else { return nil }
            return (0..<names.utf8CodeUnitCount / 3).first { index in
                (0..<3).allSatisfy {
                    view[word.lowerBound + $0] == UInt32(names.utf8Start[index * 3 + $0])
                }
            }
        }

        /// The whole number that a part of the text is. Up to nine digits cover every date.
        func number(_ range: Range<Int>) -> Int? {
            guard 1...9 ~= range.count else { return nil }
            var value = 0
            for index in range {
                let digit = view[index] &- 0x30
                guard digit < 10 else { return nil }
                value = value * 10 + Int(digit)
            }
            return value
        }

        /// The parts of the word between separators, if there are three at most.
        func split(at separator: UInt32) -> (parts: [Range<Int>], isComplete: Bool) {
            var parts: [Range<Int>] = []
            var start = word.lowerBound
            for index in word where view[index] == separator {
                parts.append(start..<index)
                start = index + 1
            }
            parts.append(start..<word.upperBound)
            return (parts, parts.count <= 3)
        }
    }

    /// The parts of `1/31/2024`, `1/31/24` or `2024/1/31`.
    private static func parseNumericDate(_ words: Words) -> (year: Int, month: Int, date: Int)? {
        let (parts, isComplete) = words.split(at: 0x2F)
        guard isComplete, parts.count == 3, let first = words.number(parts[0]),
            let second = words.number(parts[1]), let third = words.number(parts[2])
        else { return nil }
        if parts[0].count > 2 { return (first, second - 1, third) }
        let isShort = parts[2].count <= 2
        return (isShort ? third + (third < 50 ? 2000 : 1900) : third, first - 1, second)
    }

    private static func parseDisplay(_ words: inout Words) -> Double? {
        guard words.advance() else { return nil }
        if words.index(in: dayNames) != nil {
            guard words.advance() else { return nil }
        }
        let year: Int
        let month: Int
        let date: Int
        if words.contains(0x2F) {
            guard let numeric = parseNumericDate(words) else { return nil }
            (year, month, date) = numeric
        } else {
            if let index = words.index(in: monthNames) {
                guard words.advance(), let value = words.number(words.word) else { return nil }
                (month, date) = (index, value)
            } else {
                guard let value = words.number(words.word), words.advance(),
                    let index = words.index(in: monthNames)
                else { return nil }
                (month, date) = (index, value)
            }
            guard words.advance() else { return nil }
            let isNegative = view(words, startsWith: 0x2D)
            guard
                let value = words.number(
                    words.word.lowerBound + (isNegative ? 1 : 0)..<words.word.upperBound
                )
            else { return nil }
            year = isNegative ? -value : value
        }
        guard 0...11 ~= month, date >= 1, date <= daysInMonth(year: year, month: month) else { return nil }
        var (hour, minute, second) = (0, 0, 0)
        /// In minutes.
        var zone: Int?
        while words.advance() {
            if words.contains(0x3A) {
                let (parts, isComplete) = words.split(at: 0x3A)
                guard isComplete, parts.count >= 2, let hours = words.number(parts[0]),
                    let minutes = words.number(parts[1])
                else { return nil }
                (hour, minute) = (hours, minutes)
                if parts.count == 3 {
                    guard let seconds = words.number(parts[2]) else { return nil }
                    second = seconds
                }
            } else if words.isEqual(to: "Z") {
                zone = 0
            } else if words.hasPrefix("GMT") || words.hasPrefix("UTC") {
                zone = 0
                if words.word.count > 3 {
                    let start = words.word.lowerBound + 3
                    let sign = words.view[start]
                    guard words.word.count == 8, sign == 0x2B || sign == 0x2D,
                        let value = words.number(start + 1..<start + 5),
                        value / 100 < 24, value % 100 < 60
                    else { return nil }
                    zone = (sign == 0x2D ? -1 : 1) * (value / 100 * 60 + value % 100)
                }
            } else if words.isEqual(to: "AM"), 1...12 ~= hour {
                hour %= 12
            } else if words.isEqual(to: "PM"), 1...12 ~= hour {
                hour = hour % 12 + 12
            } else {
                return nil
            }
        }
        guard hour < 24, minute < 60, second < 60 else { return nil }
        let day = firstDay(year: year, month: month) + date - 1
        let time = Double(day) * 86_400_000 + Double(((hour * 60 + minute) * 60 + second) * 1000)
        if let zone { return timeClip(time - Double(zone * 60_000)) }
        return timeClip(utc(fromLocal: time))
    }

    private static func view(_ words: Words, startsWith character: UInt32) -> Bool {
        words.view[words.word.lowerBound] == character
    }
}

extension ASCIIWriter {
    /// Adds the last digits of a number.
    @inline(__always)
    fileprivate mutating func append(_ value: Int, digits: Int) {
        var value = UInt32(truncatingIfNeeded: value)
        for position in (0..<digits).reversed() {
            buffer[count + position] = UInt8(truncatingIfNeeded: 0x30 + value % 10)
            value /= 10
        }
        skip(digits)
    }
}
