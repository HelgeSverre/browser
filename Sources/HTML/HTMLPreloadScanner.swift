import DOM

/// Lightweight streaming HTML scanner that discovers subresource URLs ahead of
/// blocking scripts without building a DOM tree.
///
/// Reuses `Tokenizer` so comments, quoted/unquoted attributes, character
/// references, raw-text elements (`<textarea>`, `<title>`, `<style>`,
/// `<script>`, `<xmp>`, `<iframe>`, `<noembed>`, `<noframes>`, `<plaintext>`),
/// and `<noscript>` (when scripting is enabled) follow HTML tokenization rules.
package struct HTMLPreloadScanner {
    package enum Entry: Equatable, Sendable {
        case base(href: String)
        case meta(name: String?, httpEquiv: String?, content: String?, inHead: Bool)
        case styleSheet(Link)
        case preload(Preload)
        case classicScript(Script)
        case moduleScript(Script)
        case image(Image)
    }

    package struct Link: Equatable, Sendable {
        package let href: String
        package let type: String?
        package let media: String?
        package let crossorigin: String?
        package let referrerPolicy: String?
        package let integrity: String
        package let nonce: String?
        package let disabled: Bool
        package let isAlternate: Bool
    }

    package struct Preload: Equatable, Sendable {
        package let href: String?
        package let destination: String
        package let type: String?
        package let media: String?
        package let crossorigin: String?
        package let referrerPolicy: String?
        package let integrity: String
        package let nonce: String?
        package let imageSrcSet: String?
        package let imageSizes: String?
    }

    package struct Script: Equatable, Sendable {
        package let src: String
        package let crossorigin: String?
        package let referrerPolicy: String?
        package let integrity: String
        package let nonce: String?
        package let isAsync: Bool
        package let isDeferred: Bool
        package let isNoModule: Bool
    }

    package struct PictureSource: Equatable, Sendable {
        package let srcset: String
        package let sizes: String?
        package let type: String?
        package let media: String?
    }

    package struct Image: Equatable, Sendable {
        package let src: String?
        package let srcset: String?
        package let sizes: String?
        package let sources: [PictureSource]
        package let crossorigin: String?
        package let referrerPolicy: String?
        package let isLazy: Bool
    }

    private struct TemplateFrame {
        let isInert: Bool
    }

    private static let headElements: Set<String> = [
        "base", "basefont", "bgsound", "html", "head", "link", "meta", "noframes", "noscript",
        "script", "style", "template", "title",
    ]

    private static let javaScriptTypes: Set<String> = [
        "application/ecmascript", "application/javascript", "application/x-ecmascript",
        "application/x-javascript", "text/ecmascript", "text/javascript", "text/javascript1.0",
        "text/javascript1.1", "text/javascript1.2", "text/javascript1.3", "text/javascript1.4",
        "text/javascript1.5", "text/jscript", "text/livescript", "text/x-ecmascript",
        "text/x-javascript",
    ]

    private static let supportedPreloadDestinations: Set<String> = [
        "font", "image", "script", "style",
    ]

    private var tokenizer: Tokenizer
    private let allowDeclarativeShadowRoots: Bool
    private var templateStack: [TemplateFrame] = []
    private var inertTemplateDepth = 0
    private var foreignStack: [String] = []
    private var pictureSourcesStack: [[PictureSource]] = []
    private var inHead = true
    private var seenBaseHref = false

    package init(scriptingEnabled: Bool = true, allowDeclarativeShadowRoots: Bool = true) {
        self.tokenizer = Tokenizer("", scriptingEnabled: scriptingEnabled)
        self.allowDeclarativeShadowRoots = allowDeclarativeShadowRoots
    }

    package static func scan(
        _ source: String,
        scriptingEnabled: Bool = true,
        allowDeclarativeShadowRoots: Bool = true
    ) -> [Entry] {
        var scanner = Self(
            scriptingEnabled: scriptingEnabled,
            allowDeclarativeShadowRoots: allowDeclarativeShadowRoots
        )
        return scanner.scan(source, final: true)
    }

    package mutating func scan(_ chunk: String, final: Bool = false) -> [Entry] {
        var entries: [Entry] = []
        var stream = tokenizer
        stream.scanChunk(chunk, final: final) { token in
            consume(token, into: &entries)
        }
        tokenizer = stream
        return entries
    }

    private mutating func consume(_ token: Token, into entries: inout [Entry]) {
        switch token {
        case .startTag(let name, let attributes, let selfClosing, _):
            handleStartTag(name, attributes: attributes, selfClosing: selfClosing, into: &entries)
        case .endTag(let name):
            handleEndTag(name)
        case .doctype, .text, .comment:
            break
        }
    }

    private mutating func handleStartTag(
        _ name: String,
        attributes: AttributeList,
        selfClosing: Bool,
        into entries: inout [Entry]
    ) {
        if !foreignStack.isEmpty {
            if !selfClosing, name == "svg" || name == "math" {
                foreignStack.append(name)
            }
            return
        }

        if name == "template" {
            let mode = attributes["shadowrootmode"]?.asciiLowercased
            let isShadowRoot =
                allowDeclarativeShadowRoots && (mode == "open" || mode == "closed")
                && inertTemplateDepth == 0
            if !selfClosing {
                let isInert = !isShadowRoot
                templateStack.append(TemplateFrame(isInert: isInert))
                if isInert { inertTemplateDepth += 1 }
            }
            return
        }

        guard inertTemplateDepth == 0 else { return }

        if name == "svg" || name == "math" {
            if inHead && templateStack.isEmpty { inHead = false }
            if !selfClosing { foreignStack.append(name) }
            return
        }

        if templateStack.isEmpty {
            if name == "body" {
                inHead = false
                return
            }
            if inHead && !Self.headElements.contains(name) {
                inHead = false
            }
        }

        switch name {
        case "base":
            if !seenBaseHref, let href = attributes["href"] {
                seenBaseHref = true
                entries.append(.base(href: href))
            }

        case "meta":
            let metaName = attributes["name"]
            let httpEquiv = attributes["http-equiv"]
            let content = attributes["content"]
            if metaName != nil || httpEquiv != nil {
                entries.append(
                    .meta(
                        name: metaName,
                        httpEquiv: httpEquiv,
                        content: content,
                        inHead: inHead && templateStack.isEmpty
                    )
                )
            }

        case "link":
            emitLink(attributes, into: &entries)

        case "script":
            emitScript(attributes, into: &entries)

        case "picture":
            if !selfClosing {
                pictureSourcesStack.append([])
            }

        case "source":
            if !pictureSourcesStack.isEmpty, let srcset = attributes["srcset"] {
                let source = PictureSource(
                    srcset: srcset,
                    sizes: attributes["sizes"],
                    type: attributes["type"],
                    media: attributes["media"]
                )
                pictureSourcesStack[pictureSourcesStack.count - 1].append(source)
            }

        case "img":
            emitImage(attributes, into: &entries)

        default:
            break
        }
    }

    private mutating func handleEndTag(_ name: String) {
        if !foreignStack.isEmpty {
            if let index = foreignStack.lastIndex(of: name) {
                foreignStack.removeSubrange(index...)
            }
            return
        }
        if name == "template" {
            guard let frame = templateStack.popLast() else { return }
            if frame.isInert { inertTemplateDepth -= 1 }
            return
        }
        guard inertTemplateDepth == 0 else { return }
        if name == "head", templateStack.isEmpty {
            inHead = false
        } else if name == "picture", !pictureSourcesStack.isEmpty {
            pictureSourcesStack.removeLast()
        }
    }

    private func emitLink(_ attributes: AttributeList, into entries: inout [Entry]) {
        guard let rel = attributes["rel"] else { return }
        let tokens = rel.asciiLowercased.split { Self.isASCIIWhitespace($0) }
        let nonce = Self.policyNonce(in: attributes)
        let crossorigin = attributes["crossorigin"]
        let referrerPolicy = attributes["referrerpolicy"]
        let integrity = attributes["integrity"] ?? ""
        let media = attributes["media"]
        let type = attributes["type"]

        if tokens.contains("stylesheet") {
            let disabled = attributes["disabled"] != nil
            let isAlternate = tokens.contains("alternate")
            guard !disabled, !isAlternate,
                let href = attributes["href"], !Self.isBlank(href)
            else { return }
            if let type, !type.isEmpty, type.asciiLowercased != "text/css" { return }
            entries.append(
                .styleSheet(
                    Link(
                        href: href,
                        type: type,
                        media: media,
                        crossorigin: crossorigin,
                        referrerPolicy: referrerPolicy,
                        integrity: integrity,
                        nonce: nonce,
                        disabled: disabled,
                        isAlternate: isAlternate
                    )
                )
            )
            return
        }

        if tokens.contains("preload") {
            guard let destination = attributes["as"]?.asciiLowercased,
                Self.supportedPreloadDestinations.contains(destination)
            else { return }
            let href = attributes["href"].flatMap { Self.isBlank($0) ? nil : $0 }
            let imageSrcSet = attributes["imagesrcset"].flatMap { Self.isBlank($0) ? nil : $0 }
            if destination == "image" {
                guard href != nil || imageSrcSet != nil else { return }
            } else {
                guard href != nil else { return }
            }
            entries.append(
                .preload(
                    Preload(
                        href: href,
                        destination: destination,
                        type: type,
                        media: media,
                        crossorigin: crossorigin,
                        referrerPolicy: referrerPolicy,
                        integrity: integrity,
                        nonce: nonce,
                        imageSrcSet: imageSrcSet,
                        imageSizes: attributes["imagesizes"]
                    )
                )
            )
        }
    }

    private func emitScript(_ attributes: AttributeList, into entries: inout [Entry]) {
        guard let src = attributes["src"], !src.isEmpty else { return }
        let language = attributes["language"] ?? ""
        let rawType =
            (attributes["type"] ?? (language.isEmpty ? "" : "text/" + language)).asciiLowercased
        let trimmedType = Self.trimASCIIWhitespace(rawType)
        let isModule = rawType == "module"
        if !isModule {
            if rawType == "importmap" { return }
            if !rawType.isEmpty, !Self.javaScriptTypes.contains(trimmedType) { return }
            if attributes["nomodule"] != nil { return }
            if let target = attributes["for"], let event = attributes["event"] {
                let normalizedTarget = Self.trimASCIIWhitespace(target.asciiLowercased)
                let normalizedEvent = Self.trimASCIIWhitespace(event.asciiLowercased)
                guard normalizedTarget == "window",
                    normalizedEvent == "onload" || normalizedEvent == "onload()"
                else { return }
            }
        }
        let script = Script(
            src: src,
            crossorigin: attributes["crossorigin"],
            referrerPolicy: attributes["referrerpolicy"],
            integrity: attributes["integrity"] ?? "",
            nonce: Self.policyNonce(in: attributes),
            isAsync: attributes["async"] != nil,
            isDeferred: attributes["defer"] != nil,
            isNoModule: attributes["nomodule"] != nil
        )
        entries.append(isModule ? .moduleScript(script) : .classicScript(script))
    }

    private func emitImage(_ attributes: AttributeList, into entries: inout [Entry]) {
        let src = attributes["src"].flatMap { $0.isEmpty ? nil : $0 }
        let srcset = attributes["srcset"].flatMap { Self.isBlank($0) ? nil : $0 }
        let sources = pictureSourcesStack.last ?? []
        guard src != nil || srcset != nil || !sources.isEmpty else { return }
        let isLazy = attributes["loading"]?.asciiLowercased == "lazy"
        entries.append(
            .image(
                Image(
                    src: src,
                    srcset: srcset,
                    sizes: attributes["sizes"],
                    sources: sources,
                    crossorigin: attributes["crossorigin"],
                    referrerPolicy: attributes["referrerpolicy"],
                    isLazy: isLazy
                )
            )
        )
    }

    /// Mirrors CSP §6.7.3.1 dangling-markup nonce protection in `Node.policyNonce`.
    private static func policyNonce(in attributes: AttributeList) -> String? {
        guard let nonce = attributes["nonce"], !nonce.isEmpty, !attributes.hadDuplicateAttribute else {
            return nil
        }
        func containsMarkup(_ value: String) -> Bool {
            guard value.utf8.contains(60) else { return false }
            let lower = value.asciiLowercased
            return lower.contains("<link") || lower.contains("<script") || lower.contains("<style")
        }
        for entry in attributes.entries {
            if containsMarkup(entry.name.qualified) || containsMarkup(entry.value) { return nil }
        }
        return nonce
    }

    private static func isASCIIWhitespace(_ character: Character) -> Bool {
        character == " " || character == "\t" || character == "\n" || character == "\r"
            || character == "\u{0C}"
    }

    private static func isBlank(_ string: String) -> Bool {
        string.allSatisfy(isASCIIWhitespace)
    }

    private static func trimASCIIWhitespace(_ string: String) -> String {
        var start = string.startIndex
        var end = string.endIndex
        while start < end, isASCIIWhitespace(string[start]) { start = string.index(after: start) }
        while end > start {
            let before = string.index(before: end)
            guard isASCIIWhitespace(string[before]) else { break }
            end = before
        }
        return String(string[start..<end])
    }
}
