import Foundation

extension JSInterpreter {
    /// The locale a service uses, with the values of the Unicode extension keys it knows.
    private struct ResolvedLocale {
        let base: String
        private(set) var values: [String: String] = [:]
        private var used: [String: String] = [:]

        /// `supported` lists the types of each key, where an empty list accepts the key itself.
        init(_ interpreter: JSInterpreter, _ requested: [String], supported: [String: [String]]) {
            let tag = requested.first { interpreter.lookupIntlLocale($0) != nil }
            base = interpreter.resolveIntlLocale(requested).1
            guard let tag else { return }
            for (key, value) in JSLocaleTag(tag).keywords {
                let value = value.isEmpty ? "true" : value
                guard let types = supported[key], types.contains(value) else { continue }
                values[key] = value
                used[key] = value
            }
        }

        /// An option wins over the extension, which then stays out of the resolved locale.
        mutating func override(_ key: String, _ value: String?, among types: [String]) {
            guard let value, types.contains(value), values[key] != value else { return }
            values[key] = value
            used[key] = nil
        }

        var tag: String {
            var tag = JSLocaleTag(base)
            tag.keywords = used
            return tag.text
        }
    }

    private func intlOptions(_ value: JSValue) throws -> JSObject? {
        switch value {
        case .undefined: nil
        case .object(let object): object
        default: throw JSError.type("options must be an object")
        }
    }

    /// Reads the option that every service has and none needs, because all lookups are the same.
    private func readLocaleMatcher(_ options: JSObject?) throws {
        _ = try intlOption(options, "localeMatcher", allowed: ["lookup", "best fit"])
    }

    /// An option whose value has the form of a Unicode extension type.
    private func intlTypeOption(_ options: JSObject?, _ name: String) throws -> String? {
        guard let text = try intlOption(options, name) else { return nil }
        guard Self.isExtensionType(text) else { throw JSError.range("invalid \(name) option '\(text)'") }
        return text.lowercased()
    }

    private static func isExtensionType(_ text: String) -> Bool {
        text.split(separator: "-", omittingEmptySubsequences: false).allSatisfy {
            (3...8).contains($0.count) && $0.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
        }
    }

    private func intlBooleanOption(_ options: JSObject?, _ name: String) throws -> Bool? {
        guard let options else { return nil }
        let value = try get(options, name)
        if case .undefined = value { return nil }
        return Self.toBoolean(value)
    }

    private func service<T>(
        _ value: JSValue,
        _ name: String,
        _ read: (JSIntlRecord.Service) -> T?
    ) throws -> T {
        guard case .object(let object) = value, let record = object.intl, let service = read(record.service)
        else { throw JSError.type("the receiver is not an \(name)") }
        return service
    }

    private func intlObject(_ entries: [(String, JSValue)]) -> JSValue {
        let result = makeObject()
        for (name, value) in entries { result.defineOwn(name, JSProperty(slot: .data(value))) }
        return .object(result)
    }

    private func intlParts(_ parts: [(type: String, value: JSString)], unit: String? = nil) -> JSValue {
        .object(
            makeArray(
                parts.map { part in
                    var entries: [(String, JSValue)] = [
                        ("type", .string(part.type)), ("value", .string(part.value)),
                    ]
                    if let unit, part.type != "literal" { entries.append(("unit", .string(unit))) }
                    return intlObject(entries)
                }
            )
        )
    }

    /// Defines a service constructor with `supportedLocalesOf` and a tagged prototype.
    @discardableResult
    private func installIntlService(
        _ name: String,
        on intl: JSObject,
        length: Int = 0,
        callable: Bool = false,
        _ make: @escaping (JSInterpreter, JSValue, JSValue) throws -> JSIntlRecord.Service
    ) -> JSObject {
        let prototype = makeObject()
        let constructor = constructor(name, length, prototype: prototype, on: intl) {
            interpreter,
            _,
            arguments,
            target in
            guard target != nil || callable else { throw JSError.type("Intl.\(name) requires 'new'") }
            let result = interpreter.makeObject(
                prototype: try interpreter.prototype(forNew: target, default: prototype)
            )
            result.intl = JSIntlRecord(try make(interpreter, arguments.at(0), arguments.at(1)))
            return .object(result)
        }
        installSupportedLocales(on: constructor)
        defineTag(prototype, "Intl.\(name)")
        return prototype
    }

