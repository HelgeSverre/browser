import DOM
import Foundation
import HTML
import ImageIO
import UniformTypeIdentifiers

/// Sanitizes untrusted HTML/SVG clipboard payloads and validates/re-encodes PNG images.
enum ClipboardSanitizer {
    private static let dangerousHTMLElements: Set<String> = [
        "script",
        "iframe",
        "frame",
        "frameset",
        "object",
        "embed",
        "applet",
        "base",
        "link",
        "noscript",
        "noembed",
        "noframes",
        "meta",
        "foreignobject",
        "animate",
        "set",
        "animatemotion",
        "animatetransform",
    ]

    private static let dangerousSVGElements: Set<String> = [
        "script",
        "foreignobject",
        "iframe",
        "frame",
        "frameset",
        "object",
        "embed",
        "applet",
        "base",
        "link",
        "meta",
        "noscript",
        "handler",
        "animate",
        "set",
        "animatemotion",
        "animatetransform",
    ]

    private static let htmlURLAttributes: Set<String> = [
        "href",
        "src",
        "xlink:href",
        "action",
        "formaction",
        "poster",
        "data",
        "background",
        "ping",
    ]

    private static let svgURLAttributes: Set<String> = [
        "href",
        "xlink:href",
    ]

    private static let safeDataImageTypes: Set<String> = [
        "image/png",
        "image/jpeg",
        "image/jpg",
        "image/gif",
        "image/webp",
    ]

    /// Parses an HTML fragment and strips active/dangerous elements, comments,
    /// inline event handler attributes, and unsafe URL schemes.
    static func sanitizeHTML(_ data: Data) -> Data {
        let source = String(decoding: data, as: UTF8.self)
        guard !source.isEmpty else { return Data() }
        let context = Node(tag: "body", namespace: .html)
        let fragment = HTMLParser.parseInert(source, fragmentContext: context)
        sanitizeChildren(
            of: fragment,
            dangerousElements: dangerousHTMLElements,
            urlAttributes: htmlURLAttributes
        )
        let serialized = (try? HTMLSerializer.serialize(fragment, includingElement: false)) ?? ""
        return Data(serialized.utf8)
    }

    /// Parses SVG markup as XML and strips active/dangerous elements, comments,
    /// processing instructions, inline event handlers, and unsafe URL schemes.
    /// Returns empty `Data` if the input is not well-formed SVG XML.
    static func sanitizeSVG(_ data: Data) -> Data {
        let source = String(decoding: data, as: UTF8.self)
        guard !source.isEmpty,
            let document = XMLDocumentParser.parseStrict(source, contentType: .svg),
            let root = document.children.first(where: { $0.isElement }),
            root.tag == "svg"
        else {
            return Data()
        }
        sanitizeElement(
            root,
            dangerousElements: dangerousSVGElements,
            urlAttributes: svgURLAttributes
        )
        var output = ""
        serializeXML(root, into: &output)
        return Data(output.utf8)
    }

