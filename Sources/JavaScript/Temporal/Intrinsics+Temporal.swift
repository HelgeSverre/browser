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
