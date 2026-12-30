import DOM
import Foundation
import HTML
import Networking
import UniformTypeIdentifiers

/// HTML §7.5: a navigation response commits a document chosen by its MIME
/// type. Only `text/html` bytes (or an unlabelled response) reach the HTML
/// parser. Text and image resources get a synthesized document, so their
/// bytes can neither create elements nor run script. XML types parse as XML.
enum NavigatedDocument {
    struct Content {
        let html: String
        let document: Node?
        let charset: String?
    }

    /// Chooses the document source for a navigation. HTML is decoded once at
    /// this boundary; every other supported MIME type supplies its own tree.
    static func content(for response: Response, htmlFallback: WebTextEncoding = .utf8) -> Content {
        if let document = nonHTML(for: response) {
            return Content(html: "", document: document, charset: nil)
        }
        let decoded = WebTextEncoding.html(response, fallback: htmlFallback)
        return Content(html: decoded.text, document: nil, charset: decoded.encoding.documentName)
    }

    /// The document for a response that is not HTML, or nil when the response
    /// should be parsed as HTML.
    static func nonHTML(for response: Response) -> Node? {
        if let address = GopherAddress(response.url) {
            return GopherDocument.content(for: response, at: address)
        }
        if let visit = response.gemini,
            let document = GeminiDocument.content(for: response, visit: visit)
        {
            return document
        }
        if response.url.isFileServerAddress, response.mimeType == "text/plain" {
            return GopherDocument.text(response.data)
        }
        if response.url.isFileURL, response.mimeType == "application/octet-stream" {
            return unsupportedLocalFile(for: response)
        }
        guard let type = response.mimeType?.trimmingCharacters(in: .whitespaces).lowercased()
        else { return nil }
        if let xml = xmlContentType(type) {
            let document = xmlDocument(response.data, contentType: xml)
            // Only a successfully parsed tree can contain XHTML script elements.
            // Parsing for DOMParser and other inert consumers stays unchanged.
            for node in document.descendants where node.htmlInterface == .webHTMLScriptElement {
                node.scriptState = .parserInserted
            }
            return document
        }
        if Response.isJSONMIMEType(type) {
            // RFC 8259 §§8.1, 11. A charset parameter cannot change the UTF-8 encoding of JSON.
            let document = textDocument(ScriptBodyInit.decodeText(response.data))
            document.documentCharset = WebTextEncoding.utf8.documentName
            return document
        }
        if isPlainText(type) {
            let encoding =
                WebTextEncoding.bom(response.data) ?? response.charset.flatMap(WebTextEncoding.init(label:))
                ?? .utf8
            let document = textDocument(WebTextEncoding.decode(response.data, charset: encoding.name))
            document.documentCharset = encoding.documentName
            return document
        }
        if type.hasPrefix("image/") {
            return imageDocument(response)
        }
        return nil
    }

    /// XML 1.0 §4.3.3 requires UTF-8 and BOM-signalled UTF-16. Malformed
    /// sequences in either encoding are fatal, even inside character data.
    private static func xmlDocument(_ data: Data, contentType: Node.ContentType) -> Node {
        let mark = WebTextEncoding.bom(data)
        if let mark, mark == .utf16LE || mark == .utf16BE {
            let bytes = data.dropFirst(2)
            let units = (0..<(bytes.count / 2)).lazy.map { offset -> UInt16 in
                let index = bytes.startIndex + 2 * offset
                let unit = UInt16(bytes[index]) | UInt16(bytes[index + 1]) << 8
                return mark == .utf16LE ? unit : unit.byteSwapped
            }
            let document = parseXML(
                units,
                as: UTF16.self,
                contentType: contentType,
                truncated: !bytes.count.isMultiple(of: 2)
            )
            document.documentCharset = mark.documentName
            return document
        }
        return parseXML(data.dropFirst(mark == .utf8 ? 3 : 0), as: UTF8.self, contentType: contentType)
    }

    private static func parseXML<Input: Collection, Codec: UnicodeCodec>(
        _ input: Input,
        as codec: Codec.Type,
        contentType: Node.ContentType,
        truncated: Bool = false
    ) -> Node where Input.Element == Codec.CodeUnit {
        if !truncated, let text = String(validating: input, as: codec) {
            return XMLDocumentParser.parse(text, contentType: contentType)
        }
        // Locate the malformed scalar for the parser error document.
        var iterator = input.makeIterator()
        var decoder = Codec()
        var line = 1
        var column = 1
        scan: while true {
            switch decoder.decode(&iterator) {
            case .scalarValue(let scalar):
                if scalar == "\n" {
                    line += 1
                    column = 1
                } else {
                    column += 1
                }
            case .emptyInput, .error:
                break scan
            }
        }
        let error = XMLDocumentParser.ParseError(
            message: codec == UTF8.self ? "Input is not proper UTF-8" : "Input is not proper UTF-16",
            line: line,
            column: column
        )
        return XMLDocumentParser.makeErrorDocument(error, contentType: contentType)
    }

