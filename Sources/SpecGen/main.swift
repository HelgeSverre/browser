import Foundation

enum SpecGen {
    static func main() {
        do {
            let options = try Options(arguments: Array(CommandLine.arguments.dropFirst()))
            let repositoryRoot = try Repository.root(startingAt: options.repositoryRoot)
            let generator = try Generator(repositoryRoot: repositoryRoot)
            try generator.verifyInputs()

            let outputs = try generator.render()
            if options.checkOnly {
                try generator.verifyGeneratedOutputs(outputs)
            } else {
                try generator.write(outputs)
            }
        } catch {
            FileHandle.standardError.write(Data("SpecGen error: \(error.localizedDescription)\n".utf8))
            Foundation.exit(1)
        }
    }
}

private struct Options {
    let checkOnly: Bool
    let repositoryRoot: URL

    init(arguments: [String]) throws {
        var checkOnly = false
        var repositoryRoot = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        var index = 0

        while index < arguments.count {
            switch arguments[index] {
            case "--check":
                checkOnly = true
            case "--repository-root":
                index += 1
                guard index < arguments.count else {
                    throw SpecGenError.invalidArguments("--repository-root requires a path")
                }
                repositoryRoot = URL(fileURLWithPath: arguments[index])
            case "--help", "-h":
                print("Usage: SpecGen [--check] [--repository-root <path>]")
                Foundation.exit(0)
            default:
                throw SpecGenError.invalidArguments("unknown argument \(arguments[index])")
            }
            index += 1
        }

        self.checkOnly = checkOnly
        self.repositoryRoot = repositoryRoot
    }
}

private enum Repository {
    static func root(startingAt url: URL) throws -> URL {
        let fileManager = FileManager.default
        var candidate = url.standardizedFileURL

        while true {
            if fileManager.fileExists(atPath: candidate.appending(path: "Package.swift").path) {
                return candidate
            }
            let parent = candidate.deletingLastPathComponent()
            guard parent != candidate else {
                throw SpecGenError.repositoryRootNotFound(url.path)
            }
            candidate = parent
        }
    }
}

private struct Generator {
    private let repositoryRoot: URL

    private static let expectedChecksums = [
        NamedColorsGenerator.inputPath: "8811abbb84708bf3e66ef97270c50d7a36517ff1cd5fbaecad75cde087580873",
        "agent/specs/html/entities.json": "d741d877ac77c4194c4ad526b5b4a19aef8dfe411ab840a466891cdbb9f362e6",
        "agent/specs/webref/css.json": "4d384be936c37bc8e6cfa5f64f56ca2bf6069eae3c20d559ec91103a31eac859",
        "agent/specs/webref/dom.idl": "9301a216367ddeb88d8503886a1ab9d6082128c1b24b2f0056bdb7ecc4d15ac2",
        "agent/specs/webref/html.idl": "5c2402ba567043cf86a239166491f8451e9c4a0b33415b022ec4dec1f2271e3d",
        "agent/specs/webref/html-elements.json":
            "56030c8bb725c6009e17ca85ef729aa4cecb9f51926a9ef870f36c5ecb37dfd0",
        "agent/specs/unicode/DerivedCoreProperties-17.0.0.txt":
            "24c7fed1195c482faaefd5c1e7eb821c5ee1fb6de07ecdbaa64b56a99da22c08",
    ]

    init(repositoryRoot: URL) throws {
        self.repositoryRoot = repositoryRoot
    }

    func verifyInputs() throws {
        for path in Self.expectedChecksums.keys.sorted() {
            let input = repositoryRoot.appending(path: path)
            let actual = try SHA256.hexDigest(of: Data(contentsOf: input))
            guard actual == Self.expectedChecksums[path] else {
                throw SpecGenError.inputChecksumMismatch(
                    path: path,
                    expected: Self.expectedChecksums[path]!,
                    actual: actual
                )
            }
        }
    }

