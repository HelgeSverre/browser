import Foundation

/// What the methods of `String.prototype` do with the characters of a string.
extension JSString {
    /// The first index at `start` or later where `other` stands.
    func firstIndex(of other: JSString, from start: Int = 0) -> Int? {
        if let hp = packedWords, let np = other.packedWords {
            let hLen = Int(hp.length)
            let nLen = Int(np.length)
            guard start <= hLen - nLen else { return nil }
            guard nLen > 0 else { return start }
            let end = hLen - nLen
            let bytes = (UInt128(hp.word1) << 64) | UInt128(hp.word0)
            if nLen == 1 {
                let target = UInt8(truncatingIfNeeded: np.word0)
                var index = start
                while index <= end {
                    if UInt8(truncatingIfNeeded: bytes &>> UInt128(truncatingIfNeeded: index * 8)) == target {
                        return index
                    }
                    index += 1
                }
                return nil
            }
            let needle = (UInt128(np.word1) << 64) | UInt128(np.word0)
            let mask = UInt128.max &>> UInt128(truncatingIfNeeded: (16 - nLen) * 8)
            var index = start
            while index <= end {
                if ((bytes &>> UInt128(truncatingIfNeeded: index * 8)) & mask) == needle { return index }
                index += 1
            }
            return nil
        }
        return withViews(other) { $0.firstIndex(of: $1, from: start) }
    }

    func lastIndex(of other: JSString, from start: Int) -> Int? {
        withViews(other) { view, needle in
            if needle.count == 1, let narrow = view.narrow, let nBytes = needle.narrow {
                var index = min(start, view.count - 1)
                let target = nBytes[0]
                while index >= 0 {
                    if narrow[index] == target { return index }
                    index -= 1
                }
                return nil
            }
            return view.lastIndex(of: needle, from: start)
        }
    }

    /// Whether `other` stands at an index.
    func contains(_ other: JSString, at index: Int) -> Bool {
        withViews(other) { index >= 0 && index <= $0.count - $1.count && $0.contains($1, at: index) }
    }

    func precedes(_ other: JSString) -> Bool { withViews(other) { $0.precedes($1) } }

    /// The same text without white space and line ends at its start or end.
    func trimmed(leading: Bool, trailing: Bool) -> JSString {
        let (start, end) = withView { view in
            var (start, end) = (0, view.count)
            if let bytes = view.narrow {
                if leading { while start < end, Self.isSpace(bytes[start]) { start += 1 } }
                if trailing { while start < end, Self.isSpace(bytes[end - 1]) { end -= 1 } }
                return (start, end)
            }
            while leading, start < end, Self.isSpace(view[start]) { start += 1 }
            while trailing, start < end, Self.isSpace(view[end - 1]) { end -= 1 }
            return (start, end)
        }
        return substring(start, end)
    }

    @inline(__always)
    private static func isSpace(_ byte: UInt8) -> Bool { byte == 0x20 || byte &- 9 < 5 }

    @inline(never)
    private static func isSpace(_ unit: UInt32) -> Bool {
        if unit < 0x80 { return isSpace(UInt8(unit)) }
        return Unicode.Scalar(unit).map(JSNumber.isWhitespaceOrLineTerminator) ?? false
    }

