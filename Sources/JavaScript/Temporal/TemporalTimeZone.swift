import Foundation

enum TemporalTimeZone {
    private static let knownByLower: [String: String] = {
        var map: [String: String] = [:]
        let open: @convention(c) (UnicodeLibrary.StatusPointer) -> UnicodeLibrary.Handle? =
            UnicodeLibrary.function("ucal_openTimeZones")
        for id in UnicodeLibrary.identifiers(open) where id != "Etc/Unknown" {
            map[id.lowercased()] = id
        }
        map["utc"] = "UTC"
        return map
    }()

    /// Validates and canonicalizes a time zone identifier (IANA name or `±HH:MM` fixed offset).
    static func canonicalize(_ input: String) throws -> String {
        guard !input.isEmpty else {
            throw JSError.range("empty time zone identifier")
        }
        if let first = input.first, first == "+" || first == "-" {
            var cursor = input.startIndex
            let offset = try TemporalParser.parseOffset(
                input: input,
                cursor: &cursor,
                allowSubMinute: false
            )
            guard cursor == input.endIndex else {
                throw JSError.range("invalid offset time zone identifier '\(input)'")
            }
            return TemporalMath.formatOffset(nanoseconds: offset)
        }
        let lower = input.lowercased()
        if let canonical = knownByLower[lower] {
            return canonical
        }
        throw JSError.range("unknown time zone '\(input)'")
    }

    /// Preserve the identifier on the object, but compare IANA links by
    /// their primary zone. A numeric offset is never a named zone.
    static func equals(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        guard fixedOffsetNanoseconds(for: a) == nil, fixedOffsetNanoseconds(for: b) == nil else {
            return false
        }
        func primary(_ id: String) -> String {
            let canonical:
                @convention(c) (
                    UnicodeLibrary.ConstantUnits, Int32, UnicodeLibrary.Units,
                    Int32, UnsafeMutablePointer<Int8>, UnicodeLibrary.StatusPointer
                ) -> Int32 =
                    UnicodeLibrary.function("ucal_getCanonicalTimeZoneID")
            let units = Array(id.utf16)
            var system: Int8 = 0
            return UnicodeLibrary.text { canonical(units, Int32(units.count), $0, $1, &system, $2) }?.text
                ?? id
        }
        return primary(a) == primary(b)
    }

    static func fixedOffsetNanoseconds(for id: String) -> Int64? {
        guard let first = id.first, first == "+" || first == "-" else { return nil }
        var cursor = id.startIndex
        guard let offset = try? TemporalParser.parseOffset(input: id, cursor: &cursor, allowSubMinute: false),
            cursor == id.endIndex
        else { return nil }
        return offset
    }

    static func timeZone(for id: String) -> TimeZone? {
        if let offset = fixedOffsetNanoseconds(for: id) {
            return TimeZone(secondsFromGMT: Int(offset / 1_000_000_000))
        }
        if id == "UTC" {
            return TimeZone(secondsFromGMT: 0)
        }
        return TimeZone(identifier: id)
    }

    static func systemTimeZoneIdentifier() -> String {
        let id = TimeZone.current.identifier
        return (try? canonicalize(id)) ?? "UTC"
    }

    // IANA transitions occur at integral seconds. Floor before converting to
    // Double so the nanosecond before a change stays on the earlier side.
    private static func secondsFloor(_ ns: Int128) -> Double {
        let second = TemporalMath.nsPerSecond
        return Double(ns / second - (ns % second < 0 ? 1 : 0))
    }

    static func foundationDate(_ ns: Int128) -> Date {
        let milliseconds = TemporalMath.nsPerMillisecond
        let whole = ns / milliseconds - (ns % milliseconds < 0 ? 1 : 0)
        return Date(timeIntervalSince1970: Double(whole) / 1_000)
    }

    static func offsetNanoseconds(for timeZoneId: String, at epochNanoseconds: Int128) -> Int64 {
        if let fixed = fixedOffsetNanoseconds(for: timeZoneId) {
            return fixed
        }
        guard let tz = timeZone(for: timeZoneId) else { return 0 }
        let seconds = secondsFloor(epochNanoseconds)
        return Int64(tz.secondsFromGMT(for: Date(timeIntervalSince1970: seconds))) * 1_000_000_000
    }

