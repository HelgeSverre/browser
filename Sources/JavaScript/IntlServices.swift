import Foundation

/// The internal slots of an ECMA-402 service object. The service itself holds no script
/// values, so a bound function can keep it without keeping the object.
final class JSIntlRecord {
    enum Service {
        case collator(JSCollator)
        case displayNames(JSDisplayNames)
        case list(JSListFormat)
        case pluralRules(JSPluralRules)
        case relativeTime(JSRelativeTimeFormat)
        case segmenter(JSSegmenter)
        case segments(JSSegments)
        case segmentIterator(JSSegments)
        case locale(JSLocaleTag)
    }

    let service: Service
    /// The function that `Intl.Collator.prototype.compare` returns.
    var bound: JSObject?
    /// Where the next segment of a segment iterator starts.
    var position = 0

    init(_ service: Service) { self.service = service }
}

/// The parts of a canonical BCP 47 tag.
struct JSLocaleTag {
    var language = ""
    var script = ""
    var region = ""
    var variants: [String] = []
    /// The keys and types of the Unicode extension.
    var keywords: [String: String] = [:]
    /// Every other extension, verbatim.
    private var extensions: [String] = []

    init(_ tag: String) {
        var subtags = tag.split(separator: "-").map(String.init)[...]
        language = subtags.popFirst() ?? ""
        if let next = subtags.first, next.count == 4, next.allSatisfy(\.isLetter) {
            script = subtags.removeFirst()
        }
        if let next = subtags.first, next.count == 2 || (next.count == 3 && next.allSatisfy(\.isNumber)) {
            region = subtags.removeFirst()
        }
        while let next = subtags.first, next.count > 1 { variants.append(subtags.removeFirst()) }
        while let singleton = subtags.popFirst() {
            var values: [String] = []
            while let next = subtags.first, next.count > 1 || singleton == "x" {
                values.append(subtags.removeFirst())
            }
            guard singleton == "u" else {
                extensions.append(([singleton] + values).joined(separator: "-"))
                continue
            }
            var key: String?
            for value in values {
                if value.count == 2 {
                    key = value
                    if keywords[value] == nil { keywords[value] = "" }
                } else if let key {
                    keywords[key] = keywords[key]!.isEmpty ? value : "\(keywords[key]!)-\(value)"
                }
            }
        }
    }

    var baseName: String {
        ([language, script, region] + variants.sorted()).filter { !$0.isEmpty }.joined(separator: "-")
    }

    var text: String {
        var parts = extensions
        if !keywords.isEmpty {
            let words = keywords.sorted { $0.key < $1.key }.map { key, value in
                value.isEmpty || value == "true" ? key : "\(key)-\(value)"
            }
            parts.append(([String("u")] + words).joined(separator: "-"))
        }
        // The private use sequence comes last.
        parts.sort { ($0.hasPrefix("x-") ? "~" : $0) < ($1.hasPrefix("x-") ? "~" : $1) }
        return ([baseName] + parts).joined(separator: "-")
    }

    /// Adds or removes likely subtags and keeps the extensions.
    mutating func applyLikelySubtags(adding: Bool) {
        let convert:
            @convention(c) (
                UnicodeLibrary.Name, UnsafeMutablePointer<CChar>, Int32, UnicodeLibrary.StatusPointer
            ) -> Int32 = UnicodeLibrary.function(adding ? "uloc_addLikelySubtags" : "uloc_minimizeSubtags")
        let base = JSLocaleTag([language, script, region].filter { !$0.isEmpty }.joined(separator: "-"))
        guard let id = UnicodeLibrary.identifier({ convert(UnicodeLibrary.localeID(base.text), $0, $1, $2) }),
            let tag = UnicodeLibrary.languageTag(id)
        else { return }
        let result = JSLocaleTag(tag)
        (language, script, region) = (result.language, result.script, result.region)
    }
}