    func installSupportedLocales(on constructor: JSObject) {
        method(constructor, "supportedLocalesOf", 1) { interpreter, _, arguments, _ in
            let tags = try interpreter.intlLocales(arguments.at(0))
            if case .undefined = arguments.at(1) {
            } else {
                try interpreter.readLocaleMatcher(try interpreter.toObject(arguments.at(1)))
            }
            let supported = tags.filter { interpreter.lookupIntlLocale($0) != nil }
            return .object(interpreter.makeArray(supported.map { .string($0) }))
        }
    }

    func installIntlServices(on intl: JSObject) {
        defineTag(intl, "Intl")
        method(intl, "getCanonicalLocales", 1) { interpreter, _, arguments, _ in
            let tags = try interpreter.intlLocales(arguments.at(0))
            return .object(interpreter.makeArray(tags.map { .string($0) }))
        }
        method(intl, "supportedValuesOf", 1) { interpreter, _, arguments, _ in
            let key = try interpreter.toString(arguments.at(0))
            guard let values = JSIntlValues.values(of: key) else {
                throw JSError.range("invalid key '\(key)'")
            }
            return .object(interpreter.makeArray(values.map { .string($0) }))
        }
        installCollator(on: intl)
        installDisplayNames(on: intl)
        installListFormat(on: intl)
        installPluralRules(on: intl)
        installRelativeTimeFormat(on: intl)
        installSegmenter(on: intl)
        installLocale(on: intl)
    }

    // MARK: Collator

    private func makeCollator(_ locales: JSValue, _ optionsValue: JSValue) throws -> JSCollator {
        let requested = try intlLocales(locales)
        let options: JSObject?
        if case .undefined = optionsValue { options = nil } else { options = try toObject(optionsValue) }
        let usage = try intlOption(options, "usage", allowed: ["sort", "search"]) ?? "sort"
        try readLocaleMatcher(options)
        let collation = try intlTypeOption(options, "collation")
        let numeric = try intlBooleanOption(options, "numeric")
        let caseFirst = try intlOption(options, "caseFirst", allowed: ["upper", "lower", "false"])
        let types = [
            "co": JSIntlValues.collations, "kn": ["true", "false"], "kf": ["upper", "lower", "false"],
        ]
        var locale = ResolvedLocale(self, requested, supported: types)
        locale.override("co", collation, among: types["co"]!)
        locale.override("kn", numeric.map(String.init), among: types["kn"]!)
        locale.override("kf", caseFirst, among: types["kf"]!)
        let sensitivity = try intlOption(
            options,
            "sensitivity",
            allowed: ["base", "accent", "case", "variant"]
        )
        return try JSCollator(
            locale: locale.tag,
            dataLocale: locale.base,
            usage: usage,
            sensitivity: sensitivity ?? "variant",
            ignorePunctuation: try intlBooleanOption(options, "ignorePunctuation"),
            collation: locale.values["co"] ?? "default",
            numeric: locale.values["kn"] == "true",
            caseFirst: locale.values["kf"] ?? "false"
        )
    }

    /// ECMA-402 §20.1.1. Sorting calls this per pair, so the default collator is kept.
    func localeCompare(_ text: JSString, _ other: JSString, _ locales: JSValue, _ options: JSValue) throws
        -> Double
    {
        if case .undefined = locales, case .undefined = options {
            let collator = try defaultCollator ?? makeCollator(.undefined, .undefined)
            defaultCollator = collator
            return collator.compare(text, other)
        }
        return try makeCollator(locales, options).compare(text, other)
    }