    /// The text with as much of `filler` in front of it or behind it as it needs to have `length`
    /// characters, which are more than it has.
    func padded(to length: Int, with filler: JSString, atStart: Bool) -> JSString {
        let missing = length - self.length
        if length <= JSString.maxInlineASCII, isASCII, let fp = filler.packedWords {
            let fLen = Int(fp.length)
            let selfLen = self.length
            let sBits: UInt128 =
                packedWords.map { (UInt128($0.word1) << 64) | UInt128($0.word0) } ?? 0
            let padBits: UInt128
            if fLen == 1 {
                let repeatByte = (fp.word0 & 0xFF) &* 0x0101_0101_0101_0101
                let mask = UInt128.max &>> UInt128(truncatingIfNeeded: (16 - missing) * 8)
                padBits = ((UInt128(repeatByte) << 64) | UInt128(repeatByte)) & mask
            } else {
                let fBits = (UInt128(fp.word1) << 64) | UInt128(fp.word0)
                var built: UInt128 = 0
                var written = 0
                while written < missing {
                    let chunk = min(fLen, missing - written)
                    let mask = UInt128.max &>> UInt128(truncatingIfNeeded: (16 - chunk) * 8)
                    built |= (fBits & mask) &<< UInt128(truncatingIfNeeded: written * 8)
                    written += chunk
                }
                padBits = built
            }
            let out: UInt128 =
                atStart
                ? padBits | (sBits &<< UInt128(truncatingIfNeeded: missing * 8))
                : sBits | (padBits &<< UInt128(truncatingIfNeeded: selfLen * 8))
            return .packed(
                word0: UInt64(truncatingIfNeeded: out),
                word1: UInt64(truncatingIfNeeded: out &>> 64),
                length: length
            )
        }
        if filler.length >= missing {
            let padding = filler.length == missing ? filler : filler.substring(0, missing)
            return atStart ? padding + self : self + padding
        }
        let padding = filler.withView { view in
            JSString.make(missing, isWide: view.wide != nil) { target in
                var written = 0
                while written < missing {
                    let chunk = min(view.count, missing - written)
                    target.append(view, from: 0, to: chunk)
                    written += chunk
                }
            }
        }
        return atStart ? padding + self : self + padding
    }

    func repeated(_ times: Int) -> JSString {
        let count = length * times
        return withView { view in
            JSString.make(count, isWide: view.wide != nil) { target in
                target.append(view)
                // Each copy doubles what is there.
                while target.count < count {
                    target.append(target.written(min(target.count, count - target.count)))
                }
            }
        }
    }

    @inline(__always)
    private static func containsDollar(_ word: UInt64) -> Bool {
        let x = word ^ 0x2424_2424_2424_2424
        return ((x &- 0x0101_0101_0101_0101) & ~x & 0x8080_8080_8080_8080) != 0
    }

    @inline(__always)
    private var hasDollar: Bool {
        if isEmpty { return false }
        if let packed = packedWords {
            return Self.containsDollar(packed.word0)
                || (packed.length > 8 && Self.containsDollar(packed.word1))
        }
        return withView { view in
            if let narrow = view.narrow, view.count <= 64 {
                for index in 0..<view.count where narrow[index] == 0x24 { return true }
                return false
            }
            return view.firstIndex(of: 0x24, from: 0) != view.count
        }
    }

    /// The text with a replacement in the first place where `search` stands, or in all of them. Nil if it
    /// gets too long. `$` patterns in the template stand for parts of the text.
    func replacing(_ search: JSString, all: Bool, with template: JSString) -> JSString? {
        // Fast path for packed ASCII `replaceAll` without `$` where result fits inline.
        if all, !search.isEmpty, template.length <= search.length, !template.hasDollar,
            let hp = packedWords, let np = search.packedWords, template.isASCII
        {
            return replacingPackedLiteral(hp, np, with: template)
        }
        return withViews(search) { view, search -> JSString? in
            guard var position = view.firstIndex(of: search, from: 0) else { return self }
            if !template.hasDollar {
                if !all {
                    let count = view.count - search.count + template.length
                    guard count * 2 <= JSInterpreter.maximumMaterializedBytes else { return nil }
                    return template.withView { inserted in
                        JSString.make(count, isWide: view.wide != nil || inserted.wide != nil) { target in
                            target.append(view, from: 0, to: position)
                            target.append(inserted)
                            target.append(view, from: position + search.count, to: view.count)
                        }
                    }
                }
                if search.count > 0 {
                    return template.withView { inserted -> JSString? in
                        JSTextBuffer.build { result -> JSString? in
                            result.reserve(view.count)
                            var end = 0
                            while true {
                                result.append(view, from: end, to: position)
                                result.append(inserted, from: 0, to: inserted.count)
                                guard result.byteCount <= JSInterpreter.maximumMaterializedBytes else {
                                    return nil
                                }
                                end = position + search.count
                                guard let next = view.firstIndex(of: search, from: end) else { break }
                                position = next
                            }
                            result.append(view, from: end, to: view.count)
                            guard result.byteCount <= JSInterpreter.maximumMaterializedBytes else {
                                return nil
                            }
                            return result.string
                        }
                    }
                }
            }
            let replacement = JSReplacementTemplate(template)
            return JSTextBuffer.build { result in
                result.reserve(view.count + template.length)
                var end = 0
                while true {
                    result.append(view, from: end, to: position)
                    end = position + search.count
                    let fits = withUnsafeTemporaryAllocation(of: Int.self, capacity: 2) { bounds in
                        (bounds[0], bounds[1]) = (position, end)
                        return replacement.append(
                            to: &result,
                            view,
                            bounds.baseAddress.unsafelyUnwrapped,
                            nil
                        )
                    }
                    guard fits, result.byteCount <= JSInterpreter.maximumMaterializedBytes else { return nil }
                    // An empty text stands in front of every character and at the end.
                    guard all, let next = view.firstIndex(of: search, from: max(end, position + 1)) else {
                        break
                    }
                    position = next
                }
                result.append(view, from: end, to: view.count)
                return result.string
            }
        }
    }

