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

    private static func foundationCalendar(for id: String) -> Calendar {
        let identifier: Calendar.Identifier =
            switch id {
            case "gregory": .gregorian
            case "buddhist": .buddhist
            case "chinese": .chinese
            case "coptic": .coptic
            case "ethioaa": .ethiopicAmeteAlem
            case "ethiopic": .ethiopicAmeteMihret
            case "hebrew": .hebrew
            case "indian": .indian
            case "islamic-civil": .islamicCivil
            case "islamic-tbla": .islamicTabular
            case "islamic-umalqura": .islamicUmmAlQura
            case "japanese": .japanese
            case "persian": .persian
            case "roc": .republicOfChina
            default: .iso8601
            }
        var cal = Calendar(identifier: identifier)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        return cal
    }

    private static func dateAtUTCNoon(_ iso: TemporalISODate) -> Date {
        let days = TemporalMath.isoDateToEpochDays(iso)
        return Date(timeIntervalSince1970: Double(days) * 86_400 + 43_200)
    }

    private static func isoDate(from date: Date) -> TemporalISODate {
        let seconds = date.timeIntervalSince1970
        let days = Int64(floor(seconds / 86_400))
        return TemporalMath.epochDaysToISODate(days)
    }

    static func isoToCalendarDate(_ iso: TemporalISODate, calendar id: String) -> TemporalCalendarDate {
        if id == "iso8601" {
            let (week, yearOfWeek) = TemporalMath.isoWeekOfYear(iso)
            return TemporalCalendarDate(
                era: nil,
                eraYear: nil,
                year: iso.year,
                month: iso.month,
                monthCode: "M\(TemporalMath.pad(iso.month, width: 2))",
                day: iso.day,
                dayOfWeek: TemporalMath.isoDayOfWeek(iso),
                dayOfYear: TemporalMath.isoDayOfYear(iso),
                weekOfYear: week,
                yearOfWeek: yearOfWeek,
                daysInWeek: 7,
                daysInMonth: TemporalMath.isoDaysInMonth(year: iso.year, month: iso.month),
                daysInYear: TemporalMath.isoDaysInYear(iso.year),
                monthsInYear: 12,
                inLeapYear: TemporalMath.isLeapYear(iso.year)
            )
        }

        let cal = foundationCalendar(for: id)
        let probe = dateAtUTCNoon(iso)
        let comps = cal.dateComponents([.era, .year, .month, .day, .weekday, .isLeapMonth], from: probe)
        let year = comps.year ?? iso.year
        let month = comps.month ?? iso.month
        let day = comps.day ?? iso.day
        let isLeapMonth = comps.isLeapMonth ?? false
        let monthCode = "M\(TemporalMath.pad(month, width: 2))\(isLeapMonth ? "L" : "")"
        let daysInMonth = cal.range(of: .day, in: .month, for: probe)?.count ?? 30
        let daysInYear = cal.range(of: .day, in: .year, for: probe)?.count ?? 365
        let monthsInYear = cal.range(of: .month, in: .year, for: probe)?.count ?? 12
        let dayOfYear = cal.ordinality(of: .day, in: .year, for: probe) ?? 1
        let dayOfWeek = TemporalMath.isoDayOfWeek(iso)
        var era: String?
        var eraYear: Int?
        if id == "gregory" {
            era = iso.year <= 0 ? "bce" : "ce"
            eraYear = iso.year <= 0 ? 1 - iso.year : iso.year
        } else if id == "buddhist" {
            era = "be"
            eraYear = year
        }
        return TemporalCalendarDate(
            era: era,
            eraYear: eraYear,
            year: id == "gregory" ? iso.year : year,
            month: month,
            monthCode: monthCode,
            day: day,
            dayOfWeek: dayOfWeek,
            dayOfYear: dayOfYear,
            weekOfYear: nil,
            yearOfWeek: nil,
            daysInWeek: 7,
            daysInMonth: daysInMonth,
            daysInYear: daysInYear,
            monthsInYear: monthsInYear,
            inLeapYear: daysInYear > (monthsInYear == 12 && id == "gregory" ? 365 : 354)
        )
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
        guard let month = Int(code[start..<end]), (1...13).contains(month) else {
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

        let resolvedMonth: Int
        if let monthCode {
            let (mcMonth, mcLeap) = try parseMonthCode(monthCode)
            if id == "iso8601" || id == "gregory" {
                guard !mcLeap, (1...12).contains(mcMonth) else {
                    throw JSError.range("invalid monthCode '\(monthCode)' for calendar '\(id)'")
                }
            }
            if let month, month != mcMonth {
                throw JSError.range("month (\(month)) conflicts with monthCode (\(monthCode))")
            }
            resolvedMonth = mcMonth
        } else if let month {
            resolvedMonth = month
        } else {
            throw JSError.type("missing required month or monthCode field")
        }

        if id == "iso8601" || id == "gregory" {
            return try TemporalMath.regulateISODate(
                year: year,
                month: resolvedMonth,
                day: day,
                overflow: overflow
            )
        }

        let cal = foundationCalendar(for: id)
        var comps = DateComponents()
        comps.year = year
        comps.month = resolvedMonth
        comps.day = day
        comps.hour = 12
        if overflow == .reject {
            guard let date = cal.date(from: comps) else {
                throw JSError.range("invalid date for calendar '\(id)'")
            }
            let round = cal.dateComponents([.year, .month, .day], from: date)
            guard round.year == year, round.month == resolvedMonth, round.day == day else {
                throw JSError.range("invalid date for calendar '\(id)'")
            }
            return isoDate(from: date)
        }
        guard let date = cal.date(from: comps) else {
            throw JSError.range("invalid date for calendar '\(id)'")
        }
        return isoDate(from: date)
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
        if id == "iso8601" || id == "gregory" {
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

        let cal = foundationCalendar(for: id)
        var probe = dateAtUTCNoon(iso)
        if years != 0 {
            guard let next = cal.date(byAdding: .year, value: Int(years), to: probe) else {
                throw JSError.range("date overflow adding years")
            }
            probe = next
        }
        if months != 0 {
            guard let next = cal.date(byAdding: .month, value: Int(months), to: probe) else {
                throw JSError.range("date overflow adding months")
            }
            probe = next
        }
        let totalDays = days + weeks * 7
        var result = isoDate(from: probe)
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
            let sign: Int64 = dayDiff > 0 ? 1 : -1
            var years: Int64 = 0
            var months: Int64 = 0
            var intermediate = start

            if largestUnit == .year {
                let roughYears = Int64(end.year - start.year)
                if roughYears != 0 {
                    var candidateYears = roughYears
                    var probe = try addDate(
                        start,
                        calendar: id,
                        years: candidateYears,
                        months: 0,
                        weeks: 0,
                        days: 0,
                        overflow: .constrain
                    )
                    if sign > 0 {
                        while probe > end {
                            candidateYears -= 1
                            probe = try addDate(
                                start,
                                calendar: id,
                                years: candidateYears,
                                months: 0,
                                weeks: 0,
                                days: 0,
                                overflow: .constrain
                            )
                        }
                    } else {
                        while probe < end {
                            candidateYears += 1
                            probe = try addDate(
                                start,
                                calendar: id,
                                years: candidateYears,
                                months: 0,
                                weeks: 0,
                                days: 0,
                                overflow: .constrain
                            )
                        }
                    }
                    years = candidateYears
                    intermediate = probe
                }
            }

            let roughMonths = Int64((end.year - intermediate.year) * 12 + (end.month - intermediate.month))
            var candidateMonths = roughMonths
            var monthProbe = try addDate(
                intermediate,
                calendar: id,
                years: 0,
                months: candidateMonths,
                weeks: 0,
                days: 0,
                overflow: .constrain
            )
            if sign > 0 {
                while monthProbe > end {
                    candidateMonths -= 1
                    monthProbe = try addDate(
                        intermediate,
                        calendar: id,
                        years: 0,
                        months: candidateMonths,
                        weeks: 0,
                        days: 0,
                        overflow: .constrain
                    )
                }
            } else {
                while monthProbe < end {
                    candidateMonths += 1
                    monthProbe = try addDate(
                        intermediate,
                        calendar: id,
                        years: 0,
                        months: candidateMonths,
                        weeks: 0,
                        days: 0,
                        overflow: .constrain
                    )
                }
            }
            months = candidateMonths
            let remDays = TemporalMath.isoDateToEpochDays(end) - TemporalMath.isoDateToEpochDays(monthProbe)
            return TemporalDurationRecord(
                years: Double(years),
                months: Double(months),
                days: Double(remDays)
            )
        default:
            return TemporalDurationRecord(days: Double(dayDiff))
        }
    }
}
