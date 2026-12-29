import Foundation

/// The internal slots used by `Intl.DateTimeFormat`.
final class JSDateTimeFormatState {
    let locale: Locale
    let localeIdentifier: String
    let timeZone: TimeZone
    let timeZoneIdentifier: String
    let calendarIdentifier: String
    let numberingSystem: String
    let components: [String: String]
    let dateStyle: DateFormatter.Style?
    let timeStyle: DateFormatter.Style?
    let template: String
    let defaultComponents: Bool
    var boundFormat: JSObject?

    init(
        locale: Locale,
        localeIdentifier: String,
        timeZone: TimeZone,
        timeZoneIdentifier: String,
        components: [String: String],
        dateStyle: DateFormatter.Style?,
        timeStyle: DateFormatter.Style?,
        template: String,
        defaultComponents: Bool
    ) {
        self.locale = locale
        self.localeIdentifier = localeIdentifier
        self.timeZone = timeZone
        self.timeZoneIdentifier = timeZoneIdentifier
        calendarIdentifier = Self.calendarIdentifier(for: locale.calendar.identifier)
        numberingSystem = locale.numberingSystem.identifier
        self.components = components
        self.dateStyle = dateStyle
        self.timeStyle = timeStyle
        self.template = template
        self.defaultComponents = defaultComponents
    }

    func formatter() -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = timeZone
        if let dateStyle { formatter.dateStyle = dateStyle }
        if let timeStyle { formatter.timeStyle = timeStyle }
        if dateStyle == nil, timeStyle == nil {
            formatter.setLocalizedDateFormatFromTemplate(template)
        }
        return formatter
    }

    func formatParts(from date: Date) -> [(type: String, value: String)] {
        let base = formatter()
        guard let pattern = base.dateFormat, !pattern.isEmpty else {
            return [("literal", base.string(from: date))]
        }
        let fieldFormatter = DateFormatter()
        fieldFormatter.locale = locale
        fieldFormatter.timeZone = timeZone

        var parts: [(type: String, value: String)] = []
        func appendLiteral(_ text: String) {
            guard !text.isEmpty else { return }
            if let last = parts.last, last.type == "literal" {
                parts[parts.count - 1].value += text
            } else {
                parts.append(("literal", text))
            }
        }

        var index = pattern.startIndex
        while index < pattern.endIndex {
            let ch = pattern[index]
            if ch == "'" {
                let next = pattern.index(after: index)
                if next < pattern.endIndex, pattern[next] == "'" {
                    appendLiteral("'")
                    index = pattern.index(after: next)
                } else {
                    var literal = ""
                    index = next
                    while index < pattern.endIndex {
                        if pattern[index] == "'" {
                            let afterQuote = pattern.index(after: index)
                            if afterQuote < pattern.endIndex, pattern[afterQuote] == "'" {
                                literal.append("'")
                                index = pattern.index(after: afterQuote)
                            } else {
                                index = afterQuote
                                break
                            }
                        } else {
                            literal.append(pattern[index])
                            index = pattern.index(after: index)
                        }
                    }
                    appendLiteral(literal)
                }
            } else if ch.isASCII, ch.isLetter {
                var end = pattern.index(after: index)
                while end < pattern.endIndex, pattern[end] == ch {
                    end = pattern.index(after: end)
                }
                let token = String(pattern[index..<end])
                index = end
                if let type = Self.partType(for: ch) {
                    fieldFormatter.dateFormat = token
                    let value = fieldFormatter.string(from: date)
                    if !value.isEmpty {
                        parts.append((type, value))
                    }
                } else {
                    appendLiteral(token)
                }
            } else {
                var end = pattern.index(after: index)
                while end < pattern.endIndex, pattern[end] != "'",
                    !(pattern[end].isASCII && pattern[end].isLetter)
                {
                    end = pattern.index(after: end)
                }
                appendLiteral(String(pattern[index..<end]))
                index = end
            }
        }
        return parts
    }

    private static func partType(for field: Character) -> String? {
        switch field {
        case "G": "era"
        case "y", "Y", "u", "U", "r": "year"
        case "M", "L": "month"
        case "d", "D", "F", "g": "day"
        case "E", "e", "c": "weekday"
        case "a", "b", "B": "dayPeriod"
        case "h", "H", "k", "K", "j", "J": "hour"
        case "m": "minute"
        case "s": "second"
        case "S": "fractionalSecond"
        case "z", "Z", "O", "v", "V", "X", "x": "timeZoneName"
        default: nil
        }
    }

    func releaseReferences() {
        boundFormat = nil
    }

    private static func calendarIdentifier(for identifier: Calendar.Identifier) -> String {
        switch identifier {
        case .bangla: "bangla"
        case .buddhist: "buddhist"
        case .chinese: "chinese"
        case .coptic: "coptic"
        case .dangi: "dangi"
        case .ethiopicAmeteAlem: "ethioaa"
        case .ethiopicAmeteMihret: "ethiopic"
        case .gregorian: "gregory"
        case .gujarati: "gujarati"
        case .hebrew: "hebrew"
        case .indian: "indian"
        case .islamic: "islamic"
        case .islamicCivil: "islamic-civil"
        case .islamicTabular: "islamic-tbla"
        case .islamicUmmAlQura: "islamic-umalqura"
        case .iso8601: "iso8601"
        case .japanese: "japanese"
        case .kannada: "kannada"
        case .malayalam: "malayalam"
        case .marathi: "marathi"
        case .odia: "odia"
        case .persian: "persian"
        case .republicOfChina: "roc"
        case .tamil: "tamil"
        case .telugu: "telugu"
        case .vikram: "vikram"
        case .vietnamese: "vietnamese"
        @unknown default: "gregory"
        }
    }
}