    func render() throws -> [String: Data] {
        let entities = try decodeEntities(at: "agent/specs/html/entities.json")
        let css = try decodeCSSDefinitions(at: "agent/specs/webref/css.json")
        let tags = try decodeHTMLTags(at: "agent/specs/webref/html-elements.json")
        let interfaces = try decodeInterfaces(at: [
            "agent/specs/webref/dom.idl", "agent/specs/webref/html.idl",
        ])
        let identifierProperties = try decodeUnicodeIdentifierProperties(
            at: "agent/specs/unicode/DerivedCoreProperties-17.0.0.txt"
        )

        return [
            "Sources/CSS/NamedColors.swift": try NamedColorsGenerator.render(
                in: repositoryRoot,
                names: css.colorNames
            ),
            "Sources/HTML/NamedEntities.swift": try renderNamedEntities(entities).utf8Data(),
            "Sources/CSS/CSSProperty.swift": try renderCSSProperties(css.properties).utf8Data(),
            "Sources/DOM/HTMLTag.swift": try renderHTMLTags(tags, interfaces: interfaces).utf8Data(),
            "Sources/DOM/WebInterface.swift": try renderInterfaces(interfaces).utf8Data(),
            "Sources/JavaScript/UnicodeIdentifierProperties.swift": renderUnicodeIdentifierProperties(
                identifierProperties
            ).utf8Data(),
        ]
    }

    func verifyGeneratedOutputs(_ outputs: [String: Data]) throws {
        for path in outputs.keys.sorted() {
            let actualURL = repositoryRoot.appending(path: path)
            let expected = outputs[path]!
            guard FileManager.default.fileExists(atPath: actualURL.path) else {
                throw SpecGenError.generatedOutputMissing(path)
            }
            let actual = try Data(contentsOf: actualURL)
            guard actual == expected else {
                throw SpecGenError.generatedOutputOutOfDate(path)
            }
        }
    }

