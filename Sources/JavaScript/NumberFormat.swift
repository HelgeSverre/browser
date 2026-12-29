import Foundation

/// ECMA-402 formats the shortest decimal representation of a Number. In
/// particular, a decimal tie can round differently from Number#toFixed.
/// Keep decimal strings and BigInts in base ten throughout rounding.
private struct IntlDecimal {
    var negative: Bool
    var digits: [UInt8]
    var point: Int

    init(_ value: Double) {
        negative = value.sign == .minus
        let shortest = JSNumber.shortestDigits(abs(value))
        digits = shortest.digits.map { $0 - 48 }
        point = shortest.exponent + 1
    }

    init?(_ text: String) {
        var text = String(JSNumber.trim(text))[...]
        negative = text.first == "-"
        if negative || text.first == "+" { text.removeFirst() }
        var exponent = 0
        if let e = text.firstIndex(where: { $0 == "E" || $0 == "e" }) {
            guard let power = Int(text[text.index(after: e)...]) else { return nil }
            exponent = power
            text = text[..<e]
        }
        let bytes = text.utf8.filter { $0 != 46 }
        guard bytes.allSatisfy({ (48...57).contains($0) }) else { return nil }
        let leading = bytes.prefix(while: { $0 == 48 }).count
        if leading == bytes.count {
            digits = [0]
            point = 1
            return
        }
        point = text.prefix(while: { $0 != "." }).utf8.count - leading + exponent
        digits = bytes.dropFirst(leading).map { $0 - 48 }
    }

    var zero: Bool { digits == [0] }

    mutating func round(using format: JSNumberFormat, applyPercent: Bool = true) {
        if applyPercent, format.style == "percent", !zero { point += 2 }
        var significant = format.significant
        if let range = significant, let fraction = format.fraction {
            let places = range.upperBound - point
            let morePrecision = format.priority == "morePrecision" || format.priority == "auto"
            if morePrecision ? places < fraction.upperBound : places >= fraction.upperBound {
                significant = nil
            }
        }
        let keep = significant?.upperBound ?? (point + (format.fraction?.upperBound ?? 0))
        if !zero && (keep < digits.count || format.increment != 1) {
            round(to: keep, increment: format.increment, mode: format.rounding)
        }
        let minimum = significant.map { max(0, $0.lowerBound - point) } ?? format.fraction?.lowerBound ?? 0
        while digits.count > 1 && digits.last == 0 { digits.removeLast() }
        if point < 1 {
            digits.insert(contentsOf: repeatElement(0, count: 1 - point), at: 0)
            point = 1
        }
        let fractionDigits = format.trailingZero == "stripIfInteger" && digits.count <= point ? 0 : minimum
        if digits.count < point + fractionDigits {
            digits += repeatElement(0, count: point + fractionDigits - digits.count)
        }
        if point < format.minimumInteger {
            digits.insert(contentsOf: repeatElement(0, count: format.minimumInteger - point), at: 0)
            point = format.minimumInteger
        }
    }

    /// Round the retained integer to a multiple of increment. The remainder
    /// modulo twice the increment also gives the quotient parity for halfEven.
    private mutating func round(to keep: Int, increment: Int, mode: String) {
        let discarded = digits.dropFirst(max(0, keep))
        digits = Array(digits.prefix(max(0, keep)))
        if keep > digits.count { digits += repeatElement(0, count: keep - digits.count) }
        let residue = digits.reduce(0) { ($0 * 10 + Int($1)) % (2 * increment) }
        let remainder = residue % increment
        let first = keep < 0 ? 0 : Int(discarded.first ?? 0)
        let tail = (keep < 0 ? discarded : discarded.dropFirst()).contains { $0 != 0 }
        let halfway = 10 * remainder + first - 5 * increment
        let roundUp: Bool
        if remainder == 0 && first == 0 && !tail {
            roundUp = false
        } else if mode.hasPrefix("half") && (halfway != 0 || tail) {
            roundUp = halfway >= 0
        } else {
            switch mode {
            case "ceil", "halfCeil": roundUp = !negative
            case "floor", "halfFloor": roundUp = negative
            case "expand", "halfExpand": roundUp = true
            case "halfEven": roundUp = residue >= increment
            default: roundUp = false
            }
        }
        var adjustment = (roundUp ? increment : 0) - remainder
        var index = digits.count
        while adjustment != 0 && index > 0 {
            index -= 1
            let sum = Int(digits[index]) + adjustment
            let digit = (sum % 10 + 10) % 10
            digits[index] = UInt8(digit)
            adjustment = (sum - digit) / 10
        }
        if adjustment > 0 { digits.insert(contentsOf: String(adjustment).utf8.map { $0 - 48 }, at: 0) }
        point += digits.count - keep
        let leading = digits.prefix(while: { $0 == 0 }).count
        if leading == digits.count {
            digits = [0]
            point = 1
        } else if leading > 0 {
            digits.removeFirst(leading)
            point -= leading
        }
    }
}

extension JSNumberFormat {
    private typealias Part = (type: String, value: String)

