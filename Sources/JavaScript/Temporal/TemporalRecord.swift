import Foundation

/// Proleptic Gregorian ISO 8601 calendar date.
struct TemporalISODate: Equatable, Comparable, Hashable, Sendable {
    var year: Int
    var month: Int
    var day: Int

    static func < (lhs: TemporalISODate, rhs: TemporalISODate) -> Bool {
        (lhs.year, lhs.month, lhs.day) < (rhs.year, rhs.month, rhs.day)
    }
}

/// ISO 8601 wall-clock time with nanosecond precision.
struct TemporalISOTime: Equatable, Comparable, Hashable, Sendable {
    var hour: Int
    var minute: Int
    var second: Int
    var millisecond: Int
    var microsecond: Int
    var nanosecond: Int

    static let midnight = TemporalISOTime(
        hour: 0,
        minute: 0,
        second: 0,
        millisecond: 0,
        microsecond: 0,
        nanosecond: 0
    )

    static func < (lhs: TemporalISOTime, rhs: TemporalISOTime) -> Bool {
        (lhs.hour, lhs.minute, lhs.second, lhs.millisecond, lhs.microsecond, lhs.nanosecond)
            < (rhs.hour, rhs.minute, rhs.second, rhs.millisecond, rhs.microsecond, rhs.nanosecond)
    }

    var totalNanoseconds: Int128 {
        var ns = Int128(hour) * 3_600_000_000_000
        ns += Int128(minute) * 60_000_000_000
        ns += Int128(second) * 1_000_000_000
        ns += Int128(millisecond) * 1_000_000
        ns += Int128(microsecond) * 1_000
        ns += Int128(nanosecond)
        return ns
    }
}

/// Combined ISO 8601 date and wall-clock time.
struct TemporalISODateTime: Equatable, Comparable, Hashable, Sendable {
    var date: TemporalISODate
    var time: TemporalISOTime

    static func < (lhs: TemporalISODateTime, rhs: TemporalISODateTime) -> Bool {
        if lhs.date != rhs.date { return lhs.date < rhs.date }
        return lhs.time < rhs.time
    }
}

/// Temporal Duration Record (all 10 components).
/// Date components are integers in `(-2^32, 2^32)`; time components are exact integers whose
/// total magnitude fits within `(-2^53, 2^53)` seconds.
struct TemporalDurationRecord: Equatable, Sendable {
    var years: Double = 0
    var months: Double = 0
    var weeks: Double = 0
    var days: Double = 0
    var hours: Double = 0
    var minutes: Double = 0
    var seconds: Double = 0
    var milliseconds: Double = 0
    var microseconds: Double = 0
    var nanoseconds: Double = 0

    static let zero = TemporalDurationRecord()

    var sign: Int {
        let fields = [
            years, months, weeks, days, hours, minutes, seconds, milliseconds, microseconds, nanoseconds,
        ]
        for value in fields {
            if value < 0 { return -1 }
            if value > 0 { return 1 }
        }
        return 0
    }

    var isBlank: Bool { sign == 0 }

    func negated() -> TemporalDurationRecord {
        func neg(_ v: Double) -> Double { v == 0 ? 0 : -v }
        return TemporalDurationRecord(
            years: neg(years),
            months: neg(months),
            weeks: neg(weeks),
            days: neg(days),
            hours: neg(hours),
            minutes: neg(minutes),
            seconds: neg(seconds),
            milliseconds: neg(milliseconds),
            microseconds: neg(microseconds),
            nanoseconds: neg(nanoseconds)
        )
    }

    func abs() -> TemporalDurationRecord {
        TemporalDurationRecord(
            years: Swift.abs(years),
            months: Swift.abs(months),
            weeks: Swift.abs(weeks),
            days: Swift.abs(days),
            hours: Swift.abs(hours),
            minutes: Swift.abs(minutes),
            seconds: Swift.abs(seconds),
            milliseconds: Swift.abs(milliseconds),
            microseconds: Swift.abs(microseconds),
            nanoseconds: Swift.abs(nanoseconds)
        )
    }

    /// Time components expressed as exact nanoseconds (`days` excluded).
    var timeDurationNanoseconds: Int128 {
        var ns = Int128(exactly: hours.rounded(.towardZero)) ?? 0
        ns = ns * 60 + (Int128(exactly: minutes.rounded(.towardZero)) ?? 0)
        ns = ns * 60 + (Int128(exactly: seconds.rounded(.towardZero)) ?? 0)
        ns = ns * 1_000 + (Int128(exactly: milliseconds.rounded(.towardZero)) ?? 0)
        ns = ns * 1_000 + (Int128(exactly: microseconds.rounded(.towardZero)) ?? 0)
        ns = ns * 1_000 + (Int128(exactly: nanoseconds.rounded(.towardZero)) ?? 0)
        return ns
    }

    /// Total duration from `days` through `nanoseconds` expressed in exact nanoseconds.
    var totalDayAndTimeNanoseconds: Int128 {
        timeDurationNanoseconds + (Int128(exactly: days.rounded(.towardZero)) ?? 0) * TemporalMath.nsPerDay
    }