    func write(_ outputs: [String: Data]) throws {
        for path in outputs.keys.sorted() {
            let output = repositoryRoot.appending(path: path)
            let content = outputs[path]!
            if FileManager.default.fileExists(atPath: output.path), try Data(contentsOf: output) == content {
                continue
            }
            try FileManager.default.createDirectory(
                at: output.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try content.write(to: output, options: .atomic)
        }
    }

    private func decodeEntities(at path: String) throws -> [String: String] {
        struct Entity: Decodable {
            let characters: String
        }

        let input = try Data(contentsOf: repositoryRoot.appending(path: path))
        let decoded = try JSONDecoder().decode([String: Entity].self, from: input)
        var entities: [String: String] = [:]
        entities.reserveCapacity(decoded.count)

        for (name, entity) in decoded {
            guard name.first == "&" else {
                throw SpecGenError.invalidEntityName(name)
            }
            let normalizedName = String(name.dropFirst())
            guard entities[normalizedName] == nil else {
                throw SpecGenError.duplicateEntityName(normalizedName)
            }
            entities[normalizedName] = entity.characters
        }
        return entities
    }

    private func decodeCSSDefinitions(at path: String) throws -> (
        properties: [String], colorNames: Set<String>
    ) {
        struct CSSDefinitions: Decodable {
            let properties: [CSSPropertyDefinition]
            let types: [TypeDefinition]
        }
        struct TypeDefinition: Decodable {
            let name: String
            let syntax: String?
        }
        struct CSSPropertyDefinition: Decodable {
            let name: String
        }

        let input = try Data(contentsOf: repositoryRoot.appending(path: path))
        let css = try JSONDecoder().decode(CSSDefinitions.self, from: input)
        let names = css.properties.map(\.name)
        guard Set(names).count == names.count else {
            throw SpecGenError.duplicateCSSPropertyName
        }
        let syntax = css.types.first { $0.name == "named-color" }?.syntax ?? ""
        let colors = Set(syntax.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) })
        return (names.sorted(), colors.subtracting(["transparent"]))
    }

    private func decodeHTMLTags(at path: String) throws -> [HTMLTagDefinition] {
        struct ElementDefinitions: Decodable {
            let elements: [HTMLTagDefinition]
        }

        let input = try Data(contentsOf: repositoryRoot.appending(path: path))
        let elements = try JSONDecoder().decode(ElementDefinitions.self, from: input).elements.sorted {
            $0.name < $1.name
        }
        guard Set(elements.map(\.name)).count == elements.count else {
            throw SpecGenError.duplicateHTMLTagName
        }
        return elements
    }

    private func decodeInterfaces(at paths: [String]) throws -> [WebInterfaceDefinition] {
        let expression = try NSRegularExpression(
            pattern:
                #"(?m)^\s*(partial\s+)?interface(?:\s+(mixin))?\s+([A-Za-z_][A-Za-z0-9_]*)\s*(?::\s*([A-Za-z_][A-Za-z0-9_]*))?\s*\{"#
        )
        var definitionsByName: [String: [WebInterfaceDefinition]] = [:]

        for path in paths {
            let source = try String(contentsOf: repositoryRoot.appending(path: path), encoding: .utf8)
            let range = NSRange(source.startIndex..., in: source)
            for match in expression.matches(in: source, range: range) {
                let name = capture(match, in: source, at: 3)
                let inherits = capture(match, in: source, at: 4)
                let isPartial = !capture(match, in: source, at: 1).isEmpty
                let isMixin = !capture(match, in: source, at: 2).isEmpty
                definitionsByName[name, default: []].append(
                    WebInterfaceDefinition(
                        name: name,
                        inherits: inherits.isEmpty ? nil : inherits,
                        isMixin: isMixin,
                        hasPartialDefinition: isPartial
                    )
                )
            }
        }

        return try definitionsByName.keys.sorted().map { name in
            guard let candidates = definitionsByName[name] else {
                preconditionFailure("dictionary key disappeared")
            }
            let canonical = candidates.first(where: { !$0.hasPartialDefinition }) ?? candidates[0]
            let inheritedNames = Set(candidates.compactMap(\.inherits))
            guard inheritedNames.count <= 1 else {
                throw SpecGenError.conflictingInheritance(name)
            }
            guard Set(candidates.map(\.isMixin)).count == 1 else {
                throw SpecGenError.conflictingInterfaceKinds(name)
            }
            return WebInterfaceDefinition(
                name: name,
                inherits: inheritedNames.first ?? canonical.inherits,
                isMixin: canonical.isMixin,
                hasPartialDefinition: candidates.contains(where: \.hasPartialDefinition)
            )
        }
    }

    private func decodeUnicodeIdentifierProperties(at path: String) throws -> UnicodeIdentifierProperties {
        let source = try String(contentsOf: repositoryRoot.appending(path: path), encoding: .utf8)
        guard source.hasPrefix("# DerivedCoreProperties-17.0.0.txt\n") else {
            throw SpecGenError.unexpectedUnicodeDataVersion
        }
        var properties: [String: [ClosedRange<UInt32>]] = [:]
        for rawLine in source.split(whereSeparator: \.isNewline) {
            let fields = rawLine.prefix { $0 != "#" }.split(separator: ";", maxSplits: 1)
            guard fields.count == 2 else { continue }
            let property = fields[1].trimmingCharacters(in: .whitespaces)
            guard property == "ID_Start" || property == "ID_Continue" else { continue }

            let value = fields[0].trimmingCharacters(in: .whitespaces)
            let bounds = value.components(separatedBy: "..")
            guard bounds.count <= 2, let first = UInt32(bounds[0], radix: 16),
                let last = UInt32(bounds[bounds.count - 1], radix: 16), first <= last, last <= 0x10FFFF
            else { throw SpecGenError.invalidUnicodeRange(value) }

            // UCD lines separate categories even when adjacent scalars share this property.
            var range = first...last
            if let previous = properties[property]?.last {
                guard previous.upperBound < first else {
                    throw SpecGenError.overlappingUnicodeRanges(property)
                }
                if previous.upperBound + 1 == first {
                    range = previous.lowerBound...last
                    properties[property]?.removeLast()
                }
            }
            properties[property, default: []].append(range)
        }

        guard let start = properties["ID_Start"], let continuation = properties["ID_Continue"] else {
            throw SpecGenError.missingUnicodeIdentifierProperties
        }
        return UnicodeIdentifierProperties(start: start, continuation: continuation)
    }

    private func capture(_ match: NSTextCheckingResult, in source: String, at index: Int) -> String {
        let range = match.range(at: index)
        guard range.location != NSNotFound, let swiftRange = Range(range, in: source) else {
            return ""
        }
        return String(source[swiftRange])
    }

    private func renderNamedEntities(_ entities: [String: String]) throws -> String {
        let serialized = try JSONSerialization.data(
            withJSONObject: entities,
            options: [.sortedKeys, .withoutEscapingSlashes]
        )
        let source = String(decoding: serialized, as: UTF8.self)
        let delimiter = rawStringDelimiter(for: source)
        return """
            // Generated by SpecGen from agent/specs/html/entities.json. Do not edit.
            import Foundation

            internal enum NamedEntities {
                static let values: [String: String] = {
                    let source = \(delimiter)\"\(source)\"\(delimiter)
                    return try! JSONDecoder().decode([String: String].self, from: Data(source.utf8))
                }()
            }
            """
    }

    private func renderCSSProperties(_ properties: [String]) throws -> String {
        let cases = try enumCases(for: properties, prefix: "css")
        let declarations = zip(properties, cases).map { property, caseName in
            "    case \(caseName) = \"\(property)\""
        }.joined(separator: "\n")

        return """
            // Generated by SpecGen from agent/specs/webref/css.json. Do not edit.

            /// A canonical CSS property name from the pinned Webref snapshot.
            public enum CSSProperty: String, CaseIterable, Sendable {
            \(declarations)

                public init?(cssName: String) {
                    self.init(rawValue: cssName)
                }

                public var cssName: String {
                    rawValue
                }
            }
            """
    }

    private func renderHTMLTags(_ tags: [HTMLTagDefinition], interfaces: [WebInterfaceDefinition]) throws
        -> String
    {
        let knownInterfaces = Set(interfaces.map(\.name))
        for tag in tags where !knownInterfaces.contains(tag.interface) {
            throw SpecGenError.unknownElementInterface(tag: tag.name, interface: tag.interface)
        }

        let cases = try enumCases(for: tags.map(\.name), prefix: "tag")
        let declarations = zip(tags, cases).map { tag, caseName in
            "    case \(caseName) = \"\(tag.name)\""
        }.joined(separator: "\n")
        let interfaceCases = zip(tags, cases).map { tag, caseName in
            "        case .\(caseName): .\(enumCase(for: tag.interface, prefix: "web"))"
        }.joined(separator: "\n")

        return """
            // Generated by SpecGen from agent/specs/webref/html-elements.json. Do not edit.

            /// An HTML element name defined by the pinned HTML Standard extract.
            public enum HTMLTag: String, CaseIterable, Sendable {
            \(declarations)

                /// The Web IDL interface associated with this element in Webref.
                public var webInterface: WebInterface {
                    switch self {
            \(interfaceCases)
                    }
                }
            }
            """
    }

    private func renderInterfaces(_ interfaces: [WebInterfaceDefinition]) throws -> String {
        let names = interfaces.map(\.name)
        let cases = try enumCases(for: names, prefix: "web")
        let declarations = zip(names, cases).map { name, caseName in
            "    case \(caseName) = \"\(name)\""
        }.joined(separator: "\n")
        let metadata = zip(interfaces, cases).map { interface, caseName in
            let inheritance = interface.inherits.map { "\"\($0)\"" } ?? "nil"
            return
                "        case .\(caseName): WebInterfaceMetadata(inherits: \(inheritance), isMixin: \(interface.isMixin), hasPartialDefinition: \(interface.hasPartialDefinition))"
        }.joined(separator: "\n")

        return """
            // Generated by SpecGen from agent/specs/webref/{dom,html}.idl. Do not edit.

            /// Metadata retained from the pinned DOM and HTML Web IDL extracts.
            public struct WebInterfaceMetadata: Hashable, Sendable {
                /// The inherited interface name as written by Web IDL. It may be
                /// declared by a specification outside this pinned inventory.
                public let inherits: String?
                public let isMixin: Bool
                public let hasPartialDefinition: Bool

                public init(inherits: String?, isMixin: Bool, hasPartialDefinition: Bool) {
                    self.inherits = inherits
                    self.isMixin = isMixin
                    self.hasPartialDefinition = hasPartialDefinition
                }
            }

            /// A Web IDL interface or interface mixin declared by the pinned DOM and HTML extracts.
            public enum WebInterface: String, CaseIterable, Sendable {
            \(declarations)

                public var metadata: WebInterfaceMetadata {
                    switch self {
            \(metadata)
                    }
                }
            }
            """
    }

    private func renderUnicodeIdentifierProperties(_ properties: UnicodeIdentifierProperties) -> String {
        let startRanges = renderScalarRanges(properties.start)
        let continueRanges = renderScalarRanges(properties.continuation)
        return """
            // Generated by SpecGen from Unicode 17.0.0 DerivedCoreProperties.txt. Do not edit.

            /// ECMAScript identifier properties pinned to Unicode 17.0.0.
            ///
            /// ECMAScript additionally permits `$`, `_`, U+200C and U+200D in the
            /// positions prescribed by its lexical grammar. The lexer applies those
            /// grammar additions around this Unicode data.
            enum UnicodeIdentifierProperties {
                private static let startRanges: [UInt32] = [
            \(startRanges)
                ]

                private static let continueRanges: [UInt32] = [
            \(continueRanges)
                ]

                static func isIdentifierStart(_ scalar: UInt32) -> Bool {
                    contains(scalar, in: startRanges)
                }

                static func isIdentifierContinue(_ scalar: UInt32) -> Bool {
                    contains(scalar, in: continueRanges)
                }

                private static func contains(_ scalar: UInt32, in ranges: [UInt32]) -> Bool {
                    var lower = 0
                    var upper = ranges.count / 2
                    while lower < upper {
                        let middle = lower + (upper - lower) / 2
                        let start = ranges[middle * 2]
                        let end = ranges[middle * 2 + 1]
                        if scalar < start {
                            upper = middle
                        } else if scalar > end {
                            lower = middle + 1
                        } else {
                            return true
                        }
                    }
                    return false
                }
            }
            """
    }

    private func renderScalarRanges(_ ranges: [ClosedRange<UInt32>]) -> String {
        stride(from: 0, to: ranges.count, by: 4).map { start in
            let values = ranges[start...].prefix(4).flatMap { [$0.lowerBound, $0.upperBound] }
            return "        "
                + values.map { "0x" + String($0, radix: 16, uppercase: true) }
                .joined(separator: ", ") + ","
        }.joined(separator: "\n")
    }

    private func enumCases(for names: [String], prefix: String) throws -> [String] {
        var used: Set<String> = []
        return try names.map { name in
            let caseName = enumCase(for: name, prefix: prefix)
            guard used.insert(caseName).inserted else {
                throw SpecGenError.enumCaseCollision(caseName)
            }
            return caseName
        }
    }

    private func enumCase(for name: String, prefix: String) -> String {
        let words = name.split { !$0.isASCII || !$0.isLetter && !$0.isNumber }
        let identifier = words.map { word -> String in
            let text = String(word)
            return text.prefix(1).uppercased() + text.dropFirst()
        }.joined()
        return prefix + identifier
    }

    private func rawStringDelimiter(for source: String) -> String {
        var hashes = "#"
        while source.contains("\"\(hashes)") {
            hashes.append("#")
        }
        return hashes
    }
}

