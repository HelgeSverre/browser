import Foundation

/// Reads one line of an Adblock Plus, uBlock Origin or hosts list.
/// A line it cannot apply is skipped with a reason, because half a rule can block far too much.
struct LineParser {
    /// The trust of the list that the next lines come from.
    var trust = FilterList.Trust.none
    /// Every host and domain in the lists, shared by network and cosmetic rules.
    var names = ByteTable()

    mutating func parse(_ source: Bytes) -> ParsedLine {
        let line = source.trimmed
        guard let first = line.first, first != .character("!") else { return .comment }
        if first == .character("["), line.starts(withText: "[Adblock") || line.starts(withText: "[uBlock") {
            return .comment
        }
        if let hash = line.firstIndex(of: .character("#")) {
            if first == .character("#"),
                line.count == 1 || line[line.startIndex + 1].isBlank || line.starts(withText: "####")
            {
                return .comment
            }
            if let separator = CosmeticSeparator(in: line, from: hash) {
                return parseCosmetic(line, separator)
            }
            if first == .character("#") { return .comment }
        }
        return parseNetworkOrHosts(line)
    }

    private mutating func parseNetworkOrHosts(_ source: Bytes) -> ParsedLine {
        var line = source
        guard let blank = line.firstIndex(where: \.isBlank) else { return parseNetwork(line) }
        var index = blank
        while index + 1 < line.endIndex {
            if line[index].isBlank, line[index + 1] == .character("#") {
                line = line[..<index].trimmed
                break
            }
            index += 1
        }
        let words = line.split(whereSeparator: \.isBlank)
        guard words.count > 1 else { return parseNetwork(line) }
        guard isAddress(words[0]) else { return parseNetwork(line) }
        return .hosts(
            words.dropFirst().map { Array($0.map(\.asciiLowercased))[...] }.filter { name in
                name.allSatisfy(\.isHostByte) && !Self.isLocal(name)
            }
        )
    }

    private func isAddress(_ word: Bytes) -> Bool {
        word.contains(.character(":"))
            ? word.allSatisfy { $0.isASCIIDigit || $0 == .character(":") || $0.isASCIILetter }
            : word.split(separator: .character("."), omittingEmptySubsequences: false).count == 4
                && word.allSatisfy { $0.isASCIIDigit || $0 == .character(".") }
    }

    private static func isLocal(_ name: Bytes) -> Bool {
        name.equals("localhost") || name.equals("localhost.localdomain") || name.equals("local")
            || name.equals("broadcasthost") || name.equals("0.0.0.0") || name.starts(withText: "ip6-")
    }

    // MARK: Network rules

    private mutating func parseNetwork(_ line: Bytes) -> ParsedLine {
        var rule = NetworkRule()
        var text = line
        if text.starts(withText: "@@") {
            rule.isException = true
            text = text.dropFirst(2)
        }
        let options = Self.optionStart(in: text)
        guard let pattern = Self.pattern(options.map { text[..<$0] } ?? text) else {
            return .skipped(.invalidPattern)
        }
        rule.pattern = pattern
        guard let options else {
            // One character alone would block nearly everything.
            guard pattern.kind == .host || pattern.bytes.count > 1 else { return .skipped(.invalidPattern) }
            rule.types = Self.defaultTypes(for: rule)
            return .network(rule)
        }
        return parseOptions(text[(options + 1)...], of: rule)
    }

    /// The last `$` that a known option follows. Values such as regular expressions contain others.
    private static func optionStart(in text: Bytes) -> Int? {
        var index = text.endIndex - 1
        while index >= text.startIndex {
            if text[index] == .character("$"), let name = optionName(in: text[(index + 1)...]),
                options[name.text] != nil || name.allSatisfy({ $0 == .character("_") })
            {
                return index
            }
            index -= 1
        }
        return nil
    }

    /// The name at the start of `text` when it is a whole option name.
    private static func optionName(in text: Bytes) -> Bytes? {
        let start = text.first == .character("~") ? text.startIndex + 1 : text.startIndex
        var end = start
        while end < text.endIndex, text[end].isHostByte, text[end] != .character(".") { end += 1 }
        guard end > start else { return nil }
        guard end == text.endIndex || text[end] == .character(",") || text[end] == .character("=") else {
            return nil
        }
        return text[start..<end]
    }

