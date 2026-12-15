import DOM
import Foundation
import Graphics
import HTML
import ImageIO
import Layout
import Networking

/// Page-local resources and DOM. No device state or global browsing history.
public final class Page {
    public let document: Node
    public private(set) var url: URL
    private let scriptingEnabled: Bool
    private var navigation: DocumentLocation.Request?
    public private(set) var diagnostics: [String] = []
    public private(set) var styles = ""
    public private(set) var images: [String: CGImage] = [:]
    public private(set) var fonts: [String: [Data]] = [:]
    public var title: String {
        document.descendants.first { $0.tag == "title" }?.textContent ?? url.absoluteString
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
        try await page.prepare(session: session, scripting: scripting)
        return page
    }

    public func prepare(session: BrowserSession, scripting: Bool = true) async throws {
        let resources = Resources(base: url, session: session)
        let elements = document.descendants
        var names = Set<String>()
        let scriptsAllowed =
            scripting && scriptingEnabled
            && !elements.contains {
                $0["http-equiv"]?.lowercased() == "content-security-policy"
                    && ($0["content"]?.contains("script-src 'none'") == true)
            }
        for node in elements {
            switch node.tag {
            case "link" where Self.isStyleSheet(node):
                if let path = node["href"] { names.insert(path) }
            case "img":
                if let path = node["src"] { names.insert(path) }
            case "script" where scriptsAllowed && node["nomodule"] == nil:
                if let path = node["src"], resources.sameOrigin(path) { names.insert(path) }
            default: break
            }
        }
        let fetched = try await resources.fetch(names)
        for path in names.sorted() where fetched[path] == nil {
            diagnostics.append("Unavailable resource \(path.prefix(200))")
        }
        var faces: [(String, String)] = []
        let bridge = ScriptBridge(document: document, url: url)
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
            case "script" where scriptsAllowed && node["nomodule"] == nil:
                guard ["", "text/javascript", "application/javascript"].contains(node["type"] ?? "") else {
                    continue
                }
                var source = node.textContent
                if let src = node["src"] {
                    guard resources.sameOrigin(src), let response = fetched[src],
                        resources.sameOrigin(response.url.absoluteString)
                    else { continue }
                    source = String(decoding: response.data, as: UTF8.self)
                }
                bridge.cookies = await session.cookieView(for: url)
                do { try bridge.evaluate(source) } catch {
                    diagnostics.append("Script \(node["src"] ?? "inline"): \(error)")
                }
                for value in bridge.writes { await session.setDocumentCookie(value, for: url) }
                bridge.writes.removeAll()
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
        navigation = bridge.location.pending
        if bridge.location.rejected { diagnostics.append("Unsupported document navigation") }
        let files = try await resources.fetch(Set(faces.map(\.1)))
        for (name, path) in faces {
            if let file = files[path] { fonts[name, default: []].append(file.data) }
        }
    }

    private static func isStyleSheet(_ link: Node) -> Bool {
        guard link["disabled"] == nil, let rel = link["rel"] else { return false }
        let tokens = rel.lowercased().split { " \t\n\r\u{c}".contains($0) }
        return tokens.contains("stylesheet") && !tokens.contains("alternate")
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

private struct Resources: Sendable {
    let base: URL
    let session: BrowserSession

    func sameOrigin(_ path: String) -> Bool {
        guard let url = URL(string: path, relativeTo: base)?.absoluteURL else { return false }
        return url.scheme == base.scheme && url.host == base.host && url.port == base.port
    }

    func fetch(_ paths: Set<String>) async throws -> [String: Response] {
        let ordered = paths.sorted().prefix(96)
        var result: [String: Response] = [:]
        var total = 0
        for start in stride(from: 0, to: ordered.count, by: 6) {
            try Task.checkCancellation()
            let batch = ordered.dropFirst(start).prefix(6)
            await withTaskGroup(of: (String, Response?).self) { group in
                for path in batch {
                    group.addTask { (path, try? await load(path)) }
                }
                for await (path, response) in group {
                    guard let response, (200..<300).contains(response.status),
                        response.data.count <= 8_388_608
                    else { continue }
                    total += response.data.count
                    result[path] = response
                }
            }
            if total > 64 * 1024 * 1024 { throw URLError(.dataLengthExceedsMaximum) }
        }
        return result
    }

    func load(_ path: String) async throws -> Response {
        guard let url = URL(string: path, relativeTo: base)?.absoluteURL else { throw URLError(.badURL) }
        if url.scheme?.lowercased() == "data" {
            return try dataResponse(url)
        }
        if base.isFileURL {
            let root = base.deletingLastPathComponent().resolvingSymlinksInPath()
            let file = url.standardizedFileURL.resolvingSymlinksInPath()
            guard url.isFileURL, url.host == base.host, file.path.hasPrefix(root.path + "/"),
                try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
            else { throw URLError(.noPermissionsToReadFile) }
            return Response(data: try Data(contentsOf: file), url: file, status: 200, mimeType: nil)
        }
        guard !url.isFileURL, base.scheme != "https" || url.scheme == "https" else {
            throw URLError(.unsupportedURL)
        }
        return try await session.fetch(url, topLevel: base)
    }

    private func dataResponse(_ url: URL) throws -> Response {
        let input = url.absoluteString.dropFirst(5).prefix { $0 != "#" }
        guard let comma = input.firstIndex(of: ",") else { throw URLError(.badURL) }
        let metadata = input[..<comma].lowercased().split(separator: ";")
        guard let type = metadata.first, type == "text/css" || type.hasPrefix("image/") || type.hasPrefix("font/") else {
            throw URLError(.unsupportedURL)
        }
        let encoded = input[input.index(after: comma)...]
        guard encoded.utf8.count <= 12_582_912 else { throw URLError(.dataLengthExceedsMaximum) }
        let text = String(encoded).removingPercentEncoding ?? String(encoded)
        let data: Data
        if metadata.last == "base64" {
            guard let decoded = Data(base64Encoded: text.filter { !$0.isWhitespace }) else {
                throw URLError(.cannotDecodeContentData)
            }
            data = decoded
        } else {
            data = Data(text.utf8)
        }
        return Response(data: data, url: url, status: 200, mimeType: String(type))
    }
}
