import Foundation
import Platform

/// Normalizes a CSS keyword without allocating when it is already trimmed lowercase ASCII.
package func normalizeCSSKeyword(_ raw: String) -> String {
    let utf8 = raw.utf8
    guard let first = utf8.first, let last = utf8.last else { return "" }
    let needsTrim = first <= 0x20 || last <= 0x20 || first >= 0x80 || last >= 0x80
    let needsCase = utf8.contains { ($0 >= 0x41 && $0 <= 0x5A) || $0 >= 0x80 }
    if !needsTrim && !needsCase {
        return raw
    }
    let trimmed = needsTrim ? raw.trimmingCharacters(in: .whitespacesAndNewlines) : raw
    if trimmed.utf8.contains(where: { $0 >= 0x80 }) {
        return trimmed.lowercased()
    }
    return trimmed.asciiLowercased
}

/// Compact typed representation for CSS lengths, percentages, numbers, and sizing keywords.
///
/// Stores no heap `String`; values that do not round-trip identically (such as `calc(...)`,
/// uncommon units, or non-canonical numeric spellings) fall back to the sparse `extras` map
/// in `ComputedStyle` so exact CSS text preservation is never lost.
package enum CSSDimension: Equatable, Hashable, Sendable {
    case auto
    case none
    case normal
    case minContent
    case maxContent
    case fitContent
    case stretch
    case thin
    case medium
    case thick
    /// Literal unitless `"0"` (kept distinct from `"0px"` to preserve exact CSS text).
    case zero
    case px(Double)
    case percent(Double)
    case em(Double)
    case rem(Double)
    case vw(Double)
    case vh(Double)
    case number(Double)

    /// Parses only canonical lowercase spellings whose `cssText` equals `raw` byte-for-byte.
    package init?(exact raw: String) {
        let utf8 = raw.utf8
        guard let first = utf8.first else { return nil }

        // Fast keyword dispatch by first byte.
        if first >= UInt8(ascii: "a") && first <= UInt8(ascii: "z") {
            switch raw {
            case "auto": self = .auto
            case "none": self = .none
            case "normal": self = .normal
            case "min-content": self = .minContent
            case "max-content": self = .maxContent
            case "fit-content": self = .fitContent
            case "stretch": self = .stretch
            case "thin": self = .thin
            case "medium": self = .medium
            case "thick": self = .thick
            default: return nil
            }
            return
        }

        if raw == "0" {
            self = .zero
            return
        }

        guard let parsed = Self.parseCanonicalNumeric(raw) else { return nil }
        switch parsed.unit {
        case .none:
            self = .number(parsed.value)
        case .px:
            self = .px(parsed.value)
        case .percent:
            self = .percent(parsed.value)
        case .em:
            self = .em(parsed.value)
        case .rem:
            self = .rem(parsed.value)
        case .vw:
            self = .vw(parsed.value)
        case .vh:
            self = .vh(parsed.value)
        }
    }

    package enum CanonicalUnit: UInt8 {
        case none, px, percent, em, rem, vw, vh
    }

    /// Parses a canonical decimal number + supported lowercase unit without allocating for integers.
    /// Rejects `+`, `-0`, leading zeros (`05`), missing leading zero (`.5`), trailing decimal zeros
    /// (`10.0`, `1.50`), and scientific notation so `cssText` always matches the original string.
    static func parseCanonicalNumeric(_ raw: String) -> (value: Double, unit: CanonicalUnit)? {
        let utf8 = raw.utf8
        let end = utf8.endIndex
        var idx = utf8.startIndex
        guard idx < end else { return nil }

        var negative = false
        if utf8[idx] == UInt8(ascii: "-") {
            negative = true
            utf8.formIndex(after: &idx)
            guard idx < end else { return nil }
        }

        let firstDigit = utf8[idx]
        guard firstDigit >= UInt8(ascii: "0") && firstDigit <= UInt8(ascii: "9") else { return nil }

        var intPart: UInt64 = 0
        var intDigits = 0
        while idx < end {
            let b = utf8[idx]
            guard b >= UInt8(ascii: "0") && b <= UInt8(ascii: "9") else { break }
            intDigits += 1
            if intDigits > 15 { return nil }
            intPart = intPart &* 10 &+ UInt64(b - UInt8(ascii: "0"))
            utf8.formIndex(after: &idx)
        }
        // Reject leading zero before another digit (e.g. "05px").
        if intDigits > 1 && firstDigit == UInt8(ascii: "0") { return nil }

        var hasFraction = false
        var fracPart: UInt64 = 0
        var fracDigits = 0
        if idx < end && utf8[idx] == UInt8(ascii: ".") {
            hasFraction = true
            utf8.formIndex(after: &idx)
            var lastDigit: UInt8 = 0
            while idx < end {
                let b = utf8[idx]
                guard b >= UInt8(ascii: "0") && b <= UInt8(ascii: "9") else { break }
                fracDigits += 1
                if intDigits + fracDigits <= 15 {
                    fracPart = fracPart &* 10 &+ UInt64(b - UInt8(ascii: "0"))
                }
                lastDigit = b
                utf8.formIndex(after: &idx)
            }
            // Must have at least one fractional digit and no trailing '0'.
            guard fracDigits > 0, lastDigit != UInt8(ascii: "0") else { return nil }
        }

        let numberEnd = idx
        let unit: CanonicalUnit
        let remaining = utf8.distance(from: idx, to: end)
        switch remaining {
        case 0:
            unit = .none
        case 1:
            guard utf8[idx] == UInt8(ascii: "%") else { return nil }
            unit = .percent
        case 2:
            let b0 = utf8[idx]
            let b1 = utf8[utf8.index(after: idx)]
            if b0 == UInt8(ascii: "p") && b1 == UInt8(ascii: "x") {
                unit = .px
            } else if b0 == UInt8(ascii: "e") && b1 == UInt8(ascii: "m") {
                unit = .em
            } else if b0 == UInt8(ascii: "v") && b1 == UInt8(ascii: "w") {
                unit = .vw
            } else if b0 == UInt8(ascii: "v") && b1 == UInt8(ascii: "h") {
                unit = .vh
            } else {
                return nil
            }
        case 3:
            let i1 = utf8.index(after: idx)
            let i2 = utf8.index(after: i1)
            guard utf8[idx] == UInt8(ascii: "r"),
                utf8[i1] == UInt8(ascii: "e"),
                utf8[i2] == UInt8(ascii: "m")
            else { return nil }
            unit = .rem
        default:
            return nil
        }

        let value: Double
        if !hasFraction {
            // Reject "-0" / "-0px" etc.
            if negative && intPart == 0 { return nil }
            // Integers with <= 15 digits are exact in IEEE-754 Double and serialize cleanly
            // via CSSPropertyValue.serialize (Int(value) branch for abs < 1e15).
            guard intPart < 1_000_000_000_000_000 else { return nil }
            value = negative ? -Double(intPart) : Double(intPart)
        } else {
            let candidate: Double
            if intDigits + fracDigits <= 15 {
                if negative && intPart == 0 && fracPart == 0 { return nil }
                let divisor: Double
                switch fracDigits {
                case 1: divisor = 10
                case 2: divisor = 100
                case 3: divisor = 1_000
                case 4: divisor = 10_000
                case 5: divisor = 100_000
                case 6: divisor = 1_000_000
                default: divisor = pow(10.0, Double(fracDigits))
                }
                let magnitude = Double(intPart) + Double(fracPart) / divisor
                candidate = negative ? -magnitude : magnitude
            } else {
                guard let parsed = Double(raw[raw.startIndex..<numberEnd]) else { return nil }
                if negative && parsed == 0 { return nil }
                candidate = parsed
            }
            guard candidate.isFinite else { return nil }
            // Guarantee byte-for-byte round-trip with `serializeDouble`.
            let serialized = serializeDouble(candidate)
            guard serialized.utf8.elementsEqual(utf8[utf8.startIndex..<numberEnd]) else { return nil }
            value = candidate
        }

        return (value, unit)
    }

    @inline(__always)
    static func serializeDouble(_ number: Double) -> String {
        let cleaned = number == 0 ? 0 : number
        if let integer = Int(exactly: cleaned) { return String(integer) }
        return String(cleaned)
    }

    /// Parses a canonical bare double (no unit) whose `CSSPropertyValue.serialize` matches `raw`.
    static func parseCanonicalDouble(_ raw: String) -> Double? {
        guard let parsed = parseCanonicalNumeric(raw), parsed.unit == .none else { return nil }
        return parsed.value
    }

    /// Parses a canonical percentage (e.g. `"100%"`, `"75%"`) whose serialized text matches `raw`.
    static func parseCanonicalPercent(_ raw: String) -> Double? {
        guard let parsed = parseCanonicalNumeric(raw), parsed.unit == .percent else { return nil }
        return parsed.value
    }

    /// Parses a canonical 32-bit decimal integer (no leading `+` or `0`s, no `-0`).
    static func parseCanonicalInt32(_ raw: String) -> Int32? {
        let utf8 = raw.utf8
        guard let first = utf8.first else { return nil }
        var idx = utf8.startIndex
        var negative = false
        if first == UInt8(ascii: "-") {
            negative = true
            utf8.formIndex(after: &idx)
            guard idx < utf8.endIndex else { return nil }
        }
        let d0 = utf8[idx]
        guard d0 >= UInt8(ascii: "0") && d0 <= UInt8(ascii: "9") else { return nil }
        var value: Int64 = 0
        var digits = 0
        while idx < utf8.endIndex {
            let b = utf8[idx]
            guard b >= UInt8(ascii: "0") && b <= UInt8(ascii: "9") else { return nil }
            digits += 1
            if digits > 10 { return nil }
            value = value * 10 + Int64(b - UInt8(ascii: "0"))
            utf8.formIndex(after: &idx)
        }
        if digits > 1 && d0 == UInt8(ascii: "0") { return nil }
        if negative && value == 0 { return nil }
        let signed = negative ? -value : value
        guard signed >= Int64(Int32.min) && signed <= Int64(Int32.max) else { return nil }
        return Int32(signed)
    }

    package var cssText: String {
        switch self {
        case .auto: "auto"
        case .none: "none"
        case .normal: "normal"
        case .minContent: "min-content"
        case .maxContent: "max-content"
        case .fitContent: "fit-content"
        case .stretch: "stretch"
        case .thin: "thin"
        case .medium: "medium"
        case .thick: "thick"
        case .zero: "0"
        case .px(let v): Self.serializeDouble(v) + "px"
        case .percent(let v): Self.serializeDouble(v) + "%"
        case .em(let v): Self.serializeDouble(v) + "em"
        case .rem(let v): Self.serializeDouble(v) + "rem"
        case .vw(let v): Self.serializeDouble(v) + "vw"
        case .vh(let v): Self.serializeDouble(v) + "vh"
        case .number(let v): Self.serializeDouble(v)
        }
    }

    package var dependsOnViewport: Bool {
        switch self {
        case .vw, .vh: true
        default: false
        }
    }

    package var isPercentage: Bool {
        if case .percent = self { return true }
        return false
    }

    package var isAuto: Bool { self == .auto }

    package var pixelValue: Double? {
        switch self {
        case .px(let v): v
        case .zero: 0
        default: nil
        }
    }

    /// Resolves pixel, unitless-zero, and percentage dimensions without constructing `CSSLength`.
    @inline(__always)
    package func resolveFast(basis: Double) -> Double? {
        switch self {
        case .px(let v): return v
        case .zero: return 0
        case .percent(let v): return v * basis / 100
        default: return nil
        }
    }

    /// True for keywords (`auto`, `none`, `normal`, `min-content`, `max-content`, `fit-content`,
    /// `stretch`, `thin`, `medium`, `thick`) that never resolve to a numeric length.
    @inline(__always)
    package var isKeywordOnly: Bool {
        switch self {
        case .auto, .none, .normal, .minContent, .maxContent, .fitContent, .stretch, .thin, .medium,
            .thick:
            return true
        default:
            return false
        }
    }
}