    /// Splits at the commas that another option follows. Any other comma belongs to a value.
    private static func splitOptions(_ text: Bytes) -> [Bytes] {
        var parts: [Bytes] = []
        var start = text.startIndex
        var index = start
        while index < text.endIndex {
            if text[index] == .character("\\") {
                index += 2
                continue
            }
            if text[index] == .character(","), optionName(in: text[(index + 1)...]) != nil {
                parts.append(text[start..<index])
                start = index + 1
            }
            index += 1
        }
        parts.append(text[start...])
        return parts
    }

    private enum Option {
        case type(FilterTypes)
        case hiding(FilterTypes)
        case all, firstParty, thirdParty, strictFirst, strictThird
        case source, target, top, allowedTargets, method
        case important, badfilter, matchCase, reason
        case redirect, redirectRule, empty, mp4, removeParameter, csp, permissions
        case inlineScript, inlineFont
        case unsupported
    }

    private static let options: [String: Option] = [
        "script": .type(.script), "image": .type(.image),
        "stylesheet": .type(.stylesheet), "css": .type(.stylesheet),
        "subdocument": .type(.subdocument), "frame": .type(.subdocument),
        "document": .type(.document), "doc": .type(.document),
        "xmlhttprequest": .type(.xmlhttprequest), "xhr": .type(.xmlhttprequest),
        "media": .type(.media), "font": .type(.font),
        "object": .type(.object), "object-subrequest": .type(.object),
        "websocket": .type(.websocket), "other": .type(.other),
        "ping": .type(.ping), "beacon": .type(.ping),
        "popup": .type(.popup), "popunder": .type(.popunder),
        "generichide": .hiding(.genericHide), "ghide": .hiding(.genericHide),
        "specifichide": .hiding(.specificHide), "shide": .hiding(.specificHide),
        "elemhide": .hiding(.elementHide), "ehide": .hiding(.elementHide),
        "all": .all,
        "first-party": .firstParty, "1p": .firstParty,
        "third-party": .thirdParty, "3p": .thirdParty,
        "strict1p": .strictFirst, "strict-first-party": .strictFirst,
        "strict3p": .strictThird, "strict-third-party": .strictThird,
        "domain": .source, "from": .source, "to": .target, "top": .top,
        "denyallow": .allowedTargets, "method": .method,
        "important": .important, "badfilter": .badfilter, "match-case": .matchCase, "reason": .reason,
        "redirect": .redirect, "rewrite": .redirect, "redirect-rule": .redirectRule,
        "empty": .empty, "mp4": .mp4,
        "removeparam": .removeParameter, "queryprune": .removeParameter,
        "csp": .csp, "permissions": .permissions,
        "inline-script": .inlineScript, "inline-font": .inlineFont,
        "header": .unsupported, "responseheader": .unsupported, "requestheader": .unsupported,
        "ipaddress": .unsupported, "cname": .unsupported, "replace": .unsupported,
        "urlskip": .unsupported, "uritransform": .unsupported, "urltransform": .unsupported,
        "genericblock": .unsupported, "webrtc": .unsupported,
    ]