    /// Decodes a PNG image and re-encodes it to clean PNG bytes.
    /// Returns `nil` if the input is empty, not PNG, or fails to decode.
    static func reencodePNG(_ data: Data) -> Data? {
        guard !data.isEmpty,
            let source = CGImageSourceCreateWithData(data as CFData, nil),
            let type = CGImageSourceGetType(source),
            let utType = UTType(type as String),
            utType.conforms(to: .png),
            CGImageSourceGetCount(source) > 0,
            let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else {
            return nil
        }
        let output = NSMutableData()
        guard
            let destination = CGImageDestinationCreateWithData(
                output,
                UTType.png.identifier as CFString,
                1,
                nil
            )
        else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            return nil
        }
        return output as Data
    }

    private static func sanitizeChildren(
        of parent: Node,
        dangerousElements: Set<String>,
        urlAttributes: Set<String>
    ) {
        for child in Array(parent.children) {
            if child.tag == "#comment" || child.processingInstructionTarget != nil {
                parent.remove(child)
                continue
            }
            guard child.isElement else { continue }
            if dangerousElements.contains(child.tag.lowercased()) {
                parent.remove(child)
                continue
            }
            sanitizeElement(
                child,
                dangerousElements: dangerousElements,
                urlAttributes: urlAttributes
            )
        }
    }

    private static func sanitizeElement(
        _ element: Node,
        dangerousElements: Set<String>,
        urlAttributes: Set<String>
    ) {
        var attributesToRemove: [QualifiedName] = []
        for entry in element.attributeList.entries {
            let local = entry.name.localName.lowercased()
            let qualified = serializedAttributeName(entry.name).lowercased()
            if local.hasPrefix("on") || qualified.hasPrefix("on") || local == "srcdoc" {
                attributesToRemove.append(entry.name)
                continue
            }
            if local == "srcset" {
                if isDangerousSrcset(entry.value) {
                    attributesToRemove.append(entry.name)
                }
                continue
            }
            if (urlAttributes.contains(qualified) || urlAttributes.contains(local))
                && isDangerousURL(entry.value)
            {
                attributesToRemove.append(entry.name)
            }
        }
        for name in attributesToRemove {
            element.attributeList[dom: name] = nil
        }
        sanitizeChildren(
            of: element,
            dangerousElements: dangerousElements,
            urlAttributes: urlAttributes
        )
        if let templateContents = element.templateContents {
            sanitizeChildren(
                of: templateContents,
                dangerousElements: dangerousElements,
                urlAttributes: urlAttributes
            )
        }
    }

    private static func isDangerousSrcset(_ value: String) -> Bool {
        for candidate in value.split(separator: ",") {
            let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let firstToken = trimmed.split(whereSeparator: \.isWhitespace).first else { continue }
            if isDangerousURL(String(firstToken)) { return true }
        }
        return false
    }

    private static func isDangerousURL(_ value: String) -> Bool {
        // Strip leading C0 controls/spaces and all embedded ASCII tab/LF/CR per URL parsing rules.
        var normalized = ""
        var started = false
        for byte in value.utf8 {
            if !started {
                if byte <= 0x20 { continue }
                started = true
            }
            if byte == 0x09 || byte == 0x0A || byte == 0x0D { continue }
            if byte >= 0x41 && byte <= 0x5A {
                normalized.unicodeScalars.append(UnicodeScalar(byte + 32))
            } else if byte < 0x80 {
                normalized.unicodeScalars.append(UnicodeScalar(byte))
            } else {
                break
            }
            // Only the scheme and (for data:) the media type before ',' or ';' matter.
            if byte == UInt8(ascii: ",") { break }
        }
        if normalized.hasPrefix("javascript:") || normalized.hasPrefix("vbscript:") {
            return true
        }
        if normalized.hasPrefix("data:") {
            let rest = normalized.dropFirst(5)
            let mediaHeader = rest.prefix { $0 != "," && $0 != ";" }
                .trimmingCharacters(in: .whitespaces)
            return !safeDataImageTypes.contains(mediaHeader)
        }
        return false
    }

    private static func serializedElementName(_ element: Node) -> String {
        if let prefix = element.prefix, !prefix.isEmpty {
            return "\(prefix):\(element.tag)"
        }
        return element.tag
    }

    private static func serializedAttributeName(_ name: QualifiedName) -> String {
        if let prefix = name.prefix, !prefix.isEmpty {
            return "\(prefix):\(name.localName)"
        }
        return name.localName
    }

    private static func serializeXML(_ element: Node, into output: inout String) {
        let name = serializedElementName(element)
        output.append("<")
        output.append(name)
        for entry in element.attributeList.entries {
            output.append(" ")
            output.append(serializedAttributeName(entry.name))
            output.append("=\"")
            escapeXML(entry.value, attribute: true, into: &output)
            output.append("\"")
        }
        if element.children.isEmpty {
            output.append("/>")
            return
        }
        output.append(">")
        for child in element.children {
            if child.isText {
                escapeXML(child.data, attribute: false, into: &output)
            } else if child.isElement {
                serializeXML(child, into: &output)
            }
        }
        output.append("</")
        output.append(name)
        output.append(">")
    }

    private static func escapeXML(_ text: String, attribute: Bool, into output: inout String) {
        for scalar in text.unicodeScalars {
            switch scalar {
            case "&": output.append("&amp;")
            case "<": output.append("&lt;")
            case ">": output.append("&gt;")
            case "\"" where attribute: output.append("&quot;")
            default: output.unicodeScalars.append(scalar)
            }
        }
    }
}