private struct HTMLTagDefinition: Decodable {
    let name: String
    let interface: String
}

private struct WebInterfaceDefinition {
    let name: String
    let inherits: String?
    let isMixin: Bool
    let hasPartialDefinition: Bool
}

private struct UnicodeIdentifierProperties {
    let start: [ClosedRange<UInt32>]
    let continuation: [ClosedRange<UInt32>]
}

private enum SpecGenError: LocalizedError {
    case invalidArguments(String)
    case repositoryRootNotFound(String)
    case inputChecksumMismatch(path: String, expected: String, actual: String)
    case generatedOutputMissing(String)
    case generatedOutputOutOfDate(String)
    case invalidEntityName(String)
    case duplicateEntityName(String)
    case duplicateCSSPropertyName
    case duplicateHTMLTagName
    case conflictingInheritance(String)
    case conflictingInterfaceKinds(String)
    case unknownElementInterface(tag: String, interface: String)
    case enumCaseCollision(String)
    case unexpectedUnicodeDataVersion
    case invalidUnicodeRange(String)
    case overlappingUnicodeRanges(String)
    case missingUnicodeIdentifierProperties

    var errorDescription: String? {
        switch self {
        case .invalidArguments(let message): message
        case .repositoryRootNotFound(let path): "could not locate Package.swift above \(path)"
        case .inputChecksumMismatch(let path, let expected, let actual):
            "checksum mismatch for \(path). Expected \(expected), got \(actual)"
        case .generatedOutputMissing(let path): "generated output is missing: \(path)"
        case .generatedOutputOutOfDate(let path): "generated output is stale: \(path). Run swift run SpecGen"
        case .invalidEntityName(let name): "entity key does not begin with &: \(name)"
        case .duplicateEntityName(let name): "duplicate normalized entity name: \(name)"
        case .duplicateCSSPropertyName: "Webref CSS properties contain a duplicate name"
        case .duplicateHTMLTagName: "Webref HTML elements contain a duplicate name"
        case .conflictingInheritance(let name): "Web IDL interface \(name) has conflicting inheritance"
        case .conflictingInterfaceKinds(let name):
            "Web IDL interface \(name) is both an interface and a mixin"
        case .unknownElementInterface(let tag, let interface):
            "HTML tag \(tag) references unknown interface \(interface)"
        case .enumCaseCollision(let name): "generated Swift enum case collision: \(name)"
        case .unexpectedUnicodeDataVersion: "Unicode data is not the pinned 17.0.0 DerivedCoreProperties file"
        case .invalidUnicodeRange(let range): "invalid Unicode scalar range: \(range)"
        case .overlappingUnicodeRanges(let property): "overlapping \(property) ranges in Unicode data"
        case .missingUnicodeIdentifierProperties: "Unicode data contains no ID_Start or ID_Continue ranges"
        }
    }
}