extension JSInterpreter {
    private static let intlAvailableLocales: [String: String] = {
        var locales: [String: String] = [:]
        for identifier in Locale.availableIdentifiers {
            let locale = Locale(identifier: identifier)
            locales[intlLanguageTag(locale.identifier)] = intlLanguageTag(locale.identifier)
        }
        return locales
    }()

    static func intlLanguageTag(_ identifier: String) -> String {
        var extensionStarted = false
        return
            identifier
            .replacing("_", with: "-")
            .split(separator: "-")
            .enumerated()
            .map { index, subtag in
                let value = String(subtag)
                if value.count == 1 { extensionStarted = true }
                if index == 0 || extensionStarted { return value.lowercased() }
                if value.count == 4, value.allSatisfy(\.isLetter) {
                    return value.prefix(1).uppercased() + value.dropFirst().lowercased()
                }
                if (value.count == 2 && value.allSatisfy(\.isLetter))
                    || (value.count == 3 && value.allSatisfy(\.isNumber))
                {
                    return value.uppercased()
                }
                return value.lowercased()
            }
            .joined(separator: "-")
    }

    static func isLanguageTag(_ tag: String) -> Bool {
        let subtags = tag.split(separator: "-", omittingEmptySubsequences: false)
        guard let language = subtags.first, (2...8).contains(language.count), language.count != 4,
            language.allSatisfy({ $0.isASCII && $0.isLetter })
        else { return false }
        guard
            subtags.dropFirst().allSatisfy({
                (1...8).contains($0.count) && $0.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
            })
        else { return false }
        var rest = subtags.dropFirst()
        if let script = rest.first, script.count == 4, script.allSatisfy(\.isLetter) { rest.removeFirst() }
        if let region = rest.first,
            (region.count == 2 && region.allSatisfy(\.isLetter))
                || (region.count == 3 && region.allSatisfy(\.isNumber))
        {
            rest.removeFirst()
        }
        var variants = Set<String>()
        while let variant = rest.first, variant.count > 1 {
            guard variant.count >= 5 || (variant.count == 4 && variant.first?.isNumber == true),
                variants.insert(variant.lowercased()).inserted
            else { return false }
            rest.removeFirst()
        }
        var singletons = Set<String>()
        while let singleton = rest.popFirst() {
            guard !rest.isEmpty, singletons.insert(singleton.lowercased()).inserted else { return false }
            if singleton.lowercased() == "x" { return true }
            guard rest.first!.count >= 2 else { return false }
            while let component = rest.first, component.count > 1 { rest.removeFirst() }
        }
        return true
    }