/// ECMA-402 §10.
final class JSCollator {
    let locale: String
    let usage: String
    let sensitivity: String
    let ignorePunctuation: Bool
    let collation: String
    let numeric: Bool
    let caseFirst: String
    private let collator: UnicodeObject
    private let ascii = LazyTable()
    private let compareUnits:
        @convention(c) (
            UnicodeLibrary.Handle?, UnicodeLibrary.ConstantUnits?, Int32, UnicodeLibrary.ConstantUnits?, Int32
        ) -> Int32 = UnicodeLibrary.function("ucol_strcoll")

    init(
        locale: String,
        dataLocale: String,
        usage: String,
        sensitivity: String,
        ignorePunctuation: Bool?,
        collation: String,
        numeric: Bool,
        caseFirst: String
    ) throws {
        self.locale = locale
        self.usage = usage
        self.sensitivity = sensitivity
        self.collation = collation
        self.numeric = numeric
        self.caseFirst = caseFirst
        typealias Status = UnicodeLibrary.StatusPointer
        let open: @convention(c) (UnicodeLibrary.Name, Status) -> UnicodeLibrary.Handle? =
            UnicodeLibrary.function("ucol_open")
        let set: @convention(c) (UnicodeLibrary.Handle?, Int32, Int32, Status) -> Void =
            UnicodeLibrary.function("ucol_setAttribute")
        let get: @convention(c) (UnicodeLibrary.Handle?, Int32, Status) -> Int32 =
            UnicodeLibrary.function("ucol_getAttribute")
        let type = usage == "search" ? "search" : collation
        let tag = type == "default" ? dataLocale : "\(dataLocale)-u-co-\(type)"
        // The names and values of `UColAttribute` and `UColAttributeValue`.
        let (alternate, firstCase, caseLevel, normalization, strength, digits) = (
            Int32(1), Int32(2), Int32(3), Int32(4), Int32(5), Int32(7)
        )
        let (off, on, shifted, nonIgnorable) = (Int32(16), Int32(17), Int32(20), Int32(21))
        var ignores = false
        collator = try UnicodeObject(close: "ucol_close") { status in
            guard let handle = open(UnicodeLibrary.localeID(tag), status) else { return nil }
            set(handle, normalization, on, status)
            // "case" compares base letters, then their case.
            set(handle, strength, ["base": 0, "case": 0, "accent": 1][sensitivity] ?? 2, status)
            if sensitivity == "case" { set(handle, caseLevel, on, status) }
            set(handle, digits, numeric ? on : off, status)
            set(handle, firstCase, caseFirst == "upper" ? 25 : caseFirst == "lower" ? 24 : off, status)
            if let ignorePunctuation {
                set(handle, alternate, ignorePunctuation ? shifted : nonIgnorable, status)
            }
            ignores = get(handle, alternate, status) == shifted
            return handle
        }
        self.ignorePunctuation = ignores
    }

    /// Texts that are equal and most ASCII texts do not need the library.
    func compare(_ first: JSString, _ second: JSString) -> Double {
        if first == second { return 0 }
        if let order = first.withViews(second, { ascii.table(for: self)?.compare($0, $1) }) { return order }
        return first.utf16.withUnsafeBufferPointer { first in
            second.utf16.withUnsafeBufferPointer { second in
                Double(
                    compareUnits(
                        collator.handle,
                        first.baseAddress,
                        Int32(first.count),
                        second.baseAddress,
                        Int32(second.count)
                    )
                )
            }
        }
    }

    /// Makes the table for ASCII characters after many comparisons, because it takes as long as thousands
    /// of them.
    private final class LazyTable {
        private var comparisons = 0
        private var table: JSCollationTable?

        @inline(__always)
        func table(for collator: JSCollator) -> JSCollationTable? {
            if let table { return table }
            comparisons += 1
            // Numbers in a text and characters that some levels ignore have an order of their own.
            if comparisons == 1000, !collator.numeric, !collator.ignorePunctuation {
                table = JSCollationTable(collator.collator.handle)
            }
            return table
        }
    }
}

