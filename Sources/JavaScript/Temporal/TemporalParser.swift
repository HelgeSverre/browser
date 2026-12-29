import Foundation

/// Parsed RFC 9557 / IXDTF + ISO 8601 Temporal string components.
struct ParsedTemporalString {
    var date: TemporalISODate?
    var time: TemporalISOTime?
    var hasTimeZoneUTCDesignator = false
    var offsetText: String?
    var offsetNanoseconds: Int64?
    var timeZoneAnnotation: String?
    var calendar: String?
    var isYearMonthOnly = false
    var isMonthDayOnly = false
}

enum TemporalParser {
    /// Parses an ISO 8601 / RFC 9557 date-time string for `Instant`, `ZonedDateTime`, `PlainDate`,
    /// `PlainDateTime`, `PlainYearMonth`, or `PlainMonthDay`.
    static func parseDateTimeString(_ input: String) throws -> ParsedTemporalString {
        guard !input.isEmpty else {
            throw JSError.range("empty Temporal ISO string")
        }
        var cursor = input.startIndex
        let end = input.endIndex

        func peek() -> Character? {
            cursor < end ? input[cursor] : nil
        }
        func advance() -> Character {
            let ch = input[cursor]
            cursor = input.index(after: cursor)
            return ch
        }
        func isASCIIDigit(_ ch: Character?) -> Bool {
            guard let ch, let ascii = ch.asciiValue else { return false }
            return ascii >= 48 && ascii <= 57
        }
        func readDigits(_ count: Int) throws -> Int {
            var value = 0
            for _ in 0..<count {
                guard let ch = peek(), let d = ch.asciiValue, d >= 48 && d <= 57 else {
                    throw JSError.range("invalid Temporal ISO string: '\(input)'")
                }
                _ = advance()
                value = value * 10 + Int(d - 48)
            }
            return value
        }

        // A short month-day can omit its leading double hyphen.
        var result = ParsedTemporalString()
        let prefix = input.prefix { $0 != "[" }
        if input.hasPrefix("--")
            || (prefix.count == 4 || (prefix.count == 5 && prefix.dropFirst(2).first == "-"))
        {
            if input.hasPrefix("--") { cursor = input.index(cursor, offsetBy: 2) }
            let month = try readDigits(2)
            if peek() == "-" { _ = advance() }
            let day = try readDigits(2)
            guard TemporalMath.isValidISODate(year: 1972, month: month, day: day) else {
                throw JSError.range("invalid ISO month-day in '\(input)'")
            }
            result.date = TemporalISODate(year: 1972, month: month, day: day)
            result.isMonthDayOnly = true
            try parseAnnotations(&result, input: input, cursor: &cursor)
            guard cursor == end else {
                throw JSError.range("unexpected trailing characters in '\(input)'")
            }
            return result
        }

        // Year: `YYYY` or `±YYYYYY` (reject `-000000`)
        let year: Int
        if let first = peek(), first == "+" || first == "-" {
            let negative = first != "+"
            _ = advance()
            let digits = try readDigits(6)
            if negative && digits == 0 {
                throw JSError.range("signed negative zero year '-000000' is invalid")
            }
            year = negative ? -digits : digits
        } else {
            year = try readDigits(4)
        }

        if cursor == end || peek() == "[" {
            throw JSError.range("incomplete ISO date string: '\(input)'")
        }

        let hasDateHyphen = peek() == "-"
        if hasDateHyphen { _ = advance() }
        let month = try readDigits(2)
        guard (1...12).contains(month) else {
            throw JSError.range("invalid ISO month \(month) in '\(input)'")
        }

        var day = 1
        var sawDay = false
        if let next = peek(), next == "-" || isASCIIDigit(next) {
            if hasDateHyphen {
                guard next == "-" else {
                    throw JSError.range("mixed extended/basic ISO date format in '\(input)'")
                }
                _ = advance()
            } else if next == "-" {
                throw JSError.range("mixed basic/extended ISO date format in '\(input)'")
            }
            day = try readDigits(2)
            sawDay = true
        }
        guard TemporalMath.isValidISODate(year: year, month: month, day: day) else {
            throw JSError.range("invalid ISO date \(year)-\(month)-\(day) in '\(input)'")
        }
        result.date = TemporalISODate(year: year, month: month, day: day)
        if !sawDay {
            result.isYearMonthOnly = true
        }

        // Optional time separator: `T`, `t`, or ASCII space ` `
        if sawDay, let sep = peek(), sep == "T" || sep == "t" || sep == " " {
            _ = advance()
            result.time = try parseTimeComponent(input: input, cursor: &cursor)
        }

        // Optional UTC designator `Z`/`z` or numeric offset `±HH[:MM[:SS[.fffffffff]]]`
        if result.time != nil, let tz = peek() {
            if tz == "Z" || tz == "z" {
                _ = advance()
                result.hasTimeZoneUTCDesignator = true
            } else if tz == "+" || tz == "-" {
                let offsetStart = cursor
                let offsetNS = try parseOffset(input: input, cursor: &cursor, allowSubMinute: true)
                result.offsetNanoseconds = offsetNS
                result.offsetText = String(input[offsetStart..<cursor])
            }
        }

        try parseAnnotations(&result, input: input, cursor: &cursor)
        guard cursor == end else {
            throw JSError.range("unexpected trailing characters in '\(input)'")
        }
        return result
    }

