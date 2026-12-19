import JavaScript

/// Realm-local WHATWG `URLPattern` wrapper.
/// Compiled component `RegExp` objects are stored in `JSHostSlot` entries on
/// each wrapper instance so cycle collection traces them automatically.
final class ScriptURLPattern {
    struct CompiledComponent {
        let component: URLPatternCompiler.Component
        let patternString: String
        let names: [String]
        let hasRegExpGroups: Bool
        let regExpSlot: JSHostSlot
    }

    private let components: [CompiledComponent]
    private let hasRegExpGroups: Bool

    private init(components: [CompiledComponent]) {
        self.components = components
        self.hasRegExpGroups = components.contains { $0.hasRegExpGroups }
    }

    private static func require(_ value: JSValue) throws -> (JSObject, ScriptURLPattern) {
        guard case .object(let object) = value,
            let pattern = object.hostState as? ScriptURLPattern
        else {
            throw JSError.type("Expected URLPattern")
        }
        return (object, pattern)
    }

    private func component(_ target: URLPatternCompiler.Component) -> CompiledComponent {
        components.first { $0.component == target }!
    }

    // MARK: - WebIDL Value Conversion

    /// Distinguishes `USVString` from `URLPatternOptions` per WebIDL overload resolution.
    private static func isDictionaryArgument(_ value: JSValue) -> Bool {
        switch value {
        case .undefined, .null, .object: true
        default: false
        }
    }

    private static func readInitDict(
        from value: JSValue,
        in context: JSContext
    ) throws -> (URLPatternCompiler.InitDict, [(String, JSValue)]) {
        if case .undefined = value { return (URLPatternCompiler.InitDict(), []) }
        if case .null = value { return (URLPatternCompiler.InitDict(), []) }
        var dict = URLPatternCompiler.InitDict()
        var snapshot: [(String, JSValue)] = []

        func read(_ key: String) throws -> String? {
            let member = try context.property(key, of: value)
            if case .undefined = member { return nil }
            let text = try context.string(member)
            snapshot.append((key, .string(text)))
            return text
        }

        // WebIDL dictionary members are read in lexicographical order.
        dict.baseURL = try read("baseURL")
        dict.hash = try read("hash")
        dict.hostname = try read("hostname")
        dict.password = try read("password")
        dict.pathname = try read("pathname")
        dict.port = try read("port")
        dict.protocol = try read("protocol")
        dict.search = try read("search")
        dict.username = try read("username")
        return (dict, snapshot)
    }

    private static func readOptions(from value: JSValue, in context: JSContext) throws -> Bool {
        switch value {
        case .undefined, .null:
            return false
        case .object:
            return try context.property("ignoreCase", of: value).isTruthy
        default:
            throw JSError.type("URLPattern options must be an object")
        }
    }

    // MARK: - Compilation

    private static func compileRegExp(
        source: String,
        ignoreCase: Bool,
        regExpConstructor: JSObject,
        in context: JSContext
    ) throws -> JSObject {
        let flags = ignoreCase ? "vi" : "v"
        let constructed: JSValue
        do {
            constructed = try context.construct(
                regExpConstructor,
                arguments: [.string(source), .string(flags)]
            )
        } catch let error as JSError {
            if case .budgetExceeded = error { throw error }
            throw JSError.type("Invalid regular expression in URLPattern: \(error.description)")
        } catch {
            // Convert ECMAScript SyntaxError thrown by RegExp constructor to TypeError per spec §3.3.
            throw JSError.type("Invalid regular expression in URLPattern")
        }
        guard case .object(let regExp) = constructed else {
            throw JSError.type("Failed to compile URLPattern regular expression")
        }
        return regExp
    }