    var largestUnit: TemporalUnit {
        if years != 0 { return .year }
        if months != 0 { return .month }
        if weeks != 0 { return .week }
        if days != 0 { return .day }
        if hours != 0 { return .hour }
        if minutes != 0 { return .minute }
        if seconds != 0 { return .second }
        if milliseconds != 0 { return .millisecond }
        if microseconds != 0 { return .microsecond }
        return .nanosecond
    }

    func value(for unit: TemporalUnit) -> Double {
        switch unit {
        case .year: years
        case .month: months
        case .week: weeks
        case .day: days
        case .hour: hours
        case .minute: minutes
        case .second: seconds
        case .millisecond: milliseconds
        case .microsecond: microseconds
        case .nanosecond: nanoseconds
        case .auto: 0
        }
    }

    mutating func set(_ value: Double, for unit: TemporalUnit) {
        let clean = value == 0 ? 0 : value
        switch unit {
        case .year: years = clean
        case .month: months = clean
        case .week: weeks = clean
        case .day: days = clean
        case .hour: hours = clean
        case .minute: minutes = clean
        case .second: seconds = clean
        case .millisecond: milliseconds = clean
        case .microsecond: microseconds = clean
        case .nanosecond: nanoseconds = clean
        case .auto: break
        }
    }
}

enum TemporalUnit: Int, Comparable, CaseIterable, Sendable {
    case nanosecond = 0
    case microsecond = 1
    case millisecond = 2
    case second = 3
    case minute = 4
    case hour = 5
    case day = 6
    case week = 7
    case month = 8
    case year = 9
    case auto = 10

    static func < (lhs: TemporalUnit, rhs: TemporalUnit) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    var singularName: String {
        switch self {
        case .nanosecond: "nanosecond"
        case .microsecond: "microsecond"
        case .millisecond: "millisecond"
        case .second: "second"
        case .minute: "minute"
        case .hour: "hour"
        case .day: "day"
        case .week: "week"
        case .month: "month"
        case .year: "year"
        case .auto: "auto"
        }
    }

    var isDateUnit: Bool { self >= .day && self <= .year }
    var isTimeUnit: Bool { self <= .hour }

    var nanoseconds: Int128? {
        switch self {
        case .nanosecond: 1
        case .microsecond: 1_000
        case .millisecond: 1_000_000
        case .second: 1_000_000_000
        case .minute: 60_000_000_000
        case .hour: 3_600_000_000_000
        case .day: TemporalMath.nsPerDay
        default: nil
        }
    }

    var maxTimeIncrement: Int? {
        switch self {
        case .hour: 24
        case .minute, .second: 60
        case .millisecond, .microsecond, .nanosecond: 1_000
        default: nil
        }
    }

    static func parse(_ name: String, allowAuto: Bool = false) -> TemporalUnit? {
        switch name {
        case "year", "years": .year
        case "month", "months": .month
        case "week", "weeks": .week
        case "day", "days": .day
        case "hour", "hours": .hour
        case "minute", "minutes": .minute
        case "second", "seconds": .second
        case "millisecond", "milliseconds": .millisecond
        case "microsecond", "microseconds": .microsecond
        case "nanosecond", "nanoseconds": .nanosecond
        case "auto" where allowAuto: .auto
        default: nil
        }
    }
}

enum TemporalRoundingMode: String, Sendable {
    case ceil
    case floor
    case expand
    case trunc
    case halfCeil
    case halfFloor
    case halfExpand
    case halfTrunc
    case halfEven

    var negated: TemporalRoundingMode {
        switch self {
        case .ceil: .floor
        case .floor: .ceil
        case .halfCeil: .halfFloor
        case .halfFloor: .halfCeil
        case .expand, .trunc, .halfExpand, .halfTrunc, .halfEven: self
        }
    }
}

enum TemporalOverflow: String, Sendable {
    case constrain
    case reject
}

enum TemporalDisambiguation: String, Sendable {
    case compatible
    case earlier
    case later
    case reject
}

enum TemporalOffsetOption: String, Sendable {
    case reject
    case use
    case prefer
    case ignore
}

enum TemporalShowCalendar: String, Sendable {
    case auto
    case always
    case never
    case critical
}

enum TemporalShowTimeZone: String, Sendable {
    case auto
    case never
    case critical
}

enum TemporalShowOffset: String, Sendable {
    case auto
    case never
}

/// Internal slots record for all Temporal objects, stored in `JSObject`'s discriminated `BuiltinSlots.temporal`.
final class JSTemporalRecord {
    enum Payload {
        case instant(Int128)
        case duration(TemporalDurationRecord)
        case plainDate(TemporalISODate, calendar: String)
        case plainTime(TemporalISOTime)
        case plainDateTime(TemporalISODateTime, calendar: String)
        case plainYearMonth(TemporalISODate, calendar: String)
        case plainMonthDay(TemporalISODate, calendar: String)
        case zonedDateTime(epochNanoseconds: Int128, timeZone: String, calendar: String)
    }

    let payload: Payload

    init(_ payload: Payload) {
        self.payload = payload
    }
}