    static func parseTimeString(_ input: String) throws -> ParsedTemporalString {
        guard !input.isEmpty else { throw JSError.range("empty Temporal time string") }
        // If it starts with a date (e.g. `2020-01-01T12:30` or `+002020-...`), parse as full date-time.
        if let first = input.first, first == "+" || first == "-" {
            let parsed = try parseDateTimeString(input)
            guard parsed.time != nil, !parsed.hasTimeZoneUTCDesignator else {
                throw JSError.range("invalid PlainTime string: '\(input)'")
            }
            return parsed
        }
        var cursor = input.startIndex
        if let t = input.first, t == "T" || t == "t" {
            cursor = input.index(after: cursor)
            var result = ParsedTemporalString()
            result.time = try parseTimeComponent(input: input, cursor: &cursor)
            try parseTrailingOffsetAndAnnotations(&result, input: input, cursor: &cursor)
            return result
        }
        // Without a designator, a valid MonthDay or YearMonth takes precedence.
        if let parsed = try? parseDateTimeString(input), parsed.isMonthDayOnly || parsed.isYearMonthOnly {
            throw JSError.range("ambiguous time requires a T prefix")
        }
        // Try parsing time first; fall back to full date-time if invalid.
        do {
            var result = ParsedTemporalString()
            result.time = try parseTimeComponent(input: input, cursor: &cursor)
            try parseTrailingOffsetAndAnnotations(&result, input: input, cursor: &cursor)
            return result
        } catch {
            let parsed = try parseDateTimeString(input)
            guard parsed.time != nil, !parsed.hasTimeZoneUTCDesignator else {
                throw JSError.range("invalid PlainTime string: '\(input)'")
            }
            return parsed
        }
    }

    private static func parseTrailingOffsetAndAnnotations(
        _ result: inout ParsedTemporalString,
        input: String,
        cursor: inout String.Index
    ) throws {
        if cursor < input.endIndex {
            let ch = input[cursor]
            if ch == "Z" || ch == "z" {
                throw JSError.range("UTC designator 'Z' is not allowed in PlainTime string: '\(input)'")
            }
            if ch == "+" || ch == "-" {
                let start = cursor
                result.offsetNanoseconds = try parseOffset(
                    input: input,
                    cursor: &cursor,
                    allowSubMinute: true
                )
                result.offsetText = String(input[start..<cursor])
            }
        }
        try parseAnnotations(&result, input: input, cursor: &cursor)
        guard cursor == input.endIndex else {
            throw JSError.range("unexpected trailing characters in '\(input)'")
        }
    }