    private func installCollator(on intl: JSObject) {
        let prototype = installIntlService("Collator", on: intl, callable: true) {
            .collator(try $0.makeCollator($1, $2))
        }
        func collator(_ interpreter: JSInterpreter, _ value: JSValue) throws -> JSCollator {
            try interpreter.service(value, "Intl.Collator") {
                if case .collator(let collator) = $0 { collator } else { nil }
            }
        }
        let compare = getter(prototype, "compare") { interpreter, this, _, _ in
            let collator = try collator(interpreter, this)
            guard case .object(let object) = this, let record = object.intl else { return .undefined }
            if let bound = record.bound { return .object(bound) }
            let bound = interpreter.makeBuiltin("", 2) { interpreter, _, arguments, _ in
                let first = try interpreter.toJSString(arguments.at(0))
                return .number(collator.compare(first, try interpreter.toJSString(arguments.at(1))))
            }
            record.bound = bound
            return .object(bound)
        }
        prototype.defineOwn(
            "compare",
            JSProperty(slot: .accessor(getter: compare, setter: nil), writable: false, enumerable: false)
        )
        method(prototype, "resolvedOptions", 0) { interpreter, this, _, _ in
            let collator = try collator(interpreter, this)
            return interpreter.intlObject([
                ("locale", .string(collator.locale)), ("usage", .string(collator.usage)),
                ("sensitivity", .string(collator.sensitivity)),
                ("ignorePunctuation", .boolean(collator.ignorePunctuation)),
                ("collation", .string(collator.collation)), ("numeric", .boolean(collator.numeric)),
                ("caseFirst", .string(collator.caseFirst)),
            ])
        }
    }

    // MARK: DisplayNames

    /// ECMA-402 §12.5.1.
    private static func canonicalDisplayCode(_ type: String, _ code: String) -> String? {
        func letters(_ count: Int) -> Bool {
            code.count == count && code.allSatisfy { $0.isASCII && $0.isLetter }
        }
        switch type {
        case "language":
            guard isLanguageTag(code) else { return nil }
            let tag = intlLanguageTag(code)
            return JSLocaleTag(tag).baseName == tag ? tag : nil
        case "region":
            let isNumber = code.count == 3 && code.allSatisfy { $0.isASCII && $0.isNumber }
            return letters(2) || isNumber ? code.uppercased() : nil
        case "script": return letters(4) ? code.prefix(1).uppercased() + code.dropFirst().lowercased() : nil
        case "calendar": return isExtensionType(code) ? code.lowercased() : nil
        case "currency": return letters(3) ? code.uppercased() : nil
        default: return JSDisplayNames.fields.contains(code) ? code : nil
        }
    }

    private func installDisplayNames(on intl: JSObject) {
        let prototype = installIntlService("DisplayNames", on: intl, length: 2) {
            interpreter,
            locales,
            optionsValue in
            let requested = try interpreter.intlLocales(locales)
            guard let options = try interpreter.intlOptions(optionsValue) else {
                throw JSError.type("Intl.DisplayNames requires a type")
            }
            try interpreter.readLocaleMatcher(options)
            let style = try interpreter.intlOption(options, "style", allowed: ["narrow", "short", "long"])
            let type = try interpreter.intlOption(
                options,
                "type",
                allowed: ["language", "region", "script", "currency", "calendar", "dateTimeField"]
            )
            guard let type else { throw JSError.type("Intl.DisplayNames requires a type") }
            let fallback = try interpreter.intlOption(options, "fallback", allowed: ["code", "none"])
            let display = try interpreter.intlOption(
                options,
                "languageDisplay",
                allowed: ["dialect", "standard"]
            )
            return .displayNames(
                JSDisplayNames(
                    locale: interpreter.resolveIntlLocale(requested).1,
                    style: style ?? "long",
                    type: type,
                    fallback: fallback ?? "code",
                    languageDisplay: display ?? "dialect"
                )
            )
        }
        func names(_ interpreter: JSInterpreter, _ value: JSValue) throws -> JSDisplayNames {
            try interpreter.service(value, "Intl.DisplayNames") {
                if case .displayNames(let names) = $0 { names } else { nil }
            }
        }
        method(prototype, "of", 1) { interpreter, this, arguments, _ in
            let names = try names(interpreter, this)
            let text = try interpreter.toString(arguments.at(0))
            guard let code = Self.canonicalDisplayCode(names.type, text) else {
                throw JSError.range("invalid \(names.type) code '\(text)'")
            }
            if let name = names.name(of: code) { return .string(name) }
            return names.fallback == "code" ? .string(code) : .undefined
        }
        method(prototype, "resolvedOptions", 0) { interpreter, this, _, _ in
            let names = try names(interpreter, this)
            var entries: [(String, JSValue)] = [
                ("locale", .string(names.locale)), ("style", .string(names.style)),
                ("type", .string(names.type)), ("fallback", .string(names.fallback)),
            ]
            if names.type == "language" {
                entries.append(("languageDisplay", .string(names.languageDisplay)))
            }
            return interpreter.intlObject(entries)
        }
    }

