import Foundation

/// What the methods of `String.prototype` do with the characters of a string.
extension JSString {
    /// The first index at `start` or later where `other` stands.
    func firstIndex(of other: JSString, from start: Int = 0) -> Int? {
        withViews(other) { $0.firstIndex(of: $1, from: start) }
    }

    func lastIndex(of other: JSString, from start: Int) -> Int? {
        withViews(other) { $0.lastIndex(of: $1, from: start) }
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

    /// The text with a replacement in the first place where `search` stands, or in all of them. Nil if it
    /// gets too long. `$` patterns in the template stand for parts of the text.
    func replacing(_ search: JSString, all: Bool, with template: JSString) -> JSString? {
        withViews(search) { view, search in
            guard var position = view.firstIndex(of: search, from: 0) else { return self }
            if !all, template.withView({ $0.firstIndex(of: 0x24, from: 0) == $0.count }) {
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
            var packed = PackedASCII(word0: 0, word1: 0, length: words.length, state: 1)
            packed.word0 = Self.changeCase(words.word0, toLower: toLower)
            packed.word1 = Self.changeCase(words.word1, toLower: toLower)
            return .unpackPackedASCII(packed)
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
