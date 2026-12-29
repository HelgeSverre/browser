import Foundation

/// ICU uses a zero-based month field, which may skip a month in common
/// years (Hebrew) or repeat one in leap years (Chinese and Dangi). Temporal
/// exposes the ordinal position and the stable month code separately.
final class TemporalCalendarData: UnicodeObject {
    private typealias Handle = UnicodeLibrary.Handle
    private typealias Status = UnicodeLibrary.StatusPointer
    private enum Field: Int32 {
        case year = 1
        case month = 2
        case day = 5
        case dayOfYear = 6
        case extendedYear = 19
        case leapMonth = 22
    }

    private static let open:
        @convention(c) (UnicodeLibrary.ConstantUnits, Int32, UnicodeLibrary.Name, Int32, Status) -> Handle? =
            UnicodeLibrary.function("ucal_open")
    private static let setMillis: @convention(c) (Handle, Double, Status) -> Void = UnicodeLibrary.function(
        "ucal_setMillis"
    )
    private static let getMillis: @convention(c) (Handle, Status) -> Double = UnicodeLibrary.function(
        "ucal_getMillis"
    )
    private static let get: @convention(c) (Handle, Int32, Status) -> Int32 = UnicodeLibrary.function(
        "ucal_get"
    )
    private static let set: @convention(c) (Handle, Int32, Int32) -> Void = UnicodeLibrary.function(
        "ucal_set"
    )
    private static let clear: @convention(c) (Handle) -> Void = UnicodeLibrary.function("ucal_clear")
    private static let add: @convention(c) (Handle, Int32, Int32, Status) -> Void = UnicodeLibrary.function(
        "ucal_add"
    )
    private static let difference: @convention(c) (Handle, Double, Int32, Status) -> Int32 =
        UnicodeLibrary.function("ucal_getFieldDifference")
    private static let limit: @convention(c) (Handle, Int32, Int32, Status) -> Int32 =
        UnicodeLibrary.function("ucal_getLimit")

    private let id: String
    private var status: Int32 = 0
    private var lunar: Bool { id == "chinese" || id == "dangi" }

    init(_ id: String) throws {
        self.id = id
        let locale = UnicodeLibrary.localeID("und-u-ca-" + id)
        let utc = Array("UTC".utf16)
        try super.init(close: "ucal_close") { Self.open(utc, 3, locale, 0, $0) }
    }

    private func check() throws {
        guard status <= 0 else { throw JSError.range("calendar date outside supported range") }
    }

    private func setDay(_ days: Int64) throws {
        Self.setMillis(handle, Double(days) * 86_400_000, &status)
        try check()
    }

    private func epochDay() throws -> Int64 {
        let ms = Self.getMillis(handle, &status)
        try check()
        guard let day = Int64(exactly: floor(ms / 86_400_000)) else {
            throw JSError.range("invalid calendar date")
        }
        return day
    }

    private func field(_ field: Field) -> Int {
        Int(Self.get(handle, field.rawValue, &status))
    }

    private func daysInYear() -> Int {
        let actualMaximum: Int32 = 5
        return Int(Self.limit(handle, Field.dayOfYear.rawValue, actualMaximum, &status))
    }

    struct Month {
        let start: Int64
        let length: Int
        let code: String
    }

    private func firstDay() throws -> Int64 {
        let day = try epochDay()
        let ordinal = field(.dayOfYear)
        try check()
        return day - Int64(ordinal) + 1
    }

    private func months(starting start: Int64) throws -> [Month] {
        try setDay(start)
        let end = start + Int64(daysInYear())
        try check()
        var months: [Month] = []
        var cursor = start
        while cursor < end {
            var number = field(.month) + 1
            var leap = field(.leapMonth) == 1
            if id == "hebrew" {
                leap = number == 6
                if number >= 6 { number -= 1 }
            }
            let code = "M" + TemporalMath.pad(number, width: 2) + (leap ? "L" : "")
            Self.add(handle, Field.month.rawValue, 1, &status)
            let next = try epochDay()
            guard next > cursor else { throw JSError.range("invalid calendar month") }
            months.append(Month(start: cursor, length: Int(next - cursor), code: code))
            cursor = next
        }
        return months
    }