    // MARK: ListFormat

    private func installListFormat(on intl: JSObject) {
        let prototype = installIntlService("ListFormat", on: intl) { interpreter, locales, optionsValue in
            let requested = try interpreter.intlLocales(locales)
            let options = try interpreter.intlOptions(optionsValue)
            try interpreter.readLocaleMatcher(options)
            let type = try interpreter.intlOption(
                options,
                "type",
                allowed: ["conjunction", "disjunction", "unit"]
            )
            let style = try interpreter.intlOption(options, "style", allowed: ["long", "short", "narrow"])
            return .list(
                try JSListFormat(
                    locale: interpreter.resolveIntlLocale(requested).1,
                    type: type ?? "conjunction",
                    style: style ?? "long"
                )
            )
        }
        func format(_ interpreter: JSInterpreter, _ value: JSValue) throws -> JSListFormat {
            try interpreter.service(value, "Intl.ListFormat") {
                if case .list(let format) = $0 { format } else { nil }
            }
        }
        func parts(_ interpreter: JSInterpreter, _ this: JSValue, _ list: JSValue) throws
            -> [(type: String, value: JSString)]
        {
            let format = try format(interpreter, this)
            if case .undefined = list { return [] }
            let items = try interpreter.iterate(list).map { item in
                guard case .string(let text) = item else { throw JSError.type("a list item is not a string") }
                return text
            }
            return try format.parts(items)
        }
        method(prototype, "format", 1) { interpreter, this, arguments, _ in
            let parts = try parts(interpreter, this, arguments.at(0))
            return .string(JSString(utf16: parts.flatMap(\.value.utf16)))
        }
        method(prototype, "formatToParts", 1) { interpreter, this, arguments, _ in
            interpreter.intlParts(try parts(interpreter, this, arguments.at(0)))
        }
        method(prototype, "resolvedOptions", 0) { interpreter, this, _, _ in
            let format = try format(interpreter, this)
            return interpreter.intlObject([
                ("locale", .string(format.locale)), ("type", .string(format.type)),
                ("style", .string(format.style)),
            ])
        }
    }

    // MARK: PluralRules

    private func installPluralRules(on intl: JSObject) {
        let prototype = installIntlService("PluralRules", on: intl) { interpreter, locales, optionsValue in
            let requested = try interpreter.intlLocales(locales)
            let options: JSObject?
            if case .undefined = optionsValue {
                options = nil
            } else {
                options = try interpreter.toObject(optionsValue)
            }
            try interpreter.readLocaleMatcher(options)
            let type = try interpreter.intlOption(options, "type", allowed: ["cardinal", "ordinal"])
            // Number formatting reads the digit options, and only those apply here.
            let digits = interpreter.makeObject()
            for name in [
                "notation", "compactDisplay", "minimumIntegerDigits", "minimumFractionDigits",
                "maximumFractionDigits", "minimumSignificantDigits", "maximumSignificantDigits",
                "roundingIncrement", "roundingMode", "roundingPriority", "trailingZeroDisplay",
            ] {
                guard let options else { break }
                digits.defineOwn(name, JSProperty(slot: .data(try interpreter.get(options, name))))
            }
            return .pluralRules(
                try JSPluralRules(
                    locale: interpreter.resolveIntlLocale(requested).1,
                    type: type ?? "cardinal",
                    digits: try interpreter.makeNumberFormat([locales, .object(digits)])
                )
            )
        }
        func rules(_ interpreter: JSInterpreter, _ value: JSValue) throws -> JSPluralRules {
            try interpreter.service(value, "Intl.PluralRules") {
                if case .pluralRules(let rules) = $0 { rules } else { nil }
            }
        }
        method(prototype, "select", 1) { interpreter, this, arguments, _ in
            let rules = try rules(interpreter, this)
            return .string(try rules.category(of: try interpreter.toNumber(arguments.at(0))))
        }
        method(prototype, "selectRange", 2) { interpreter, this, arguments, _ in
            let rules = try rules(interpreter, this)
            for index in 0..<2 {
                if case .undefined = arguments.at(index) { throw JSError.type("a range needs two numbers") }
            }
            let start = try interpreter.toNumber(arguments.at(0))
            let end = try interpreter.toNumber(arguments.at(1))
            guard !start.isNaN, !end.isNaN else { throw JSError.range("a range needs two numbers") }
            return .string(try rules.category(from: start, to: end))
        }
        method(prototype, "resolvedOptions", 0) { interpreter, this, _, _ in
            let rules = try rules(interpreter, this)
            let digits = rules.digits.digitOptions
            let categories = interpreter.makeArray(rules.categories.map { .string($0) })
            return interpreter.intlObject(
                [("locale", .string(rules.locale)), ("type", .string(rules.type))]
                    + rules.digits.notationOptions + digits.precision
                    + [("pluralCategories", .object(categories))] + digits.rounding
            )
        }
    }