    private mutating func parseOptions(_ text: Bytes, of source: NetworkRule) -> ParsedLine {
        var rule = source
        var included: FilterTypes = []
        var excluded: FilterTypes = []
        var hiding: FilterTypes = []
        var isCancellation = false
        var seen: [String] = []

        for part in Self.splitOptions(text) {
            let isNegated = part.first == .character("~")
            let body = isNegated ? part.dropFirst() : part
            let equals = body.firstIndex(of: .character("="))
            let name = (equals.map { body[..<$0] } ?? body).text
            if !name.isEmpty, name.allSatisfy({ $0 == "_" }) { continue }
            guard let option = Self.options[name] else { return .skipped(.unknownOption(name)) }
            let value = equals.map { Self.unquoted(body[($0 + 1)...]) }
            let isRepeated = seen.contains(name)
            seen.append(name)
            let invalid = ParsedLine.skipped(.invalidOption(name))
            guard !isRepeated else { return invalid }
            // Every option belongs to one of these groups by whether it takes a value and a `~`.
            switch option {
            case .type, .firstParty, .thirdParty:
                guard value == nil else { return invalid }
            case .source, .target, .top, .allowedTargets, .method, .reason:
                guard !isNegated, value?.isEmpty == false else { return invalid }
            case .redirect, .redirectRule, .csp, .permissions:
                guard !isNegated, value?.isEmpty == false || rule.isException else { return invalid }
            case .removeParameter:
                guard !isNegated else { return invalid }
            case .unsupported: break
            default:
                guard !isNegated, value == nil else { return invalid }
            }

            switch option {
            case .type(let type):
                if isNegated { excluded.formUnion(type) } else { included.formUnion(type) }
            case .hiding(let type): hiding.formUnion(type)
            case .all: included.formUnion([.subresources, .document, .popup])
            case .firstParty: rule.party = isNegated ? .third : .first
            case .thirdParty: rule.party = isNegated ? .first : .third
            case .strictFirst: rule.party = .strictFirst
            case .strictThird: rule.party = .strictThird
            case .source:
                guard let hosts = hostSet(value!, separator: .character("|")) else { return invalid }
                rule.source = hosts
            case .target:
                guard let hosts = hostSet(value!, separator: .character("|")) else { return invalid }
                rule.target = hosts
            case .top:
                guard let hosts = hostSet(value!, separator: .character("|")) else { return invalid }
                rule.top = hosts
            case .allowedTargets:
                guard let hosts = hostSet(value!, separator: .character("|")), hosts.excluded.isEmpty,
                    hosts.includedPatterns.isEmpty, hosts.excludedPatterns.isEmpty
                else { return invalid }
                rule.allowedTargets = hosts.included
            case .method:
                for method in value!.text.lowercased().split(separator: "|") {
                    if method.hasPrefix("~") {
                        rule.excludedMethods.append(String(method.dropFirst()))
                    } else {
                        rule.methods.append(String(method))
                    }
                }
                rule.methods.sort()
                rule.excludedMethods.sort()
            case .important:
                guard !rule.isException else { return invalid }
                rule.isImportant = true
            case .badfilter: isCancellation = true
            case .matchCase:
                guard rule.pattern.kind == .regularExpression else { return invalid }
                rule.matchCase = true
            case .reason: break
            case .unsupported: return .skipped(.unsupportedOption(name))
            case .redirect, .redirectRule, .empty, .mp4, .removeParameter, .csp, .permissions, .inlineScript,
                .inlineFont:
                guard rule.modifier == nil else { return invalid }
                switch modifier(option, value: value?.text ?? "", isException: rule.isException) {
                case .success(let modifier): rule.modifier = modifier
                case .failure(let skip): return .skipped(skip.reason ?? .invalidOption(name))
                }
                if case .redirect = option {
                    rule.blocks = !rule.isException
                } else if case .empty = option {
                    rule.blocks = !rule.isException
                } else if case .mp4 = option {
                    rule.blocks = !rule.isException
                    included.formUnion(.media)
                } else {
                    rule.blocks = false
                }
            }
        }

        guard rule.allowedTargets.isEmpty || !rule.source.isEmpty else {
            return .skipped(.invalidOption("denyallow"))
        }
        if !hiding.isEmpty {
            guard rule.modifier == nil else { return .skipped(.invalidOption("generichide")) }
            // Only an exception has a meaning: these switch hiding off.
            guard rule.isException else { return .skipped(.unsupportedOption("generichide")) }
            rule.types = hiding.union(included)
        } else if let types = Self.types(included, except: excluded, for: rule) {
            rule.types = types
        } else {
            return .skipped(.invalidOption("type"))
        }
        return isCancellation ? .cancellation(rule) : .network(rule)
    }

    private struct ModifierFailure: Error { var reason: FilterSkipReason? }

