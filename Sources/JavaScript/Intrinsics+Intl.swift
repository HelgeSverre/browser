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
    var boundFormat: JSObject?

    init(
        locale: Locale,
        localeIdentifier: String,
        timeZone: TimeZone,
        timeZoneIdentifier: String,
        components: [String: String],
        dateStyle: DateFormatter.Style?,
        timeStyle: DateFormatter.Style?,
        template: String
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

    private static func intlLanguageTag(_ identifier: String) -> String {
        identifier
            .replacing("_", with: "-")
            .split(separator: "-")
            .enumerated()
            .map { index, subtag in
                let value = String(subtag)
                if index == 0 { return value.lowercased() }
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

    private static func isLanguageTag(_ tag: String) -> Bool {
        let subtags = tag.split(separator: "-", omittingEmptySubsequences: false)
        guard let language = subtags.first, (2...8).contains(language.count),
            language.allSatisfy({ $0.isASCII && $0.isLetter })
        else { return false }
        return subtags.dropFirst().allSatisfy {
            (1...8).contains($0.count) && $0.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
        }
    }

    private func dateTimeFormatLocales(_ value: JSValue) throws -> [String] {
        if case .undefined = value { return [] }
        if case .string(let locale) = value { return [locale.text] }
        let object = try toObject(value)
        let length = try lengthOfArrayLike(object)
        var locales: [String] = []
        for index in 0..<Int(length) {
            let locale = try toString(get(object, String(index)))
            if !locales.contains(locale) { locales.append(locale) }
        }
        return locales
    }

    private func resolveDateTimeFormatLocale(_ requested: [String]) throws -> (Locale, String) {
        for locale in requested {
            guard Self.isLanguageTag(locale) else { throw JSError.range("invalid language tag '\(locale)'") }
            let base = locale.range(of: "-u-").map { String(locale[..<$0.lowerBound]) } ?? locale
            var candidate = Self.intlLanguageTag(base)
            while !candidate.isEmpty {
                if let resolved = Self.intlAvailableLocales[candidate] {
                    return (Locale(identifier: resolved), resolved)
                }
                guard let separator = candidate.lastIndex(of: "-") else { break }
                candidate = String(candidate[..<separator])
            }
        }
        let current = Self.intlLanguageTag(Locale.current.identifier)
        return (Locale(identifier: current), current)
    }

    private func dateTimeFormatOption(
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

    private func makeDateTimeFormatState(_ locales: JSValue, _ optionsValue: JSValue) throws
        -> JSDateTimeFormatState
    {
        let requested = try dateTimeFormatLocales(locales)
        let (locale, localeIdentifier) = try resolveDateTimeFormatLocale(requested)
        let options: JSObject?
        if JSInterpreter.isNullish(optionsValue) {
            options = nil
        } else {
            options = try toObject(optionsValue)
        }

        let timeZone: TimeZone
        let timeZoneIdentifier: String
        if let requestedZone = try dateTimeFormatOption(options, "timeZone") {
            guard let resolved = TimeZone(identifier: requestedZone) else {
                throw JSError.range("invalid time zone '\(requestedZone)'")
            }
            timeZone = resolved
            timeZoneIdentifier = resolved.identifier == "GMT" ? "UTC" : resolved.identifier
        } else {
            timeZone = .current
            timeZoneIdentifier = timeZone.identifier == "GMT" ? "UTC" : timeZone.identifier
        }

        _ = try dateTimeFormatOption(options, "localeMatcher", allowed: ["lookup", "best fit"])
        _ = try dateTimeFormatOption(options, "formatMatcher", allowed: ["basic", "best fit"])
        let styles = ["full", "long", "medium", "short"]
        let dateStyle = try dateTimeFormatOption(options, "dateStyle", allowed: Set(styles)).flatMap(
            dateFormatterStyle
        )
        let timeStyle = try dateTimeFormatOption(options, "timeStyle", allowed: Set(styles)).flatMap(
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
            "timeZoneName": ["long", "short"],
        ]
        var components: [String: String] = [:]
        for name in names {
            if let value = try dateTimeFormatOption(options, name, allowed: allowed[name]) {
                components[name] = value
            }
        }
        if dateStyle != nil || timeStyle != nil {
            guard components.isEmpty else {
                throw JSError.type("dateStyle and timeStyle cannot be combined with date components")
            }
        } else if components.isEmpty {
            components = ["year": "numeric", "month": "numeric", "day": "numeric"]
        }
        let hour12 = try dateTimeFormatBooleanOption(options, "hour12")
        let hourCycle = try dateTimeFormatOption(options, "hourCycle", allowed: ["h11", "h12", "h23", "h24"])
        if hour12 != nil, hourCycle != nil {
            throw JSError.type("hour12 and hourCycle cannot both be set")
        }
        let template = dateTimeFormatTemplate(
            components,
            hour12: hour12 ?? hourCycle.map { $0 == "h11" || $0 == "h12" }
        )
        return JSDateTimeFormatState(
            locale: locale,
            localeIdentifier: localeIdentifier,
            timeZone: timeZone,
            timeZoneIdentifier: timeZoneIdentifier,
            components: components,
            dateStyle: dateStyle,
            timeStyle: timeStyle,
            template: template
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

    private func dateTimeFormatTemplate(_ components: [String: String], hour12: Bool?) -> String {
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
            case "hour": return hour12 == true ? "h" : "H"
            case "minute": return value == "2-digit" ? "mm" : "m"
            case "second": return value == "2-digit" ? "ss" : "s"
            case "timeZoneName": return value == "long" ? "zzzz" : "z"
            default: return ""
            }
        }
        return ["weekday", "era", "year", "month", "day", "hour", "minute", "second", "timeZoneName"]
            .map { token($0, components) }
            .joined()
    }

    private func dateTimeFormat(_ this: JSValue, _ operation: String) throws -> JSDateTimeFormatState {
        guard case .object(let object) = this, let state = object.dateTimeFormat else {
            throw JSError.type("Intl.DateTimeFormat.prototype.\(operation) requires a DateTimeFormat")
        }
        return state
    }

    func installIntl() {
        let intl = makeObject()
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
                let time: Double
                if case .object(let object) = arguments.at(0), let dateValue = object.dateValue {
                    time = dateValue
                } else {
                    time = try interpreter.toNumber(arguments.at(0))
                }
                guard time.isFinite else { throw JSError.range("cannot format an invalid time value") }
                return .string(state.formatter().string(from: Date(timeIntervalSince1970: time / 1_000)))
            }
            state.boundFormat = function
            return .object(function)
        }
        prototype.defineOwn(
            "format",
            JSProperty(slot: .accessor(getter: format, setter: nil), writable: false, enumerable: false)
        )
        intl.defineOwn("DateTimeFormat", .hidden(.object(constructor)))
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
