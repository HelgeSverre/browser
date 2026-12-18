import DOM
import JavaScript

extension JSContext {
    /// Web IDL DOMString preserves code units. Use string(_:) for USVString.
    func domString(_ value: JSValue) throws -> DOMString {
        let string = try javaScriptString(value)
        return string.isWellFormed ? .unicode(string.text) : .unpaired(string.utf16)
    }
}

extension JSValue {
    static func domString(_ value: DOMString) -> JSValue {
        switch value {
        case .unicode(let text): .string(text)
        case .unpaired(let units): .string(JSString(utf16: units))
        }
    }
}