    private func modifier(_ option: Option, value: String, isException: Bool)
        -> Result<FilterModifier, ModifierFailure>
    {
        switch option {
        case .empty: return .success(.redirect(name: "empty", priority: 0))
        case .mp4: return .success(.redirect(name: "noop-1s.mp4", priority: 0))
        case .redirect, .redirectRule:
            var name = value
            var priority = 0
            if let colon = value.lastIndex(of: ":"), let number = Int(value[value.index(after: colon)...]) {
                name = String(value[..<colon])
                priority = number
            }
            // An exception without a value cancels every replacement.
            if name.isEmpty { return .success(.redirect(name: "", priority: 0)) }
            guard let standIn = StandIn(named: name) else {
                return .failure(ModifierFailure(reason: .missingStandIn(name)))
            }
            return .success(.redirect(name: standIn.name, priority: priority))
        case .removeParameter:
            if value.hasPrefix("/"), QueryParameterFilter.expression(value) == nil {
                return .failure(ModifierFailure())
            }
            return .success(.removeParameter(value))
        case .csp:
            // A list must not make pages report to its author.
            guard !value.lowercased().contains("report-") else { return .failure(ModifierFailure()) }
            return .success(.contentSecurityPolicy(value))
        case .permissions:
            guard !value.lowercased().contains("report-to") else { return .failure(ModifierFailure()) }
            return .success(.permissionsPolicy(value.split(separator: "|").joined(separator: ", ")))
        case .inlineScript:
            return .success(.contentSecurityPolicy("script-src 'unsafe-eval' * blob: data:"))
        case .inlineFont: return .success(.contentSecurityPolicy("font-src *"))
        default: return .failure(ModifierFailure())
        }
    }

    /// Nil when the types do not fit what the rule does.
    private static func types(_ included: FilterTypes, except excluded: FilterTypes, for rule: NetworkRule)
        -> FilterTypes?
    {
        switch rule.modifier {
        case .contentSecurityPolicy, .permissionsPolicy:
            let pages: FilterTypes = [.document, .subdocument]
            guard included.isSubset(of: pages), excluded.isSubset(of: pages) else { return nil }
            return (included.isEmpty ? pages : included).subtracting(excluded)
        case .removeParameter:
            guard included.isDisjoint(with: [.popup, .popunder]) else { return nil }
            if included.isEmpty, excluded.isEmpty { return [.document, .subdocument, .xmlhttprequest] }
        case .redirect:
            guard included.isDisjoint(with: [.popup, .popunder, .ping, .websocket]) else { return nil }
        case nil: break
        }
        if included.isEmpty {
            let types = defaultTypes(for: rule)
            return excluded.isEmpty ? types : types.intersection(.subresources).subtracting(excluded)
        }
        return included.subtracting(excluded)
    }

    /// A rule without a type leaves navigation alone, unless it names a host and nothing else.
    private static func defaultTypes(for rule: NetworkRule) -> FilterTypes {
        guard rule.modifier == nil, rule.isException || rule.pattern.kind == .host else {
            return .subresources
        }
        return [.subresources, .document]
    }

    private static func unquoted(_ value: Bytes) -> Bytes {
        guard value.count > 1, let first = value.first, first == value.last,
            first == .character("'") || first == .character("\"") || first == .character("`")
        else {
            guard value.contains(.character("\\")), value.position(of: "\\,") != nil else { return value }
            return Array(value.text.replacingOccurrences(of: "\\,", with: ",").utf8)[...]
        }
        return value.dropFirst().dropLast()
    }

    static func pattern(_ source: Bytes) -> FilterPattern? {
        var text = source
        var pattern = FilterPattern()
        if text.count > 2, text.first == .character("/"), text.last == .character("/") {
            pattern.kind = .regularExpression
            pattern.bytes = Array(text.dropFirst().dropLast())
            return pattern
        }
        guard !text.contains(where: \.isBlank) else { return nil }
        if text.allSatisfy({ $0 < 0x80 && $0.isHostByte }), text.contains(.character(".")),
            text.first!.isASCIILetter || text.first!.isASCIIDigit,
            text.last!.isASCIILetter || text.last!.isASCIIDigit
        {
            pattern.kind = .host
            pattern.bytes = text.map(\.asciiLowercased)
            return pattern
        }
        if text.starts(withText: "||") {
            pattern.anchor = .host
            text = text.dropFirst(2)
        } else if text.first == .character("|") {
            pattern.anchor = .start
            text = text.dropFirst()
        }
        if text.last == .character("|") {
            pattern.endsAtEnd = true
            text = text.dropLast()
        }
        while text.first == .character("*") {
            text = text.dropFirst()
            pattern.anchor = .none
        }
        while text.last == .character("*") {
            text = text.dropLast()
            pattern.endsAtEnd = false
        }
        if text.isEmpty { return FilterPattern() }

        if text.contains(where: { $0 >= 0x80 }) {
            var host = text[text.startIndex..<text.startIndex]
            if pattern.anchor == .host {
                host = text.prefix { $0 >= 0x80 || $0.isHostByte }
                guard let encoded = asciiHost(host) else { return nil }
                pattern.bytes = Array(encoded)
            }
            for byte in text[host.endIndex...] {
                if byte < 0x80 {
                    pattern.bytes.append(byte.asciiLowercased)
                } else {
                    pattern.bytes += Array("%\(String(byte, radix: 16))".utf8)
                }
            }
        } else {
            pattern.bytes = text.map(\.asciiLowercased)
        }
        if pattern.anchor == .host, !pattern.endsAtEnd, pattern.bytes.last == .character("^") {
            let host = pattern.bytes.dropLast()
            let isAddress = host.first == .character("[") && host.last == .character("]")
            if isAddress || (host.allSatisfy(\.isHostByte) && host.last != .character(".")), !host.isEmpty {
                return FilterPattern(kind: .host, bytes: Array(host))
            }
        }
        pattern.kind = .text
        return pattern
    }

