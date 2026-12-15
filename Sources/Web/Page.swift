import DOM
import Foundation
import Graphics
import HTML
import ImageIO
import JavaScript
import Layout
import Networking

/// Page-local resources and DOM. No device state or global browsing history.
public final class Page {
    public let document: Node
    public private(set) var url: URL
    private let scriptingEnabled: Bool
    private var navigation: DocumentLocation.Request?
    public private(set) var diagnostics: [PageDiagnostic] = []
    public private(set) var styles = ""
    public private(set) var images: [String: CGImage] = [:]
    public private(set) var fonts: [String: [Data]] = [:]
    public var title: String {
        document.documentTitle ?? url.absoluteString
    }

    /// Fixed text suitable for a development window. It exposes categories only.
    public var diagnosticSummary: String? {
        guard !diagnostics.isEmpty else { return nil }
        return diagnostics.map(\.summary).joined(separator: ", ")
    }

    public init(html: String, url: URL, scripting: Bool = true) {
        self.document = HTMLParser.parse(html, scriptingEnabled: scripting)
        self.scriptingEnabled = scripting
        self.url = url
    }

    public func makeLayout(viewport: CGSize) -> LayoutEngine {
        LayoutEngine(document, css: styles, viewport: viewport, images: images, fonts: fonts,
                     scriptingEnabled: scriptingEnabled)
    }

    public func scrollOffset(forFragment fragment: String, viewport: CGSize) -> Double {
        makeLayout(viewport: viewport).scrollOffset(forFragment: fragment)
    }

    public func layout(viewport: CGSize, scroll: Double? = nil) -> LayoutResult {
        let layout = makeLayout(viewport: viewport)
        let offset = scroll ?? url.fragment.map { layout.scrollOffset(forFragment: $0) } ?? 0
        return layout.paint(scroll: offset)
    }

    public static func load(
        _ url: URL, session: BrowserSession = BrowserSession(),
        scripting: Bool = true
    ) async throws -> sending Page {
        var target = url
        let maximumScriptNavigations = 8
        for _ in 0...maximumScriptNavigations {
            try Task.checkCancellation()
            let page = try await loadDocument(target, session: session, scripting: scripting)
            try Task.checkCancellation()
            switch page.navigation {
            case .none:
                return page
            case .reload:
                target = page.url
            case .navigate(let next):
                if next.fragment != nil, next.hasSameDocumentURL(as: page.url) {
                    page.url = next
                    page.navigation = nil
                    return page
                }
                target = next
            }
        }
        throw BrowserSessionError.tooManyRedirects
    }

    private static func loadDocument(
        _ url: URL, session: BrowserSession, scripting: Bool
    ) async throws -> sending Page {
        let response: Response
        if url.isFileURL {
            response = Response(data: try Data(contentsOf: url), url: url, status: 200, mimeType: "text/html")
        } else {
            response = try await session.fetch(url)
        }
        try Task.checkCancellation()
        guard response.data.count <= 8_388_608 else { throw URLError(.dataLengthExceedsMaximum) }
        let page = Page(html: String(decoding: response.data, as: UTF8.self), url: response.url,
                        scripting: scripting)
        try await page.prepare(
            session: session, scripting: scripting, policyHeaders: response.headerValues(for: "Content-Security-Policy"))
        return page
    }