    private static func xmlContentType(_ type: String) -> Node.ContentType? {
        switch type {
        case "text/xml": .textXML
        case "application/xml": .xml
        case "application/xhtml+xml": .xhtml
        case "image/svg+xml": .svg
        default: type.hasSuffix("+xml") ? .xml : nil
        }
    }

    /// The types HTML §7.5.2 renders as source text.
    private static func isPlainText(_ type: String) -> Bool {
        switch type {
        case "text/plain", "text/css", "text/vtt",
            "text/javascript", "application/javascript", "application/x-javascript",
            "text/ecmascript", "application/ecmascript", "text/x-json":
            true
        default: false
        }
    }

    static func textDocument(_ text: String) -> Node {
        let document = HTMLParser.parse(
            "<html><head><meta name=\"color-scheme\" content=\"light dark\"></head>"
                + "<body><pre></pre></body></html>",
            scriptingEnabled: false
        )
        document.quirksMode = false
        if let pre = document.descendants.first(where: { $0.tag == "pre" }), !text.isEmpty {
            // HTML §7.5.4 uses the parser's input stream even for plain text. Inserting a text
            // node directly skips its newline normalization.
            let normalized =
                text.utf8.contains(13)
                ? text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
                : text
            pre.append(Node(tag: "#text", data: normalized))
        }
        return document
    }

    /// A document made by the browser, whose own text is added as nodes.
    ///
    /// - Parameter style: A file from `Styles`.
    static func generatedDocument(_ body: String, style: [UInt8] = [], titled title: String) -> Node {
        let document = HTMLParser.parse(
            "<html><head><meta name=\"color-scheme\" content=\"light dark\"><title></title>"
                + "<style>\(String(decoding: style, as: UTF8.self))</style></head><body>\(body)</body></html>",
            scriptingEnabled: false
        )
        document.quirksMode = false
        document.descendants.first { $0.tag == "title" }?.append(Node(tag: "#text", data: title))
        return document
    }

    static func imageDocument(_ response: Response) -> Node {
        // Only a document from the web may request the image again. Use the bytes that arrived.
        let source =
            response.url.isGopherAddress || response.url.isGeminiAddress || response.url.isFileServerAddress
                || response.url.isFileURL
            ? "data:\(response.mimeType ?? "");base64,\(response.data.base64EncodedString())"
            : response.url.absoluteString
        let document = HTMLParser.parse(
            "<html><head></head><body><img></body></html>",
            scriptingEnabled: false
        )
        document.quirksMode = false
        document.descendants.first(where: { $0.tag == "img" })?
            .setAttribute("src", value: source)
        return document
    }

    private static let localFileStyle = Array(
        "body{font:14px/1.5 system-ui,sans-serif;margin:24px;max-width:48em}"
            .appending("h1{font-size:18px;margin:0 0 12px}")
            .appending("p{margin:6px 0}")
            .appending("button{margin-top:12px;padding:6px 12px;font:inherit}").utf8
    )

    /// Minimal description page for a local file whose binary content cannot be rendered in a tab.
    private static func unsupportedLocalFile(for response: Response) -> Node {
        let fileName = response.url.lastPathComponent
        let ext = response.url.pathExtension
        let kindDescription =
            ext.isEmpty
            ? "Binary file"
            : (UTType(filenameExtension: ext)?.localizedDescription ?? "\(ext.uppercased()) file")
        let sizeText = Int64(response.data.count).formatted(.byteCount(style: .file))
        let document = generatedDocument(
            "<h1></h1><p data-file-kind></p><p data-file-size></p>"
                + "<button type=\"button\" data-action=\"open-external\">Open in another app</button>",
            style: localFileStyle,
            titled: fileName
        )
        document.documentCharset = WebTextEncoding.utf8.documentName
        document.descendants.first { $0.tag == "h1" }?.append(Node(tag: "#text", data: fileName))
        document.descendants.first { $0["data-file-kind"] != nil }?.append(
            Node(tag: "#text", data: kindDescription)
        )
        document.descendants.first { $0["data-file-size"] != nil }?.append(
            Node(tag: "#text", data: sizeText)
        )
        return document
    }
}