    /// Converts an international name to the form that addresses use.
    private static func asciiHost(_ host: Bytes) -> Bytes? {
        guard host.contains(where: { $0 >= 0x80 }) else { return Array(host.map(\.asciiLowercased))[...] }
        guard let encoded = URL(string: "http://" + host.text)?.host(percentEncoded: true),
            encoded.utf8.allSatisfy(\.isHostByte)
        else { return nil }
        return Array(encoded.lowercased().utf8)[...]
    }

    /// Splits at `separator`, except inside a value written as `/regular expression/`.
    private static func splitHosts(_ text: Bytes, separator: UInt8) -> [Bytes] {
        var parts: [Bytes] = []
        var index = text.startIndex
        while index <= text.endIndex {
            var end = index
            let body = index < text.endIndex && text[index] == .character("~") ? index + 1 : index
            if body < text.endIndex, text[body] == .character("/") {
                end = body + 1
                while end < text.endIndex,
                    !(text[end] == separator && text[end - 1] == .character("/") && end > body + 1)
                { end += 1 }
            } else {
                while end < text.endIndex, text[end] != separator { end += 1 }
            }
            parts.append(text[index..<end])
            index = end + 1
        }
        return parts
    }

    private mutating func hostSet(_ text: Bytes, separator: UInt8) -> HostSet? {
        var hosts = HostSet()
        for part in Self.splitHosts(text, separator: separator) {
            var value = part.trimmed
            let isExcluded = value.first == .character("~")
            if isExcluded { value = value.dropFirst() }
            if value.count > 2, value.first == .character("/"), value.last == .character("/") {
                let expression = value.dropFirst().dropLast().text
                guard (try? NSRegularExpression(pattern: expression)) != nil else { return nil }
                if isExcluded {
                    hosts.excludedPatterns.append(expression)
                } else {
                    hosts.includedPatterns.append(expression)
                }
                continue
            }
            let entity = value.hasSuffix(".*")
            guard var name = Self.asciiHost(entity ? value.dropLast(2) : value), !name.isEmpty,
                name.allSatisfy({ $0.isHostByte || "[]:".utf8.contains($0) })
            else { return nil }
            if entity { name = (Array(name) + Array(".*".utf8))[...] }
            let number = names.insert(name)
            if isExcluded { hosts.excluded.append(number) } else { hosts.included.append(number) }
        }
        hosts.sort()
        return hosts
    }

    // MARK: Cosmetic rules

    private struct CosmeticSeparator {
        var start: Int
        var end: Int
        var isException = false
        var isOtherSyntax = false

        /// `##`, `#@#`, `#?#`, `#$#`, `#$?#`, `#%#` or an exception form, with text after it.
        init?(in line: Bytes, from hash: Int) {
            var start = hash
            while true {
                var index = start + 1
                func at(_ character: Unicode.Scalar) -> Bool {
                    index < line.endIndex && line[index] == .character(character)
                }
                isException = at("@")
                if isException { index += 1 }
                isOtherSyntax = at("$") || at("%")
                if isOtherSyntax { index += 1 }
                if at("?") { index += 1 }
                if at("#"), index + 1 < line.endIndex {
                    self.start = start
                    end = index + 1
                    return
                }
                guard let next = line[(start + 1)...].firstIndex(of: .character("#")) else { return nil }
                start = next
            }
        }
    }