/// ECMA-402 §12.
struct JSDisplayNames {
    static let fields = [
        "era", "year", "quarter", "month", "weekOfYear", "weekday", "day", "dayPeriod", "hour", "minute",
        "second", "timeZoneName",
    ]

    let locale: String
    let style: String
    let type: String
    let fallback: String
    let languageDisplay: String

    /// The name of a canonical code, or nil when the locale data has none.
    func name(of code: String) -> JSString? {
        switch type {
        case "currency": currencyName(code)
        case "dateTimeField": fieldName(code)
        default: localeName(code)
        }
    }

    private func localeName(_ code: String) -> JSString? {
        typealias Status = UnicodeLibrary.StatusPointer
        typealias Handle = UnicodeLibrary.Handle
        typealias Lookup =
            @convention(c) (Handle?, UnicodeLibrary.Name, UnicodeLibrary.Units, Int32, Status) -> Int32
        let open: @convention(c) (UnicodeLibrary.Name, UnsafePointer<Int32>, Int32, Status) -> Handle? =
            UnicodeLibrary.function("uldn_openForContext")
        // `UDisplayContext`: dialect names, no capitalization, length and no substitute.
        let contexts: [Int32] = [
            languageDisplay == "dialect" ? 1 : 0, 256, style == "long" ? 512 : 513, 769,
        ]
        guard
            let names = try? UnicodeObject(
                close: "uldn_close",
                { open(UnicodeLibrary.localeID(locale), contexts, Int32(contexts.count), $0) }
            )
        else { return nil }
        if type == "calendar" {
            let lookup:
                @convention(c) (
                    Handle?, UnicodeLibrary.Name, UnicodeLibrary.Name, UnicodeLibrary.Units, Int32, Status
                ) -> Int32 = UnicodeLibrary.function("uldn_keyValueDisplayName")
            let legacy: @convention(c) (UnicodeLibrary.Name, UnicodeLibrary.Name) -> UnicodeLibrary.Name? =
                UnicodeLibrary.function("uloc_toLegacyType")
            let value = code.withCString { legacy("calendar", $0).map { String(cString: $0) } } ?? code
            let name = UnicodeLibrary.text { lookup(names.handle, "calendar", value, $0, $1, $2) }
            return name?.text == value ? nil : name
        }
        let lookup: Lookup = UnicodeLibrary.function(
            type == "region"
                ? "uldn_regionDisplayName"
                : type == "script" ? "uldn_scriptDisplayName" : "uldn_localeDisplayName"
        )
        let argument = type == "language" ? UnicodeLibrary.localeID(code) : code
        let name = UnicodeLibrary.text { lookup(names.handle, argument, $0, $1, $2) }
        return name?.length == 0 || name?.text == argument ? nil : name
    }

    private func currencyName(_ code: String) -> JSString? {
        let lookup:
            @convention(c) (
                UnicodeLibrary.ConstantUnits, UnicodeLibrary.Name, Int32, UnsafeMutablePointer<Int8>,
                UnsafeMutablePointer<Int32>, UnicodeLibrary.StatusPointer
            ) -> UnicodeLibrary.ConstantUnits? = UnicodeLibrary.function("ucurr_getName")
        var status: UnicodeLibrary.Status = 0
        var isChoice: Int8 = 0
        var length: Int32 = 0
        let kind: Int32 = style == "long" ? 1 : style == "narrow" ? 2 : 0
        let units = Array(code.utf16) + [0]
        return units.withUnsafeBufferPointer { buffer in
            guard
                let name = lookup(
                    buffer.baseAddress!,
                    UnicodeLibrary.localeID(locale),
                    kind,
                    &isChoice,
                    &length,
                    &status
                ), status <= 0
            else { return nil }
            let result = JSString(utf16: UnsafeBufferPointer(start: name, count: Int(length)))
            return result.text == code ? nil : result
        }
    }

