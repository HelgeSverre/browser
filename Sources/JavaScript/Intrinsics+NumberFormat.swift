import Foundation

/// ECMA-402 §16. Keep JS references separate from the formatter captured by
/// the bound function, which can outlive its original receiver.
final class JSNumberFormatState {
    let format: JSNumberFormat
    var boundFormat: JSObject?

    init(_ format: JSNumberFormat) { self.format = format }
}

struct JSNumberFormat {
    let locale: Locale
    let formatter: NumberFormatter
    let symbols: [String]
    let identifier: String
    let style: String
    let currency: String?
    let currencyDisplay: String
    let currencySign: String
    let unit: String?
    let unitDisplay: String
    let minimumInteger: Int
    let fraction: ClosedRange<Int>?
    let significant: ClosedRange<Int>?
    let increment: Int
    let rounding: String
    let priority: String
    let trailingZero: String
    let grouping: String?
    let notation: String
    let compactDisplay: String
    let sign: String

    func resolvedOptions(_ interpreter: JSInterpreter) -> JSValue {
        let result = interpreter.makeObject()
        func set(_ key: String, _ value: JSValue) { result.defineOwn(key, JSProperty(slot: .data(value))) }
        set("locale", .string(identifier))
        set("numberingSystem", .string(locale.numberingSystem.identifier))
        set("style", .string(style))
        if let currency {
            set("currency", .string(currency))
            set("currencyDisplay", .string(currencyDisplay))
            set("currencySign", .string(currencySign))
        }
        if let unit {
            set("unit", .string(unit))
            set("unitDisplay", .string(unitDisplay))
        }
        let digits = digitOptions
        for (name, value) in digits.precision { set(name, value) }
        set("useGrouping", grouping.map { .string($0) } ?? .boolean(false))
        for (name, value) in notationOptions { set(name, value) }
        set("signDisplay", .string(sign))
        for (name, value) in digits.rounding { set(name, value) }
        return .object(result)
    }

    var notationOptions: [(String, JSValue)] {
        let notation: [(String, JSValue)] = [("notation", .string(self.notation))]
        return self.notation == "compact"
            ? notation + [("compactDisplay", .string(compactDisplay))] : notation
    }

    /// The options that `SetNumberFormatDigitOptions` resolves, in the order scripts see them.
    var digitOptions: (precision: [(String, JSValue)], rounding: [(String, JSValue)]) {
        var precision: [(String, JSValue)] = [("minimumIntegerDigits", .number(Double(minimumInteger)))]
        for (name, range) in [("FractionDigits", fraction), ("SignificantDigits", significant)] {
            guard let range else { continue }
            precision.append(("minimum" + name, .number(Double(range.lowerBound))))
            precision.append(("maximum" + name, .number(Double(range.upperBound))))
        }
        return (
            precision,
            [
                ("roundingIncrement", .number(Double(increment))), ("roundingMode", .string(rounding)),
                ("roundingPriority", .string(priority)), ("trailingZeroDisplay", .string(trailingZero)),
            ]
        )
    }
}

extension JSInterpreter {
    private func numberFormatLocales(_ arguments: [JSValue]) throws -> ([String], JSObject?) {
        let requested = try intlLocales(arguments.at(0))
        let options: JSObject?
        if case .undefined = arguments.at(1) {
            options = nil
        } else {
            options = try toObject(arguments.at(1))
        }
        _ = try intlOption(options, "localeMatcher", allowed: ["lookup", "best fit"])
        return (requested, options)
    }

    private func numberFormatLocale(_ requested: [String], options: JSObject?) throws -> (Locale, String) {
        let (locale, identifier) = resolveIntlLocale(requested)
        let system = try intlOption(options, "numberingSystem")
        if let system,
            !system.split(separator: "-", omittingEmptySubsequences: false).allSatisfy({
                (3...8).contains($0.count) && $0.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
            })
        {
            throw JSError.range("invalid numberingSystem")
        }
        let tag = requested.first { lookupIntlLocale($0) != nil }?.lowercased() ?? ""
        let subtags = tag.split(separator: "-")
        var requestedSystem: String?
        if let u = subtags.firstIndex(of: "u"), let nu = subtags[(u + 1)...].firstIndex(of: "nu"),
            nu + 1 < subtags.count
        {
            requestedSystem = String(subtags[nu + 1])
        }
        guard let chosen = system ?? requestedSystem,
            Locale.NumberingSystem.availableNumberingSystems.contains(where: { $0.identifier == chosen })
        else { return (locale, identifier) }
        let extended = identifier + "-u-nu-" + chosen
        let candidate = Locale(identifier: extended)
        // ECMA-402 requires positional decimal digits. Foundation also lists algorithmic systems.
        let probe = NumberFormatter()
        probe.locale = candidate
        probe.numberStyle = .decimal
        guard probe.decimalSeparator != nil
        else { return (locale, identifier) }
        return (candidate, chosen == requestedSystem ? extended : identifier)
    }