    static func isoDateTime(for timeZoneId: String, at epochNanoseconds: Int128) -> TemporalISODateTime {
        let offset = offsetNanoseconds(for: timeZoneId, at: epochNanoseconds)
        return TemporalMath.epochNanosecondsToISODateTime(epochNanoseconds + Int128(offset))
    }

    /// Computes possible exact UTC epoch nanoseconds matching the given wall-clock `dateTime` in `timeZoneId`.
    /// Returns 0 elements for a DST gap, 1 element normally, or 2 elements for a DST fold.
    static func possibleEpochNanoseconds(
        for dateTime: TemporalISODateTime,
        in timeZoneId: String
    ) -> [Int128] {
        let localNS = TemporalMath.isoDateToEpochNanoseconds(dateTime)
        if let fixed = fixedOffsetNanoseconds(for: timeZoneId) {
            return [localNS - Int128(fixed)]
        }
        guard let tz = timeZone(for: timeZoneId) else {
            return [localNS]
        }

        // Probe offsets 1 day before and 1 day after to capture any DST transition surrounding this instant.
        let approxSec = Double(localNS / TemporalMath.nsPerSecond)
        let offsetBefore =
            Int64(tz.secondsFromGMT(for: Date(timeIntervalSince1970: approxSec - 86_400))) * 1_000_000_000
        let offsetAfter =
            Int64(tz.secondsFromGMT(for: Date(timeIntervalSince1970: approxSec + 86_400))) * 1_000_000_000
        if offsetBefore == offsetAfter {
            return [localNS - Int128(offsetBefore)]
        }

        var candidates: [Int128] = []
        for offset in [offsetBefore, offsetAfter] {
            let candidate = localNS - Int128(offset)
            let actual = offsetNanoseconds(for: timeZoneId, at: candidate)
            if actual == offset, !candidates.contains(candidate) {
                candidates.append(candidate)
            }
        }
        candidates.sort()
        return candidates
    }

    static func disambiguate(
        dateTime: TemporalISODateTime,
        timeZoneId: String,
        disambiguation: TemporalDisambiguation
    ) throws -> Int128 {
        let possible = possibleEpochNanoseconds(for: dateTime, in: timeZoneId)
        if possible.count == 1 {
            return possible[0]
        }
        if possible.count > 1 {
            switch disambiguation {
            case .compatible, .earlier:
                return possible[0]
            case .later:
                return possible[possible.count - 1]
            case .reject:
                throw JSError.range("ambiguous wall-clock time in time zone '\(timeZoneId)'")
            }
        }
        // DST gap (0 possible instants).
        switch disambiguation {
        case .reject:
            throw JSError.range("non-existent wall-clock time in time zone '\(timeZoneId)'")
        case .earlier, .later, .compatible:
            let localNS = TemporalMath.isoDateToEpochNanoseconds(dateTime)
            let approxSec = Double(localNS / TemporalMath.nsPerSecond)
            guard let tz = timeZone(for: timeZoneId) else { return localNS }
            let offsetBefore =
                Int64(tz.secondsFromGMT(for: Date(timeIntervalSince1970: approxSec - 86_400))) * 1_000_000_000
            let offsetAfter =
                Int64(tz.secondsFromGMT(for: Date(timeIntervalSince1970: approxSec + 86_400))) * 1_000_000_000
            if disambiguation == .earlier {
                return localNS - Int128(offsetAfter)
            }
            return localNS - Int128(offsetBefore)
        }
    }

    static func checkedEpoch(_ ns: Int128) throws -> Int128 {
        guard TemporalMath.isValidEpochNanoseconds(ns) else { throw JSError.range("instant out of range") }
        return ns
    }

    static func roundedOffset(_ offset: Int64) -> Int64 {
        Int64(
            TemporalMath.roundInt128(Int128(offset), increment: TemporalMath.nsPerMinute, mode: .halfExpand)
        )
    }

    static func interpretString(
        _ parsed: ParsedTemporalString,
        date: TemporalISODate,
        zone: String,
        option: TemporalOffsetOption,
        disambiguation: TemporalDisambiguation
    ) throws -> Int128 {
        guard let time = parsed.time else { return try startOfDay(date: date, timeZoneId: zone) }
        let dt = TemporalISODateTime(date: date, time: time)
        if parsed.hasTimeZoneUTCDesignator {
            return try checkedEpoch(TemporalMath.isoDateToEpochNanoseconds(dt))
        }
        // Offset seconds, including an explicit :00, request an exact match.
        let matchMinutes = parsed.offsetText.map { $0.filter { $0.isNumber }.count <= 4 } ?? false
        return try checkedEpoch(
            interpretOffset(
                dateTime: dt,
                timeZoneId: zone,
                offsetNanoseconds: parsed.offsetNanoseconds,
                offsetOption: option,
                disambiguation: disambiguation,
                matchMinutes: matchMinutes
            )
        )
    }