    private static func encodingCallback(
        for component: URLPatternCompiler.Component,
        isSpecial: Bool,
        ipv6Hostname: Bool
    ) -> (String) throws -> String {
        switch component {
        case .protocol:
            return { try URLPatternCompiler.encodeProtocolCallback($0) }
        case .username:
            return URLPatternCompiler.canonicalizeUsername
        case .password:
            return URLPatternCompiler.canonicalizePassword
        case .hostname:
            if ipv6Hostname {
                return URLPatternCompiler.encodeIPv6HostnameCallback
            }
            return URLPatternCompiler.encodeHostnameCallback
        case .port:
            return URLPatternCompiler.encodePortCallback
        case .pathname:
            if isSpecial {
                return { URLPatternCompiler.encodePathnameCallback($0, isSpecial: true) }
            }
            return URLPatternCompiler.canonicalizeOpaquePathname
        case .search:
            return { URLPatternCompiler.canonicalizeSearch($0, isSpecial: isSpecial) }
        case .hash:
            return URLPatternCompiler.canonicalizeHash
        }
    }

    private static func options(
        for component: URLPatternCompiler.Component,
        isSpecial: Bool,
        ignoreCase: Bool
    ) -> URLPatternCompiler.Options {
        var result: URLPatternCompiler.Options
        switch component {
        case .hostname:
            result = .hostname
        case .pathname:
            result = isSpecial ? .pathname : .default
        default:
            result = .default
        }
        result.ignoreCase = ignoreCase
        return result
    }

    private static func compileComponent(
        _ component: URLPatternCompiler.Component,
        pattern: String,
        isSpecial: Bool,
        ignoreCase: Bool,
        owner: JSObject,
        slot: JSHostSlot,
        regExpConstructor: JSObject,
        in context: JSContext
    ) throws -> CompiledComponent {
        let opts = options(for: component, isSpecial: isSpecial, ignoreCase: ignoreCase)
        let ipv6 = component == .hostname && URLPatternCompiler.hostnameLooksLikeIPv6(pattern)
        if ipv6, pattern.hasPrefix("["), pattern.hasSuffix("]"),
            !pattern.contains(where: { "*?+{}()\\".contains($0) })
        {
            let normalized = try URLPatternCompiler.canonicalizeIPv6Hostname(pattern)
            let source = "^\(URLPatternCompiler.escapeRegexpString(normalized))$"
            let regExp = try compileRegExp(
                source: source,
                ignoreCase: ignoreCase,
                regExpConstructor: regExpConstructor,
                in: context
            )
            slot[owner] = .object(regExp)
            return CompiledComponent(
                component: component,
                patternString: normalized,
                names: [],
                hasRegExpGroups: false,
                regExpSlot: slot
            )
        }
        let parts = try URLPatternCompiler.parsePatternString(
            pattern,
            options: opts,
            encodingCallback: encodingCallback(for: component, isSpecial: isSpecial, ipv6Hostname: ipv6)
        )
        if component == .protocol, let firstPart = parts.first, firstPart.type == .fixedText,
            let firstScalar = firstPart.value.unicodeScalars.first,
            !URLPatternCompiler.isASCIIAlpha(firstScalar)
        {
            throw URLPatternCompiler.PatternError.invalid("Protocol must start with an ASCII letter")
        }
        let (source, names) = URLPatternCompiler.generateRegExpAndNameList(parts: parts, options: opts)
        let regExp = try compileRegExp(
            source: source,
            ignoreCase: ignoreCase,
            regExpConstructor: regExpConstructor,
            in: context
        )
        slot[owner] = .object(regExp)
        let serialized = URLPatternCompiler.generatePatternString(parts: parts, options: opts)
        let hasRegExp = parts.contains { $0.type == .regexp }
        return CompiledComponent(
            component: component,
            patternString: serialized,
            names: names,
            hasRegExpGroups: hasRegExp,
            regExpSlot: slot
        )
    }

