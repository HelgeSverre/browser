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