    func intlLocales(_ value: JSValue) throws -> [String] {
        if case .undefined = value { return [] }
        if case .string(let locale) = value {
            guard Self.isLanguageTag(locale.text) else { throw JSError.range("invalid language tag") }
            return [Self.intlLanguageTag(locale.text)]
        }
        let object = try toObject(value)
        if case .locale(let tag)? = object.intl?.service { return [tag.text] }
        let length = try lengthOfArrayLike(object)
        var locales: [String] = []
        for index in 0..<Int(length) {
            let key = String(index)
            guard try hasProperty(object, key) else { continue }
            let value = try get(object, key)
            switch value {
            case .object, .string: break
            default: throw JSError.type("locale must be a string or object")
            }
            let locale: String
            if case .object(let object) = value, case .locale(let tag)? = object.intl?.service {
                locale = tag.text
            } else {
                locale = try toString(value)
            }
            guard Self.isLanguageTag(locale) else { throw JSError.range("invalid language tag") }
            let canonical = Self.intlLanguageTag(locale)
            if !locales.contains(canonical) { locales.append(canonical) }
        }
        return locales
    }

    func lookupIntlLocale(_ locale: String) -> String? {
        let base = locale.range(of: "-u-").map { String(locale[..<$0.lowerBound]) } ?? locale
        var candidate = base
        while !candidate.isEmpty {
            if let resolved = Self.intlAvailableLocales[candidate] {
                return resolved
            }
            guard let separator = candidate.lastIndex(of: "-") else { break }
            candidate = String(candidate[..<separator])
        }
        return nil
    }

    func resolveIntlLocale(_ requested: [String]) -> (Locale, String) {
        for tag in requested {
            if let resolved = lookupIntlLocale(tag) { return (Locale(identifier: resolved), resolved) }
        }
        let current = Self.intlLanguageTag(Locale.current.identifier)
        return (Locale(identifier: current), current)
    }

    func intlOption(
        _ options: JSObject?,
        _ name: String,
        allowed: Set<String>? = nil
    ) throws -> String? {
        guard let options else { return nil }
        let value = try get(options, name)
        if case .undefined = value { return nil }
        let text = try toString(value)
        if let allowed, !allowed.contains(text) {
            throw JSError.range("invalid \(name) option '\(text)'")
        }
        return text
    }

    private func dateTimeFormatBooleanOption(_ options: JSObject?, _ name: String) throws -> Bool? {
        guard let options else { return nil }
        let value = try get(options, name)
        if case .undefined = value { return nil }
        return JSInterpreter.toBoolean(value)
    }

    /// Parts of a date that an operation can require or fall back to.
    enum DateParts {
        case date, time, all, yearMonth, monthDay

        fileprivate var names: [String] {
            let date = ["year", "month", "day"]
            let time = ["hour", "minute", "second"]
            return switch self {
            case .date: date
            case .time: time
            case .all: date + time
            case .yearMonth: ["year", "month"]
            case .monthDay: ["month", "day"]
            }
        }
    }