    private static func parseTimeComponent(
        input: String,
        cursor: inout String.Index
    ) throws -> TemporalISOTime {
        let end = input.endIndex
        func peek() -> Character? { cursor < end ? input[cursor] : nil }
        func advance() -> Character {
            let ch = input[cursor]
            cursor = input.index(after: cursor)
            return ch
        }
        func isASCIIDigit(_ ch: Character?) -> Bool {
            guard let ch, let a = ch.asciiValue else { return false }
            return a >= 48 && a <= 57
        }
        func readDigits(_ count: Int) throws -> Int {
            var value = 0
            for _ in 0..<count {
                guard let ch = peek(), let d = ch.asciiValue, d >= 48 && d <= 57 else {
                    throw JSError.range("invalid time component in '\(input)'")
                }
                _ = advance()
                value = value * 10 + Int(d - 48)
            }
            return value
        }

        let hour = try readDigits(2)
        guard (0...23).contains(hour) else {
            throw JSError.range("invalid hour \(hour) in '\(input)'")
        }
        var minute = 0
        var second = 0
        var subsecond = 0

        if let next = peek(), next == ":" || isASCIIDigit(next) {
            let hasColon = next == ":"
            if hasColon { _ = advance() }
            minute = try readDigits(2)
            guard (0...59).contains(minute) else {
                throw JSError.range("invalid minute \(minute) in '\(input)'")
            }
            if let sNext = peek(), sNext == ":" || isASCIIDigit(sNext) {
                if hasColon {
                    guard sNext == ":" else {
                        throw JSError.range("mixed time separator format in '\(input)'")
                    }
                    _ = advance()
                } else if sNext == ":" {
                    throw JSError.range("mixed time separator format in '\(input)'")
                }
                second = try readDigits(2)
                // Leap second `:60` clamps to `:59` per Temporal spec.
                if second == 60 { second = 59 }
                guard (0...59).contains(second) else {
                    throw JSError.range("invalid second \(second) in '\(input)'")
                }
                if let dot = peek(), dot == "." || dot == "," {
                    _ = advance()
                    subsecond = try parseFractionNanoseconds(input: input, cursor: &cursor)
                }
            }
        }

        return TemporalISOTime(
            hour: hour,
            minute: minute,
            second: second,
            millisecond: subsecond / 1_000_000,
            microsecond: (subsecond / 1_000) % 1_000,
            nanosecond: subsecond % 1_000
        )
    }

    private static func parseFractionNanoseconds(
        input: String,
        cursor: inout String.Index
    ) throws -> Int {
        var digits = 0
        var scale = 100_000_000
        var value = 0
        while cursor < input.endIndex, let a = input[cursor].asciiValue, a >= 48 && a <= 57 {
            digits += 1
            guard digits <= 9 else {
                throw JSError.range("too many fractional second digits in '\(input)'")
            }
            value += Int(a - 48) * scale
            scale /= 10
            cursor = input.index(after: cursor)
        }
        guard digits > 0 else {
            throw JSError.range("expected fractional digits in '\(input)'")
        }
        return value
    }

