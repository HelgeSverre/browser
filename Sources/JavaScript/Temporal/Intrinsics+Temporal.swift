import Foundation

extension JSInterpreter {
    func defineTemporalGetter(
        _ prototype: JSObject,
        _ name: String,
        _ body: @escaping (JSInterpreter, JSValue) throws -> JSValue
    ) {
        let fn = getter(prototype, name) { interpreter, this, _, _ in
            try body(interpreter, this)
        }
        prototype.defineOwn(
            name,
            JSProperty(slot: .accessor(getter: fn, setter: nil), writable: false, enumerable: false)
        )
    }

    func makeTemporalDateTimeFormat(
        locales: JSValue,
        options: JSValue,
        timeZoneOverride: String? = nil
    ) throws -> JSDateTimeFormatState {
        let localeId =
            if case .undefined = locales {
                Locale.current.identifier.replacingOccurrences(of: "_", with: "-")
            } else {
                try toJSString(locales).text
            }
        let locale = Locale(identifier: localeId)
        let opts = try temporalOptionsObject(options)
        let tz: TimeZone
        if let tzId = timeZoneOverride {
            tz = TemporalTimeZone.timeZone(for: tzId) ?? .current
        } else if let opts, case .string(let s) = try get(opts, "timeZone") {
            tz = TemporalTimeZone.timeZone(for: s.text) ?? .current
        } else {
            tz = .current
        }
        return JSDateTimeFormatState(
            locale: locale,
            localeIdentifier: localeId,
            timeZone: tz,
            timeZoneIdentifier: tz.identifier,
            components: [:],
            dateStyle: .short,
            timeStyle: .medium,
            template: ""
        )
    }

    func installTemporal() {
        let temporal = makeObject()
        defineTag(temporal, "Temporal")
        globalObject.defineOwn("Temporal", .hidden(.object(temporal)))

        installTemporalNow(on: temporal)
        installTemporalInstant(on: temporal)
        installTemporalDuration(on: temporal)
        installTemporalPlainTime(on: temporal)
        installTemporalPlainDate(on: temporal)
        installTemporalPlainDateTime(on: temporal)
        installTemporalPlainYearMonth(on: temporal)
        installTemporalPlainMonthDay(on: temporal)
        installTemporalZonedDateTime(on: temporal)
    }
}