/// Typed key for box length/dimension properties to avoid string hashing in layout hot paths.
package enum CSSBoxLength: UInt8, Sendable {
    case width
    case height
    case minWidth
    case minHeight
    case maxWidth
    case maxHeight
    case top
    case right
    case bottom
    case left
    case marginTop
    case marginRight
    case marginBottom
    case marginLeft
    case paddingTop
    case paddingRight
    case paddingBottom
    case paddingLeft
    case rowGap
    case columnGap
    case flexBasis

    package var cssName: String {
        switch self {
        case .width: "width"
        case .height: "height"
        case .minWidth: "min-width"
        case .minHeight: "min-height"
        case .maxWidth: "max-width"
        case .maxHeight: "max-height"
        case .top: "top"
        case .right: "right"
        case .bottom: "bottom"
        case .left: "left"
        case .marginTop: "margin-top"
        case .marginRight: "margin-right"
        case .marginBottom: "margin-bottom"
        case .marginLeft: "margin-left"
        case .paddingTop: "padding-top"
        case .paddingRight: "padding-right"
        case .paddingBottom: "padding-bottom"
        case .paddingLeft: "padding-left"
        case .rowGap: "row-gap"
        case .columnGap: "column-gap"
        case .flexBasis: "flex-basis"
        }
    }
}

extension CSSLength {
    @inline(__always)
    package func resolve(_ dim: CSSDimension, basis: Double) -> Double? {
        switch dim {
        case .px(let v): return v
        case .zero: return 0
        case .percent(let v): return v * basis / 100
        case .em(let v): return v * fontSize
        case .rem(let v): return v * rootFontSize
        case .vw(let v): return v * viewport.width / 100
        case .vh(let v): return v * viewport.height / 100
        case .number(let v): return v == 0 ? 0 : nil
        case .auto, .none, .normal, .minContent, .maxContent, .fitContent, .stretch, .thin, .medium,
            .thick:
            return nil
        }
    }

    @inline(__always)
    package func evaluate(_ dim: CSSDimension, basis: Double) -> Value? {
        switch dim {
        case .px(let v): return .length(v)
        case .zero: return .number(0)
        case .percent(let v): return .length(v * basis / 100)
        case .em(let v): return .length(v * fontSize)
        case .rem(let v): return .length(v * rootFontSize)
        case .vw(let v): return .length(v * viewport.width / 100)
        case .vh(let v): return .length(v * viewport.height / 100)
        case .number(let v): return .number(v)
        case .auto, .none, .normal, .minContent, .maxContent, .fitContent, .stretch, .thin, .medium,
            .thick:
            return nil
        }
    }
}