    /// Parses a numeric UTC offset `±HH[:MM[:SS[.fffffffff]]]`.
    static func parseOffset(
        input: String,
        cursor: inout String.Index,
        allowSubMinute: Bool = true
    ) throws -> Int64 {
        let end = input.endIndex
        guard cursor < end else { throw JSError.range("expected UTC offset in '\(input)'") }
        let signChar = input[cursor]
        guard signChar == "+" || signChar == "-" else {
            throw JSError.range("invalid UTC offset sign in '\(input)'")
        }
        let negative = signChar != "+"
        cursor = input.index(after: cursor)

        func readDigits(_ count: Int) throws -> Int {
            var value = 0
            for _ in 0..<count {
                guard cursor < end, let a = input[cursor].asciiValue, a >= 48 && a <= 57 else {
                    throw JSError.range("invalid UTC offset in '\(input)'")
                }
                value = value * 10 + Int(a - 48)
                cursor = input.index(after: cursor)
            }
            return value
        }

        let hour = try readDigits(2)
        guard (0...23).contains(hour) else {
            throw JSError.range("UTC offset hour out of range in '\(input)'")
        }
        var minute = 0
        var second = 0
        var ns = 0
        if cursor < end {
            let next = input[cursor]
            if next == ":" || (next.asciiValue.map { $0 >= 48 && $0 <= 57 } == true) {
                let hasColon = next == ":"
                if hasColon { cursor = input.index(after: cursor) }
                minute = try readDigits(2)
                guard (0...59).contains(minute) else {
                    throw JSError.range("UTC offset minute out of range in '\(input)'")
                }
                if cursor < end {
                    let sNext = input[cursor]
                    if sNext == ":" || (sNext.asciiValue.map { $0 >= 48 && $0 <= 57 } == true) {
                        guard allowSubMinute else {
                            throw JSError.range("sub-minute UTC offset not allowed in '\(input)'")
                        }
                        if hasColon {
                            guard sNext == ":" else {
                                throw JSError.range("mixed UTC offset format in '\(input)'")
                            }
                            cursor = input.index(after: cursor)
                        } else if sNext == ":" {
                            throw JSError.range("mixed UTC offset format in '\(input)'")
                        }
                        second = try readDigits(2)
                        guard (0...59).contains(second) else {
                            throw JSError.range("UTC offset second out of range in '\(input)'")
                        }
                        if cursor < end, input[cursor] == "." || input[cursor] == "," {
                            cursor = input.index(after: cursor)
                            ns = try parseFractionNanoseconds(input: input, cursor: &cursor)
                        }
                    }
                }
            }
        }
        let total =
            Int64(hour) * 3_600_000_000_000
            + Int64(minute) * 60_000_000_000
            + Int64(second) * 1_000_000_000
            + Int64(ns)
        return negative ? -total : total
    }

    static func parseAnnotations(
        _ result: inout ParsedTemporalString,
        input: String,
        cursor: inout String.Index
    ) throws {
        var sawTimeZone = false
        var sawKey = false
        var criticalCalendar = false
        while cursor < input.endIndex, input[cursor] == "[" {
            cursor = input.index(after: cursor)
            var critical = false
            if cursor < input.endIndex, input[cursor] == "!" {
                critical = true
                cursor = input.index(after: cursor)
            }
            guard let close = input[cursor...].firstIndex(of: "]") else {
                throw JSError.range("unterminated annotation in '\(input)'")
            }
            let body = String(input[cursor..<close])
            cursor = input.index(after: close)
            guard !body.isEmpty else {
                throw JSError.range("empty annotation in '\(input)'")
            }
            if let eq = body.firstIndex(of: "=") {
                let key = String(body[..<eq])
                let value = String(body[body.index(after: eq)...])
                sawKey = true
                let parts = value.split(separator: "-", omittingEmptySubsequences: false)
                guard let first = key.utf8.first, first == 95 || (97...122).contains(first),
                    key.utf8.allSatisfy({
                        $0 == 95 || $0 == 45 || (97...122).contains($0) || (48...57).contains($0)
                    }),
                    !parts.isEmpty,
                    parts.allSatisfy({
                        !$0.isEmpty && $0.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
                    })
                else {
                    throw JSError.range("invalid annotation '\(body)' in '\(input)'")
                }
                if key == "u-ca" {
                    if result.calendar != nil && (critical || criticalCalendar) {
                        throw JSError.range("duplicate critical calendar annotation in '\(input)'")
                    }
                    if result.calendar == nil {
                        result.calendar = value
                    }
                    criticalCalendar = critical
                } else if critical {
                    throw JSError.range("unsupported critical annotation '\(key)' in '\(input)'")
                }
            } else {
                guard !sawTimeZone, !sawKey else {
                    throw JSError.range("duplicate time zone annotation in '\(input)'")
                }
                if body.first == "+" || body.first == "-" {
                    var index = body.startIndex
                    _ = try parseOffset(input: body, cursor: &index, allowSubMinute: false)
                    guard index == body.endIndex else { throw JSError.range("invalid offset annotation") }
                } else {
                    for part in body.split(separator: "/", omittingEmptySubsequences: false) {
                        guard let first = part.first, !first.isNumber, first != "-", first != "+",
                            part != ".", part != "..",
                            part.allSatisfy({
                                $0.isASCII && ($0.isLetter || $0.isNumber || "._+-".contains($0))
                            })
                        else { throw JSError.range("invalid time zone annotation") }
                    }
                }
                result.timeZoneAnnotation = body
                sawTimeZone = true
            }
        }
    }