    func makeNumberFormat(_ arguments: [JSValue]) throws -> JSNumberFormat {
        let (requested, options) = try numberFormatLocales(arguments)
        let (locale, identifier) = try numberFormatLocale(requested, options: options)
        func option(_ name: String, _ fallback: String, _ allowed: Set<String>) throws -> String {
            try intlOption(options, name, allowed: allowed) ?? fallback
        }
        func value(_ name: String) throws -> JSValue? {
            guard let options else { return nil }
            let raw = try get(options, name)
            if case .undefined = raw { return nil }
            return raw
        }
        func digits(_ value: JSValue?, _ range: ClosedRange<Int>) throws -> Int? {
            guard let value else { return nil }
            let number = try toNumber(value)
            guard number >= Double(range.lowerBound), number <= Double(range.upperBound) else {
                throw JSError.range("invalid number format precision")
            }
            return Int(number)
        }

        let style = try option("style", "decimal", ["decimal", "percent", "currency", "unit"])
        let currency = try intlOption(options, "currency")
        if style == "currency", currency == nil { throw JSError.type("currency is required") }
        if let currency, currency.count != 3 || !currency.allSatisfy({ $0.isASCII && $0.isLetter }) {
            throw JSError.range("invalid currency code")
        }
        let display = try option("currencyDisplay", "symbol", ["code", "symbol", "narrowSymbol", "name"])
        let currencySign = try option("currencySign", "standard", ["standard", "accounting"])
        let unit = try intlOption(options, "unit")
        if style == "unit", unit == nil { throw JSError.type("unit is required") }
        if let unit, !JSIntlValues.isUnit(unit) { throw JSError.range("invalid unit") }
        let unitDisplay = try option("unitDisplay", "short", ["short", "narrow", "long"])
        let notation = try option(
            "notation",
            "standard",
            ["standard", "scientific", "engineering", "compact"]
        )

        var minimum = 0
        var maximum = style == "percent" ? 0 : 3
        let formatter = NumberFormatter()
        formatter.locale = locale
        formatter.numberStyle = style == "currency" ? .currency : .decimal
        if style == "currency" {
            formatter.currencyCode = currency?.uppercased()
            minimum = formatter.minimumFractionDigits
            maximum = formatter.maximumFractionDigits
        }

        // SetNumberFormatDigitOptions reads these properties before coercing them.
        let integer = try digits(value("minimumIntegerDigits"), 1...21) ?? 1
        let minFD = try value("minimumFractionDigits")
        let maxFD = try value("maximumFractionDigits")
        let minSD = try value("minimumSignificantDigits")
        let maxSD = try value("maximumSignificantDigits")
        let increment = try digits(value("roundingIncrement"), 1...5000) ?? 1
        guard [1, 2, 5, 10, 20, 25, 50, 100, 200, 250, 500, 1000, 2000, 2500, 5000].contains(increment) else {
            throw JSError.range("invalid roundingIncrement")
        }
        let rounding = try option(
            "roundingMode",
            "halfExpand",
            [
                "ceil", "floor", "expand", "trunc", "halfCeil", "halfFloor", "halfExpand", "halfTrunc",
                "halfEven",
            ]
        )
        let priority = try option("roundingPriority", "auto", ["auto", "morePrecision", "lessPrecision"])
        let trailingZero = try option("trailingZeroDisplay", "auto", ["auto", "stripIfInteger"])
        var significant: ClosedRange<Int>?
        var fraction: ClosedRange<Int>?
        let hasExplicitDigits = minFD != nil || maxFD != nil || minSD != nil || maxSD != nil
        if notation == "compact", !hasExplicitDigits, priority == "auto" {
            fraction = 0...0
            significant = 1...2
        } else {
            if minSD != nil || maxSD != nil || priority != "auto" {
                let low = try digits(minSD, 1...21) ?? 1
                significant = low...(try digits(maxSD, low...21) ?? 21)
            }
            if significant == nil || priority != "auto" {
                if increment != 1 { maximum = minimum }
                let low = try digits(minFD, 0...100)
                let high = try digits(maxFD, 0...100)
                let lower = low ?? min(minimum, high ?? minimum)
                let upper = high ?? max(maximum, lower)
                guard lower <= upper else { throw JSError.range("inconsistent fraction digits") }
                fraction = lower...upper
            }
        }
        if increment != 1 {
            guard significant == nil else { throw JSError.type("roundingIncrement requires fraction digits") }
            guard fraction?.lowerBound == fraction?.upperBound else {
                throw JSError.range("roundingIncrement requires fixed precision")
            }
        }
        let compactDisplay = try option("compactDisplay", "short", ["short", "long"])
        var grouping: String? = notation == "compact" ? "min2" : "auto"
        if let raw = try value("useGrouping") {
            if case .boolean(true) = raw {
                grouping = "always"
            } else if !Self.toBoolean(raw) {
                grouping = nil
            } else {
                let text = try toString(raw)
                switch text {
                case "true", "false": break
                case "always", "auto", "min2": grouping = text
                default: throw JSError.range("invalid useGrouping")
                }
            }
        }
        let sign = try option("signDisplay", "auto", ["auto", "always", "never", "exceptZero", "negative"])
        return JSNumberFormat(
            locale: locale,
            formatter: formatter,
            symbols: (0...9).map { $0.formatted(.number.locale(locale)) },
            identifier: identifier,
            style: style,
            currency: style == "currency" ? currency?.uppercased() : nil,
            currencyDisplay: display,
            currencySign: currencySign,
            unit: style == "unit" ? unit : nil,
            unitDisplay: unitDisplay,
            minimumInteger: integer,
            fraction: fraction,
            significant: significant,
            increment: increment,
            rounding: rounding,
            priority: priority,
            trailingZero: trailingZero,
            grouping: grouping,
            notation: notation,
            compactDisplay: compactDisplay,
            sign: sign
        )
    }

