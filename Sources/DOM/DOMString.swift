/// Web IDL DOMString is a sequence of UTF-16 code units. Keep the native
/// String fast path until a value contains an unpaired surrogate.
package enum DOMString: Equatable, ExpressibleByStringLiteral {
    case unicode(String)
    case unpaired([UInt16])

    package init(stringLiteral value: String) { self = .unicode(value) }

    init(utf16 units: [UInt16]) {
        if let text = String(validating: units, as: UTF16.self) {
            self = .unicode(text)
        } else {
            self = .unpaired(units)
        }
    }

    /// The scalar value string used by rendering, parsers and FormData.
    package var text: String {
        switch self {
        case .unicode(let text): text
        case .unpaired(let units): String(decoding: units, as: UTF16.self)
        }
    }

    package var utf16Count: Int {
        switch self {
        case .unicode(let text): text.utf16.count
        case .unpaired(let units): units.count
        }
    }

    var utf16: [UInt16] {
        switch self {
        case .unicode(let text): Array(text.utf16)
        case .unpaired(let units): units
        }
    }

    package func substring(_ range: Range<Int>) -> DOMString {
        DOMString(utf16: Array(utf16[range]))
    }

    package func replacing(_ range: Range<Int>, with replacement: DOMString) -> DOMString {
        var units = utf16
        units.replaceSubrange(range, with: replacement.utf16)
        return DOMString(utf16: units)
    }

    /// Joining adjacent nodes can turn two lone surrogates back into one scalar.
    struct Builder {
        private var text = ""
        private var units: [UInt16]?

        mutating func append(_ part: DOMString) {
            switch part {
            case .unicode(let string):
                if units == nil {
                    text += string
                } else {
                    units?.append(contentsOf: string.utf16)
                }
            case .unpaired(let raw):
                if units == nil { units = Array(text.utf16) }
                units?.append(contentsOf: raw)
            }
        }

        var value: DOMString { units.map(DOMString.init(utf16:)) ?? .unicode(text) }
    }

    package static func == (lhs: Self, rhs: Self) -> Bool {
        switch (lhs, rhs) {
        case (.unicode(let a), .unicode(let b)): a.utf8.elementsEqual(b.utf8)
        case (.unpaired(let a), .unpaired(let b)): a == b
        default: false
        }
    }
}
