import Foundation

/// The prelude of one valid `@import` statement (CSS Cascade 5 §2).
package struct StyleSheetImport: Sendable {
    /// The specified URL, relative to the importing sheet.
    package let url: String
    /// The target cascade layer. An empty name is an anonymous layer.
    package let layer: String?
    /// The text between the parentheses of `supports()`.
    package let supportsText: String?
    /// A false `supports()` condition prevents the fetch and hides the layer.
    package let isSupported: Bool
    let media: String

    /// Parses the text after the `@import` keyword.
    init?(_ prelude: String) {
        let source = prelude.trimmingCSSWhitespace()
        guard let first = source.first else { return nil }
        let address: (value: String, end: String.Index)?
        if first == "\"" || first == "'" {
            address = quotedString(in: source, from: source.startIndex)
        } else {
            // A keyword needs a separator before a URL function.
            guard prelude.first.map(isCSSWhitespace) == true else { return nil }
            address = parseURLFunction(source, from: source.startIndex)
        }
        guard let address else { return nil }
        url = address.value

        var rest = source[address.end...].trimmingCSSWhitespace()
        var layer: String?
        if String(rest.prefix(5)).asciiLowercased == "layer" {
            let end = rest.index(rest.startIndex, offsetBy: 5)
            if end == rest.endIndex || isCSSWhitespace(rest[end]) {
                layer = ""
                rest = rest[end...].trimmingCSSWhitespace()
            } else if rest[end] == "(", let close = matchingParen(in: rest, from: end) {
                // An invalid name stays in the media query list, which it makes false.
                let name = rest[rest.index(after: end)..<close].trimmingCSSWhitespace()
                if LayerRegistry.validName(name) {
                    layer = name
                    rest = rest[rest.index(after: close)...].trimmingCSSWhitespace()
                }
            }
        }
        self.layer = layer

        var supportsText: String?
        if String(rest.prefix(9)).asciiLowercased == "supports(" {
            let open = rest.index(rest.startIndex, offsetBy: 8)
            if let close = matchingParen(in: rest, from: open) {
                supportsText = rest[rest.index(after: open)..<close].trimmingCSSWhitespace()
                rest = rest[rest.index(after: close)...].trimmingCSSWhitespace()
            }
        }
        self.supportsText = supportsText
        isSupported = supportsText.map(StyleSheet.supports) ?? true
        media = rest
    }

    /// CSSOM §6.4.4. The media list of the rule can differ from the parsed one.
    func cssText(media: String) -> String {
        var parts = ["@import", "url(\(serializedCSSString(url)))"]
        if let layer { parts.append(layer.isEmpty ? "layer" : "layer(\(layer))") }
        if let supportsText { parts.append("supports(\(supportsText))") }
        if !media.isEmpty { parts.append(media) }
        return parts.joined(separator: " ") + ";"
    }
}

/// The statements of a sheet through its last valid `@import`. Only `@charset`
/// and `@layer` statements can precede the first import. Any other valid rule,
/// including a layer statement between two imports, ends the region. Rules
/// that a parser ignores as invalid do not.
package struct ImportPrelude: Sendable {
    enum Statement: Sendable {
        case layers([String])
        case sheet(StyleSheetImport)
    }

    private(set) var statements: [Statement] = []
    package private(set) var imports: [StyleSheetImport] = []
    /// True when the sheet may contain an `!important` `revert-layer` declaration,
    /// directly or through substitution or escaping.
    let mayRevertLayer: Bool

    /// The number of `@layer` statements before the first import.
    var leadingLayerCount: Int {
        statements.prefix { if case .layers = $0 { true } else { false } }.count
    }

    private static let blockRules: Set<String> = [
        "-webkit-keyframes", "container", "counter-style", "font-face", "font-feature-values",
        "font-palette-values", "function", "keyframes", "layer", "media", "page", "position-try",
        "property", "scope", "starting-style", "supports", "view-transition",
    ]

    /// Returns whether `css` contains at least one valid `@import` statement in its import prelude.
    /// Fast-rejects sheets without `@import` and skips `mayRevertLayer` scanning.
    package static func hasImports(in css: String) -> Bool {
        let rawBytes = css[...].utf8
        guard rawBytes.contains(0x40), containsASCIICaseInsensitive(rawBytes, "@import") else {
            return false
        }
        return !ImportPrelude(css: css, checkMayRevertLayer: false).imports.isEmpty
    }

    package init(css: String) {
        self.init(css: css, checkMayRevertLayer: true)
    }

    private init(css: String, checkMayRevertLayer: Bool) {
        let source = CSSInput.preprocess(css)[...]
        // A CSS `!important` declaration requires an unescaped `!`.
        if checkMayRevertLayer, source.utf8.contains(0x21) {
            let bytes = source.utf8
            mayRevertLayer =
                bytes.contains(0x5C)
                || containsASCIICaseInsensitive(bytes, "revert-layer")
                || containsASCIICaseInsensitive(bytes, "var(")
                || containsASCIICaseInsensitive(bytes, "env(")
        } else {
            mayRevertLayer = false
        }
        var index = source.startIndex
        var layers: [Statement] = []
        while index < source.endIndex {
            let boundary = CSSComponentScanner.ruleBoundary(in: source, from: index)
            let prelude = CSSParser.topLevelPrelude(source[index..<(boundary ?? source.endIndex)])
            let block = boundary.flatMap { source.utf8[$0] == 0x7B ? $0 : nil }
            guard prelude.utf8.first == 0x40 else {
                if block != nil, !Selector.startsWithCustomProperty(prelude), !Selector.list(prelude).isEmpty
                {
                    return
                }
                // An invalid qualified rule extends through its block.
                guard let boundary, let open = block ?? nextBlockBoundary(in: source, from: boundary),
                    let next = Self.end(ofBlock: open, in: source)
                else { return }
                index = next
                continue
            }
            let name = prelude.dropFirst().prefix {
                $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || !$0.isASCII
            }
            let keyword = String(name).asciiLowercased
            if let block {
                guard !Self.blockRules.contains(keyword), let next = Self.end(ofBlock: block, in: source)
                else { return }
                index = next
                continue
            }
            // The end of the sheet also completes a statement.
            let next = boundary.map { source.index(after: $0) } ?? source.endIndex
            let value = String(prelude[name.endIndex...])
            switch keyword {
            case "import":
                guard let rule = StyleSheetImport(value) else { break }
                statements += layers
                statements.append(.sheet(rule))
                imports.append(rule)
                layers.removeAll()
            case "layer":
                guard let names = CSSParser.layerNames(value) else { break }
                guard statements.isEmpty else { return }
                layers.append(.layers(names))
            case "namespace": return
            default: break
            }
            index = next
        }
    }

    private static func end(ofBlock open: String.Index, in source: Substring) -> String.Index? {
        CSSComponentScanner.matching(in: source, from: open, open: 0x7B, close: 0x7D)
            .map { source.index(after: $0) }
    }
}