    /// Parses an ISO 8601 duration string (`±P[nY][nM][nW][nD][T[nH][nM][nS]]`).
    static func parseDurationString(_ input: String) throws -> TemporalDurationRecord {
        guard !input.isEmpty else {
            throw JSError.range("empty duration string")
        }
        var cursor = input.startIndex
        let end = input.endIndex
        var sign: Double = 1
        if let first = input.first, first == "+" || first == "-" {
            sign = first == "+" ? 1 : -1
            cursor = input.index(after: cursor)
        }
        guard cursor < end, input[cursor] == "P" || input[cursor] == "p" else {
            throw JSError.range("invalid duration string: '\(input)'")
        }
        cursor = input.index(after: cursor)

        var duration = TemporalDurationRecord()
        var inTime = false
        var sawAny = false
        var sawFraction = false
        var previousDateOrder = 0
        var previousTimeOrder = 0

        while cursor < end {
            let ch = input[cursor]
            if ch == "T" || ch == "t" {
                guard !inTime else {
                    throw JSError.range("duplicate 'T' in duration string: '\(input)'")
                }
                inTime = true
                cursor = input.index(after: cursor)
                guard cursor < end else {
                    throw JSError.range("empty time part in duration string: '\(input)'")
                }
                continue
            }
            guard !sawFraction else {
                throw JSError.range("fractional component must be the last unit in '\(input)'")
            }

            let numStart = cursor
            while cursor < end, let a = input[cursor].asciiValue, a >= 48 && a <= 57 {
                cursor = input.index(after: cursor)
            }
            guard cursor > numStart else {
                throw JSError.range("expected digits in duration string: '\(input)'")
            }
            let integerPart = Double(input[numStart..<cursor]) ?? .infinity
            var fractionNS: Int128 = 0
            var hasFraction = false
            if cursor < end, input[cursor] == "." || input[cursor] == "," {
                guard inTime else {
                    throw JSError.range("fractional date unit not allowed in duration: '\(input)'")
                }
                hasFraction = true
                sawFraction = true
                cursor = input.index(after: cursor)
                fractionNS = Int128(try parseFractionNanoseconds(input: input, cursor: &cursor))
            }

            guard cursor < end else {
                throw JSError.range("missing unit designator in duration string: '\(input)'")
            }
            let unitChar = input[cursor].uppercased()
            cursor = input.index(after: cursor)
            sawAny = true

            if !inTime {
                let order: Int
                switch unitChar {
                case "Y":
                    order = 1
                    duration.years = sign * integerPart
                case "M":
                    order = 2
                    duration.months = sign * integerPart
                case "W":
                    order = 3
                    duration.weeks = sign * integerPart
                case "D":
                    order = 4
                    duration.days = sign * integerPart
                default:
                    throw JSError.range("invalid date duration unit '\(unitChar)' in '\(input)'")
                }
                guard order > previousDateOrder else {
                    throw JSError.range("out-of-order duration unit '\(unitChar)' in '\(input)'")
                }
                previousDateOrder = order
            } else {
                let order: Int
                switch unitChar {
                case "H":
                    order = 1
                    duration.hours = sign * integerPart
                    if hasFraction {
                        let extra = fractionNS * 3_600
                        let mins = extra / TemporalMath.nsPerMinute
                        let rem1 = extra % TemporalMath.nsPerMinute
                        let secs = rem1 / TemporalMath.nsPerSecond
                        let rem2 = rem1 % TemporalMath.nsPerSecond
                        duration.minutes = sign * Double(mins)
                        duration.seconds = sign * Double(secs)
                        duration.milliseconds = sign * Double(rem2 / 1_000_000)
                        duration.microseconds = sign * Double((rem2 / 1_000) % 1_000)
                        duration.nanoseconds = sign * Double(rem2 % 1_000)
                    }
                case "M":
                    order = 2
                    duration.minutes = sign * integerPart
                    if hasFraction {
                        let extra = fractionNS * 60
                        let secs = extra / TemporalMath.nsPerSecond
                        let rem = extra % TemporalMath.nsPerSecond
                        duration.seconds = sign * Double(secs)
                        duration.milliseconds = sign * Double(rem / 1_000_000)
                        duration.microseconds = sign * Double((rem / 1_000) % 1_000)
                        duration.nanoseconds = sign * Double(rem % 1_000)
                    }
                case "S":
                    order = 3
                    duration.seconds = sign * integerPart
                    if hasFraction {
                        duration.milliseconds = sign * Double(fractionNS / 1_000_000)
                        duration.microseconds = sign * Double((fractionNS / 1_000) % 1_000)
                        duration.nanoseconds = sign * Double(fractionNS % 1_000)
                    }
                default:
                    throw JSError.range("invalid time duration unit '\(unitChar)' in '\(input)'")
                }
                guard order > previousTimeOrder else {
                    throw JSError.range("out-of-order duration unit '\(unitChar)' in '\(input)'")
                }
                previousTimeOrder = order
            }
        }

        guard sawAny, TemporalMath.isValidDuration(duration) else {
            throw JSError.range("invalid duration string: '\(input)'")
        }
        for unit in TemporalUnit.allCases where duration.value(for: unit) == 0 { duration.set(0, for: unit) }
        return duration
    }