    private mutating func parseCosmetic(_ line: Bytes, _ separator: CosmeticSeparator) -> ParsedLine {
        guard !separator.isOtherSyntax else { return .skipped(.otherSyntax) }
        let body = line[separator.end...].trimmed
        if body.first == .character("^") { return .skipped(.responseFilter) }
        var rule = CosmeticRule(isException: separator.isException, selector: body)

        let sites = line[..<separator.start].trimmed
        if !sites.isEmpty, !sites.equals("*") {
            // `>>` asks about the page around a frame.
            guard sites.position(of: ">>") == nil else { return .skipped(.unsupportedOption(">>")) }
            guard let hosts = hostSet(sites, separator: .character(",")) else {
                return .skipped(.invalidOption("site"))
            }
            rule.sites = hosts
        }
        if body.starts(withText: "+js(") { return parseScriptlet(body, rule) }

        // Most selectors are one class or id.
        if let first = body.first, first == .character(".") || first == .character("#"),
            body.dropFirst().allSatisfy({ $0.isHostByte && $0 != .character(".") }), body.count > 1
        {
            return .cosmetic(rule)
        }
        var selector = body
        if selector.position(of: "-abp-has") != nil { selector = Self.modernized(selector) }
        if ProceduralSelector.isProcedural(selector) {
            // Steps cost time on every page change, so a list must name the sites that need them.
            guard rule.sites.hasIncluded || rule.isException, ProceduralSelector(selector.text) != nil else {
                return .skipped(.procedural)
            }
            rule.selector = selector
            rule.action = .steps
            return .cosmetic(rule)
        }
        guard !selector.contains(.character("{")), !selector.contains(.character("}")) else {
            return .skipped(.invalidSelector)
        }
        if let style = selector.position(of: ":style(") {
            guard selector.last == .character(")"), rule.sites.hasIncluded || rule.isException else {
                return .skipped(.invalidOption("style"))
            }
            let declarations = selector[(style + 7)...].dropLast().text
            guard !declarations.allSatisfy(\.isWhitespace) else { return .skipped(.invalidOption("style")) }
            guard Self.isSafe(declarations) else { return .skipped(.unsafeStyle) }
            rule.action = .style(declarations)
            selector = selector[..<style]
        }
        rule.selector = selector
        return selector.isEmpty ? .skipped(.invalidSelector) : .cosmetic(rule)
    }

    private func parseScriptlet(_ body: Bytes, _ rule: CosmeticRule) -> ParsedLine {
        guard body.last == .character(")"), rule.sites.hasIncluded || rule.isException else {
            return .skipped(.scriptlet)
        }
        var rule = rule
        rule.action = .scriptlet
        let arguments = body.dropFirst(4).dropLast().text
        if rule.isException, arguments.isEmpty {
            rule.selector = []
            return .cosmetic(rule)
        }
        guard let scriptlet = Scriptlet(arguments: arguments) else { return .skipped(.scriptlet) }
        if !rule.isException, trust < (scriptlet.needsTrust ? .full : .scriptlets) {
            return .skipped(.untrustedScriptlet)
        }
        rule.selector = Array(scriptlet.key.utf8)[...]
        return .cosmetic(rule)
    }

    /// Adblock Plus had its own spelling of `:has()` before CSS defined one.
    private static func modernized(_ selector: Bytes) -> Bytes {
        var text = selector.text.replacingOccurrences(of: ":-abp-has(", with: ":has(")
        for quote in ["\"", "'"] {
            text = text.replacingOccurrences(
                of: "\\[-abp-has=\(quote)([^\(quote)]*)\(quote)\\]",
                with: ":has($1)",
                options: .regularExpression
            )
        }
        return Array(text.utf8)[...]
    }

    /// A style that can load a file would let a list track its users.
    private static func isSafe(_ declarations: String) -> Bool {
        let text = declarations.lowercased()
        return !["url(", "image-set(", "\\", "//", "/*", "src("].contains(where: text.contains)
    }
}