    func formatted(_ value: JSValue, in interpreter: JSInterpreter, asParts: Bool = false) throws -> JSValue {
        let primitive = try interpreter.toPrimitive(value, hint: .number)
        var decimal: IntlDecimal?
        var number: Double
        if case .bigInt(let integer) = primitive {
            let text = try interpreter.bigIntString(integer).text
            decimal = IntlDecimal(text)
            number = Double(text) ?? .infinity
        } else {
            number = try interpreter.toNumber(primitive)
            if number.isFinite {
                if case .string(let text) = primitive, number != 0 { decimal = IntlDecimal(text.text) }
                if decimal == nil { decimal = IntlDecimal(number) }
            }
        }
        var compactTemplate: Double?
        var scientificExponent: Int?
        if var value = decimal {
            if style == "percent", !value.zero { value.point += 2 }
            switch notation {
            case "compact":
                let raw = value
                let initialMagnitude = value.zero ? 0 : max(0, value.point - 1)
                var scale = compactScale(forMagnitude: initialMagnitude)
                value.point -= scale
                value.round(using: self, applyPercent: false)
                let roundedMagnitude = value.zero ? 0 : max(0, value.point - 1 + scale)
                let adjustedScale = compactScale(forMagnitude: roundedMagnitude)
                if adjustedScale != scale {
                    scale = adjustedScale
                    value = raw
                    value.point -= scale
                    value.round(using: self, applyPercent: false)
                }
                decimal = value
                if scale > 0 {
                    compactTemplate = pow(10.0, Double(min(15, max(0, value.point - 1 + scale))))
                }
            case "scientific", "engineering":
                let step = notation == "engineering" ? 3 : 1
                var exponent =
                    value.zero ? 0 : Int(floor(Double(value.point - 1) / Double(step))) * step
                value.point -= exponent
                value.round(using: self, applyPercent: false)
                if !value.zero, value.point > step {
                    let shift = Int(floor(Double(value.point - 1) / Double(step))) * step
                    exponent += shift
                    value.point -= shift
                }
                decimal = value
                scientificExponent = exponent
            default:
                value.round(using: self, applyPercent: false)
                decimal = value
            }
        }
        let isZero = decimal?.digits.allSatisfy({ $0 == 0 }) ?? false
        let negative =
            !number.isNaN && number.sign == .minus && sign != "never"
            && !(isZero && (sign == "negative" || sign == "exceptZero"))
        let plus = sign == "always" || (sign == "exceptZero" && !isZero && !number.isNaN)
        if decimal != nil && !number.isFinite { number = 1 }
        let sample = compactTemplate ?? abs(number)
        let template = pattern(
            negative ? -sample : sample,
            plus: plus,
            compact: compactTemplate != nil
        )
        var parts: [Part] = []
        var emitted = false
        for run in template.runs {
            let text = String(template[run.range].characters)
            if run.numberPart != nil || run.numberSymbol == .decimalSeparator {
                if !emitted {
                    if let decimal {
                        parts += localizedDigits(decimal)
                        if let exponent = scientificExponent {
                            parts += exponentParts(exponent)
                        }
                    } else {
                        parts.append((number.isNaN ? "nan" : "infinity", text))
                    }
                    emitted = true
                }
                continue
            }
            let type: String
            switch run.numberSymbol {
            case .currency: type = "currency"
            case .percent: type = "percentSign"
            case .sign: type = negative ? "minusSign" : "plusSign"
            default:
                if compactTemplate != nil, emitted {
                    parts += splitCompactRun(text)
                    continue
                }
                type = "literal"
            }
            parts.append((type, text))
        }
        if let unit { parts = try adding(unit, to: parts, for: number) }
        if !asParts { return .string(parts.map(\.value).joined()) }
        return .object(
            interpreter.makeArray(
                parts.map { part in
                    let result = interpreter.makeObject()
                    result.defineOwn("type", JSProperty(slot: .data(.string(part.type))))
                    result.defineOwn("value", JSProperty(slot: .data(.string(part.value))))
                    return .object(result)
                }
            )
        )
    }

    /// Puts the name of the unit where the locale has it. The name can depend on the number, and can
    /// stand on both sides of it.
    private func adding(_ unit: String, to number: [Part], for value: Double) throws -> [Part] {
        let width = ["narrow": "narrow", "long": "full-name"][unitDisplay] ?? "short"
        let result = try unicodeText(
            of: value,
            skeleton: "\(skeleton) unit/\(unit) unit-width-\(width)",
            locale: identifier
        )
        let text = result.units
        let fields = result.fields(.number)
        // UNUM_PERCENT_FIELD and UNUM_MEASURE_UNIT_FIELD.
        let names = fields.filter { $0.field == 8 || $0.field == 11 }.map(\.range)
            .sorted { $0.lowerBound < $1.lowerBound }
        let digits = fields.filter { $0.field != 8 && $0.field != 11 }.map(\.range)
        let start = digits.map(\.lowerBound).min() ?? 0
        let end = digits.map(\.upperBound).max() ?? start
        func parts(in range: Range<Int>) -> [Part] {
            var parts: [Part] = []
            var position = range.lowerBound
            func append(_ type: String, upTo end: Int) {
                guard end > position else { return }
                parts.append((type, String(decoding: text[position..<end], as: UTF16.self)))
                position = end
            }
            for name in names where range.contains(name.lowerBound) {
                append("literal", upTo: name.lowerBound)
                append("unit", upTo: name.upperBound)
            }
            append("literal", upTo: range.upperBound)
            return parts
        }
        // Some unit patterns express the count in the word itself, as in
        // the Arabic dual. In that case there is no number to substitute.
        if digits.isEmpty && !names.isEmpty { return parts(in: 0..<text.count) }
        return parts(in: 0..<start) + number + parts(in: end..<text.count)
    }