    static func formatDuration(_ d: TemporalDurationRecord, fractionalSecondDigits: Int? = nil) -> String {
        let sign = d.sign < 0 ? "-" : ""
        let a = d.abs()
        var out = "\(sign)P"
        if a.years != 0 { out += "\(formatInteger(a.years))Y" }
        if a.months != 0 { out += "\(formatInteger(a.months))M" }
        if a.weeks != 0 { out += "\(formatInteger(a.weeks))W" }
        if a.days != 0 { out += "\(formatInteger(a.days))D" }

        let subSecTotal =
            (Int128(exactly: a.milliseconds) ?? 0) * 1_000_000
            + (Int128(exactly: a.microseconds) ?? 0) * 1_000
            + (Int128(exactly: a.nanoseconds) ?? 0)
        let extraSeconds = subSecTotal / TemporalMath.nsPerSecond
        let remNS = Int64(subSecTotal % TemporalMath.nsPerSecond)
        let totalSeconds = (Int128(exactly: a.seconds) ?? 0) + extraSeconds

        let hasTime = a.hours != 0 || a.minutes != 0 || totalSeconds != 0 || remNS != 0
        if hasTime || d.isBlank || fractionalSecondDigits != nil {
            out += "T"
            if a.hours != 0 { out += "\(formatInteger(a.hours))H" }
            if a.minutes != 0 { out += "\(formatInteger(a.minutes))M" }
            if totalSeconds != 0 || remNS != 0 || (!hasTime && d.isBlank) || fractionalSecondDigits != nil {
                var secText = "\(totalSeconds)"
                if let digits = fractionalSecondDigits {
                    if digits > 0 {
                        let frac = TemporalMath.pad(Int(remNS), width: 9)
                        secText += "." + String(frac.prefix(digits))
                    }
                } else if remNS != 0 {
                    var frac = TemporalMath.pad(Int(remNS), width: 9)
                    while frac.last == "0" { frac.removeLast() }
                    secText += "." + frac
                }
                out += "\(secText)S"
            }
        }
        return out
    }

    private static func formatInteger(_ v: Double) -> String {
        if let exact = Int64(exactly: v) { return String(exact) }
        return String(format: "%.0f", locale: Locale(identifier: "en_US_POSIX"), v)
    }
}