    private static func protocolMatchesSpecialScheme(
        _ pattern: String,
        regExpConstructor: JSObject,
        regExpExec: JSCallback,
        in context: JSContext
    ) throws -> Bool {
        if pattern.isEmpty { return false }
        let lowered = pattern.lowercased()
        if URLPatternCompiler.Component.specialSchemes.contains(lowered) { return true }
        if pattern == "*" { return true }
        let parts = try URLPatternCompiler.parsePatternString(
            pattern,
            options: .default,
            encodingCallback: encodingCallback(for: .protocol, isSpecial: false, ipv6Hostname: false)
        )
        let (source, _) = URLPatternCompiler.generateRegExpAndNameList(parts: parts, options: .default)
        let regExp = try compileRegExp(
            source: source,
            ignoreCase: false,
            regExpConstructor: regExpConstructor,
            in: context
        )
        for scheme in URLPatternCompiler.Component.specialSchemes {
            let match = try context.invokeCallback(
                regExpExec,
                this: .object(regExp),
                arguments: [.string(scheme)]
            )
            if case .object = match { return true }
        }
        return false
    }

    private static func initialize(
        _ owner: JSObject,
        args: [JSValue],
        componentSlots: [URLPatternCompiler.Component: JSHostSlot],
        regExpConstructor: JSObject,
        regExpExec: JSCallback,
        in context: JSContext
    ) throws {
        let inputValue: JSValue = args.count >= 1 ? args[0] : .undefined
        var baseURLString: String?
        var ignoreCase = false

        // WebIDL overload resolution:
        // (URLPatternInput input, USVString baseURL, optional URLPatternOptions options = {})
        // (optional URLPatternInput input = {}, optional URLPatternOptions options = {})
        if args.count >= 3 {
            baseURLString = try context.string(args[1])
            ignoreCase = try readOptions(from: args[2], in: context)
        } else if args.count == 2 {
            if isDictionaryArgument(args[1]) {
                ignoreCase = try readOptions(from: args[1], in: context)
            } else {
                baseURLString = try context.string(args[1])
            }
        }

        let isDictInput = isDictionaryArgument(inputValue)
        var initDict: URLPatternCompiler.InitDict

        if isDictInput {
            if baseURLString != nil {
                throw JSError.type("Cannot pass baseURL argument when input is a URLPatternInit dictionary")
            }
            (initDict, _) = try readInitDict(from: inputValue, in: context)
        } else {
            let inputString = try context.string(inputValue)
            do {
                initDict = try URLPatternCompiler.parseConstructorString(inputString) { proto in
                    (try? protocolMatchesSpecialScheme(
                        proto,
                        regExpConstructor: regExpConstructor,
                        regExpExec: regExpExec,
                        in: context
                    )) ?? false
                }
            } catch let error as URLPatternCompiler.PatternError {
                throw JSError.type(String(describing: error))
            }
            if baseURLString == nil && initDict.protocol == nil {
                throw JSError.type("Relative URLPattern string requires a baseURL")
            }
            if let base = baseURLString {
                guard let parsedBase = URLRecord.parse(base) else {
                    throw JSError.type("Invalid baseURL '\(base)'")
                }
                initDict.baseURL = parsedBase.href
            }
        }

        let processed: URLPatternCompiler.InitDict
        do {
            processed = try URLPatternCompiler.processInit(initDict, type: .pattern)
        } catch let error as URLPatternCompiler.PatternError {
            throw JSError.type(String(describing: error))
        }

        // Fill unspecified components with full wildcard `*`.
        var resolved = processed
        for component in URLPatternCompiler.Component.allCases where resolved[component] == nil {
            resolved[component] = "*"
        }

        let protocolPattern = resolved.protocol ?? "*"
        let isSpecial: Bool
        do {
            isSpecial = try protocolMatchesSpecialScheme(
                protocolPattern,
                regExpConstructor: regExpConstructor,
                regExpExec: regExpExec,
                in: context
            )
        } catch let error as URLPatternCompiler.PatternError {
            throw JSError.type(String(describing: error))
        }

        // Strip default port if protocol matches a specific special scheme with a literal numeric port.
        if let port = resolved.port, !port.isEmpty,
            port.unicodeScalars.allSatisfy(URLPatternCompiler.isASCIIDigit),
            let portNumber = UInt16(port),
            let defaultPort = URLPatternCompiler.Component.defaultPorts[protocolPattern.lowercased()],
            Int(portNumber) == defaultPort
        {
            resolved.port = ""
        }

        var compiled: [CompiledComponent] = []
        compiled.reserveCapacity(URLPatternCompiler.Component.allCases.count)
        do {
            for component in URLPatternCompiler.Component.allCases {
                let pattern = resolved[component] ?? "*"
                compiled.append(
                    try compileComponent(
                        component,
                        pattern: pattern,
                        isSpecial: isSpecial,
                        ignoreCase: ignoreCase,
                        owner: owner,
                        slot: componentSlots[component]!,
                        regExpConstructor: regExpConstructor,
                        in: context
                    )
                )
            }
        } catch let error as URLPatternCompiler.PatternError {
            throw JSError.type(String(describing: error))
        }

        owner.hostState = ScriptURLPattern(components: compiled)
    }