    func months(in year: Int) throws -> [Month] {
        // ICU can wrap intermediate day counts even for fields that fit in
        // Int32. Check against the calendar years at both Temporal endpoints
        // before converting user-supplied fields to a Julian day.
        if lunar {
            // The related ISO year names the year in which the new year falls.
            guard TemporalMath.isoYearMonthWithinLimits(year: year, month: 7) else {
                throw JSError.range("year out of range")
            }
            try setDay(TemporalMath.isoDateToEpochDays(year: year, month: 7, day: 1))
        } else {
            try setDay(TemporalMath.minEpochDays - 1)
            let first = field(.extendedYear)
            try setDay(TemporalMath.maxEpochDays)
            let last = field(.extendedYear)
            let offset = id == "ethioaa" ? 5500 : 0
            guard year >= first + offset && year <= last + offset else {
                throw JSError.range("year out of range")
            }
            let extended = Int32(year - offset)
            Self.clear(handle)
            Self.set(handle, Field.extendedYear.rawValue, extended)
            Self.set(handle, Field.month.rawValue, 0)
            Self.set(handle, Field.day.rawValue, 1)
        }
        let start = try firstDay()
        let end = start + Int64(daysInYear()) - 1
        guard end >= TemporalMath.minEpochDays - 1 && start <= TemporalMath.maxEpochDays else {
            throw JSError.range("calendar year out of range")
        }
        return try months(starting: start)
    }

    func date(_ iso: TemporalISODate) throws -> TemporalCalendarDate {
        let day = TemporalMath.isoDateToEpochDays(iso)
        try setDay(day)
        let start = try firstDay()
        let year =
            lunar
            ? TemporalMath.epochDaysToISODate(start).year
            : field(.extendedYear) + (id == "ethioaa" ? 5500 : 0)
        let length = daysInYear()
        let list = try months(starting: start)
        guard let index = list.lastIndex(where: { $0.start <= day }) else {
            throw JSError.range("invalid month")
        }
        let month = list[index]
        let leap = lunar || id == "hebrew" ? list.count == 13 : length > (id.hasPrefix("islamic") ? 354 : 365)
        let (era, eraYear) = TemporalCalendar.era(for: id, year: year, iso: iso)
        return TemporalCalendarDate(
            era: era,
            eraYear: eraYear,
            year: year,
            month: index + 1,
            monthCode: month.code,
            day: Int(day - month.start) + 1,
            dayOfWeek: TemporalMath.isoDayOfWeek(iso),
            dayOfYear: Int(day - start) + 1,
            weekOfYear: nil,
            yearOfWeek: nil,
            daysInWeek: 7,
            daysInMonth: month.length,
            daysInYear: length,
            monthsInYear: list.count,
            inLeapYear: leap
        )
    }

    func addingMonths(_ count: Int64, to iso: TemporalISODate, overflow: TemporalOverflow) throws
        -> TemporalISODate
    {
        // Even the shortest epagomenal month has five days. A larger
        // displacement cannot fit, and ucal_add could wrap its day counter.
        let span = TemporalMath.maxEpochDays - (TemporalMath.minEpochDays - 1)
        guard count.magnitude <= span / 5, let count = Int32(exactly: count) else {
            throw JSError.range("month out of range")
        }
        try setDay(TemporalMath.isoDateToEpochDays(iso))
        let oldDay = field(.day)
        Self.add(handle, Field.month.rawValue, count, &status)
        let newDay = field(.day)
        if oldDay != newDay && overflow == .reject { throw JSError.range("day outside target month") }
        return try TemporalMath.epochDaysToISODate(epochDay())
    }

    func difference(from start: TemporalISODate, to end: TemporalISODate, largest: TemporalUnit) throws
        -> TemporalDurationRecord
    {
        try setDay(TemporalMath.isoDateToEpochDays(start))
        let target = Double(TemporalMath.isoDateToEpochDays(end)) * 86_400_000
        let years = largest == .year ? Self.difference(handle, target, Field.year.rawValue, &status) : 0
        let months = Self.difference(handle, target, Field.month.rawValue, &status)
        let days = Self.difference(handle, target, Field.day.rawValue, &status)
        try check()
        return TemporalDurationRecord(years: Double(years), months: Double(months), days: Double(days))
    }
}