    private func fieldName(_ code: String) -> JSString? {
        typealias Status = UnicodeLibrary.StatusPointer
        let open: @convention(c) (UnicodeLibrary.Name, Status) -> UnicodeLibrary.Handle? =
            UnicodeLibrary.function("udatpg_open")
        let lookup:
            @convention(c) (
                UnicodeLibrary.Handle?, Int32, Int32, UnicodeLibrary.Units, Int32, Status
            ) -> Int32 = UnicodeLibrary.function("udatpg_getFieldDisplayName")
        // `UDateTimePatternField`.
        let fields: [String: Int32] = [
            "era": 0, "year": 1, "quarter": 2, "month": 3, "weekOfYear": 4, "weekday": 6, "day": 9,
            "dayPeriod": 10, "hour": 11, "minute": 12, "second": 13, "timeZoneName": 15,
        ]
        guard let field = fields[code],
            let generator = try? UnicodeObject(
                close: "udatpg_close",
                { open(UnicodeLibrary.localeID(locale), $0) }
            )
        else { return nil }
        let width: Int32 = style == "long" ? 0 : style == "short" ? 1 : 2
        return UnicodeLibrary.text { lookup(generator.handle, field, width, $0, $1, $2) }
    }
}

/// ECMA-402 §14.
struct JSListFormat {
    let locale: String
    let type: String
    let style: String
    private let format: UnicodeObject

    init(locale: String, type: String, style: String) throws {
        self.locale = locale
        self.type = type
        self.style = style
        let open:
            @convention(c) (UnicodeLibrary.Name, Int32, Int32, UnicodeLibrary.StatusPointer)
                -> UnicodeLibrary.Handle? = UnicodeLibrary.function("ulistfmt_openForType")
        let kind: Int32 = type == "conjunction" ? 0 : type == "disjunction" ? 1 : 2
        let width: Int32 = style == "long" ? 0 : style == "short" ? 1 : 2
        format = try UnicodeObject(close: "ulistfmt_close") {
            open(UnicodeLibrary.localeID(locale), kind, width, $0)
        }
    }

    func parts(_ items: [JSString]) throws -> [(type: String, value: JSString)] {
        guard !items.isEmpty else { return [] }
        let run:
            @convention(c) (
                UnicodeLibrary.Handle?, UnsafePointer<UnicodeLibrary.ConstantUnits?>,
                UnsafePointer<Int32>, Int32, UnicodeLibrary.Handle?, UnicodeLibrary.StatusPointer
            ) -> Void = UnicodeLibrary.function("ulistfmt_formatStringsToResult")
        let result = try UnicodeFormattedText(
            open: "ulistfmt_openResult",
            close: "ulistfmt_closeResult",
            asValue: "ulistfmt_resultAsValue"
        )
        // One buffer holds every item, so all pointers stay valid during the call.
        // The library reports no position for an empty item, so a private character stands in.
        let texts = items.map { $0.length == 0 ? [0xE000] : $0.utf16 }
        let joined = texts.flatMap(\.self) + [0]
        var status: UnicodeLibrary.Status = 0
        joined.withUnsafeBufferPointer { buffer in
            var offset = 0
            let pointers = texts.map { text -> UnicodeLibrary.ConstantUnits? in
                defer { offset += text.count }
                return buffer.baseAddress! + offset
            }
            let lengths = texts.map { Int32($0.count) }
            run(format.handle, pointers, lengths, Int32(items.count), result.handle, &status)
        }
        guard status <= 0 else { throw JSError.range("the list cannot be formatted") }
        let units = result.units
        var parts: [(type: String, value: JSString)] = []
        var end = 0
        var next = items.makeIterator()
        for (field, range) in result.fields(.list) where field == 1 {
            if range.lowerBound > end {
                parts.append(("literal", JSString(utf16: units[end..<range.lowerBound])))
            }
            parts.append(("element", next.next() ?? ""))
            end = range.upperBound
        }
        if end < units.count { parts.append(("literal", JSString(utf16: units[end...]))) }
        return parts
    }
}