    private func replacingPackedLiteral(
        _ hp: (word0: UInt64, word1: UInt64, length: UInt8),
        _ np: (word0: UInt64, word1: UInt64, length: UInt8),
        with template: JSString
    ) -> JSString {
        let hLen = Int(hp.length)
        let nLen = Int(np.length)
        let tLen = template.length
        guard nLen <= hLen else { return self }
        let hBits = (UInt128(hp.word1) << 64) | UInt128(hp.word0)
        let nBits = (UInt128(np.word1) << 64) | UInt128(np.word0)
        let nMask = UInt128.max &>> UInt128(truncatingIfNeeded: (16 - nLen) * 8)
        let tBits: UInt128
        if let tp = template.packedWords {
            tBits = (UInt128(tp.word1) << 64) | UInt128(tp.word0)
        } else {
            tBits = 0
        }
        var out: UInt128 = 0
        var outLen = 0
        var index = 0
        var changed = false
        while index < hLen {
            if index <= hLen - nLen, ((hBits &>> UInt128(truncatingIfNeeded: index * 8)) & nMask) == nBits {
                if tLen > 0 {
                    let tMask = UInt128.max &>> UInt128(truncatingIfNeeded: (16 - tLen) * 8)
                    out |= (tBits & tMask) &<< UInt128(truncatingIfNeeded: outLen * 8)
                    outLen += tLen
                }
                index += nLen
                changed = true
            } else {
                let byte = (hBits &>> UInt128(truncatingIfNeeded: index * 8)) & 0xFF
                out |= byte &<< UInt128(truncatingIfNeeded: outLen * 8)
                outLen += 1
                index += 1
            }
        }
        guard changed else { return self }
        if outLen == 0 { return .empty }
        return .packed(
            word0: UInt64(truncatingIfNeeded: out),
            word1: UInt64(truncatingIfNeeded: out &>> 64),
            length: outLen
        )
    }

    /// The memory of a string that is written once.
    struct Target {
        fileprivate let bytes: UnsafeMutablePointer<UInt8>?
        fileprivate let units: UnsafeMutablePointer<UInt16>?
        private(set) var count = 0

        /// The first code units that are written already.
        fileprivate func written(_ count: Int) -> JSTextView {
            if let bytes { return JSTextView(narrow: bytes, count) }
            return JSTextView(wide: units.unsafelyUnwrapped, count)
        }

        @inline(__always)
        mutating func append(_ view: JSTextView) { append(view, from: 0, to: view.count) }

        @inline(__always)
        mutating func append(_ view: JSTextView, from start: Int, to end: Int) {
            if let narrow = view.narrow, let bytes {
                (bytes + count).update(from: narrow + start, count: end - start)
            } else if let narrow = view.narrow, let units {
                JSString.widen(narrow + start, end - start, to: units + count)
            } else if let wide = view.wide, let units {
                (units + count).update(from: wide + start, count: end - start)
            }
            count += end - start
        }
    }

