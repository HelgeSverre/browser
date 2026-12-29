import Foundation

/// Calendar date fields projected from an ISO 8601 date in a given calendar.
struct TemporalCalendarDate {
    var era: String?
    var eraYear: Int?
    var year: Int
    var month: Int
    var monthCode: String
    var day: Int
    var dayOfWeek: Int
    var dayOfYear: Int
    var weekOfYear: Int?
    var yearOfWeek: Int?
    var daysInWeek: Int
    var daysInMonth: Int
    var daysInYear: Int
    var monthsInYear: Int
    var inLeapYear: Bool
}

enum TemporalCalendar {
    /// Supported BCP 47 calendar identifiers per ECMA-402 / Temporal.
    private static let canonicalAliases: [String: String] = [
        "iso8601": "iso8601",
        "gregory": "gregory",
        "buddhist": "buddhist",
        "chinese": "chinese",
        "coptic": "coptic",
        "dangi": "dangi",
        "ethioaa": "ethioaa",
        "ethiopic-amete-alem": "ethioaa",
        "ethiopic": "ethiopic",
        "hebrew": "hebrew",
        "indian": "indian",
        "islamic-civil": "islamic-civil",
        "islamicc": "islamic-civil",
        "islamic-tbla": "islamic-tbla",
        "islamic-umalqura": "islamic-umalqura",
        "japanese": "japanese",
        "persian": "persian",
        "roc": "roc",
    ]

    static func canonicalize(_ input: String) throws -> String {
        let lower = input.lowercased()
        guard let canonical = canonicalAliases[lower] else {
            throw JSError.range("unsupported calendar '\(input)'")
        }
        return canonical
    }

    static func formatCalendarAnnotation(_ calendar: String, show: TemporalShowCalendar) -> String {
        switch show {
        case .never: ""
        case .always: "[u-ca=\(calendar)]"
        case .critical: "[!u-ca=\(calendar)]"
        case .auto: calendar == "iso8601" ? "" : "[u-ca=\(calendar)]"
        }
    }

    // These calendars share the proleptic Gregorian months and leap rule.
    private static func yearOffset(_ id: String) -> Int? {
        switch id {
        case "iso8601", "gregory", "japanese": 0
        case "buddhist": 543
        case "roc": -1911
        default: nil
        }
    }

    private static let japaneseEras: [(name: String, start: TemporalISODate)] = [
        ("reiwa", .init(year: 2019, month: 5, day: 1)),
        ("heisei", .init(year: 1989, month: 1, day: 8)),
        ("showa", .init(year: 1926, month: 12, day: 25)),
        ("taisho", .init(year: 1912, month: 7, day: 30)),
        ("meiji", .init(year: 1868, month: 9, day: 8)),
    ]

    static func hasEras(_ id: String) -> Bool {
        id != "iso8601" && id != "chinese" && id != "dangi"
    }

    static func era(for id: String, year: Int, iso: TemporalISODate) -> (String?, Int?) {
        switch id {
        case "japanese":
            if let entry = japaneseEras.first(where: { iso >= $0.start }) {
                return (entry.name, year - entry.start.year + 1)
            }
            fallthrough
        case "gregory": return year > 0 ? ("ce", year) : ("bce", 1 - year)
        case "roc": return year > 0 ? ("roc", year) : ("broc", 1 - year)
        case "islamic-civil", "islamic-tbla", "islamic-umalqura":
            return year > 0 ? ("ah", year) : ("bh", 1 - year)
        case "buddhist": return ("be", year)
        case "ethioaa": return ("aa", year)
        case "ethiopic": return year > 0 ? ("am", year) : ("aa", year + 5500)
        case "hebrew", "coptic": return ("am", year)
        case "persian": return ("ap", year)
        case "indian": return ("shaka", year)
        default: return (nil, nil)
        }
    }

    static func resolveYear(calendar: String, year: Int?, era: String?, eraYear: Int?) throws -> Int? {
        if era == nil && eraYear == nil { return year }
        guard let era, let eraYear else { throw JSError.type("era and eraYear must be provided together") }
        guard Int32(exactly: eraYear) != nil else { throw JSError.range("eraYear out of range") }
        let resolved: Int
        switch (calendar, era.lowercased()) {
        case ("gregory", "ce"), ("gregory", "ad"), ("japanese", "ce"), ("roc", "roc"),
            ("hebrew", "am"), ("coptic", "am"), ("ethiopic", "am"), ("ethioaa", "aa"),
            ("buddhist", "be"), ("indian", "shaka"), ("persian", "ap"):
            resolved = eraYear
        case ("gregory", "bce"), ("gregory", "bc"), ("japanese", "bce"), ("roc", "broc"):
            resolved = 1 - eraYear
        case ("ethiopic", "aa"): resolved = eraYear - 5500
        case ("japanese", let name):
            guard let entry = japaneseEras.first(where: { $0.name == name }) else {
                throw JSError.range("invalid era")
            }
            resolved = entry.start.year - 1 + eraYear
        case (let id, "ah") where id.hasPrefix("islamic"): resolved = eraYear
        case (let id, "bh") where id.hasPrefix("islamic"): resolved = 1 - eraYear
        default: throw JSError.range("unknown era for calendar")
        }
        if let year, year != resolved { throw JSError.range("inconsistent year and eraYear") }
        return resolved
    }

