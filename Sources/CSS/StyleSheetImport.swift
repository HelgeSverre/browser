import Foundation

/// The prelude of one valid `@import` statement (CSS Cascade 5 §2).
package struct StyleSheetImport: Sendable {
    /// The specified URL, relative to the importing sheet.
    package let url: String
    /// The target cascade layer. An empty name is an anonymous layer.
    let layer: String?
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

        var isSupported = true
        if String(rest.prefix(9)).asciiLowercased == "supports(" {
            let open = rest.index(rest.startIndex, offsetBy: 8)
            if let close = matchingParen(in: rest, from: open) {
                isSupported = StyleSheet.supports(String(rest[rest.index(after: open)..<close]))
                rest = rest[rest.index(after: close)...].trimmingCSSWhitespace()
            }
        }
        self.isSupported = isSupported
        media = rest
    }
}

/// The start of a sheet through its last valid `@import`. Only `@charset` and
/// `@layer` statements can precede the first import. Any other valid rule,
/// including a layer statement between two imports, ends the region. Rules
/// that a parser ignores as invalid do not.
struct ImportPrelude {
    enum Statement {
        case layers([String])
        case sheet(StyleSheetImport)
    }

    private(set) var statements: [Statement] = []
    /// The start of the source when it has no valid import.
    private(set) var end: String.Index

    var imports: [StyleSheetImport] {
        statements.compactMap { if case .sheet(let rule) = $0 { rule } else { nil } }
    }

    private static let blockRules: Set<String> = [
        "-webkit-keyframes", "container", "counter-style", "font-face", "font-feature-values",
        "font-palette-values", "function", "keyframes", "layer", "media", "page", "position-try",
        "property", "scope", "starting-style", "supports", "view-transition",
    ]

    init(_ source: Substring) {
        end = source.startIndex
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
                layers.removeAll()
                end = next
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

extension StyleSheet {
    /// The imports a loader needs to supply, in order, to `parseAuthorSheet`.
    package static func imports(in css: String) -> [StyleSheetImport] {
        ImportPrelude(CSSInput.preprocess(css)[...]).imports
    }

    /// The source text of the imports and the layer statements before them.
    /// CSSOM edits replace only the rules that follow.
    package static func importPrelude(of css: String) -> String {
        let source = CSSInput.preprocess(css)
        let text = source[..<ImportPrelude(source[...]).end]
        return text.isEmpty || text.hasSuffix(";") ? String(text) : text + ";"
    }
}