    /// A string of `count` code units that `write` appends. They may all be ASCII, even if `isWide`.
    @inline(__always)
    static func make(_ count: Int, isWide: Bool, _ write: (inout Target) -> Void) -> JSString {
        if isWide {
            let storage = JSTextStorage.make(count: count * 2, capacity: count * 2)
            var target = Target(bytes: nil, units: storage.units)
            write(&target)
            let units = UnsafeBufferPointer(start: storage.units, count: count)
            var bits: UInt16 = 0
            for unit in units { bits |= unit }
            return bits < 0x80 ? JSString(units: units) : JSString(storage, count: count, isWide: true)
        }
        if count > JSString.maxInlineASCII {
            let storage = JSTextStorage.make(count: count, capacity: count)
            var target = Target(bytes: storage.bytes, units: nil)
            write(&target)
            return JSString(storage, count: count, isWide: false)
        }
        return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: JSString.maxInlineASCII) { buffer in
            var target = Target(bytes: buffer.baseAddress, units: nil)
            write(&target)
            return JSString(ascii: UnsafeBufferPointer(start: buffer.baseAddress, count: count))
        }
    }

    // MARK: Case

    /// The bytes of a word whose letters of one case are changed to the other. All are ASCII.
    @inline(__always)
    private static func changeCase(_ word: UInt64, toLower: Bool) -> UInt64 {
        // Adding these sets the high bit of a byte from the first letter on, and of one behind the last.
        let first: UInt64 = toLower ? 0x3F3F_3F3F_3F3F_3F3F : 0x1F1F_1F1F_1F1F_1F1F
        let behind: UInt64 = toLower ? 0x2525_2525_2525_2525 : 0x0505_0505_0505_0505
        return word ^ ((word &+ first) & ~(word &+ behind) & 0x8080_8080_8080_8080) &>> 2
    }

    /// The text in one case with the full mappings of Unicode, which depend on no locale. A capital sigma
    /// that ends a word becomes `ς`.
    func converted(toLower: Bool) -> JSString {
        if let words = packedWords {
            return .packed(
                word0: Self.changeCase(words.word0, toLower: toLower),
                word1: Self.changeCase(words.word1, toLower: toLower),
                length: Int(words.length)
            )
        }
        return withView { view in
            guard view.count > 0 else { return self }
            if let bytes = view.narrow { return convertedNarrow(bytes, view.count, toLower: toLower) }
            return Self.converted(view, view.wide.unsafelyUnwrapped, toLower: toLower)
        }
    }

    private func convertedNarrow(_ bytes: UnsafePointer<UInt8>, _ count: Int, toLower: Bool) -> JSString {
        // More than 16 characters, so the last word overlaps the one before it.
        let source = UnsafeRawPointer(bytes)
        func word(_ index: Int) -> UInt64 { source.loadUnaligned(fromByteOffset: index, as: UInt64.self) }
        var start = 0
        while start < count {
            let index = min(start, count - 8)
            if Self.changeCase(word(index), toLower: toLower) != word(index) { break }
            start += 8
        }
        if start >= count { return self }
        let storage = JSTextStorage.make(count: count, capacity: count)
        let target = UnsafeMutableRawPointer(storage.bytes)
        for start in stride(from: 0, to: count, by: 8) {
            let index = min(start, count - 8)
            var changed = Self.changeCase(word(index), toLower: toLower)
            withUnsafeBytes(of: &changed) {
                (target + index).copyMemory(from: $0.baseAddress.unsafelyUnwrapped, byteCount: 8)
            }
        }
        return JSString(storage, count: count, isWide: false)
    }

    private static func converted(_ view: JSTextView, _ units: UnsafePointer<UInt16>, toLower: Bool)
        -> JSString
    {
        let map = toLower ? JSCharacterMap.lowercase : JSCharacterMap.uppercase
        return JSTextBuffer.build { result in
            result.reserve(view.count)
            var index = 0
            while index < view.count {
                let (value, length) = view.codePoint(at: index)
                let mapped = map[value]
                if mapped != JSCharacterMap.general {
                    result.appendCodePoint(mapped)
                } else if value == 0x3A3, toLower {
                    result.appendCodePoint(endsWord(view, index) ? 0x3C2 : 0x3C3)
                } else if let scalar = Unicode.Scalar(value) {
                    let properties = scalar.properties
                    let text = toLower ? properties.lowercaseMapping : properties.uppercaseMapping
                    for scalar in text.unicodeScalars { result.append(scalar) }
                }
                index += length
            }
            return result.string
        }
    }

    /// The condition Final_Sigma: a cased letter before the character, and none behind it, where characters
    /// that case ignores do not count.
    private static func endsWord(_ view: JSTextView, _ index: Int) -> Bool {
        var position = index
        var isBehindLetter = false
        while position > 0 {
            let (value, length) = view.codePoint(before: position)
            position -= length
            guard let properties = Unicode.Scalar(value)?.properties else { break }
            if properties.isCaseIgnorable { continue }
            isBehindLetter = properties.isCased
            break
        }
        guard isBehindLetter else { return false }
        position = index + 1
        while position < view.count {
            let (value, length) = view.codePoint(at: position)
            position += length
            guard let properties = Unicode.Scalar(value)?.properties else { break }
            if properties.isCaseIgnorable { continue }
            return !properties.isCased
        }
        return true
    }

    // MARK: Normalization

    enum NormalizationForm: String {
        case composed = "NFC"
        case decomposed = "NFD"
        case compatibilityComposed = "NFKC"
        case compatibilityDecomposed = "NFKD"
    }

    func normalized(_ form: NormalizationForm) -> JSString {
        // ASCII is the same in every form.
        if isASCII { return self }
        switch form {
        case .composed:
            // No character below U+0300 combines with one before it or is composed itself.
            if withView({ view in (0..<view.count).allSatisfy { view[$0] < 0x300 } }) { return self }
        case .decomposed: if let result = decomposed() { return result }
        case .compatibilityComposed, .compatibilityDecomposed: break
        }
        return Self.normalizers[form].flatMap(normalized) ?? self
    }

    /// The library's data for each form, which lives as long as the process.
    private nonisolated(unsafe) static let normalizers: [NormalizationForm: UnicodeLibrary.Handle] = {
        typealias Get = @convention(c) (UnicodeLibrary.StatusPointer) -> UnicodeLibrary.Handle?
        let names: [(NormalizationForm, String)] = [
            (.composed, "NFC"), (.decomposed, "NFD"), (.compatibilityComposed, "NFKC"),
            (.compatibilityDecomposed, "NFKD"),
        ]
        var normalizers: [NormalizationForm: UnicodeLibrary.Handle] = [:]
        for (form, name) in names {
            var status: UnicodeLibrary.Status = 0
            let get: Get = UnicodeLibrary.function("unorm2_get\(name)Instance")
            normalizers[form] = get(&status)
        }
        return normalizers
    }()

    private static let normalize:
        @convention(c) (
            UnicodeLibrary.Handle?, UnicodeLibrary.ConstantUnits?, Int32, UnicodeLibrary.Units, Int32,
            UnicodeLibrary.StatusPointer
        ) -> Int32 = UnicodeLibrary.function("unorm2_normalize")

    /// The text that the library makes. Nil if it is too long for it.
    private func normalized(_ normalizer: UnicodeLibrary.Handle) -> JSString? {
        withView { view in
            guard let count = Int32(exactly: view.count) else { return nil }
            return UnicodeLibrary.text { Self.normalize(normalizer, view.wide, count, $0, $1, $2) }
        }
    }

    /// The canonical decomposition, or nil if a character has more than one mark, whose order matters.
    private func decomposed() -> JSString? {
        withView { view in
            return JSTextBuffer.build { result in
                result.reserve(view.count + view.count / 4)
                var index = 0
                while index < view.count {
                    let (value, length) = view.codePoint(at: index)
                    index += length
                    if value < 0xC0 {
                        result.appendCodePoint(value)
                        continue
                    }
                    let mapped = JSCharacterMap.decomposition[value]
                    if mapped == JSCharacterMap.general { return nil }
                    if mapped > 0x10_FFFF {
                        result.appendCodePoint(mapped & 0xFFFF)
                        result.appendCodePoint(mapped >> 16)
                    } else {
                        result.appendCodePoint(mapped)
                    }
                }
                return result.string
            }
        }
    }
}
