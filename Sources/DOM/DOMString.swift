import Foundation

/// Web IDL DOMString is a sequence of UTF-16 code units. Keep the native
/// String fast path until a value contains an unpaired surrogate.
package enum DOMString: Hashable, ExpressibleByStringLiteral {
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
        case (.unicode(let a), .unicode(let b)):
            let au = a.utf8
            let bu = b.utf8
            if let equal = au.withContiguousStorageIfAvailable({ ba in
                bu.withContiguousStorageIfAvailable({ bb in
                    guard ba.count == bb.count else { return false }
                    if ba.isEmpty { return true }
                    if ba.count <= 16 {
                        for i in 0..<ba.count where ba[i] != bb[i] { return false }
                        return true
                    }
                    return memcmp(ba.baseAddress!, bb.baseAddress!, ba.count) == 0
                })
            }), let result = equal {
                return result
            }
            var ac = a
            var bc = b
            return ac.withUTF8 { ba in
                bc.withUTF8 { bb in
                    ba.count == bb.count
                        && (ba.isEmpty || memcmp(ba.baseAddress!, bb.baseAddress!, ba.count) == 0)
                }
            }
        case (.unpaired(let a), .unpaired(let b)): return a == b
        default: return false
        }
    }

    package func hash(into hasher: inout Hasher) {
        switch self {
        case .unicode(let text):
            hasher.combine(UInt8(0))
            if text.utf8.withContiguousStorageIfAvailable({
                hasher.combine(bytes: UnsafeRawBufferPointer($0))
            }) != nil {
                return
            }
            var copy = text
            copy.withUTF8 { hasher.combine(bytes: UnsafeRawBufferPointer($0)) }
        case .unpaired(let units):
            hasher.combine(UInt8(1))
            hasher.combine(units)
        }
    }
}