    // MARK: RelativeTimeFormat

    private func installRelativeTimeFormat(on intl: JSObject) {
        let prototype = installIntlService("RelativeTimeFormat", on: intl) {
            interpreter,
            locales,
            optionsValue in
            let requested = try interpreter.intlLocales(locales)
            let options: JSObject?
            if case .undefined = optionsValue {
                options = nil
            } else {
                options = try interpreter.toObject(optionsValue)
            }
            try interpreter.readLocaleMatcher(options)
            let system = try interpreter.intlTypeOption(options, "numberingSystem")
            let systems = JSIntlValues.numberingSystems
            var locale = ResolvedLocale(interpreter, requested, supported: ["nu": systems])
            locale.override("nu", system, among: systems)
            let style = try interpreter.intlOption(options, "style", allowed: ["long", "short", "narrow"])
            let numeric = try interpreter.intlOption(options, "numeric", allowed: ["always", "auto"])
            return .relativeTime(
                try JSRelativeTimeFormat(
                    locale: locale.tag,
                    dataLocale: locale.base,
                    style: style ?? "long",
                    numeric: numeric ?? "always",
                    numberingSystem: locale.values["nu"]
                        ?? Locale(identifier: locale.base).numberingSystem.identifier
                )
            )
        }
        func format(_ interpreter: JSInterpreter, _ value: JSValue) throws -> JSRelativeTimeFormat {
            try interpreter.service(value, "Intl.RelativeTimeFormat") {
                if case .relativeTime(let format) = $0 { format } else { nil }
            }
        }
        func parts(
            _ interpreter: JSInterpreter,
            _ this: JSValue,
            _ arguments: UnsafeBufferPointer<JSValue>
        ) throws -> (unit: String, parts: [(type: String, value: JSString)]) {
            let format = try format(interpreter, this)
            let value = try interpreter.toNumber(arguments.at(0))
            let name = try interpreter.toString(arguments.at(1))
            let unit = name.hasSuffix("s") ? String(name.dropLast()) : name
            guard JSRelativeTimeFormat.units.contains(unit) else {
                throw JSError.range("invalid unit '\(name)'")
            }
            guard value.isFinite else { throw JSError.range("the value is not finite") }
            return (unit, try format.parts(value, unit))
        }
        method(prototype, "format", 2) { interpreter, this, arguments, _ in
            let parts = try parts(interpreter, this, arguments).parts
            return .string(JSString(utf16: parts.flatMap(\.value.utf16)))
        }
        method(prototype, "formatToParts", 2) { interpreter, this, arguments, _ in
            let result = try parts(interpreter, this, arguments)
            return interpreter.intlParts(result.parts, unit: result.unit)
        }
        method(prototype, "resolvedOptions", 0) { interpreter, this, _, _ in
            let format = try format(interpreter, this)
            return interpreter.intlObject([
                ("locale", .string(format.locale)), ("style", .string(format.style)),
                ("numeric", .string(format.numeric)), ("numberingSystem", .string(format.numberingSystem)),
            ])
        }
    }

    // MARK: Segmenter