    // MARK: - Matching

    private func match(
        owner: JSObject,
        args: [JSValue],
        regExpExec: JSCallback,
        in context: JSContext
    ) throws -> JSValue? {
        let inputValue: JSValue = args.count >= 1 ? args[0] : .undefined
        var baseURLString: String?
        if args.count >= 2, case .undefined = args[1] {
            baseURLString = nil
        } else if args.count >= 2 {
            baseURLString = try context.string(args[1])
        }

        var inputs: [JSValue] = []
        var componentInputs: [URLPatternCompiler.Component: String] = [:]

        if Self.isDictionaryArgument(inputValue) {
            if baseURLString != nil {
                throw JSError.type("Cannot pass baseURL argument when input is a URLPatternInit dictionary")
            }
            let (initDict, snapshot) = try Self.readInitDict(from: inputValue, in: context)
            let initCopy = try context.makeObject()
            for (key, value) in snapshot {
                initCopy[key] = value
            }
            inputs.append(.object(initCopy))

            let processed: URLPatternCompiler.InitDict
            do {
                processed = try URLPatternCompiler.processInit(initDict, type: .url)
            } catch {
                return nil
            }
            for comp in URLPatternCompiler.Component.allCases {
                componentInputs[comp] = processed[comp] ?? ""
            }
        } else {
            let inputString = try context.string(inputValue)
            inputs.append(.string(inputString))
            var parsedBase: URLRecord?
            if let baseURLString {
                inputs.append(.string(baseURLString))
                guard let base = URLRecord.parse(baseURLString) else { return nil }
                parsedBase = base
            }
            guard let url = URLRecord.parse(inputString, base: parsedBase) else { return nil }
            componentInputs[.protocol] = URLPatternCompiler.stripTrailingColon(url.get(.protocol))
            componentInputs[.username] = url.get(.username)
            componentInputs[.password] = url.get(.password)
            componentInputs[.hostname] = url.get(.hostname)
            componentInputs[.port] = url.get(.port)
            componentInputs[.pathname] = url.get(.pathname)
            componentInputs[.search] = URLPatternCompiler.stripLeadingPrefix(url.get(.search), prefix: "?")
            componentInputs[.hash] = URLPatternCompiler.stripLeadingPrefix(url.get(.hash), prefix: "#")
        }

        let result = try context.makeObject()
        result["inputs"] = try context.makeArray(inputs)

        for entry in components {
            let inputText = componentInputs[entry.component] ?? ""
            guard case .object(let regExp) = entry.regExpSlot[owner] else {
                throw JSError.host("URLPattern internal regular expression missing")
            }
            let matchValue = try context.invokeCallback(
                regExpExec,
                this: .object(regExp),
                arguments: [.string(inputText)]
            )
            guard case .object = matchValue else {
                return nil
            }
            let groups = try context.makeObject()
            for (index, name) in entry.names.enumerated() {
                let capture = try context.property(String(index + 1), of: matchValue)
                if case .string = capture {
                    groups[name] = capture
                } else {
                    groups[name] = .undefined
                }
            }
            let componentResult = try context.makeObject()
            componentResult["input"] = .string(inputText)
            componentResult["groups"] = .object(groups)
            result[entry.component.rawValue] = .object(componentResult)
        }

        return .object(result)
    }