    static func isoToCalendarDate(_ iso: TemporalISODate, calendar id: String) throws -> TemporalCalendarDate
    {
        guard let offset = yearOffset(id) else { return try TemporalCalendarData(id).date(iso) }
        let (week, yearOfWeek) = TemporalMath.isoWeekOfYear(iso)
        let year = iso.year + offset
        let (era, eraYear) = era(for: id, year: year, iso: iso)
        return TemporalCalendarDate(
            era: era,
            eraYear: eraYear,
            year: year,
            month: iso.month,
            monthCode: "M\(TemporalMath.pad(iso.month, width: 2))",
            day: iso.day,
            dayOfWeek: TemporalMath.isoDayOfWeek(iso),
            dayOfYear: TemporalMath.isoDayOfYear(iso),
            weekOfYear: id == "iso8601" ? week : nil,
            yearOfWeek: id == "iso8601" ? yearOfWeek : nil,
            daysInWeek: 7,
            daysInMonth: TemporalMath.isoDaysInMonth(year: iso.year, month: iso.month),
            daysInYear: TemporalMath.isoDaysInYear(iso.year),
            monthsInYear: 12,
            inLeapYear: TemporalMath.isLeapYear(iso.year)
        )
    }

    static func firstOfMonth(_ iso: TemporalISODate, calendar: String) throws -> TemporalISODate {
        let day = try isoToCalendarDate(iso, calendar: calendar).day
        return TemporalMath.addDays(iso, Int64(1 - day))
    }

    static func monthDayReference(_ iso: TemporalISODate, calendar id: String) throws -> TemporalISODate {
        if yearOffset(id) != nil { return TemporalISODate(year: 1972, month: iso.month, day: iso.day) }
        let fields = try isoToCalendarDate(iso, calendar: id)
        return try monthDayReference(
            calendar: id,
            code: fields.monthCode,
            day: fields.day,
            overflow: .constrain
        )
    }

    /// NonISOMonthDayToISOReferenceDate prefers the latest matching date
    /// in 1900...1972, then the earliest in 1973...2035 for rare leap months.
    static func monthDayReference(calendar id: String, code: String, day: Int, overflow: TemporalOverflow)
        throws -> TemporalISODate
    {
        if let offset = yearOffset(id) {
            return try dateFromFields(
                calendar: id,
                year: 1972 + offset,
                month: nil,
                monthCode: code,
                day: day,
                overflow: overflow
            )
        }
        let data = try TemporalCalendarData(id)
        func year(_ y: Int, _ m: Int, _ d: Int) throws -> Int {
            try data.date(TemporalISODate(year: y, month: m, day: d)).year
        }
        let pivot = try year(1972, 12, 31)
        let first = try year(1900, 1, 1)
        let last = try year(2035, 12, 31)
        var best: (day: Int, date: TemporalISODate)?
        for backwards in [true, false] {
            let years = stride(from: pivot, through: backwards ? first : last, by: backwards ? -1 : 1)
            for year in years {
                guard let m = try data.months(in: year).first(where: { $0.code == code }) else { continue }
                let d = min(day, m.length)
                let iso = TemporalMath.epochDaysToISODate(m.start + Int64(d - 1))
                guard (backwards ? 1900...1972 : 1973...2035).contains(iso.year) else { continue }
                if d == day { return iso }
                if d > (best?.day ?? 0) { best = (d, iso) }
            }
        }
        if overflow == .constrain, let best { return best.date }
        throw JSError.range("month and day have no calendar reference date")
    }

    static func parseMonthCode(_ code: String) throws -> (month: Int, isLeap: Bool) {
        guard code.hasPrefix("M"), code.count == 3 || code.count == 4 else {
            throw JSError.range("invalid monthCode '\(code)'")
        }
        let isLeap = code.count == 4
        if isLeap && code.last != "L" {
            throw JSError.range("invalid monthCode '\(code)'")
        }
        let start = code.index(after: code.startIndex)
        let end = code.index(start, offsetBy: 2)
        guard code[start..<end].utf8.allSatisfy({ (48...57).contains($0) }),
            let month = Int(code[start..<end])
        else {
            throw JSError.range("invalid monthCode '\(code)'")
        }
        return (month, isLeap)
    }