extension String {
    fileprivate func utf8Data() -> Data {
        Data((self + "\n").utf8)
    }
}

private enum SHA256 {
    private static let initialState: [UInt32] = [
        0x6A09_E667, 0xBB67_AE85, 0x3C6E_F372, 0xA54F_F53A,
        0x510E_527F, 0x9B05_688C, 0x1F83_D9AB, 0x5BE0_CD19,
    ]

    private static let constants: [UInt32] = [
        0x428A_2F98, 0x7137_4491, 0xB5C0_FBCF, 0xE9B5_DBA5, 0x3956_C25B, 0x59F1_11F1, 0x923F_82A4,
        0xAB1C_5ED5,
        0xD807_AA98, 0x1283_5B01, 0x2431_85BE, 0x550C_7DC3, 0x72BE_5D74, 0x80DE_B1FE, 0x9BDC_06A7,
        0xC19B_F174,
        0xE49B_69C1, 0xEFBE_4786, 0x0FC1_9DC6, 0x240C_A1CC, 0x2DE9_2C6F, 0x4A74_84AA, 0x5CB0_A9DC,
        0x76F9_88DA,
        0x983E_5152, 0xA831_C66D, 0xB003_27C8, 0xBF59_7FC7, 0xC6E0_0BF3, 0xD5A7_9147, 0x06CA_6351,
        0x1429_2967,
        0x27B7_0A85, 0x2E1B_2138, 0x4D2C_6DFC, 0x5338_0D13, 0x650A_7354, 0x766A_0ABB, 0x81C2_C92E,
        0x9272_2C85,
        0xA2BF_E8A1, 0xA81A_664B, 0xC24B_8B70, 0xC76C_51A3, 0xD192_E819, 0xD699_0624, 0xF40E_3585,
        0x106A_A070,
        0x19A4_C116, 0x1E37_6C08, 0x2748_774C, 0x34B0_BCB5, 0x391C_0CB3, 0x4ED8_AA4A, 0x5B9C_CA4F,
        0x682E_6FF3,
        0x748F_82EE, 0x78A5_636F, 0x84C8_7814, 0x8CC7_0208, 0x90BE_FFFA, 0xA450_6CEB, 0xBEF9_A3F7,
        0xC671_78F2,
    ]