    private func compactScale(forMagnitude magnitude: Int) -> Int {
        guard magnitude >= 3 else { return 0 }
        let clamped = min(magnitude, 15)
        let probe = pow(10.0, Double(clamped)).formatted(
            .number.locale(locale).notation(.compactName).grouping(.never).attributed
        )
        var integerDigits = 0
        for run in probe.runs where run.numberPart == .integer && run.numberSymbol == nil {
            integerDigits += probe[run.range].characters.count
        }
        guard integerDigits > 0 else { return 0 }
        return max(0, clamped - (integerDigits - 1))
    }

    private func splitCompactRun(_ text: String) -> [Part] {
        let trimmedStart = text.prefix(while: \.isWhitespace)
        let remainder = text.dropFirst(trimmedStart.count)
        let trimmedEnd = remainder.reversed().prefix(while: \.isWhitespace)
        let body = remainder.dropLast(trimmedEnd.count)
        var result: [Part] = []
        if !trimmedStart.isEmpty { result.append(("literal", String(trimmedStart))) }
        if !body.isEmpty { result.append(("compact", String(body))) }
        if !trimmedEnd.isEmpty { result.append(("literal", String(trimmedEnd.reversed()))) }
        return result
    }

    private func exponentParts(_ exponent: Int) -> [Part] {
        var result: [Part] = [("exponentSeparator", formatter.exponentSymbol ?? "E")]
        if exponent < 0 { result.append(("exponentMinusSign", formatter.minusSign ?? "-")) }
        let digits = String(abs(exponent)).utf8.map { symbols[Int($0 - 48)] }.joined()
        result.append(("exponentInteger", digits))
        return result
    }

    /// Use the locale's attributed pattern for signs, bidirectional marks,
    /// spacing and currency placement. Only the numeric field is replaced.
    private func pattern(_ number: Double, plus: Bool, compact: Bool = false) -> AttributedString {
        let strategy: NumberFormatStyleConfiguration.SignDisplayStrategy = plus ? .always() : .automatic
        if let currency {
            let presentation: CurrencyFormatStyleConfiguration.Presentation =
                switch currencyDisplay {
                case "code": .isoCode
                case "narrowSymbol": .narrow
                case "name": .fullName
                default: .standard
                }
            let accounting = currencySign == "accounting"
            let sign: CurrencyFormatStyleConfiguration.SignDisplayStrategy =
                accounting
                ? (plus ? .accountingAlways(showZero: true) : .accounting)
                : (plus ? .always() : .automatic)
            return number.formatted(
                .currency(code: currency).locale(locale).presentation(presentation).sign(strategy: sign)
                    .attributed
            )
        }
        if style == "percent" {
            return number.formatted(.percent.locale(locale).sign(strategy: strategy).attributed)
        }
        if compact {
            return number.formatted(
                .number.locale(locale).notation(.compactName).sign(strategy: strategy).attributed
            )
        }
        return number.formatted(.number.locale(locale).sign(strategy: strategy).attributed)
    }

    private func localizedDigits(_ decimal: IntlDecimal) -> [Part] {
        let separator =
            (currency == nil ? formatter.groupingSeparator : formatter.currencyGroupingSeparator) ?? ""
        let primary = formatter.groupingSize
        let secondary = formatter.secondaryGroupingSize > 0 ? formatter.secondaryGroupingSize : primary
        var group = grouping != nil && primary > 0 && decimal.point > primary
        if group && decimal.point == primary + 1 {
            if grouping == "min2" {
                group = false
            } else if grouping == "auto" {
                let firstGroup = pow(10.0, Double(primary))
                group = formatter.string(from: NSNumber(value: firstGroup))?.contains(separator) == true
            }
        }
        func text(_ range: Range<Int>) -> String { decimal.digits[range].map { symbols[Int($0)] }.joined() }
        var result: [Part] = []
        var start = 0
        if group {
            var end = (decimal.point - primary - 1) % secondary + 1
            while end <= decimal.point - primary {
                result.append(("integer", text(start..<end)))
                result.append(("group", separator))
                start = end
                end += secondary
            }
        }
        result.append(("integer", text(start..<decimal.point)))
        if decimal.point < decimal.digits.count {
            let point = currency == nil ? formatter.decimalSeparator : formatter.currencyDecimalSeparator
            result.append(("decimal", point ?? ""))
            result.append(("fraction", text(decimal.point..<decimal.digits.count)))
        }
        return result
    }
}
