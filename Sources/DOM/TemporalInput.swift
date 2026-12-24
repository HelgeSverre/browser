/// HTML §2.3.5 and §4.10.5. Validation compares calendar values in their
/// step units. No host calendar, time zone or daylight-saving conversion
/// participates in the arithmetic for local dates and times.
struct TemporalInput {
    let serialized: String
    let units: Double

    init?(_ text: String, type: String) {
        switch type {
        case "time":
            guard let time = Self.time(text[...]) else { return nil }
            serialized = text
            units = time.seconds
        case "datetime-local":
            guard let split = text.firstIndex(where: { $0 == "T" || $0 == " " }),
                let days = Self.calendarUnits(text[..<split], type: "date"),
                let time = Self.time(text[text.index(after: split)...])
            else { return nil }
            serialized = text[..<split] + "T" + time.normalized
            units = days * 86400 + time.seconds
        default:
            guard let n = Self.calendarUnits(text[...], type: type) else { return nil }
            serialized = text
            units = n
        }
    }

    static let types: Set<String> = ["date", "month", "week", "time", "datetime-local"]
    private static let day = 86_400_000.0

    /// Week 0 starts on the Monday three days before 1970-01-01.
    func milliseconds(type: String) -> Double {
        switch type {
        case "date": return units * Self.day
        case "week": return (units * 7 - 3) * Self.day
        case "month":
            let (year, month) = Self.yearAndMonth(units)
            return Self.days(year: year, month: month) * Self.day
        default: return (units * 1000).rounded()
        }
    }

    static func text(milliseconds: Double, type: String) -> String? {
        let days = (milliseconds / day).rounded(.down)
        switch type {
        case "date": return text(units: days, type: type)
        case "week": return text(units: ((days + 3) / 7).rounded(.down), type: type)
        case "month":
            guard let date = date(days) else { return nil }
            return text(units: Double((date.year - 1970) * 12 + date.month - 1), type: type)
        default: return text(units: milliseconds / 1000, type: type)
        }
    }

    /// The valid string for a value, or nil outside the years that HTML can write.
    static func text(units: Double, type: String) -> String? {
        guard units.isFinite, abs(units) < 1e13 else { return nil }
        func padded(_ value: Int, _ width: Int) -> String {
            let text = String(value)
            return String(repeating: "0", count: max(0, width - text.count)) + text
        }
        switch type {
        case "month":
            let (year, month) = yearAndMonth(units)
            return year > 0 ? "\(padded(year, 4))-\(padded(month, 2))" : nil
        case "date":
            guard let date = date(units) else { return nil }
            return "\(padded(date.year, 4))-\(padded(date.month, 2))-\(padded(date.day, 2))"
        case "week":
            // The Thursday decides which year a week belongs to.
            let thursday = units * 7
            guard let date = date(thursday) else { return nil }
            let week = Int(thursday - days(year: date.year, month: 1)) / 7 + 1
            return "\(padded(date.year, 4))-W\(padded(week, 2))"
        default:
            let total = (units * 1000).rounded()
            let days = (total / day).rounded(.down)
            let rest = Int(total - days * day)
            var time = "\(padded(rest / 3_600_000, 2)):\(padded(rest / 60000 % 60, 2))"
            if rest % 60000 != 0 { time += ":" + padded(rest / 1000 % 60, 2) }
            if rest % 1000 != 0 { time += "." + padded(rest % 1000, 3) }
            guard let clock = Self.time(time[...])?.normalized else { return nil }
            guard type == "datetime-local" else { return clock }
            return text(units: days, type: "date").map { $0 + "T" + clock }
        }
    }

    private static func yearAndMonth(_ months: Double) -> (year: Int, month: Int) {
        let years = (months / 12).rounded(.down)
        return (1970 + Int(years), Int(months - years * 12) + 1)
    }

    private static func days(year: Int, month: Int) -> Double {
        // Counting from March puts the leap day at the end of the year.
        let y = month > 2 ? year : year - 1
        let dayOfYear = (153 * (month > 2 ? month - 3 : month + 9) + 2) / 5
        return Double(
            y * 365 + floorDivide(y, 4) - floorDivide(y, 100) + floorDivide(y, 400) + dayOfYear - 719468
        )
    }

    private static func floorDivide(_ value: Int, _ divisor: Int) -> Int {
        Int((Double(value) / Double(divisor)).rounded(.down))
    }

    private static func date(_ days: Double) -> (year: Int, month: Int, day: Int)? {
        var year = 1970 + Int((days / 365.2425).rounded(.down))
        while Self.days(year: year, month: 1) > days { year -= 1 }
        while Self.days(year: year + 1, month: 1) <= days { year += 1 }
        guard year > 0, let month = (1...12).last(where: { Self.days(year: year, month: $0) <= days }) else {
            return nil
        }
        return (year, month, Int(days - Self.days(year: year, month: month)) + 1)
    }

    private static func calendarUnits(_ text: Substring, type: String) -> Double? {
        guard let match = text.wholeMatch(of: /([0-9]{4,})-(W?)([0-9]{2})(?:-([0-9]{2}))?/),
            let year = Double(match.1), year > 0,
            let part = Int(match.3), part > 0,
            (type == "week") == (match.2 == "W"),
            (type == "date") == (match.4 != nil)
        else { return nil }
        // Gregorian weekdays and leap years repeat every 400 years.
        let cycle = match.1.utf8.reduce(0) { ($0 * 10 + Int($1 - 48)) % 400 }
        let leap = cycle % 4 == 0 && (cycle % 100 != 0 || cycle == 0)
        let previous = year - 1
        // Days before January 1, relative to the 719162 days before 1970.
        let start =
            previous * 365 + (previous / 4).rounded(.down)
            - (previous / 100).rounded(.down) + (previous / 400).rounded(.down) - 719162
        if type == "week" {
            // Monday = 0. Week one contains January 4. The epoch for a
            // week input is the Monday three days before 1970-01-01.
            let y = (cycle + 399) % 400
            let weekday = (y + y / 4 - y / 100) % 7
            let hasExtraWeek = weekday == 3 || (weekday == 2 && leap)
            guard part <= (hasExtraWeek ? 53 : 52) else { return nil }
            let monday = start - Double(weekday) + (weekday > 3 ? 7 : 0)
            return (monday + 3) / 7 + Double(part - 1)
        }
        guard part <= 12 else { return nil }
        if type == "month" { return (year - 1970) * 12 + Double(part - 1) }
        let lengths = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
        guard let raw = match.4, let day = Int(raw), (1...lengths[part - 1]).contains(day) else { return nil }
        return start + Double(lengths.prefix(part - 1).reduce(0, +) + day - 1)
    }

    private static func time(_ text: Substring) -> (seconds: Double, normalized: String)? {
        guard let match = text.wholeMatch(of: /([0-9]{2}):([0-9]{2})(?::([0-9]{2})(?:\.([0-9]{1,3}))?)?/),
            let hour = Int(match.1), hour < 24,
            let minute = Int(match.2), minute < 60,
            let second = Int(match.3 ?? "0"), second < 60
        else { return nil }
        var fraction = match.4 ?? ""
        while fraction.last == "0" { fraction.removeLast() }
        var normalized = "\(match.1):\(match.2)"
        if second != 0 || !fraction.isEmpty { normalized += ":\(match.3 ?? "00")" }
        if !fraction.isEmpty { normalized += ".\(fraction)" }
        let seconds = Double(hour * 3600 + minute * 60 + second) + (Double("0." + fraction) ?? 0)
        return (seconds, normalized)
    }
}