    // MARK: - Installation

    static func install(in context: JSContext) {
        guard case .object(let regExpConstructor) = context.globalObject["RegExp"],
            case .object(let regExpPrototype) = regExpConstructor["prototype"],
            let regExpExecValue = regExpPrototype["exec"],
            case .object(let regExpExecObject) = regExpExecValue
        else {
            return
        }

        var componentSlots: [URLPatternCompiler.Component: JSHostSlot] = [:]
        for component in URLPatternCompiler.Component.allCases {
            componentSlots[component] = JSHostSlot("urlpattern.regexp.\(component.rawValue)")
        }
        let regExpConstructorSlot = JSHostSlot("urlpattern.regExpConstructor")
        let regExpExecSlot = JSHostSlot("urlpattern.regExpExec")

        let iface = context.installHostInterface("URLPattern", length: 0) {
            [weak context, weak regExpConstructor, weak regExpExecObject] object, args in
            guard let context, let regExpConstructor, let regExpExecObject,
                let execCallback = try? context.callback(from: .object(regExpExecObject))
            else {
                throw JSError.host("Context closed")
            }
            try initialize(
                object,
                args: args,
                componentSlots: componentSlots,
                regExpConstructor: regExpConstructor,
                regExpExec: execCallback,
                in: context
            )
        }

        // Keep intrinsic RegExp constructor and exec alive without retaining the context.
        if case .object(let constructor) = iface.prototype["constructor"] {
            regExpConstructorSlot[constructor] = .object(regExpConstructor)
            regExpExecSlot[constructor] = .object(regExpExecObject)
        }

        for component in URLPatternCompiler.Component.allCases {
            iface.getter(component.rawValue) { receiver in
                let (_, pattern) = try require(receiver)
                return .string(pattern.component(component).patternString)
            }
        }

        iface.getter("hasRegExpGroups") { receiver in
            let (_, pattern) = try require(receiver)
            return .boolean(pattern.hasRegExpGroups)
        }

        iface.method("exec", length: 0) { [weak context, weak regExpExecObject] receiver, args in
            let (owner, pattern) = try require(receiver)
            guard let context, let regExpExecObject,
                let execCallback = try? context.callback(from: .object(regExpExecObject))
            else {
                throw JSError.host("Context closed")
            }
            return try pattern.match(owner: owner, args: args, regExpExec: execCallback, in: context) ?? .null
        }

        iface.method("test", length: 0) { [weak context, weak regExpExecObject] receiver, args in
            let (owner, pattern) = try require(receiver)
            guard let context, let regExpExecObject,
                let execCallback = try? context.callback(from: .object(regExpExecObject))
            else {
                throw JSError.host("Context closed")
            }
            return .boolean(
                try pattern.match(owner: owner, args: args, regExpExec: execCallback, in: context) != nil
            )
        }

        // Ensure detached prototype methods retain the intrinsic RegExp.prototype.exec.
        if let execMethod = iface.prototype["exec"], case .object(let execObj) = execMethod {
            regExpExecSlot[execObj] = .object(regExpExecObject)
        }
        if let testMethod = iface.prototype["test"], case .object(let testObj) = testMethod {
            regExpExecSlot[testObj] = .object(regExpExecObject)
        }
    }
}
