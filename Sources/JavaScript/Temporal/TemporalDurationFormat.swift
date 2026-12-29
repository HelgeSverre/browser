import Foundation

extension JSInterpreter {
    private struct DurationUnitFormat {
        var unit: TemporalUnit
        var style: String
        var always: Bool
        var numeric: Bool { style == "numeric" || style == "2-digit" }
    }

    // ECMA-402 GetDurationUnitOptions. A sequence of numeric clock fields
    // must continue to seconds, then use fractional subsecond fields.
    private func durationUnits(_ options: JSObject?, style: String) throws -> [DurationUnitFormat] {
        var formats: [DurationUnitFormat] = []
        for unit in TemporalUnit.allCases.reversed() where unit != .auto {
            let name = unit.singularName + "s"
            var styles: Set<String> = ["long", "short", "narrow"]
            if unit <= .hour { styles.insert("numeric") }
            if unit <= .hour && unit >= .second { styles.insert("2-digit") }
            let requested = try intlOption(options, name, allowed: styles)
            let followsNumber = formats.last?.numeric == true || formats.last?.style == "fractional"
            let digital = style == "digital" || followsNumber
            var field = requested ?? (digital ? (unit > .hour ? "short" : "numeric") : style)
            var always = requested != nil || (digital && unit <= .hour && unit >= .second)
            if field == "numeric" && unit < .second {
                field = "fractional"
                always = false
            }
            if let display = try intlOption(options, name + "Display", allowed: ["auto", "always"]) {
                always = display == "always"
            }
            if field == "fractional" && always {
                throw JSError.range("cannot display a fractional unit separately")
            }
            if followsNumber && field != "fractional" {
                guard field == "numeric" || field == "2-digit" else {
                    throw JSError.range("invalid style after a numeric duration field")
                }
                field = "2-digit"
            }
            formats.append(DurationUnitFormat(unit: unit, style: field, always: always))
        }
        return formats
    }

    func localizedDuration(_ duration: TemporalDurationRecord, _ arguments: UnsafeBufferPointer<JSValue>)
        throws -> JSValue
    {
        let requested = try intlLocales(arguments.at(0))
        let options = try temporalOptionsObject(arguments.at(1))
        _ = try intlOption(options, "localeMatcher", allowed: ["lookup", "best fit"])
        let system = try intlTypeOption(options, "numberingSystem")
        let (locale, identifier) = resolveIntlLocale(requested)
        let tag = requested.first { lookupIntlLocale($0) != nil } ?? identifier
        let style =
            try intlOption(options, "style", allowed: ["long", "short", "narrow", "digital"]) ?? "short"
        let formats = try durationUnits(options, style: style)
        var digits: Int?
        if let options {
            let raw = try get(options, "fractionalDigits")
            if case .undefined = raw {
            } else {
                let value = try toNumber(raw)
                guard (0...9).contains(value) else { throw JSError.range("invalid fractionalDigits") }
                digits = Int(value)
            }
        }

        // Fold fractional fields into the preceding unit before rounding. Pass
        // the exact decimal to NumberFormat so no nanoseconds are lost.
        var fraction: Int128 = 0
        var divisor: Int128 = 1
        for format in formats.reversed() {
            if format.style != "fractional" { break }
            fraction += Int128(duration.value(for: format.unit)) * divisor
            divisor *= 1000
        }
        let decimalUnit = divisor == 1 ? nil : formats.last { $0.style != "fractional" }?.unit
        let clock = DateFormatter.dateFormat(fromTemplate: "Hms", options: 0, locale: locale) ?? "H:mm:ss"
        let separator = String(
            clock.drop(while: { $0 != "H" }).drop(while: { $0 == "H" }).prefix(while: { $0 != "m" })
        )
        var items: [JSString] = []
        var numeric: [String] = []
        for format in formats where format.style != "fractional" {
            let unit = format.unit
            let fractional = unit == decimalUnit
            let count =
                Int128(duration.value(for: unit)) * (fractional ? divisor : 1) + (fractional ? fraction : 0)
            let between =
                unit == .minute && !numeric.isEmpty
                && (duration.seconds != 0 || fraction != 0
                    || formats.contains { $0.unit == .second && $0.always })
            guard format.always || count != 0 || between else { continue }
            let negative = items.isEmpty && numeric.isEmpty && duration.sign < 0
            var text = (negative ? "-" : "") + String(abs(count) / (fractional ? divisor : 1))
            let bag = makeObject(prototype: nil)
            if let system { bag.defineOwn("numberingSystem", .hidden(.string(system))) }
            if fractional {
                text += "." + TemporalMath.pad(Int(abs(count) % divisor), width: String(divisor).count - 1)
                bag.defineOwn("roundingMode", .hidden(.string("trunc")))
                bag.defineOwn("minimumFractionDigits", .hidden(.number(Double(digits ?? 0))))
                bag.defineOwn("maximumFractionDigits", .hidden(.number(Double(digits ?? 9))))
            }
            if format.numeric {
                bag.defineOwn("useGrouping", .hidden(.boolean(false)))
                if format.style == "2-digit" {
                    bag.defineOwn("minimumIntegerDigits", .hidden(.number(2)))
                }
            } else {
                bag.defineOwn("style", .hidden(.string("unit")))
                bag.defineOwn("unit", .hidden(.string(unit.singularName)))
                bag.defineOwn("unitDisplay", .hidden(.string(format.style)))
            }
            let formatter = try makeNumberFormat([.string(tag), .object(bag)])
            let number = try toJSString(formatter.formatted(.string(text), in: self))
            if format.numeric { numeric.append(number.text) } else { items.append(number) }
        }
        if !numeric.isEmpty {
            items.append(JSString(numeric.joined(separator: separator.isEmpty ? ":" : separator)))
        }
        let list = try JSListFormat(
            locale: identifier,
            type: "unit",
            style: style == "digital" ? "short" : style
        )
        return .string(JSString(utf16: try list.parts(items).flatMap(\.value.utf16)))
    }
}