/// ECMA-402 §17.
struct JSPluralRules {
    let locale: String
    let type: String
    let digits: JSNumberFormat
    private let rules: UnicodeObject

    init(locale: String, type: String, digits: JSNumberFormat) throws {
        self.locale = locale
        self.type = type
        self.digits = digits
        let open:
            @convention(c) (UnicodeLibrary.Name, Int32, UnicodeLibrary.StatusPointer)
                -> UnicodeLibrary.Handle? = UnicodeLibrary.function("uplrules_openForType")
        rules = try UnicodeObject(close: "uplrules_close") {
            open(UnicodeLibrary.localeID(locale), type == "cardinal" ? 0 : 1, $0)
        }
    }

    var categories: [String] {
        let keywords:
            @convention(c) (UnicodeLibrary.Handle?, UnicodeLibrary.StatusPointer) -> UnicodeLibrary.Handle? =
                UnicodeLibrary.function("uplrules_getKeywords")
        let found = Set(UnicodeLibrary.identifiers { keywords(rules.handle, $0) })
        return ["zero", "one", "two", "few", "many", "other"].filter(found.contains)
    }

    func category(of value: Double) throws -> JSString {
        guard value.isFinite else { return "other" }
        typealias Handle = UnicodeLibrary.Handle
        let select:
            @convention(c) (Handle?, Handle?, UnicodeLibrary.Units, Int32, UnicodeLibrary.StatusPointer)
                -> Int32 = UnicodeLibrary.function("uplrules_selectFormatted")
        let result = try digits.unicodeText(of: value, skeleton: digits.skeleton, locale: locale)
        return UnicodeLibrary.text { select(rules.handle, result.handle, $0, $1, $2) } ?? "other"
    }

    func category(from start: Double, to end: Double) throws -> JSString {
        typealias Status = UnicodeLibrary.StatusPointer
        typealias Handle = UnicodeLibrary.Handle
        let open:
            @convention(c) (
                UnicodeLibrary.ConstantUnits, Int32, Int32, Int32, UnicodeLibrary.Name, OpaquePointer?,
                Status
            ) -> Handle? =
                UnicodeLibrary.function("unumrf_openForSkeletonWithCollapseAndIdentityFallback")
        let run: @convention(c) (Handle?, Double, Double, Handle?, Status) -> Void =
            UnicodeLibrary.function("unumrf_formatDoubleRange")
        let select: @convention(c) (Handle?, Handle?, UnicodeLibrary.Units, Int32, Status) -> Int32 =
            UnicodeLibrary.function("uplrules_selectForRange")
        let skeleton = Array(digits.skeleton.utf16)
        let formatter = try UnicodeObject(close: "unumrf_close") {
            open(skeleton, Int32(skeleton.count), 0, 2, UnicodeLibrary.localeID(locale), nil, $0)
        }
        let result = try UnicodeFormattedText(
            open: "unumrf_openResult",
            close: "unumrf_closeResult",
            asValue: "unumrf_resultAsValue"
        )
        var status: UnicodeLibrary.Status = 0
        run(formatter.handle, start, end, result.handle, &status)
        return UnicodeLibrary.text { select(rules.handle, result.handle, $0, $1, $2) } ?? "other"
    }
}

extension JSNumberFormat {
    /// The number as the Unicode library formats it for a skeleton.
    func unicodeText(of value: Double, skeleton: String, locale: String) throws -> UnicodeFormattedText {
        typealias Status = UnicodeLibrary.StatusPointer
        typealias Handle = UnicodeLibrary.Handle
        let open:
            @convention(c) (UnicodeLibrary.ConstantUnits, Int32, UnicodeLibrary.Name, Status) -> Handle? =
                UnicodeLibrary.function("unumf_openForSkeletonAndLocale")
        let run: @convention(c) (Handle?, Double, Handle?, Status) -> Void =
            UnicodeLibrary.function("unumf_formatDouble")
        let units = Array(skeleton.utf16)
        let formatter = try UnicodeObject(close: "unumf_close") {
            open(units, Int32(units.count), UnicodeLibrary.localeID(locale), $0)
        }
        let result = try UnicodeFormattedText(
            open: "unumf_openResult",
            close: "unumf_closeResult",
            asValue: "unumf_resultAsValue"
        )
        var status: UnicodeLibrary.Status = 0
        run(formatter.handle, value, result.handle, &status)
        return result
    }