    static func interpretOffset(
        dateTime: TemporalISODateTime,
        timeZoneId: String,
        offsetNanoseconds: Int64?,
        offsetOption: TemporalOffsetOption,
        disambiguation: TemporalDisambiguation,
        matchMinutes: Bool = false
    ) throws -> Int128 {
        let localNS = TemporalMath.isoDateToEpochNanoseconds(dateTime)
        if let offsetNanoseconds {
            if offsetOption == .prefer || offsetOption == .reject {
                guard abs(TemporalMath.isoDateToEpochDays(dateTime.date)) <= TemporalMath.maxEpochDays else {
                    throw JSError.range("wall-clock day outside the epoch range")
                }
            }
            switch offsetOption {
            case .use:
                return localNS - Int128(offsetNanoseconds)
            case .ignore:
                return try disambiguate(
                    dateTime: dateTime,
                    timeZoneId: timeZoneId,
                    disambiguation: disambiguation
                )
            case .prefer, .reject:
                for candidate in possibleEpochNanoseconds(for: dateTime, in: timeZoneId) {
                    let actual = Self.offsetNanoseconds(for: timeZoneId, at: candidate)
                    if actual == offsetNanoseconds
                        || (matchMinutes && roundedOffset(actual) == offsetNanoseconds)
                    {
                        return candidate
                    }
                }
                if offsetOption == .reject { throw JSError.range("UTC offset does not match time zone") }
            }
        }
        return try disambiguate(
            dateTime: dateTime,
            timeZoneId: timeZoneId,
            disambiguation: disambiguation
        )
    }

    static func startOfDay(date: TemporalISODate, timeZoneId: String) throws -> Int128 {
        let midnight = TemporalISODateTime(date: date, time: .midnight)
        let result: Int128
        if let first = possibleEpochNanoseconds(for: midnight, in: timeZoneId).first {
            result = first
        } else {
            // A gap may start before midnight. The transition is the first
            // instant of the day, even if shifting by the gap would be later.
            let before = TemporalMath.isoDateToEpochNanoseconds(midnight) - TemporalMath.nsPerDay
            guard let first = nextTransition(for: timeZoneId, after: before) else {
                throw JSError.range("cannot find start of day")
            }
            result = first
        }
        guard TemporalMath.isValidEpochNanoseconds(result) else {
            throw JSError.range("start of day out of range")
        }
        return result
    }

    static func nextTransition(for timeZoneId: String, after epochNanoseconds: Int128) -> Int128? {
        if fixedOffsetNanoseconds(for: timeZoneId) != nil { return nil }
        guard let tz = timeZone(for: timeZoneId) else { return nil }
        let seconds = secondsFloor(epochNanoseconds)
        let probe = Date(timeIntervalSince1970: seconds)
        guard let transition = tz.nextDaylightSavingTimeTransition(after: probe) else { return nil }
        let ns = Int128(Int64((transition.timeIntervalSince1970).rounded())) * TemporalMath.nsPerSecond
        return ns > epochNanoseconds && TemporalMath.isValidEpochNanoseconds(ns) ? ns : nil
    }

    /// Foundation exposes forward transitions. Expand the search backwards
    /// until a change is bracketed, then walk to the last one before the input.
    static func previousTransition(for id: String, before ns: Int128) -> Int128? {
        guard fixedOffsetNanoseconds(for: id) == nil, id != "UTC" else { return nil }
        var width = TemporalMath.nsPerDay * 366
        while true {
            let lower = max(TemporalMath.minEpochNanoseconds - TemporalMath.nsPerSecond, ns - width)
            if var previous = nextTransition(for: id, after: lower), previous < ns {
                while let next = nextTransition(for: id, after: previous), next < ns { previous = next }
                return previous
            }
            if lower <= TemporalMath.minEpochNanoseconds { return nil }
            width *= 2
        }
    }
}