    static func dateFromFields(
        calendar id: String,
        year: Int?,
        month: Int?,
        monthCode: String?,
        day: Int?,
        overflow: TemporalOverflow
    ) throws -> TemporalISODate {
        guard let year else { throw JSError.type("missing required year field") }
        guard let day else { throw JSError.type("missing required day field") }

        guard month != nil || monthCode != nil else { throw JSError.type("month or monthCode required") }
        if let offset = yearOffset(id) {
            let (isoYear, overflowed) = year.subtractingReportingOverflow(offset)
            guard !overflowed else { throw JSError.range("year out of range") }
            var resolved = month
            if let monthCode {
                let (number, leap) = try parseMonthCode(monthCode)
                guard !leap, (1...12).contains(number), month == nil || month == number else {
                    throw JSError.range("invalid or inconsistent month code")
                }
                resolved = number
            }
            return try TemporalMath.regulateISODate(
                year: isoYear,
                month: resolved!,
                day: day,
                overflow: overflow
            )
        }

        let months = try TemporalCalendarData(id).months(in: year)
        guard !months.isEmpty else { throw JSError.range("invalid calendar year") }
        let selected: TemporalCalendarData.Month
        if let monthCode {
            let (number, leap) = try parseMonthCode(monthCode)
            var index = months.firstIndex { $0.code == monthCode }
            if index == nil && leap && overflow == .constrain {
                if id == "hebrew" && number == 5 {
                    index = months.firstIndex { $0.code == "M06" }
                } else if id == "chinese" || id == "dangi" {
                    index = months.firstIndex { $0.code == String(monthCode.dropLast()) }
                }
            }
            guard let index, month == nil || month == index + 1 else {
                throw JSError.range("invalid or inconsistent month code")
            }
            selected = months[index]
        } else {
            let ordinal = min(month!, months.count)
            guard ordinal > 0, overflow == .constrain || ordinal == month else {
                throw JSError.range("invalid month")
            }
            selected = months[ordinal - 1]
        }
        guard day > 0, overflow == .constrain || day <= selected.length else {
            throw JSError.range("invalid day")
        }
        return TemporalMath.epochDaysToISODate(selected.start + Int64(min(day, selected.length) - 1))
    }

    static func addDate(
        _ iso: TemporalISODate,
        calendar id: String,
        years: Int64,
        months: Int64,
        weeks: Int64,
        days: Int64,
        overflow: TemporalOverflow
    ) throws -> TemporalISODate {
        if yearOffset(id) != nil {
            var y = Int64(iso.year) + years
            var m = Int64(iso.month) + months
            if m > 12 || m < 1 {
                let zeroBased = m - 1
                var dy = zeroBased / 12
                var rem = zeroBased % 12
                if rem < 0 {
                    dy -= 1
                    rem += 12
                }
                y += dy
                m = rem + 1
            }
            let regulated = try TemporalMath.regulateISODate(
                year: Int(y),
                month: Int(m),
                day: iso.day,
                overflow: overflow
            )
            let totalDays = days + weeks * 7
            let result = TemporalMath.addDays(regulated, totalDays)
            guard TemporalMath.isoDateWithinLimits(result) else {
                throw JSError.range("resulting date is outside valid Temporal range")
            }
            return result
        }

        var result = iso
        if years != 0 {
            let fields = try isoToCalendarDate(iso, calendar: id)
            result = try dateFromFields(
                calendar: id,
                year: fields.year + Int(years),
                month: nil,
                monthCode: fields.monthCode,
                day: fields.day,
                overflow: overflow
            )
        }
        if months != 0 {
            result = try TemporalCalendarData(id).addingMonths(months, to: result, overflow: overflow)
        }
        let totalDays = days + weeks * 7
        if totalDays != 0 {
            result = TemporalMath.addDays(result, totalDays)
        }
        guard TemporalMath.isoDateWithinLimits(result) else {
            throw JSError.range("resulting date is outside valid Temporal range")
        }
        return result
    }

    static func differenceDate(
        from start: TemporalISODate,
        to end: TemporalISODate,
        calendar id: String,
        largestUnit: TemporalUnit
    ) throws -> TemporalDurationRecord {
        let dayDiff = TemporalMath.isoDateToEpochDays(end) - TemporalMath.isoDateToEpochDays(start)
        if dayDiff == 0 { return .zero }

        switch largestUnit {
        case .day:
            return TemporalDurationRecord(days: Double(dayDiff))
        case .week:
            let weeks = dayDiff / 7
            let days = dayDiff % 7
            return TemporalDurationRecord(weeks: Double(weeks), days: Double(days))
        case .month, .year:
            let sign = dayDiff > 0 ? 1 : -1
            // ISODateSurpasses compares the original day *before* constraining
            // it. For instance, February 28 falls short of January 31 + 1 month.
            if yearOffset(id) != nil {
                var count = (end.year - start.year) * 12 + end.month - start.month
                if (end.day - start.day) * sign < 0 { count -= sign }
                let years = largestUnit == .year ? count / 12 : 0
                let anchor = try addDate(
                    start,
                    calendar: id,
                    years: 0,
                    months: Int64(count),
                    weeks: 0,
                    days: 0,
                    overflow: .constrain
                )
                let days = TemporalMath.isoDateToEpochDays(end) - TemporalMath.isoDateToEpochDays(anchor)
                return TemporalDurationRecord(
                    years: Double(years),
                    months: Double(count - 12 * years),
                    days: Double(days)
                )
            }
            return try TemporalCalendarData(id).difference(from: start, to: end, largest: largestUnit)
        default:
            return TemporalDurationRecord(days: Double(dayDiff))
        }
    }
}