    static func hexDigest(of input: Data) throws -> String {
        var bytes = Array(input)
        let bitLength = UInt64(bytes.count).multipliedReportingOverflow(by: 8)
        guard !bitLength.overflow else {
            throw SpecGenError.invalidArguments("input is too large to hash")
        }
        bytes.append(0x80)
        while bytes.count % 64 != 56 {
            bytes.append(0)
        }
        bytes.append(contentsOf: withUnsafeBytes(of: bitLength.partialValue.bigEndian, Array.init))

        var state = initialState
        for offset in stride(from: 0, to: bytes.count, by: 64) {
            var schedule = Array(repeating: UInt32.zero, count: 64)
            for index in 0..<16 {
                let start = offset + index * 4
                schedule[index] =
                    UInt32(bytes[start]) << 24 | UInt32(bytes[start + 1]) << 16 | UInt32(bytes[start + 2])
                    << 8 | UInt32(bytes[start + 3])
            }
            for index in 16..<64 {
                let s0 =
                    schedule[index - 15].rotatedRight(by: 7) ^ schedule[index - 15].rotatedRight(by: 18)
                    ^ (schedule[index - 15] >> 3)
                let s1 =
                    schedule[index - 2].rotatedRight(by: 17) ^ schedule[index - 2].rotatedRight(by: 19)
                    ^ (schedule[index - 2] >> 10)
                schedule[index] = schedule[index - 16] &+ s0 &+ schedule[index - 7] &+ s1
            }

            var a = state[0]
            var b = state[1]
            var c = state[2]
            var d = state[3]
            var e = state[4]
            var f = state[5]
            var g = state[6]
            var h = state[7]

            for index in 0..<64 {
                let sum1 = e.rotatedRight(by: 6) ^ e.rotatedRight(by: 11) ^ e.rotatedRight(by: 25)
                let choose = (e & f) ^ (~e & g)
                let temporary1 = h &+ sum1 &+ choose &+ constants[index] &+ schedule[index]
                let sum0 = a.rotatedRight(by: 2) ^ a.rotatedRight(by: 13) ^ a.rotatedRight(by: 22)
                let majority = (a & b) ^ (a & c) ^ (b & c)
                let temporary2 = sum0 &+ majority

                h = g
                g = f
                f = e
                e = d &+ temporary1
                d = c
                c = b
                b = a
                a = temporary1 &+ temporary2
            }

            state[0] &+= a
            state[1] &+= b
            state[2] &+= c
            state[3] &+= d
            state[4] &+= e
            state[5] &+= f
            state[6] &+= g
            state[7] &+= h
        }

        return state.map { String(format: "%08x", $0) }.joined()
    }
}

extension UInt32 {
    fileprivate func rotatedRight(by amount: UInt32) -> UInt32 {
        (self >> amount) | (self << (32 - amount))
    }
}

SpecGen.main()