    func localizedNumber(_ value: JSValue, _ arguments: UnsafeBufferPointer<JSValue>) throws -> JSValue {
        try makeNumberFormat(Array(arguments)).formatted(value, in: self)
    }

    func installNumberFormat(on intl: JSObject) {
        let prototype = makeObject()
        let constructor = constructor("NumberFormat", 0, prototype: prototype, on: intl) {
            interpreter,
            _,
            arguments,
            target in
            let result = interpreter.makeObject(
                prototype: try interpreter.prototype(forNew: target, default: prototype)
            )
            result.numberFormat = JSNumberFormatState(try interpreter.makeNumberFormat(Array(arguments)))
            return .object(result)
        }
        defineTag(prototype, "Intl.NumberFormat")
        method(constructor, "supportedLocalesOf", 1) { interpreter, _, arguments, _ in
            let (tags, _) = try interpreter.numberFormatLocales(Array(arguments))
            return .object(
                interpreter.makeArray(
                    tags.filter { interpreter.lookupIntlLocale($0) != nil }.map {
                        .string($0)
                    }
                )
            )
        }
        func state(_ value: JSValue) throws -> JSNumberFormatState {
            guard case .object(let receiver) = value, let state = receiver.numberFormat else {
                throw JSError.type("expected an Intl.NumberFormat receiver")
            }
            return state
        }
        method(prototype, "resolvedOptions", 0) { interpreter, this, _, _ in
            try state(this).format.resolvedOptions(interpreter)
        }
        let getter = getter(prototype, "format") { interpreter, this, _, _ in
            let record = try state(this)
            if let bound = record.boundFormat { return .object(bound) }
            let format = record.format
            let bound = interpreter.makeBuiltin("", 1) { interpreter, _, arguments, _ in
                try format.formatted(arguments.at(0), in: interpreter)
            }
            record.boundFormat = bound
            return .object(bound)
        }
        prototype.defineOwn(
            "format",
            JSProperty(slot: .accessor(getter: getter, setter: nil), writable: false, enumerable: false)
        )
        method(prototype, "formatToParts", 1) { interpreter, this, arguments, _ in
            try state(this).format.formatted(arguments.at(0), in: interpreter, asParts: true)
        }
    }
}