    private func installSegmenter(on intl: JSObject) {
        let prototype = installIntlService("Segmenter", on: intl) { interpreter, locales, optionsValue in
            let requested = try interpreter.intlLocales(locales)
            let options = try interpreter.intlOptions(optionsValue)
            try interpreter.readLocaleMatcher(options)
            let granularity = try interpreter.intlOption(
                options,
                "granularity",
                allowed: ["grapheme", "word", "sentence"]
            )
            return .segmenter(
                JSSegmenter(
                    locale: interpreter.resolveIntlLocale(requested).1,
                    granularity: granularity ?? "grapheme"
                )
            )
        }
        func segmenter(_ interpreter: JSInterpreter, _ value: JSValue) throws -> JSSegmenter {
            try interpreter.service(value, "Intl.Segmenter") {
                if case .segmenter(let segmenter) = $0 { segmenter } else { nil }
            }
        }
        method(prototype, "resolvedOptions", 0) { interpreter, this, _, _ in
            let segmenter = try segmenter(interpreter, this)
            return interpreter.intlObject([
                ("locale", .string(segmenter.locale)), ("granularity", .string(segmenter.granularity)),
            ])
        }

        func segment(_ interpreter: JSInterpreter, _ segments: JSSegments, at offset: Int) -> (JSValue, Int)?
        {
            guard let segment = segments.segment(at: offset) else { return nil }
            var entries: [(String, JSValue)] = [
                ("segment", .string(segment.text)), ("index", .number(Double(segment.range.lowerBound))),
                ("input", .string(segments.input)),
            ]
            if segments.granularity == "word" {
                entries.append(("isWordLike", .boolean(segment.isWordLike)))
            }
            return (interpreter.intlObject(entries), segment.range.upperBound)
        }
        let parent = self.prototype(of: arrayIteratorPrototypeObject) ?? objectPrototype
        let iteratorPrototype = makeObject(prototype: parent)
        defineTag(iteratorPrototype, "Segmenter String Iterator")
        method(iteratorPrototype, "next", 0) { interpreter, this, _, _ in
            guard case .object(let object) = this, let record = object.intl,
                case .segmentIterator(let segments) = record.service
            else { throw JSError.type("next requires a segment iterator") }
            guard let (value, end) = segment(interpreter, segments, at: record.position) else {
                return interpreter.iteratorResult(.undefined, done: true)
            }
            record.position = end
            return interpreter.iteratorResult(value, done: false)
        }

        let segmentsPrototype = makeObject()
        func segments(_ interpreter: JSInterpreter, _ value: JSValue) throws -> JSSegments {
            try interpreter.service(value, "Segments object") {
                if case .segments(let segments) = $0 { segments } else { nil }
            }
        }
        method(segmentsPrototype, "containing", 1) { interpreter, this, arguments, _ in
            let segments = try segments(interpreter, this)
            let offset = JSNumber.toIntegerOrInfinity(try interpreter.toNumber(arguments.at(0)))
            guard offset >= 0, offset < Double(segments.input.length) else { return .undefined }
            return segment(interpreter, segments, at: Int(offset))?.0 ?? .undefined
        }
        let iterator = makeBuiltin("[Symbol.iterator]", 0) { interpreter, this, _, _ in
            let segments = try segments(interpreter, this)
            let iterator = interpreter.makeObject(prototype: iteratorPrototype)
            iterator.intl = JSIntlRecord(.segmentIterator(segments))
            return .object(iterator)
        }
        segmentsPrototype.defineOwn(.symbol(symbols.iterator), .hidden(.object(iterator)))
        method(prototype, "segment", 1) { interpreter, this, arguments, _ in
            let segmenter = try segmenter(interpreter, this)
            let text = try interpreter.toJSString(arguments.at(0))
            let result = interpreter.makeObject(prototype: segmentsPrototype)
            result.intl = JSIntlRecord(.segments(try JSSegments(segmenter, text)))
            return .object(result)
        }
    }

    // MARK: Locale