    public func prepare(
        session: BrowserSession, scripting: Bool = true, policyHeaders: [String] = []
    ) async throws {
        var resources = Resources(base: url, session: session)
        let elements = document.descendants
        var names = Set<String>()
        var policy = ScriptPolicy(documentURL: url, headerValues: policyHeaders)
        let bridge = scripting && scriptingEnabled ? ScriptBridge(document: document, url: url) : nil
        for node in elements {
            switch node.tag {
            case "link" where Self.isStyleSheet(node):
                if let path = node["href"] { names.insert(path) }
            case "img":
                if let path = node["src"] { names.insert(path) }
            default: break
            }
        }
        let fetched = try await resources.fetch(names)
        if names.contains(where: { fetched[$0] == nil }) { record(.resourceLoadFailure) }
        var faces: [(String, String)] = []
        for node in elements {
            try Task.checkCancellation()
            var css: String?
            var base = url
            switch node.tag {
            case "style":
                let text = node.textContent.trimmingCharacters(in: .whitespacesAndNewlines)
                if text.hasPrefix("<![CDATA["), text.hasSuffix("]]>"),
                    elements.first(where: { $0.tag == "html" })?["xmlns"] == "http://www.w3.org/1999/xhtml"
                {
                    css = String(text.dropFirst(9).dropLast(3))
                } else {
                    css = node.textContent
                }
            case "link" where Self.isStyleSheet(node):
                if let path = node["href"], let response = fetched[path] {
                    css = String(decoding: response.data, as: UTF8.self)
                    base = response.url
                }
            case "img":
                if let path = node["src"], let response = fetched[path],
                    let image = Self.decode(response.data)
                {
                    images[path] = image
                }
            case "meta" where node.parent?.tag == "head":
                if node["http-equiv"]?.lowercased() == "content-security-policy", let content = node["content"] {
                    policy.enforce(meta: content)
                }
            case "script":
                if let bridge, let kind = node.scriptKind {
                    guard kind == .classic else {
                        record(.unsupportedScript)
                        continue
                    }
                    try await execute(node, using: bridge, policy: policy, resources: &resources)
                }
            default: break
            }
            if let css {
                let media = node["media"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if media.isEmpty || media.lowercased() == "all" {
                    styles += css + "\n"
                } else {
                    styles += "@media \(media) {\n\(css)\n}\n"
                }
                faces += Self.fontSources(css, base: base)
            }
        }
        navigation = bridge?.location.pending
        if bridge?.location.rejected == true { record(.navigationPolicyRejected) }
        let files = try await resources.fetch(Set(faces.map(\.1)))
        for (name, path) in faces {
            if let file = files[path] { fonts[name, default: []].append(file.data) }
        }
    }

    private func execute(
        _ node: Node, using bridge: ScriptBridge, policy: ScriptPolicy, resources: inout Resources
    ) async throws {
        let source: String
        if let path = node["src"] {
            do {
                source = try await resources.script(path, policy: policy.externalScriptRequestPolicy)
            } catch BrowserSessionError.policyRejected {
                record(.scriptPolicyRejected)
                return
            } catch {
                try Task.checkCancellation()
                record(.resourceLoadFailure)
                return
            }
        } else {
            guard policy.allowsInlineScript else {
                record(.scriptPolicyRejected)
                return
            }
            source = node.textContent
        }
        try Task.checkCancellation()
        let session = resources.session
        bridge.cookies = await session.cookieView(for: url)
        do {
            try bridge.evaluate(source)
        } catch JSError.syntax {
            record(.scriptSyntaxFailure)
        } catch {
            record(.scriptRuntimeFailure)
        }
        for value in bridge.writes { await session.setDocumentCookie(value, for: url) }
        bridge.writes.removeAll()
    }

    private static func isStyleSheet(_ link: Node) -> Bool {
        guard link["disabled"] == nil, let rel = link["rel"] else { return false }
        let tokens = rel.lowercased().split { " \t\n\r\u{c}".contains($0) }
        return tokens.contains("stylesheet") && !tokens.contains("alternate")
    }

    private func record(_ diagnostic: PageDiagnostic) {
        // Retain the first occurrence of each category, in encounter order.
        if !diagnostics.contains(diagnostic) { diagnostics.append(diagnostic) }
    }

    private static func decode(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
            let metadata = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let width = metadata[kCGImagePropertyPixelWidth] as? Int,
            let height = metadata[kCGImagePropertyPixelHeight] as? Int,
            width > 0, height > 0, width <= 67_108_864 / height
        else { return nil }
        if width > 2048 || height > 2048 {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 2048,
            ]
            return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    private static func fontSources(_ css: String, base: URL) -> [(String, String)] {
        var result: [(String, String)] = []
        for face in css.matches(of: /@font-face\s*\{([^}]+)\}/) {
            let content = face.output.1
            guard let name = content.firstMatch(of: /font-family:\s*['"]?([^;'"\}]+)/)?.output.1,
                let src = content.firstMatch(of: /url\(\s*['"]?([^'")]+)/)?.output.1,
                let url = URL(string: String(src), relativeTo: base)?.absoluteURL
            else { continue }
            result.append((String(name), url.absoluteString))
        }
        return result
    }
}

private extension Node {
    enum ScriptKind { case classic, module }

    var scriptKind: ScriptKind? {
        let type = self["type"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        switch type {
        case "module": return .module
        case "", "text/javascript", "application/javascript", "text/ecmascript", "application/ecmascript":
            return self["nomodule"] == nil ? .classic : nil
        default: return nil
        }
    }
}