    /// The digit options as a number skeleton of the Unicode library.
    var skeleton: String {
        var stems = ["integer-width/*" + String(repeating: "0", count: minimumInteger)]
        let significantText = significant.map {
            String(repeating: "@", count: $0.lowerBound)
                + String(repeating: "#", count: $0.upperBound - $0.lowerBound)
        }
        if let fraction {
            if increment != 1 {
                let step = Decimal(increment) / pow(Decimal(10), fraction.upperBound)
                stems.append("precision-increment/\(step)")
            } else {
                var stem =
                    "." + String(repeating: "0", count: fraction.lowerBound)
                    + String(repeating: "#", count: fraction.upperBound - fraction.lowerBound)
                if let significantText {
                    stem += "/\(significantText)\(priority == "lessPrecision" ? "s" : "r")"
                }
                stems.append(stem == "." ? "precision-integer" : stem)
            }
        } else if let significantText {
            stems.append(significantText)
        }
        let modes = [
            "ceil": "ceiling", "floor": "floor", "expand": "up", "trunc": "down",
            "halfCeil": "half-ceiling", "halfFloor": "half-floor", "halfExpand": "half-up",
            "halfTrunc": "half-down", "halfEven": "half-even",
        ]
        stems.append("rounding-mode-\(modes[rounding] ?? "half-up")")
        switch notation {
        case "compact": stems.append("compact-\(compactDisplay)")
        case "scientific", "engineering": stems.append(notation)
        default: break
        }
        return stems.joined(separator: " ")
    }
}

/// ECMA-402 §18.
struct JSRelativeTimeFormat {
    static let units = ["year", "quarter", "month", "week", "day", "hour", "minute", "second"]

    let locale: String
    let style: String
    let numeric: String
    let numberingSystem: String
    private let format: UnicodeObject

    init(locale: String, dataLocale: String, style: String, numeric: String, numberingSystem: String) throws {
        self.locale = locale
        self.style = style
        self.numeric = numeric
        self.numberingSystem = numberingSystem
        let open:
            @convention(c) (
                UnicodeLibrary.Name, UnicodeLibrary.Handle?, Int32, Int32, UnicodeLibrary.StatusPointer
            ) -> UnicodeLibrary.Handle? = UnicodeLibrary.function("ureldatefmt_open")
        let width: Int32 = style == "long" ? 0 : style == "short" ? 1 : 2
        let noCapitalization: Int32 = 256
        format = try UnicodeObject(close: "ureldatefmt_close") {
            open(
                UnicodeLibrary.localeID("\(dataLocale)-u-nu-\(numberingSystem)"),
                nil,
                width,
                noCapitalization,
                $0
            )
        }
    }

