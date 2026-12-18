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

    package static func == (lhs: Self, rhs: Self) -> Bool {
        switch (lhs, rhs) {
        case (.unicode(let a), .unicode(let b)): a.utf8.elementsEqual(b.utf8)
        case (.unpaired(let a), .unpaired(let b)): a == b
        default: false
        }
    }
}