    private func makeLocale(_ value: JSValue, _ optionsValue: JSValue) throws -> JSLocaleTag {
        switch value {
        case .string, .object: break
        default: throw JSError.type("a locale must be a string or an object")
        }
        let options: JSObject?
        if case .undefined = optionsValue { options = nil } else { options = try toObject(optionsValue) }
        let text: String
        if case .object(let object) = value, case .locale(let tag)? = object.intl?.service {
            text = tag.text
        } else {
            text = try toString(value)
        }
        guard Self.isLanguageTag(text) else { throw JSError.range("invalid language tag") }
        var tag = JSLocaleTag(Self.intlLanguageTag(text))

        func isWord(_ text: String, _ lengths: Set<Int>, letters: Bool) -> Bool {
            lengths.contains(text.count)
                && text.allSatisfy { $0.isASCII && (letters ? $0.isLetter : $0.isNumber) }
        }
        if let language = try intlOption(options, "language") {
            guard isWord(language, [2, 3, 5, 6, 7, 8], letters: true) else {
                throw JSError.range("invalid language")
            }
            tag.language = language.lowercased()
        }
        if let script = try intlOption(options, "script") {
            guard isWord(script, [4], letters: true) else { throw JSError.range("invalid script") }
            tag.script = script.prefix(1).uppercased() + script.dropFirst().lowercased()
        }
        if let region = try intlOption(options, "region") {
            guard isWord(region, [2], letters: true) || isWord(region, [3], letters: false) else {
                throw JSError.range("invalid region")
            }
            tag.region = region.uppercased()
        }
        tag.keywords["ca"] = try intlTypeOption(options, "calendar") ?? tag.keywords["ca"]
        tag.keywords["co"] = try intlTypeOption(options, "collation") ?? tag.keywords["co"]
        tag.keywords["hc"] =
            try intlOption(options, "hourCycle", allowed: ["h11", "h12", "h23", "h24"]) ?? tag.keywords["hc"]
        tag.keywords["kf"] =
            try intlOption(options, "caseFirst", allowed: ["upper", "lower", "false"]) ?? tag.keywords["kf"]
        if let numeric = try intlBooleanOption(options, "numeric") {
            tag.keywords["kn"] = numeric ? "" : "false"
        }
        tag.keywords["nu"] = try intlTypeOption(options, "numberingSystem") ?? tag.keywords["nu"]
        return tag
    }

    private func installLocale(on intl: JSObject) {
        let prototype = makeObject()
        constructor("Locale", 1, prototype: prototype, on: intl) { interpreter, _, arguments, target in
            guard let target else { throw JSError.type("Intl.Locale requires 'new'") }
            let result = interpreter.makeObject(
                prototype: try interpreter.prototype(forNew: target, default: prototype)
            )
            let tag = try interpreter.makeLocale(arguments.at(0), arguments.at(1))
            result.intl = JSIntlRecord(.locale(tag))
            return .object(result)
        }
        defineTag(prototype, "Intl.Locale")
        func tag(_ interpreter: JSInterpreter, _ value: JSValue) throws -> JSLocaleTag {
            try interpreter.service(value, "Intl.Locale") {
                if case .locale(let tag) = $0 { tag } else { nil }
            }
        }
        for (name, adding) in [("maximize", true), ("minimize", false)] {
            method(prototype, name, 0) { interpreter, this, _, _ in
                var tag = try tag(interpreter, this)
                tag.applyLikelySubtags(adding: adding)
                let result = interpreter.makeObject(prototype: prototype)
                result.intl = JSIntlRecord(.locale(tag))
                return .object(result)
            }
        }
        method(prototype, "toString", 0) { interpreter, this, _, _ in
            .string(try tag(interpreter, this).text)
        }
        func text(_ value: String?) -> JSValue {
            guard let value, !value.isEmpty else { return .undefined }
            return .string(value)
        }
        let getters: [(String, (JSLocaleTag) -> JSValue)] = [
            ("baseName", { .string($0.baseName) }), ("calendar", { text($0.keywords["ca"]) }),
            ("caseFirst", { text($0.keywords["kf"]) }), ("collation", { text($0.keywords["co"]) }),
            ("hourCycle", { text($0.keywords["hc"]) }), ("language", { .string($0.language) }),
            ("numberingSystem", { text($0.keywords["nu"]) }),
            ("numeric", { .boolean(["", "true"].contains($0.keywords["kn"])) }),
            ("region", { text($0.region) }), ("script", { text($0.script) }),
            ("variants", { text($0.variants.sorted().joined(separator: "-")) }),
        ]
        for (name, read) in getters {
            let getter = getter(prototype, name) { interpreter, this, _, _ in
                read(try tag(interpreter, this))
            }
            prototype.defineOwn(
                .string(JSString(name)),
                JSProperty(slot: .accessor(getter: getter, setter: nil), writable: false, enumerable: false)
            )
        }
    }
}