    func parts(_ value: Double, _ unit: String) throws -> [(type: String, value: JSString)] {
        let run:
            @convention(c) (
                UnicodeLibrary.Handle?, Double, Int32, UnicodeLibrary.Handle?, UnicodeLibrary.StatusPointer
            ) -> Void = UnicodeLibrary.function(
                numeric == "always" ? "ureldatefmt_formatNumericToResult" : "ureldatefmt_formatToResult"
            )
        let result = try UnicodeFormattedText(
            open: "ureldatefmt_openResult",
            close: "ureldatefmt_closeResult",
            asValue: "ureldatefmt_resultAsValue"
        )
        var status: UnicodeLibrary.Status = 0
        run(format.handle, value, Int32(Self.units.firstIndex(of: unit)!), result.handle, &status)
        guard status <= 0 else { throw JSError.range("the relative time cannot be formatted") }
        let units = result.units
        // Grouping separators lie inside the integer, so they are painted last.
        var types = [String](repeating: "literal", count: units.count)
        let names: [Int32: String] = [0: "integer", 1: "fraction", 2: "decimal", 6: "group"]
        for (field, range) in result.fields(.number).sorted(by: { $0.field < $1.field }) {
            guard let name = names[field] else { continue }
            for index in range { types[index] = name }
        }
        var parts: [(type: String, value: JSString)] = []
        var start = 0
        for index in units.indices where index + 1 == units.count || types[index + 1] != types[index] {
            parts.append((types[index], JSString(utf16: units[start...index])))
            start = index + 1
        }
        return parts
    }
}

/// ECMA-402 §19.
struct JSSegmenter {
    let locale: String
    let granularity: String
}

/// A string and its boundaries for one segmenter.
final class JSSegments {
    let granularity: String
    let input: JSString
    private let units: [UInt16]
    /// The end of each segment, and whether a word segment is like a word.
    private let ends: [(offset: Int, isWordLike: Bool)]

    init(_ segmenter: JSSegmenter, _ input: JSString) throws {
        granularity = segmenter.granularity
        self.input = input
        let units = input.utf16
        self.units = units
        typealias Status = UnicodeLibrary.StatusPointer
        let open:
            @convention(c) (
                Int32, UnicodeLibrary.Name, UnicodeLibrary.ConstantUnits?, Int32, Status
            ) -> UnicodeLibrary.Handle? = UnicodeLibrary.function("ubrk_open")
        let next: @convention(c) (UnicodeLibrary.Handle?) -> Int32 = UnicodeLibrary.function("ubrk_next")
        let rule: @convention(c) (UnicodeLibrary.Handle?) -> Int32 =
            UnicodeLibrary.function("ubrk_getRuleStatus")
        let kind: Int32 = granularity == "grapheme" ? 0 : granularity == "word" ? 1 : 3
        // Rule results below this are spaces and punctuation.
        let wordLimit: Int32 = 100
        ends = try units.withUnsafeBufferPointer { text in
            guard !text.isEmpty else { return [] }
            let iterator = try UnicodeObject(close: "ubrk_close") {
                open(
                    kind,
                    UnicodeLibrary.localeID(segmenter.locale),
                    text.baseAddress,
                    Int32(text.count),
                    $0
                )
            }
            return withExtendedLifetime(iterator) {
                var ends: [(offset: Int, isWordLike: Bool)] = []
                while case let end = next(iterator.handle), end >= 0 {
                    ends.append((Int(end), rule(iterator.handle) >= wordLimit))
                }
                return ends
            }
        }
    }

    /// The segment around a UTF-16 offset.
    func segment(at offset: Int) -> (range: Range<Int>, text: JSString, isWordLike: Bool)? {
        guard units.indices.contains(offset) else { return nil }
        var low = 0
        var high = ends.count - 1
        while low < high {
            let middle = (low + high) / 2
            if ends[middle].offset > offset { high = middle } else { low = middle + 1 }
        }
        let range = (low == 0 ? 0 : ends[low - 1].offset)..<ends[low].offset
        return (range, JSString(utf16: units[range]), ends[low].isWordLike)
    }
}

/// The lists behind `Intl.supportedValuesOf`.
enum JSIntlValues {
    private typealias Status = UnicodeLibrary.StatusPointer
    private typealias Handle = UnicodeLibrary.Handle

