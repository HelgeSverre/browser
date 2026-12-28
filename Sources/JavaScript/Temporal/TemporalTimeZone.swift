import Foundation

enum TemporalTimeZone {
    private static let knownByLower: [String: String] = {
        var map: [String: String] = [:]
        for id in TimeZone.knownTimeZoneIdentifiers {
            map[id.lowercased()] = id
        }
        map["utc"] = "UTC"
        map["etc/utc"] = "UTC"
        map["etc/gmt"] = "UTC"
        map["gmt"] = "UTC"
        map["z"] = "UTC"
        return map
    }()

    /// Validates and canonicalizes a time zone identifier (IANA name or `±HH:MM` fixed offset).
    static func canonicalize(_ input: String) throws -> String {
        guard !input.isEmpty else {
            throw JSError.range("empty time zone identifier")
        }
        if let first = input.first, first == "+" || first == "-" || first == "\u{2212}" {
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
        if let tz = TimeZone(identifier: input) {
            return tz.identifier
        }
        throw JSError.range("unknown time zone '\(input)'")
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

    static func offsetNanoseconds(for timeZoneId: String, at epochNanoseconds: Int128) -> Int64 {
        if let fixed = fixedOffsetNanoseconds(for: timeZoneId) {
            return fixed
        }
        guard let tz = timeZone(for: timeZoneId) else { return 0 }
        let seconds = Double(epochNanoseconds / TemporalMath.nsPerSecond)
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

    static func interpretOffset(
        dateTime: TemporalISODateTime,
        timeZoneId: String,
        offsetNanoseconds: Int64?,
        offsetOption: TemporalOffsetOption,
        disambiguation: TemporalDisambiguation
    ) throws -> Int128 {
        let localNS = TemporalMath.isoDateToEpochNanoseconds(dateTime)
        if let offsetNanoseconds {
            switch offsetOption {
            case .use:
                return localNS - Int128(offsetNanoseconds)
            case .ignore:
                return try disambiguate(
                    dateTime: dateTime,
                    timeZoneId: timeZoneId,
                    disambiguation: disambiguation
                )
            case .prefer:
                let possible = possibleEpochNanoseconds(for: dateTime, in: timeZoneId)
                for candidate in possible {
                    if Self.offsetNanoseconds(for: timeZoneId, at: candidate) == offsetNanoseconds {
                        return candidate
                    }
                }
                return try disambiguate(
                    dateTime: dateTime,
                    timeZoneId: timeZoneId,
                    disambiguation: disambiguation
                )
            case .reject:
                let possible = possibleEpochNanoseconds(for: dateTime, in: timeZoneId)
                for candidate in possible {
                    let actual = Self.offsetNanoseconds(for: timeZoneId, at: candidate)
                    // Match sub-minute offsets rounded to nearest minute when equal, or exact ns.
                    if actual == offsetNanoseconds {
                        return candidate
                    }
                }
                throw JSError.range("UTC offset does not match time zone '\(timeZoneId)'")
            }
        }
        return try disambiguate(
            dateTime: dateTime,
            timeZoneId: timeZoneId,
            disambiguation: disambiguation
        )
    }

    static func startOfDay(date: TemporalISODate, timeZoneId: String) -> Int128 {
        let midnight = TemporalISODateTime(date: date, time: .midnight)
        if let result = try? disambiguate(
            dateTime: midnight,
            timeZoneId: timeZoneId,
            disambiguation: .compatible
        ) {
            return result
        }
        return TemporalMath.isoDateToEpochNanoseconds(midnight)
    }

    static func nextTransition(for timeZoneId: String, after epochNanoseconds: Int128) -> Int128? {
        if fixedOffsetNanoseconds(for: timeZoneId) != nil { return nil }
        guard let tz = timeZone(for: timeZoneId) else { return nil }
        let seconds = Double(epochNanoseconds / TemporalMath.nsPerSecond)
        let probe = Date(timeIntervalSince1970: seconds)
        guard let transition = tz.nextDaylightSavingTimeTransition(after: probe) else { return nil }
        let ns = Int128(Int64((transition.timeIntervalSince1970).rounded())) * TemporalMath.nsPerSecond
        return ns > epochNanoseconds ? ns : nil
    }
}