    /// `CreateDateTimeFormat`. The defaults apply when the options name none of the required parts.
    private func makeDateTimeFormatState(
        _ locales: JSValue,
        _ optionsValue: JSValue,
        required: DateParts = .all,
        defaults: DateParts = .date,
        zoneOverride: String? = nil
    ) throws -> JSDateTimeFormatState {
        let requested = try intlLocales(locales)
        let options: JSObject?
        if case .undefined = optionsValue {
            options = nil
        } else {
            options = try toObject(optionsValue)
        }

        _ = try intlOption(options, "localeMatcher", allowed: ["lookup", "best fit"])
        let calendar = try intlTypeOption(options, "calendar")
        var resolved = ResolvedLocale(self, requested, supported: ["ca": JSIntlValues.calendars])
        resolved.override("ca", calendar, among: JSIntlValues.calendars)
        let localeIdentifier = resolved.tag
        var tag = JSLocaleTag(resolved.base)
        tag.keywords = resolved.values
        let locale = Locale(identifier: tag.text)
        let hour12 = try dateTimeFormatBooleanOption(options, "hour12")
        let hourCycle = try intlOption(options, "hourCycle", allowed: ["h11", "h12", "h23", "h24"])
        let timeZone: TimeZone
        let timeZoneIdentifier: String
        let requestedZone = try intlOption(options, "timeZone")
        if let zoneOverride {
            guard requestedZone == nil else {
                throw JSError.type("ZonedDateTime already specifies a time zone")
            }
            guard let zone = TemporalTimeZone.timeZone(for: zoneOverride) else {
                throw JSError.range("unsupported formatter time zone")
            }
            timeZone = zone
            timeZoneIdentifier = zoneOverride
        } else if let requestedZone {
            guard let resolved = TimeZone(identifier: requestedZone) else {
                throw JSError.range("invalid time zone '\(requestedZone)'")
            }
            timeZone = resolved
            timeZoneIdentifier = resolved.identifier == "GMT" ? "UTC" : resolved.identifier
        } else {
            timeZone = .current
            timeZoneIdentifier = timeZone.identifier == "GMT" ? "UTC" : timeZone.identifier
        }

        _ = try intlOption(options, "formatMatcher", allowed: ["basic", "best fit"])
        let styles = ["full", "long", "medium", "short"]
        let dateStyle = try intlOption(options, "dateStyle", allowed: Set(styles)).flatMap(
            dateFormatterStyle
        )
        let timeStyle = try intlOption(options, "timeStyle", allowed: Set(styles)).flatMap(
            dateFormatterStyle
        )
        let names = ["weekday", "era", "year", "month", "day", "hour", "minute", "second", "timeZoneName"]
        let allowed: [String: Set<String>] = [
            "weekday": ["long", "short", "narrow"],
            "era": ["long", "short", "narrow"],
            "year": ["numeric", "2-digit"],
            "month": ["numeric", "2-digit", "long", "short", "narrow"],
            "day": ["numeric", "2-digit"],
            "hour": ["numeric", "2-digit"],
            "minute": ["numeric", "2-digit"],
            "second": ["numeric", "2-digit"],
            "timeZoneName": [
                "long", "short", "shortOffset", "longOffset", "shortGeneric", "longGeneric",
            ],
        ]
        var components: [String: String] = [:]
        for name in names {
            if let value = try intlOption(options, name, allowed: allowed[name]) {
                components[name] = value
            }
        }
        let defaultComponents = components.isEmpty && dateStyle == nil && timeStyle == nil
        if dateStyle != nil || timeStyle != nil {
            guard components.isEmpty else {
                throw JSError.type("dateStyle and timeStyle cannot be combined with date components")
            }
            if (required == .date && timeStyle != nil) || (required == .time && dateStyle != nil) {
                throw JSError.type("the style does not apply to this method")
            }
        } else if (required.names + (required == .time ? [] : ["weekday"]))
            .allSatisfy({ components[$0] == nil })
        {
            for name in defaults.names { components[name] = "numeric" }
            if zoneOverride != nil && components["timeZoneName"] == nil {
                components["timeZoneName"] = "short"
            }
        }
        let template = dateTimeFormatTemplate(
            components,
            hour12: hour12,
            hourCycle: hour12 == nil ? hourCycle : nil
        )
        return JSDateTimeFormatState(
            locale: locale,
            localeIdentifier: localeIdentifier,
            timeZone: timeZone,
            timeZoneIdentifier: timeZoneIdentifier,
            components: components,
            dateStyle: dateStyle,
            timeStyle: timeStyle,
            template: template,
            defaultComponents: defaultComponents
        )
    }