    /// The units that ECMA-402 sanctions.
    static let units = [
        "acre", "bit", "byte", "celsius", "centimeter", "day", "degree", "fahrenheit", "fluid-ounce",
        "foot", "gallon", "gigabit", "gigabyte", "gram", "hectare", "hour", "inch", "kilobit",
        "kilobyte", "kilogram", "kilometer", "liter", "megabit", "megabyte", "meter", "microsecond",
        "mile", "mile-scandinavian", "milliliter", "millimeter", "millisecond", "minute", "month",
        "nanosecond", "ounce", "percent", "petabyte", "pound", "second", "stone", "terabit",
        "terabyte", "week", "yard", "year",
    ]

    /// Whether the text is a sanctioned unit, or two of them joined as in `meter-per-second`.
    static func isUnit(_ text: String) -> Bool {
        if units.contains(text) { return true }
        guard let separator = text.range(of: "-per-") else { return false }
        return units.contains(String(text[..<separator.lowerBound]))
            && units.contains(String(text[separator.upperBound...]))
    }

    static func values(of key: String) -> [String]? {
        switch key {
        case "calendar": calendars
        case "collation": collations
        case "currency": currencies
        case "numberingSystem": numberingSystems
        case "timeZone": timeZones
        case "unit": units
        default: nil
        }
    }

    private static func types(_ key: String, _ names: [String]) -> [String] {
        let convert: @convention(c) (UnicodeLibrary.Name, UnicodeLibrary.Name) -> UnicodeLibrary.Name? =
            UnicodeLibrary.function("uloc_toUnicodeLocaleType")
        return Set(
            key.withCString { key in
                names.compactMap { name in
                    name.withCString { convert(key, $0).map { String(cString: $0) } }
                }
            }
        ).sorted()
    }

    static let calendars: [String] = {
        let open: @convention(c) (UnicodeLibrary.Name, UnicodeLibrary.Name, Int8, Status) -> Handle? =
            UnicodeLibrary.function("ucal_getKeywordValuesForLocale")
        return types("calendar", UnicodeLibrary.identifiers { open("calendar", "und", 0, $0) })
    }()

    static let collations: [String] = {
        let open: @convention(c) (UnicodeLibrary.Name, Status) -> Handle? =
            UnicodeLibrary.function("ucol_getKeywordValues")
        // ECMA-402 reserves these for the `usage` option.
        return types("collation", UnicodeLibrary.identifiers { open("collation", $0) })
            .filter { $0 != "standard" && $0 != "search" }
    }()

    static let currencies: [String] = {
        let open: @convention(c) (UInt32, Status) -> Handle? =
            UnicodeLibrary.function("ucurr_openISOCurrencies")
        return Set(UnicodeLibrary.identifiers { open(UInt32(Int32.max), $0) }).sorted()
    }()

    /// ECMA-402 supports only systems with ten positional digits.
    static let numberingSystems: [String] = {
        let list: @convention(c) (Status) -> Handle? = UnicodeLibrary.function("unumsys_openAvailableNames")
        let open: @convention(c) (UnicodeLibrary.Name, Status) -> Handle? =
            UnicodeLibrary.function("unumsys_openByName")
        let radix: @convention(c) (Handle?) -> Int32 = UnicodeLibrary.function("unumsys_getRadix")
        let isAlgorithmic: @convention(c) (Handle?) -> Int8 =
            UnicodeLibrary.function("unumsys_isAlgorithmic")
        return UnicodeLibrary.identifiers { list($0) }
            .filter { name in
                guard let system = try? UnicodeObject(close: "unumsys_close", { open(name, $0) }) else {
                    return false
                }
                return radix(system.handle) == 10 && isAlgorithmic(system.handle) == 0
            }
            .sorted()
    }()

    static let timeZones: [String] = {
        let open: @convention(c) (Int32, UnicodeLibrary.Name?, UnsafePointer<Int32>?, Status) -> Handle? =
            UnicodeLibrary.function("ucal_openTimeZoneIDEnumeration")
        let canonicalLocation: Int32 = 2
        let zones = UnicodeLibrary.identifiers { open(canonicalLocation, nil, nil, $0) }
        return Set(zones + ["UTC"]).sorted()
    }()
}