/// Compact typed CSS color representation preserving exact source spelling for CSSOM/tests
/// while eliminating repeated `parseColor` string parsing in layout and paint.
package enum CSSColorValue: Equatable, Hashable, Sendable {
    case transparent
    case currentColor
    case currentColorCamel
    case black
    case white
    case named(UInt8)
    case hex3(UInt16)
    case hex6(UInt32)
    case rgb(UInt8, UInt8, UInt8)
    case parsed(SIMD4<Float>, String)

    private static let namedTable: [(name: String, rgb: UInt32)] = {
        CSSNamedColors.rgb.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
    }()

    private static let namedIndex: [String: UInt8] = {
        var map: [String: UInt8] = [:]
        map.reserveCapacity(namedTable.count)
        for (i, entry) in namedTable.enumerated() {
            map[entry.name] = UInt8(i)
        }
        return map
    }()

    package init?(exact raw: String) {
        let utf8 = raw.utf8
        guard let first = utf8.first else { return nil }
        switch first {
        case UInt8(ascii: "#"):
            let count = utf8.count
            if count == 4, let nibbles = Self.parseLowerHex(utf8.dropFirst()) {
                self = .hex3(UInt16(nibbles))
                return
            }
            if count == 7, let hex = Self.parseLowerHex(utf8.dropFirst()) {
                self = .hex6(hex)
                return
            }
            guard let rgba = parseColor(raw) else { return nil }
            self = .parsed(rgba, raw)
            return
        case UInt8(ascii: "a")...UInt8(ascii: "z"):
            switch raw {
            case "black":
                self = .black
                return
            case "white":
                self = .white
                return
            case "transparent":
                self = .transparent
                return
            case "currentcolor":
                self = .currentColor
                return
            case "currentColor":
                self = .currentColorCamel
                return
            default:
                break
            }
            if let idx = Self.namedIndex[raw] {
                self = .named(idx)
                return
            }
            if raw.hasPrefix("rgb("), utf8.last == UInt8(ascii: ")"),
                let (r, g, b) = Self.parseCanonicalRGB(raw)
            {
                self = .rgb(r, g, b)
                return
            }
            guard let rgba = parseColor(raw) else { return nil }
            self = .parsed(rgba, raw)
            return
        default:
            guard let rgba = parseColor(raw) else { return nil }
            self = .parsed(rgba, raw)
            return
        }
    }

    private static func parseLowerHex(_ bytes: Substring.UTF8View) -> UInt32? {
        var result: UInt32 = 0
        for b in bytes {
            let nibble: UInt32
            if b >= UInt8(ascii: "0") && b <= UInt8(ascii: "9") {
                nibble = UInt32(b - UInt8(ascii: "0"))
            } else if b >= UInt8(ascii: "a") && b <= UInt8(ascii: "f") {
                nibble = UInt32(b - UInt8(ascii: "a") + 10)
            } else {
                return nil
            }
            result = (result << 4) | nibble
        }
        return result
    }

    /// Matches canonical `"rgb(r, g, b)"` where r/g/b are 0...255 without leading zeros.
    private static func parseCanonicalRGB(_ raw: String) -> (UInt8, UInt8, UInt8)? {
        let utf8 = raw.utf8
        // "rgb(" is 4 bytes, ")" is 1 byte
        guard utf8.count >= 10 && utf8.count <= 18 else { return nil }
        var idx = utf8.index(utf8.startIndex, offsetBy: 4)
        let end = utf8.index(before: utf8.endIndex)

        func readByte() -> UInt8? {
            guard idx < end else { return nil }
            let d0 = utf8[idx]
            guard d0 >= UInt8(ascii: "0") && d0 <= UInt8(ascii: "9") else { return nil }
            var val: Int = 0
            var digits = 0
            while idx < end {
                let b = utf8[idx]
                guard b >= UInt8(ascii: "0") && b <= UInt8(ascii: "9") else { break }
                digits += 1
                if digits > 3 { return nil }
                val = val * 10 + Int(b - UInt8(ascii: "0"))
                utf8.formIndex(after: &idx)
            }
            if digits > 1 && d0 == UInt8(ascii: "0") { return nil }
            guard val <= 255 else { return nil }
            return UInt8(val)
        }

        func readCommaSpace() -> Bool {
            guard idx < end, utf8[idx] == UInt8(ascii: ",") else { return false }
            utf8.formIndex(after: &idx)
            guard idx < end, utf8[idx] == UInt8(ascii: " ") else { return false }
            utf8.formIndex(after: &idx)
            return true
        }

        guard let r = readByte(), readCommaSpace(),
            let g = readByte(), readCommaSpace(),
            let b = readByte(), idx == end
        else { return nil }
        return (r, g, b)
    }

    @inline(__always)
    package var rgba: SIMD4<Float>? {
        switch self {
        case .transparent:
            return .zero
        case .currentColor, .currentColorCamel:
            return nil
        case .black:
            return SIMD4(0, 0, 0, 1)
        case .white:
            return SIMD4(1, 1, 1, 1)
        case .named(let idx):
            return Self.srgb(Self.namedTable[Int(idx)].rgb)
        case .hex3(let v):
            let r = Float((v >> 8) & 0xF) / 15.0
            let g = Float((v >> 4) & 0xF) / 15.0
            let b = Float(v & 0xF) / 15.0
            return SIMD4(r, g, b, 1)
        case .hex6(let v):
            return Self.srgb(v)
        case .rgb(let r, let g, let b):
            return SIMD4(Float(r) / 255.0, Float(g) / 255.0, Float(b) / 255.0, 1)
        case .parsed(let value, _):
            return value
        }
    }

    @inline(__always)
    package func resolved(currentColor: SIMD4<Float>) -> SIMD4<Float> {
        rgba ?? currentColor
    }

    package var cssText: String {
        switch self {
        case .transparent: "transparent"
        case .currentColor: "currentcolor"
        case .currentColorCamel: "currentColor"
        case .black: "black"
        case .white: "white"
        case .named(let idx): Self.namedTable[Int(idx)].name
        case .hex3(let v):
            Self.formatHex(UInt32(v), digits: 3)
        case .hex6(let v):
            Self.formatHex(v, digits: 6)
        case .rgb(let r, let g, let b):
            "rgb(\(r), \(g), \(b))"
        case .parsed(_, let raw):
            raw
        }
    }

    private static func srgb(_ rgb: UInt32) -> SIMD4<Float> {
        SIMD4<Float>(
            Float((rgb >> 16) & 0xFF) / 255,
            Float((rgb >> 8) & 0xFF) / 255,
            Float(rgb & 0xFF) / 255,
            1
        )
    }

    private static func formatHex(_ value: UInt32, digits: Int) -> String {
        let hexChars: [UInt8] = Array("0123456789abcdef".utf8)
        var bytes: [UInt8] = [UInt8(ascii: "#")]
        bytes.reserveCapacity(digits + 1)
        for shift in stride(from: (digits - 1) * 4, through: 0, by: -4) {
            bytes.append(hexChars[Int((value >> shift) & 0xF)])
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    package static func == (lhs: CSSColorValue, rhs: CSSColorValue) -> Bool {
        switch (lhs, rhs) {
        case (.transparent, .transparent),
            (.currentColor, .currentColor),
            (.currentColorCamel, .currentColorCamel),
            (.black, .black),
            (.white, .white):
            return true
        case (.named(let a), .named(let b)):
            return a == b
        case (.hex3(let a), .hex3(let b)):
            return a == b
        case (.hex6(let a), .hex6(let b)):
            return a == b
        case (.rgb(let r1, let g1, let b1), .rgb(let r2, let g2, let b2)):
            return r1 == r2 && g1 == g2 && b1 == b2
        case (.parsed(_, let a), .parsed(_, let b)):
            return a == b
        default:
            return false
        }
    }

    package func hash(into hasher: inout Hasher) {
        switch self {
        case .transparent: hasher.combine(0 as UInt8)
        case .currentColor: hasher.combine(1 as UInt8)
        case .currentColorCamel: hasher.combine(2 as UInt8)
        case .black: hasher.combine(3 as UInt8)
        case .white: hasher.combine(4 as UInt8)
        case .named(let idx):
            hasher.combine(5 as UInt8)
            hasher.combine(idx)
        case .hex3(let v):
            hasher.combine(6 as UInt8)
            hasher.combine(v)
        case .hex6(let v):
            hasher.combine(7 as UInt8)
            hasher.combine(v)
        case .rgb(let r, let g, let b):
            hasher.combine(8 as UInt8)
            hasher.combine(UInt32(r) << 16 | UInt32(g) << 8 | UInt32(b))
        case .parsed(_, let raw):
            hasher.combine(9 as UInt8)
            hasher.combine(raw)
        }
    }
}

/// Compact typed `z-index` value (`auto` or canonical 32-bit integer).
package enum CSSZIndex: Equatable, Hashable, Sendable {
    case auto
    case integer(Int32)

    package init?(exact raw: String) {
        if raw == "auto" {
            self = .auto
        } else if let n = CSSDimension.parseCanonicalInt32(raw) {
            self = .integer(n)
        } else {
            return nil
        }
    }

    package var cssText: String {
        switch self {
        case .auto: "auto"
        case .integer(let n): String(n)
        }
    }

    package var intValue: Int? {
        if case .integer(let n) = self { return Int(n) }
        return nil
    }
}

// MARK: - Compact 1-Byte Keyword Enums

/// CSS Display 3 keyword representation.
package enum CSSDisplay: UInt8, Equatable, Hashable, Sendable {
    case none
    case contents
    case block
    case flowRoot
    case inline
    case inlineBlock
    case flex
    case inlineFlex
    case grid
    case inlineGrid
    case table
    case inlineTable
    case tableRow
    case tableRowGroup
    case tableHeaderGroup
    case tableFooterGroup
    case tableColumn
    case tableColumnGroup
    case tableCell
    case tableCaption
    case listItem
    case ruby
    case blockRuby
    case rubyBase
    case rubyText
    case rubyBaseContainer
    case rubyTextContainer
    case webkitBox
    case webkitInlineBox
    case other

    package init?(exact raw: String) {
        switch raw {
        case "none": self = .none
        case "contents": self = .contents
        case "block": self = .block
        case "flow-root": self = .flowRoot
        case "inline": self = .inline
        case "inline-block": self = .inlineBlock
        case "flex": self = .flex
        case "inline-flex": self = .inlineFlex
        case "grid": self = .grid
        case "inline-grid": self = .inlineGrid
        case "table": self = .table
        case "inline-table": self = .inlineTable
        case "table-row": self = .tableRow
        case "table-row-group": self = .tableRowGroup
        case "table-header-group": self = .tableHeaderGroup
        case "table-footer-group": self = .tableFooterGroup
        case "table-column": self = .tableColumn
        case "table-column-group": self = .tableColumnGroup
        case "table-cell": self = .tableCell
        case "table-caption": self = .tableCaption
        case "list-item": self = .listItem
        case "ruby": self = .ruby
        case "block ruby": self = .blockRuby
        case "ruby-base": self = .rubyBase
        case "ruby-text": self = .rubyText
        case "ruby-base-container": self = .rubyBaseContainer
        case "ruby-text-container": self = .rubyTextContainer
        case "-webkit-box": self = .webkitBox
        case "-webkit-inline-box": self = .webkitInlineBox
        default: return nil
        }
    }

    package init(_ raw: String?) {
        guard let raw else {
            self = .inline
            return
        }
        self.init(raw)
    }

    package init(_ raw: String) {
        self = Self(exact: normalizeCSSKeyword(raw)) ?? .other
    }

    package var rawKeyword: String {
        switch self {
        case .none: "none"
        case .contents: "contents"
        case .block: "block"
        case .flowRoot: "flow-root"
        case .inline: "inline"
        case .inlineBlock: "inline-block"
        case .flex: "flex"
        case .inlineFlex: "inline-flex"
        case .grid: "grid"
        case .inlineGrid: "inline-grid"
        case .table: "table"
        case .inlineTable: "inline-table"
        case .tableRow: "table-row"
        case .tableRowGroup: "table-row-group"
        case .tableHeaderGroup: "table-header-group"
        case .tableFooterGroup: "table-footer-group"
        case .tableColumn: "table-column"
        case .tableColumnGroup: "table-column-group"
        case .tableCell: "table-cell"
        case .tableCaption: "table-caption"
        case .listItem: "list-item"
        case .ruby: "ruby"
        case .blockRuby: "block ruby"
        case .rubyBase: "ruby-base"
        case .rubyText: "ruby-text"
        case .rubyBaseContainer: "ruby-base-container"
        case .rubyTextContainer: "ruby-text-container"
        case .webkitBox: "-webkit-box"
        case .webkitInlineBox: "-webkit-inline-box"
        case .other: "inline"
        }
    }

    package var isNone: Bool { self == .none }
    package var isContents: Bool { self == .contents }
    package var isFlex: Bool { self == .flex || self == .inlineFlex }
    package var isGrid: Bool { self == .grid || self == .inlineGrid }
    package var isTable: Bool { self == .table || self == .inlineTable }

    package var isTablePart: Bool {
        switch self {
        case .tableRow, .tableRowGroup, .tableHeaderGroup, .tableFooterGroup,
            .tableColumn, .tableColumnGroup, .tableCell, .tableCaption:
            true
        default:
            false
        }
    }

    package var isInlineLevel: Bool {
        switch self {
        case .inline, .inlineBlock, .inlineFlex, .inlineGrid, .inlineTable, .ruby, .webkitInlineBox:
            true
        default:
            false
        }
    }

    package var isInlinePrefixed: Bool {
        switch self {
        case .inlineBlock, .inlineFlex, .inlineGrid, .inlineTable:
            true
        default:
            false
        }
    }

    package var isBlockAlignableContainer: Bool {
        switch self {
        case .block, .flowRoot, .inlineBlock, .listItem, .blockRuby:
            true
        default:
            false
        }
    }

    package var isRuby: Bool {
        switch self {
        case .ruby, .blockRuby, .rubyBase, .rubyText, .rubyBaseContainer, .rubyTextContainer:
            true
        default:
            false
        }
    }

    package var blockified: CSSDisplay {
        switch self {
        case .inline: .block
        case .inlineTable: .table
        case .inlineFlex: .flex
        case .inlineGrid: .grid
        case .ruby: .blockRuby
        default: self
        }
    }
}

package enum CSSPositionKind: UInt8, Equatable, Hashable, Sendable {
    case `static`
    case relative
    case absolute
    case fixed
    case sticky

    package init?(exact raw: String) {
        switch raw {
        case "static": self = .static
        case "relative": self = .relative
        case "absolute": self = .absolute
        case "fixed": self = .fixed
        case "sticky": self = .sticky
        default: return nil
        }
    }

    package var rawKeyword: String {
        switch self {
        case .static: "static"
        case .relative: "relative"
        case .absolute: "absolute"
        case .fixed: "fixed"
        case .sticky: "sticky"
        }
    }
}

package enum CSSTextDirection: UInt8, Equatable, Hashable, Sendable {
    case ltr
    case rtl

    package init?(exact raw: String) {
        switch raw {
        case "ltr": self = .ltr
        case "rtl": self = .rtl
        default: return nil
        }
    }

    package init(_ raw: String) {
        self = normalizeCSSKeyword(raw) == "rtl" ? .rtl : .ltr
    }

    package var rawKeyword: String { self == .rtl ? "rtl" : "ltr" }
    package var isRTL: Bool { self == .rtl }
}

package enum CSSWritingMode: UInt8, Equatable, Hashable, Sendable {
    case horizontalTB
    case verticalRL
    case verticalLR
    case sidewaysRL
    case sidewaysLR

    package init?(exact raw: String) {
        switch raw {
        case "horizontal-tb": self = .horizontalTB
        case "vertical-rl": self = .verticalRL
        case "vertical-lr": self = .verticalLR
        case "sideways-rl": self = .sidewaysRL
        case "sideways-lr": self = .sidewaysLR
        default: return nil
        }
    }

    package init(_ raw: String) {
        self = Self(exact: normalizeCSSKeyword(raw)) ?? .horizontalTB
    }

    package var rawKeyword: String {
        switch self {
        case .horizontalTB: "horizontal-tb"
        case .verticalRL: "vertical-rl"
        case .verticalLR: "vertical-lr"
        case .sidewaysRL: "sideways-rl"
        case .sidewaysLR: "sideways-lr"
        }
    }

    package var isVertical: Bool { self != .horizontalTB }
    package var isBlockRightToLeft: Bool { self == .verticalRL || self == .sidewaysRL }
    package var isSidewaysLR: Bool { self == .sidewaysLR }
}

package enum CSSVisibility: UInt8, Equatable, Hashable, Sendable {
    case visible
    case hidden
    case collapse

    package init?(exact raw: String) {
        switch raw {
        case "visible": self = .visible
        case "hidden": self = .hidden
        case "collapse": self = .collapse
        default: return nil
        }
    }

    package init(_ raw: String) {
        self = Self(exact: normalizeCSSKeyword(raw)) ?? .visible
    }

    package var rawKeyword: String {
        switch self {
        case .visible: "visible"
        case .hidden: "hidden"
        case .collapse: "collapse"
        }
    }

    package var isHidden: Bool { self == .hidden || self == .collapse }
}

package enum CSSOverflowMode: UInt8, Equatable, Hashable, Sendable {
    case visible
    case hidden
    case clip
    case scroll
    case auto

    package init?(exact raw: String) {
        switch raw {
        case "visible": self = .visible
        case "hidden": self = .hidden
        case "clip": self = .clip
        case "scroll": self = .scroll
        case "auto": self = .auto
        default: return nil
        }
    }

    package init(_ raw: String) {
        self = Self(exact: normalizeCSSKeyword(raw)) ?? .visible
    }

    package var rawKeyword: String {
        switch self {
        case .visible: "visible"
        case .hidden: "hidden"
        case .clip: "clip"
        case .scroll: "scroll"
        case .auto: "auto"
        }
    }

    package var clips: Bool { self != .visible }
    package var scrolls: Bool { self == .auto || self == .scroll }
    package var isScrollContainerAxis: Bool { self == .auto || self == .scroll || self == .hidden }
}

package enum CSSFloatSide: UInt8, Equatable, Hashable, Sendable {
    case none
    case left
    case right
    case inlineStart
    case inlineEnd

    package init?(exact raw: String) {
        switch raw {
        case "none": self = .none
        case "left": self = .left
        case "right": self = .right
        case "inline-start": self = .inlineStart
        case "inline-end": self = .inlineEnd
        default: return nil
        }
    }

    package init(_ raw: String) {
        self = Self(exact: normalizeCSSKeyword(raw)) ?? .none
    }

    package var rawKeyword: String {
        switch self {
        case .none: "none"
        case .left: "left"
        case .right: "right"
        case .inlineStart: "inline-start"
        case .inlineEnd: "inline-end"
        }
    }

    package var isFloating: Bool { self != .none }
}

package enum CSSClearSide: UInt8, Equatable, Hashable, Sendable {
    case none
    case left
    case right
    case both
    case inlineStart
    case inlineEnd

    package init?(exact raw: String) {
        switch raw {
        case "none": self = .none
        case "left": self = .left
        case "right": self = .right
        case "both": self = .both
        case "inline-start": self = .inlineStart
        case "inline-end": self = .inlineEnd
        default: return nil
        }
    }

    package init(_ raw: String) {
        self = Self(exact: normalizeCSSKeyword(raw)) ?? .none
    }

    package var rawKeyword: String {
        switch self {
        case .none: "none"
        case .left: "left"
        case .right: "right"
        case .both: "both"
        case .inlineStart: "inline-start"
        case .inlineEnd: "inline-end"
        }
    }
}

package enum CSSPointerEvents: UInt8, Equatable, Hashable, Sendable {
    case auto
    case none
    case visiblePainted
    case visibleFill
    case visibleStroke
    case visible
    case painted
    case fill
    case stroke
    case all
    case boundingBox

    package init?(exact raw: String) {
        switch raw {
        case "auto": self = .auto
        case "none": self = .none
        case "visiblepainted": self = .visiblePainted
        case "visiblefill": self = .visibleFill
        case "visiblestroke": self = .visibleStroke
        case "visible": self = .visible
        case "painted": self = .painted
        case "fill": self = .fill
        case "stroke": self = .stroke
        case "all": self = .all
        case "bounding-box": self = .boundingBox
        default: return nil
        }
    }

    package init(_ raw: String) {
        self = Self(exact: normalizeCSSKeyword(raw)) ?? .auto
    }

    package var rawKeyword: String {
        switch self {
        case .auto: "auto"
        case .none: "none"
        case .visiblePainted: "visiblepainted"
        case .visibleFill: "visiblefill"
        case .visibleStroke: "visiblestroke"
        case .visible: "visible"
        case .painted: "painted"
        case .fill: "fill"
        case .stroke: "stroke"
        case .all: "all"
        case .boundingBox: "bounding-box"
        }
    }

    package var isNone: Bool { self == .none }
}

package enum CSSBoxSizing: UInt8, Equatable, Hashable, Sendable {
    case contentBox
    case borderBox

    package init?(exact raw: String) {
        switch raw {
        case "content-box": self = .contentBox
        case "border-box": self = .borderBox
        default: return nil
        }
    }

    package init(_ raw: String) {
        self = normalizeCSSKeyword(raw) == "border-box" ? .borderBox : .contentBox
    }

    package var rawKeyword: String { self == .borderBox ? "border-box" : "content-box" }
    package var isBorderBox: Bool { self == .borderBox }
}

package enum CSSTextAlign: UInt8, Equatable, Hashable, Sendable {
    case start
    case end
    case left
    case right
    case center
    case justify
    case matchParent
    case webkitLeft
    case webkitRight
    case webkitCenter

    package init?(exact raw: String) {
        switch raw {
        case "start": self = .start
        case "end": self = .end
        case "left": self = .left
        case "right": self = .right
        case "center": self = .center
        case "justify": self = .justify
        case "match-parent": self = .matchParent
        case "-webkit-left": self = .webkitLeft
        case "-webkit-right": self = .webkitRight
        case "-webkit-center": self = .webkitCenter
        default: return nil
        }
    }

    package init(_ raw: String) {
        self = Self(exact: normalizeCSSKeyword(raw)) ?? .start
    }

    package var rawKeyword: String {
        switch self {
        case .start: "start"
        case .end: "end"
        case .left: "left"
        case .right: "right"
        case .center: "center"
        case .justify: "justify"
        case .matchParent: "match-parent"
        case .webkitLeft: "-webkit-left"
        case .webkitRight: "-webkit-right"
        case .webkitCenter: "-webkit-center"
        }
    }
}

package enum CSSWhiteSpaceCollapse: UInt8, Equatable, Hashable, Sendable {
    case collapse
    case preserve
    case preserveBreaks
    case preserveSpaces
    case breakSpaces

    package init?(exact raw: String) {
        switch raw {
        case "collapse": self = .collapse
        case "preserve": self = .preserve
        case "preserve-breaks": self = .preserveBreaks
        case "preserve-spaces": self = .preserveSpaces
        case "break-spaces": self = .breakSpaces
        default: return nil
        }
    }

    package init(_ raw: String) {
        self = Self(exact: normalizeCSSKeyword(raw)) ?? .collapse
    }

    package var rawKeyword: String {
        switch self {
        case .collapse: "collapse"
        case .preserve: "preserve"
        case .preserveBreaks: "preserve-breaks"
        case .preserveSpaces: "preserve-spaces"
        case .breakSpaces: "break-spaces"
        }
    }
}

package enum CSSTextWrapMode: UInt8, Equatable, Hashable, Sendable {
    case wrap
    case nowrap

    package init?(exact raw: String) {
        switch raw {
        case "wrap": self = .wrap
        case "nowrap": self = .nowrap
        default: return nil
        }
    }

    package init(_ raw: String) {
        self = normalizeCSSKeyword(raw) == "nowrap" ? .nowrap : .wrap
    }

    package var rawKeyword: String { self == .nowrap ? "nowrap" : "wrap" }
}

package enum CSSTextWrapStyle: UInt8, Equatable, Hashable, Sendable {
    case auto
    case balance
    case stable
    case pretty

    package init?(exact raw: String) {
        switch raw {
        case "auto": self = .auto
        case "balance": self = .balance
        case "stable": self = .stable
        case "pretty": self = .pretty
        default: return nil
        }
    }

    package var rawKeyword: String {
        switch self {
        case .auto: "auto"
        case .balance: "balance"
        case .stable: "stable"
        case .pretty: "pretty"
        }
    }
}

package enum CSSUnicodeBidi: UInt8, Equatable, Hashable, Sendable {
    case normal
    case embed
    case isolate
    case bidiOverride
    case isolateOverride
    case plaintext

    package init?(exact raw: String) {
        switch raw {
        case "normal": self = .normal
        case "embed": self = .embed
        case "isolate": self = .isolate
        case "bidi-override": self = .bidiOverride
        case "isolate-override": self = .isolateOverride
        case "plaintext": self = .plaintext
        default: return nil
        }
    }

    package init(_ raw: String) {
        self = Self(exact: normalizeCSSKeyword(raw)) ?? .normal
    }

    package var rawKeyword: String {
        switch self {
        case .normal: "normal"
        case .embed: "embed"
        case .isolate: "isolate"
        case .bidiOverride: "bidi-override"
        case .isolateOverride: "isolate-override"
        case .plaintext: "plaintext"
        }
    }
}

package enum CSSFlexDirection: UInt8, Equatable, Hashable, Sendable {
    case row
    case rowReverse
    case column
    case columnReverse

    package init?(exact raw: String) {
        switch raw {
        case "row": self = .row
        case "row-reverse": self = .rowReverse
        case "column": self = .column
        case "column-reverse": self = .columnReverse
        default: return nil
        }
    }

    package init(_ raw: String) {
        self = Self(exact: normalizeCSSKeyword(raw)) ?? .row
    }

    package var rawKeyword: String {
        switch self {
        case .row: "row"
        case .rowReverse: "row-reverse"
        case .column: "column"
        case .columnReverse: "column-reverse"
        }
    }

    package var isColumn: Bool { self == .column || self == .columnReverse }
    package var isReversed: Bool { self == .rowReverse || self == .columnReverse }
}

package enum CSSFlexWrap: UInt8, Equatable, Hashable, Sendable {
    case nowrap
    case wrap
    case wrapReverse

    package init?(exact raw: String) {
        switch raw {
        case "nowrap": self = .nowrap
        case "wrap": self = .wrap
        case "wrap-reverse": self = .wrapReverse
        default: return nil
        }
    }

    package init(_ raw: String) {
        self = Self(exact: normalizeCSSKeyword(raw)) ?? .nowrap
    }

    package var rawKeyword: String {
        switch self {
        case .nowrap: "nowrap"
        case .wrap: "wrap"
        case .wrapReverse: "wrap-reverse"
        }
    }

    package var wraps: Bool { self != .nowrap }
    package var isReversed: Bool { self == .wrapReverse }
}

/// Single-keyword forms of `text-transform`. Multi-token combinations fall back to `extras`
/// to preserve exact author token ordering.
package enum CSSTextTransform: UInt8, Equatable, Hashable, Sendable {
    case none
    case capitalize
    case uppercase
    case lowercase
    case fullWidth
    case fullSizeKana

    package init?(exact raw: String) {
        switch raw {
        case "none": self = .none
        case "capitalize": self = .capitalize
        case "uppercase": self = .uppercase
        case "lowercase": self = .lowercase
        case "full-width": self = .fullWidth
        case "full-size-kana": self = .fullSizeKana
        default: return nil
        }
    }

    package var rawKeyword: String {
        switch self {
        case .none: "none"
        case .capitalize: "capitalize"
        case .uppercase: "uppercase"
        case .lowercase: "lowercase"
        case .fullWidth: "full-width"
        case .fullSizeKana: "full-size-kana"
        }
    }
}

package enum CSSTextOverflow: UInt8, Equatable, Hashable, Sendable {
    case clip
    case ellipsis

    package init?(exact raw: String) {
        switch raw {
        case "clip": self = .clip
        case "ellipsis": self = .ellipsis
        default: return nil
        }
    }

    package init(_ raw: String) {
        self = normalizeCSSKeyword(raw) == "ellipsis" ? .ellipsis : .clip
    }

    package var rawKeyword: String { self == .ellipsis ? "ellipsis" : "clip" }
}

package enum CSSWordBreak: UInt8, Equatable, Hashable, Sendable {
    case normal
    case breakAll
    case keepAll
    case breakWord

    package init?(exact raw: String) {
        switch raw {
        case "normal": self = .normal
        case "break-all": self = .breakAll
        case "keep-all": self = .keepAll
        case "break-word": self = .breakWord
        default: return nil
        }
    }

    package init(_ raw: String) {
        self = Self(exact: normalizeCSSKeyword(raw)) ?? .normal
    }

    package var rawKeyword: String {
        switch self {
        case .normal: "normal"
        case .breakAll: "break-all"
        case .keepAll: "keep-all"
        case .breakWord: "break-word"
        }
    }
}

package enum CSSOverflowWrap: UInt8, Equatable, Hashable, Sendable {
    case normal
    case breakWord
    case anywhere

    package init?(exact raw: String) {
        switch raw {
        case "normal": self = .normal
        case "break-word": self = .breakWord
        case "anywhere": self = .anywhere
        default: return nil
        }
    }

    package init(_ raw: String) {
        self = Self(exact: normalizeCSSKeyword(raw)) ?? .normal
    }

    package var rawKeyword: String {
        switch self {
        case .normal: "normal"
        case .breakWord: "break-word"
        case .anywhere: "anywhere"
        }
    }
}

package enum CSSLineBreak: UInt8, Equatable, Hashable, Sendable {
    case auto
    case loose
    case normal
    case strict
    case anywhere

    package init?(exact raw: String) {
        switch raw {
        case "auto": self = .auto
        case "loose": self = .loose
        case "normal": self = .normal
        case "strict": self = .strict
        case "anywhere": self = .anywhere
        default: return nil
        }
    }

    package var rawKeyword: String {
        switch self {
        case .auto: "auto"
        case .loose: "loose"
        case .normal: "normal"
        case .strict: "strict"
        case .anywhere: "anywhere"
        }
    }
}

package enum CSSHyphens: UInt8, Equatable, Hashable, Sendable {
    case none
    case manual
    case auto

    package init?(exact raw: String) {
        switch raw {
        case "none": self = .none
        case "manual": self = .manual
        case "auto": self = .auto
        default: return nil
        }
    }

    package var rawKeyword: String {
        switch self {
        case .none: "none"
        case .manual: "manual"
        case .auto: "auto"
        }
    }
}

package enum CSSVerticalAlignKeyword: UInt8, Equatable, Hashable, Sendable {
    case baseline
    case sub
    case `super`
    case top
    case textTop
    case middle
    case bottom
    case textBottom
    case other

    package init?(exact raw: String) {
        switch raw {
        case "baseline": self = .baseline
        case "sub": self = .sub
        case "super": self = .super
        case "top": self = .top
        case "text-top": self = .textTop
        case "middle": self = .middle
        case "bottom": self = .bottom
        case "text-bottom": self = .textBottom
        default: return nil
        }
    }

    package init(_ raw: String) {
        let lower = normalizeCSSKeyword(raw)
        if lower.isEmpty {
            self = .baseline
        } else {
            self = Self(exact: lower) ?? .other
        }
    }

    package var rawKeyword: String {
        switch self {
        case .baseline: "baseline"
        case .sub: "sub"
        case .super: "super"
        case .top: "top"
        case .textTop: "text-top"
        case .middle: "middle"
        case .bottom: "bottom"
        case .textBottom: "text-bottom"
        case .other: "baseline"
        }
    }
}

package enum CSSBorderCollapse: UInt8, Equatable, Hashable, Sendable {
    case separate
    case collapse

    package init?(exact raw: String) {
        switch raw {
        case "separate": self = .separate
        case "collapse": self = .collapse
        default: return nil
        }
    }

    package init(_ raw: String) {
        self = normalizeCSSKeyword(raw) == "collapse" ? .collapse : .separate
    }

    package var rawKeyword: String { self == .collapse ? "collapse" : "separate" }
}

package enum CSSCaptionSide: UInt8, Equatable, Hashable, Sendable {
    case top
    case bottom

    package init?(exact raw: String) {
        switch raw {
        case "top": self = .top
        case "bottom": self = .bottom
        default: return nil
        }
    }

    package init(_ raw: String) {
        self = normalizeCSSKeyword(raw) == "bottom" ? .bottom : .top
    }

    package var rawKeyword: String { self == .bottom ? "bottom" : "top" }
}

package enum CSSTableLayout: UInt8, Equatable, Hashable, Sendable {
    case auto
    case fixed

    package init?(exact raw: String) {
        switch raw {
        case "auto": self = .auto
        case "fixed": self = .fixed
        default: return nil
        }
    }

    package init(_ raw: String) {
        self = normalizeCSSKeyword(raw) == "fixed" ? .fixed : .auto
    }

    package var rawKeyword: String { self == .fixed ? "fixed" : "auto" }
}

package enum CSSEmptyCells: UInt8, Equatable, Hashable, Sendable {
    case show
    case hide

    package init?(exact raw: String) {
        switch raw {
        case "show": self = .show
        case "hide": self = .hide
        default: return nil
        }
    }

    package init(_ raw: String) {
        self = normalizeCSSKeyword(raw) == "hide" ? .hide : .show
    }

    package var rawKeyword: String { self == .hide ? "hide" : "show" }
}

package enum CSSListStylePosition: UInt8, Equatable, Hashable, Sendable {
    case outside
    case inside

    package init?(exact raw: String) {
        switch raw {
        case "outside": self = .outside
        case "inside": self = .inside
        default: return nil
        }
    }

    package init(_ raw: String) {
        self = normalizeCSSKeyword(raw) == "inside" ? .inside : .outside
    }

    package var rawKeyword: String { self == .inside ? "inside" : "outside" }
}

package enum CSSRubyAlign: UInt8, Equatable, Hashable, Sendable {
    case start
    case center
    case spaceBetween
    case spaceAround

    package init?(exact raw: String) {
        switch raw {
        case "start": self = .start
        case "center": self = .center
        case "space-between": self = .spaceBetween
        case "space-around": self = .spaceAround
        default: return nil
        }
    }

    package init(_ raw: String) {
        self = Self(exact: normalizeCSSKeyword(raw)) ?? .spaceAround
    }

    package var rawKeyword: String {
        switch self {
        case .start: "start"
        case .center: "center"
        case .spaceBetween: "space-between"
        case .spaceAround: "space-around"
        }
    }
}

package enum CSSRubyPosition: UInt8, Equatable, Hashable, Sendable {
    case over
    case under

    package init?(exact raw: String) {
        switch raw {
        case "over": self = .over
        case "under": self = .under
        default: return nil
        }
    }

    package init(_ raw: String) {
        self = normalizeCSSKeyword(raw) == "under" ? .under : .over
    }

    package var rawKeyword: String { self == .under ? "under" : "over" }
}

package enum CSSObjectFit: UInt8, Equatable, Hashable, Sendable {
    case fill
    case contain
    case cover
    case none
    case scaleDown

    package init?(exact raw: String) {
        switch raw {
        case "fill": self = .fill
        case "contain": self = .contain
        case "cover": self = .cover
        case "none": self = .none
        case "scale-down": self = .scaleDown
        default: return nil
        }
    }

    package init(_ raw: String) {
        self = Self(exact: normalizeCSSKeyword(raw)) ?? .fill
    }

    package var rawKeyword: String {
        switch self {
        case .fill: "fill"
        case .contain: "contain"
        case .cover: "cover"
        case .none: "none"
        case .scaleDown: "scale-down"
        }
    }
}

package enum CSSImageRendering: UInt8, Equatable, Hashable, Sendable {
    case auto
    case smooth
    case highQuality
    case crispEdges
    case pixelated

    package init?(exact raw: String) {
        switch raw {
        case "auto": self = .auto
        case "smooth": self = .smooth
        case "high-quality": self = .highQuality
        case "crisp-edges": self = .crispEdges
        case "pixelated": self = .pixelated
        default: return nil
        }
    }

    package init(_ raw: String) {
        switch normalizeCSSKeyword(raw) {
        case "smooth": self = .smooth
        case "high-quality": self = .highQuality
        case "crisp-edges", "optimizespeed": self = .crispEdges
        case "pixelated": self = .pixelated
        default: self = .auto
        }
    }

    package var rawKeyword: String {
        switch self {
        case .auto: "auto"
        case .smooth: "smooth"
        case .highQuality: "high-quality"
        case .crispEdges: "crisp-edges"
        case .pixelated: "pixelated"
        }
    }
}

package enum CSSImageOrientation: UInt8, Equatable, Hashable, Sendable {
    case fromImage
    case none

    package init?(exact raw: String) {
        switch raw {
        case "from-image": self = .fromImage
        case "none": self = .none
        default: return nil
        }
    }

    package init(_ raw: String) {
        self = normalizeCSSKeyword(raw) == "none" ? .none : .fromImage
    }

    package var rawKeyword: String { self == .none ? "none" : "from-image" }
}

package enum CSSIsolation: UInt8, Equatable, Hashable, Sendable {
    case auto
    case isolate

    package init?(exact raw: String) {
        switch raw {
        case "auto": self = .auto
        case "isolate": self = .isolate
        default: return nil
        }
    }

    package init(_ raw: String) {
        self = normalizeCSSKeyword(raw) == "isolate" ? .isolate : .auto
    }

    package var rawKeyword: String { self == .isolate ? "isolate" : "auto" }
}

package enum CSSMixBlendMode: UInt8, Equatable, Hashable, Sendable {
    case normal
    case multiply
    case screen
    case overlay
    case darken
    case lighten
    case colorDodge
    case colorBurn
    case hardLight
    case softLight
    case difference
    case exclusion
    case hue
    case saturation
    case color
    case luminosity
    case plusDarker
    case plusLighter

    package init?(exact raw: String) {
        switch raw {
        case "normal": self = .normal
        case "multiply": self = .multiply
        case "screen": self = .screen
        case "overlay": self = .overlay
        case "darken": self = .darken
        case "lighten": self = .lighten
        case "color-dodge": self = .colorDodge
        case "color-burn": self = .colorBurn
        case "hard-light": self = .hardLight
        case "soft-light": self = .softLight
        case "difference": self = .difference
        case "exclusion": self = .exclusion
        case "hue": self = .hue
        case "saturation": self = .saturation
        case "color": self = .color
        case "luminosity": self = .luminosity
        case "plus-darker": self = .plusDarker
        case "plus-lighter": self = .plusLighter
        default: return nil
        }
    }

    package init(_ raw: String) {
        self = Self(exact: normalizeCSSKeyword(raw)) ?? .normal
    }

    package var rawKeyword: String {
        switch self {
        case .normal: "normal"
        case .multiply: "multiply"
        case .screen: "screen"
        case .overlay: "overlay"
        case .darken: "darken"
        case .lighten: "lighten"
        case .colorDodge: "color-dodge"
        case .colorBurn: "color-burn"
        case .hardLight: "hard-light"
        case .softLight: "soft-light"
        case .difference: "difference"
        case .exclusion: "exclusion"
        case .hue: "hue"
        case .saturation: "saturation"
        case .color: "color"
        case .luminosity: "luminosity"
        case .plusDarker: "plus-darker"
        case .plusLighter: "plus-lighter"
        }
    }
}

package enum CSSTransformStyle: UInt8, Equatable, Hashable, Sendable {
    case flat
    case preserve3D

    package init?(exact raw: String) {
        switch raw {
        case "flat": self = .flat
        case "preserve-3d": self = .preserve3D
        default: return nil
        }
    }

    package init(_ raw: String) {
        self = normalizeCSSKeyword(raw) == "preserve-3d" ? .preserve3D : .flat
    }

    package var rawKeyword: String { self == .preserve3D ? "preserve-3d" : "flat" }
}

package enum CSSBackfaceVisibility: UInt8, Equatable, Hashable, Sendable {
    case visible
    case hidden

    package init?(exact raw: String) {
        switch raw {
        case "visible": self = .visible
        case "hidden": self = .hidden
        default: return nil
        }
    }

    package init(_ raw: String) {
        self = normalizeCSSKeyword(raw) == "hidden" ? .hidden : .visible
    }

    package var rawKeyword: String { self == .hidden ? "hidden" : "visible" }
}

package enum CSSBoxDecorationBreak: UInt8, Equatable, Hashable, Sendable {
    case slice
    case clone

    package init?(exact raw: String) {
        switch raw {
        case "slice": self = .slice
        case "clone": self = .clone
        default: return nil
        }
    }

    package init(_ raw: String) {
        self = normalizeCSSKeyword(raw) == "clone" ? .clone : .slice
    }

    package var rawKeyword: String { self == .clone ? "clone" : "slice" }
}

package enum CSSMaskMode: UInt8, Equatable, Hashable, Sendable {
    case matchSource
    case alpha
    case luminance

    package init?(exact raw: String) {
        switch raw {
        case "match-source": self = .matchSource
        case "alpha": self = .alpha
        case "luminance": self = .luminance
        default: return nil
        }
    }

    package init(_ raw: String) {
        self = Self(exact: normalizeCSSKeyword(raw)) ?? .matchSource
    }

    package var rawKeyword: String {
        switch self {
        case .matchSource: "match-source"
        case .alpha: "alpha"
        case .luminance: "luminance"
        }
    }
}

package enum CSSBackgroundAttachment: UInt8, Equatable, Hashable, Sendable {
    case scroll
    case fixed
    case local

    package init?(exact raw: String) {
        switch raw {
        case "scroll": self = .scroll
        case "fixed": self = .fixed
        case "local": self = .local
        default: return nil
        }
    }

    package init(_ raw: String) {
        self = Self(exact: normalizeCSSKeyword(raw)) ?? .scroll
    }

    package var rawKeyword: String {
        switch self {
        case .scroll: "scroll"
        case .fixed: "fixed"
        case .local: "local"
        }
    }
}

package enum CSSBackgroundBox: UInt8, Equatable, Hashable, Sendable {
    case borderBox
    case paddingBox
    case contentBox
    case text
    case borderArea

    package init?(exact raw: String) {
        switch raw {
        case "border-box": self = .borderBox
        case "padding-box": self = .paddingBox
        case "content-box": self = .contentBox
        case "border-area": self = .borderArea
        case "text": self = .text
        default: return nil
        }
    }

    package init(_ raw: String, default fallback: CSSBackgroundBox = .borderBox) {
        self = Self(exact: normalizeCSSKeyword(raw)) ?? fallback
    }

    package var rawKeyword: String {
        switch self {
        case .borderBox: "border-box"
        case .paddingBox: "padding-box"
        case .contentBox: "content-box"
        case .borderArea: "border-area"
        case .text: "text"
        }
    }
}

package enum CSSBorderLineStyle: UInt8, Equatable, Hashable, Sendable {
    case none
    case hidden
    case dotted
    case dashed
    case solid
    case double
    case groove
    case ridge
    case inset
    case outset

    package init?(exact raw: String) {
        switch raw {
        case "none": self = .none
        case "hidden": self = .hidden
        case "dotted": self = .dotted
        case "dashed": self = .dashed
        case "solid": self = .solid
        case "double": self = .double
        case "groove": self = .groove
        case "ridge": self = .ridge
        case "inset": self = .inset
        case "outset": self = .outset
        default: return nil
        }
    }

    package var rawKeyword: String {
        switch self {
        case .none: "none"
        case .hidden: "hidden"
        case .dotted: "dotted"
        case .dashed: "dashed"
        case .solid: "solid"
        case .double: "double"
        case .groove: "groove"
        case .ridge: "ridge"
        case .inset: "inset"
        case .outset: "outset"
        }
    }

    package var drawsBorder: Bool { self != .none && self != .hidden }
}

package enum CSSFillRule: UInt8, Equatable, Hashable, Sendable {
    case nonzero
    case evenodd

    package init?(exact raw: String) {
        switch raw {
        case "nonzero": self = .nonzero
        case "evenodd": self = .evenodd
        default: return nil
        }
    }

    package init(_ raw: String) {
        self = normalizeCSSKeyword(raw) == "evenodd" ? .evenodd : .nonzero
    }

    package var rawKeyword: String { self == .evenodd ? "evenodd" : "nonzero" }
}

package enum CSSVectorEffect: UInt8, Equatable, Hashable, Sendable {
    case none
    case nonScalingStroke

    package init?(exact raw: String) {
        switch raw {
        case "none": self = .none
        case "non-scaling-stroke": self = .nonScalingStroke
        default: return nil
        }
    }

    package init(_ raw: String) {
        self = normalizeCSSKeyword(raw) == "non-scaling-stroke" ? .nonScalingStroke : .none
    }

    package var rawKeyword: String { self == .nonScalingStroke ? "non-scaling-stroke" : "none" }
}

package enum CSSAppearance: UInt8, Equatable, Hashable, Sendable {
    case auto
    case none
    case other

    package init?(exact raw: String) {
        switch raw {
        case "auto": self = .auto
        case "none": self = .none
        default: return nil
        }
    }

    package init(_ raw: String) {
        switch normalizeCSSKeyword(raw) {
        case "", "auto": self = .auto
        case "none": self = .none
        default: self = .other
        }
    }

    package var rawKeyword: String {
        switch self {
        case .auto: "auto"
        case .none: "none"
        case .other: "auto"
        }
    }
}

package enum CSSResizeMode: UInt8, Equatable, Hashable, Sendable {
    case none
    case both
    case horizontal
    case vertical
    case block
    case inline

    package init?(exact raw: String) {
        switch raw {
        case "none": self = .none
        case "both": self = .both
        case "horizontal": self = .horizontal
        case "vertical": self = .vertical
        case "block": self = .block
        case "inline": self = .inline
        default: return nil
        }
    }

    package init(_ raw: String) {
        self = Self(exact: normalizeCSSKeyword(raw)) ?? .none
    }

    package var rawKeyword: String {
        switch self {
        case .none: "none"
        case .both: "both"
        case .horizontal: "horizontal"
        case .vertical: "vertical"
        case .block: "block"
        case .inline: "inline"
        }
    }
}

package enum CSSScrollBehavior: UInt8, Equatable, Hashable, Sendable {
    case auto
    case smooth

    package init?(exact raw: String) {
        switch raw {
        case "auto": self = .auto
        case "smooth": self = .smooth
        default: return nil
        }
    }

    package init(_ raw: String) {
        self = normalizeCSSKeyword(raw) == "smooth" ? .smooth : .auto
    }

    package var rawKeyword: String { self == .smooth ? "smooth" : "auto" }
}

package enum CSSContainerType: UInt8, Equatable, Hashable, Sendable {
    case normal
    case size
    case inlineSize

    package init?(exact raw: String) {
        switch raw {
        case "normal": self = .normal
        case "size": self = .size
        case "inline-size": self = .inlineSize
        default: return nil
        }
    }

    package init(_ raw: String) {
        self = Self(exact: normalizeCSSKeyword(raw)) ?? .normal
    }

    package var rawKeyword: String {
        switch self {
        case .normal: "normal"
        case .size: "size"
        case .inlineSize: "inline-size"
        }
    }

    package var isQueryContainer: Bool { self == .size || self == .inlineSize }
    package var isSizeContainer: Bool { self == .size }
}

package enum CSSContentVisibility: UInt8, Equatable, Hashable, Sendable {
    case visible
    case hidden
    case auto

    package init?(exact raw: String) {
        switch raw {
        case "visible": self = .visible
        case "hidden": self = .hidden
        case "auto": self = .auto
        default: return nil
        }
    }

    package init(_ raw: String?) {
        guard let raw else {
            self = .visible
            return
        }
        self = Self(exact: normalizeCSSKeyword(raw)) ?? .visible
    }

    package var rawKeyword: String {
        switch self {
        case .visible: "visible"
        case .hidden: "hidden"
        case .auto: "auto"
        }
    }
}

package enum CSSUserSelect: UInt8, Equatable, Hashable, Sendable {
    case auto
    case none
    case text
    case all
    case contain

    package init?(exact raw: String) {
        switch raw {
        case "auto": self = .auto
        case "none": self = .none
        case "text": self = .text
        case "all": self = .all
        case "contain": self = .contain
        default: return nil
        }
    }

    package var rawKeyword: String {
        switch self {
        case .auto: "auto"
        case .none: "none"
        case .text: "text"
        case .all: "all"
        case .contain: "contain"
        }
    }
}

/// Keyword-only subset of `font-style` (`normal`, `italic`, bare `oblique`).
/// Explicit oblique angles fall back to `extras` to preserve exact CSS text.
package enum CSSFontStyleKeyword: UInt8, Equatable, Hashable, Sendable {
    case normal
    case italic
    case oblique

    package init?(exact raw: String) {
        switch raw {
        case "normal": self = .normal
        case "italic": self = .italic
        case "oblique": self = .oblique
        default: return nil
        }
    }

    package var rawKeyword: String {
        switch self {
        case .normal: "normal"
        case .italic: "italic"
        case .oblique: "oblique"
        }
    }

    package var fontStyle: CSSFontStyle {
        switch self {
        case .normal: .normal
        case .italic: .italic
        case .oblique: .oblique(CSSFontStyle.defaultAngle)
        }
    }
}