    private func dateFormatterStyle(_ value: String) -> DateFormatter.Style? {
        switch value {
        case "full": .full
        case "long": .long
        case "medium": .medium
        case "short": .short
        default: nil
        }
    }

    private func dateTimeFormatTemplate(
        _ components: [String: String],
        hour12: Bool?,
        hourCycle: String?
    ) -> String {
        func token(_ name: String, _ values: [String: String]) -> String {
            guard let value = values[name] else { return "" }
            switch name {
            case "weekday": return value == "long" ? "EEEE" : value == "narrow" ? "EEEEE" : "EEE"
            case "era": return value == "long" ? "GGGG" : value == "narrow" ? "GGGGG" : "G"
            case "year": return value == "2-digit" ? "yy" : "y"
            case "month":
                return switch value {
                case "2-digit": "MM"
                case "long": "MMMM"
                case "short": "MMM"
                case "narrow": "MMMMM"
                default: "M"
                }
            case "day": return value == "2-digit" ? "dd" : "d"
            case "hour":
                let symbol: String
                switch hourCycle {
                case "h11": symbol = "K"
                case "h12": symbol = "h"
                case "h23": symbol = "H"
                case "h24": symbol = "k"
                default:
                    symbol = hour12 == true ? "h" : hour12 == false ? "H" : "j"
                }
                return value == "2-digit" ? symbol + symbol : symbol
            case "minute": return value == "2-digit" ? "mm" : "m"
            case "second": return value == "2-digit" ? "ss" : "s"
            case "timeZoneName":
                return switch value {
                case "long": "zzzz"
                case "shortOffset": "O"
                case "longOffset": "OOOO"
                case "shortGeneric": "v"
                case "longGeneric": "vvvv"
                default: "z"
                }
            default: return ""
            }
        }
        return ["weekday", "era", "year", "month", "day", "hour", "minute", "second", "timeZoneName"]
            .map { token($0, components) }
            .joined()
    }

    /// ECMA-402 §20.4.
    func localizedDate(
        _ time: Double,
        _ arguments: UnsafeBufferPointer<JSValue>,
        required: DateParts,
        defaults: DateParts
    ) throws -> JSValue {
        guard !time.isNaN else { return .string("Invalid Date") }
        let state = try makeDateTimeFormatState(
            arguments.at(0),
            arguments.at(1),
            required: required,
            defaults: defaults
        )
        return .string(state.formatter().string(from: Date(timeIntervalSince1970: time / 1_000)))
    }

    func localizedTemporalDate(
        _ value: JSValue,
        _ arguments: UnsafeBufferPointer<JSValue>,
        defaults: DateParts,
        zone: String? = nil
    ) throws -> JSValue {
        let state = try makeDateTimeFormatState(
            arguments.at(0),
            arguments.at(1),
            defaults: defaults,
            zoneOverride: zone
        )
        let resolved = try formatState(state, for: value)
        let date = try dateTimeValue(value, allowZoned: zone != nil)
        return .string(resolved.formatter().string(from: date))
    }

    /// HandleDateTimeValue selects a pattern for the input type. Plain values
    /// keep their ISO wall fields even in a gap in the formatter's time zone.
    private func formatState(_ state: JSDateTimeFormatState, for value: JSValue) throws
        -> JSDateTimeFormatState
    {
        guard case .object(let object) = value, let record = object.temporal else { return state }
        let defaults: DateParts
        var plain = true
        func checkCalendar(_ id: String, allowISO: Bool = true) throws {
            guard (allowISO && id == "iso8601") || state.calendarIdentifier == id else {
                throw JSError.range("Temporal calendar does not match formatter")
            }
        }
        switch record.payload {
        case .plainTime: defaults = .time
        case .plainYearMonth(_, let cal):
            try checkCalendar(cal, allowISO: false)
            defaults = .yearMonth
        case .plainMonthDay(_, let cal):
            try checkCalendar(cal, allowISO: false)
            defaults = .monthDay
        case .plainDate(_, let cal):
            try checkCalendar(cal)
            defaults = .date
        case .plainDateTime(_, let cal):
            try checkCalendar(cal)
            defaults = .all
        case .instant:
            defaults = .all
            plain = false
        case .zonedDateTime(_, _, let cal):
            try checkCalendar(cal)
            return state
        case .duration: return state
        }
        if !plain && !state.defaultComponents { return state }
        var names = defaults.names
        if defaults == .date || defaults == .all { names.append("weekday") }
        if names.contains("year") { names.append("era") }
        let fields =
            state.defaultComponents
            ? Dictionary(uniqueKeysWithValues: defaults.names.map { ($0, "numeric") })
            : state.components.filter { names.contains($0.key) }
        let dateStyle = defaults == .time ? nil : state.dateStyle
        let timeStyle = defaults == .time || defaults == .all ? state.timeStyle : nil
        guard !fields.isEmpty || dateStyle != nil || timeStyle != nil else {
            throw JSError.type("no requested components apply to this Temporal value")
        }
        let template =
            fields == state.components
            ? state.template : dateTimeFormatTemplate(fields, hour12: nil, hourCycle: nil)
        return JSDateTimeFormatState(
            locale: state.locale,
            localeIdentifier: state.localeIdentifier,
            timeZone: plain ? TimeZone(secondsFromGMT: 0)! : state.timeZone,
            timeZoneIdentifier: plain ? "UTC" : state.timeZoneIdentifier,
            components: fields,
            dateStyle: dateStyle,
            timeStyle: timeStyle,
            template: template,
            defaultComponents: state.defaultComponents
        )
    }

    private func dateTimeValue(_ value: JSValue, allowZoned: Bool = false) throws -> Date {
        let time: Double
        if case .undefined = value {
            time = Date().timeIntervalSince1970 * 1_000
        } else if case .object(let object) = value, let record = object.temporal {
            let local: TemporalISODateTime
            switch record.payload {
            case .instant(let ns):
                return TemporalTimeZone.foundationDate(ns)
            case .zonedDateTime(let ns, _, _):
                guard allowZoned else { throw JSError.type("cannot format a ZonedDateTime directly") }
                return TemporalTimeZone.foundationDate(ns)
            case .plainDate(let date, _), .plainYearMonth(let date, _), .plainMonthDay(let date, _):
                var noon = TemporalISOTime.midnight
                noon.hour = 12
                local = TemporalISODateTime(date: date, time: noon)
            case .plainDateTime(let dt, _):
                local = dt
            case .plainTime(let time):
                local = TemporalISODateTime(date: TemporalISODate(year: 1970, month: 1, day: 1), time: time)
            case .duration:
                throw JSError.type("cannot format a Duration as a date")
            }
            return TemporalTimeZone.foundationDate(TemporalMath.isoDateToEpochNanoseconds(local))
        } else if case .object(let object) = value, let dateValue = object.dateValue {
            time = dateValue
        } else {
            time = try toNumber(value)
        }
        guard time.isFinite else { throw JSError.range("cannot format an invalid time value") }
        return Date(timeIntervalSince1970: time / 1_000)
    }

    private func dateTimeFormat(_ this: JSValue, _ operation: String) throws -> JSDateTimeFormatState {
        guard case .object(let object) = this, let state = object.dateTimeFormat else {
            throw JSError.type("Intl.DateTimeFormat.prototype.\(operation) requires a DateTimeFormat")
        }
        return state
    }

    func installIntl() {
        let intl = makeObject()
        installNumberFormat(on: intl)
        let prototype = makeObject()
        let constructor = makeBuiltin("DateTimeFormat", 0, constructs: true) {
            interpreter,
            _,
            arguments,
            newTarget in
            let state = try interpreter.makeDateTimeFormatState(arguments.at(0), arguments.at(1))
            let object = interpreter.makeObject(
                prototype: try interpreter.prototype(forNew: newTarget, default: prototype)
            )
            object.dateTimeFormat = state
            return .object(object)
        }
        constructor.defineOwn("prototype", .constant(.object(prototype)))
        prototype.defineOwn("constructor", .hidden(.object(constructor)))
        prototype.defineOwn(.symbol(symbols.toStringTag), .constant(.string("Intl.DateTimeFormat")))

        method(prototype, "resolvedOptions", 0) { interpreter, this, _, _ in
            let state = try interpreter.dateTimeFormat(this, "resolvedOptions")
            let result = interpreter.makeObject()
            result.defineOwn("locale", JSProperty(slot: .data(.string(state.localeIdentifier))))
            result.defineOwn("calendar", JSProperty(slot: .data(.string(state.calendarIdentifier))))
            result.defineOwn("numberingSystem", JSProperty(slot: .data(.string(state.numberingSystem))))
            result.defineOwn("timeZone", JSProperty(slot: .data(.string(state.timeZoneIdentifier))))
            if let dateStyle = state.dateStyle {
                result.defineOwn(
                    "dateStyle",
                    JSProperty(slot: .data(.string(interpreter.dateFormatterStyleName(dateStyle))))
                )
            }
            if let timeStyle = state.timeStyle {
                result.defineOwn(
                    "timeStyle",
                    JSProperty(slot: .data(.string(interpreter.dateFormatterStyleName(timeStyle))))
                )
            }
            for name in [
                "weekday", "era", "year", "month", "day", "hour", "minute", "second", "timeZoneName",
            ] {
                if let value = state.components[name] {
                    result.defineOwn(name, JSProperty(slot: .data(.string(value))))
                }
            }
            return .object(result)
        }

        let format = getter(prototype, "format") { interpreter, this, _, _ in
            let state = try interpreter.dateTimeFormat(this, "format")
            if let boundFormat = state.boundFormat { return .object(boundFormat) }
            let function = interpreter.makeBuiltin("", 1) { interpreter, _, arguments, _ in
                let resolved = try interpreter.formatState(state, for: arguments.at(0))
                let date = try interpreter.dateTimeValue(arguments.at(0))
                return .string(resolved.formatter().string(from: date))
            }
            state.boundFormat = function
            return .object(function)
        }
        prototype.defineOwn(
            "format",
            JSProperty(slot: .accessor(getter: format, setter: nil), writable: false, enumerable: false)
        )
        method(prototype, "formatToParts", 1) { interpreter, this, arguments, _ in
            let state = try interpreter.dateTimeFormat(this, "formatToParts")
            let resolved = try interpreter.formatState(state, for: arguments.at(0))
            let date = try interpreter.dateTimeValue(arguments.at(0))
            let parts = resolved.formatParts(from: date).map { part -> JSValue in
                let entry = interpreter.makeObject()
                entry.defineOwn("type", JSProperty(slot: .data(.string(part.type))))
                entry.defineOwn("value", JSProperty(slot: .data(.string(part.value))))
                return .object(entry)
            }
            return .object(interpreter.makeArray(parts))
        }
        intl.defineOwn("DateTimeFormat", .hidden(.object(constructor)))
        installSupportedLocales(on: constructor)
        installIntlServices(on: intl)
        globalObject.defineOwn("Intl", .hidden(.object(intl)))
    }

    private func dateFormatterStyleName(_ style: DateFormatter.Style) -> String {
        switch style {
        case .full: "full"
        case .long: "long"
        case .medium: "medium"
        case .short: "short"
        case .none: ""
        @unknown default: ""
        }
    }
}
