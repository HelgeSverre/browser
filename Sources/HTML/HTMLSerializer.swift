import DOM
import Platform

/// HTML §13.3. Markup getters (`innerHTML`/`outerHTML`) omit shadow roots;
/// `getHTML()` opts in via `serializableShadowRoots` and `shadowRoots`.
package struct HTMLSerializer {
    package struct LimitExceeded: Error {}

    private var remainingBytes: Int
    private let step: () throws -> Void
    private let serializableShadowRoots: Bool
    private let shadowRoots: Set<ObjectIdentifier>
    private var output = ""
    private let stack = NativeStackLimit()

    package static func serialize(
        _ element: Node,
        includingElement: Bool,
        serializableShadowRoots: Bool = false,
        shadowRoots: Set<ObjectIdentifier> = [],
        maximumBytes: Int = .max,
        step: @escaping () throws -> Void = {}
    ) throws -> String {
        var serializer = Self(
            remainingBytes: maximumBytes,
            step: step,
            serializableShadowRoots: serializableShadowRoots,
            shadowRoots: shadowRoots
        )
        try serializer.write(element, includeTags: includingElement)
        return serializer.output
    }

    private mutating func write(_ element: Node, includeTags: Bool) throws {
        guard stack.hasSpace else { throw LimitExceeded() }
        try step()
        if includeTags {
            try append("<")
            try writeName(element)
            for entry in element.attributeList.entries {
                try step()
                try append(" ")
                try append(entry.name.serialized)
                try append("=\"")
                try escape(entry.value, attribute: true)
                try append("\"")
            }
            try append(">")
        }

        if element.namespace == .html {
            switch element.tag {
            case "area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta",
                "source", "track", "wbr", "basefont", "bgsound", "frame", "keygen", "param":
                return
            default: break
            }
        }

        if includeTags, element.isElement, let shadow = element.shadowRoot,
            let options = shadow.shadowOptions,
            (serializableShadowRoots && options.serializable)
                || shadowRoots.contains(ObjectIdentifier(shadow))
        {
            try append("<template shadowrootmode=\"")
            try append(options.mode.rawValue)
            try append("\"")
            if options.delegatesFocus { try append(" shadowrootdelegatesfocus=\"\"") }
            if options.serializable { try append(" shadowrootserializable=\"\"") }
            if options.clonable { try append(" shadowrootclonable=\"\"") }
            if options.slotAssignment == .manual {
                try append(" shadowrootslotassignment=\"manual\"")
            }
            try append(">")
            try writeChildren(of: shadow, rawTextParent: shadow)
            try append("</template>")
        }

        try writeChildren(of: element.templateContents ?? element, rawTextParent: element)
        if includeTags {
            try append("</")
            try writeName(element)
            try append(">")
        }
    }

    private mutating func writeChildren(of container: Node, rawTextParent: Node) throws {
        for child in container.children {
            if child.isText {
                try step()
                if isRawText(rawTextParent) {
                    try append(child.data)
                } else {
                    try escape(child.data)
                }
            } else if child.tag == "#comment" {
                try step()
                try append("<!--")
                try append(child.data)
                try append("-->")
            } else if let target = child.processingInstructionTarget {
                try step()
                try append("<?")
                try append(target)
                try append(" ")
                try append(child.data)
                try append("?>")
            } else {
                try write(child, includeTags: true)
            }
        }
    }

    private mutating func writeName(_ element: Node) throws {
        if case .other = element.namespace, let prefix = element.prefix {
            try append(prefix)
            try append(":")
        }
        try append(element.tag)
    }

    private func isRawText(_ element: Node) -> Bool {
        guard element.namespace == .html else { return false }
        switch element.tag {
        case "script", "style", "xmp", "iframe", "noembed", "noframes", "plaintext": return true
        case "noscript": return element.nodeDocument?.documentWindow != nil
        default: return false
        }
    }

    /// Charge a host step per 16 output bytes, even for a single large text node.
    private mutating func charge(_ bytes: Int) throws {
        guard bytes <= remainingBytes else { throw LimitExceeded() }
        let blocks = remainingBytes / 16
        remainingBytes -= bytes
        for _ in (remainingBytes / 16)..<blocks { try step() }
    }

    private mutating func append(_ text: String) throws {
        try charge(text.utf8.count)
        output += text
    }

    private mutating func escape(_ text: String, attribute: Bool = false) throws {
        for scalar in text.unicodeScalars {
            switch scalar {
            case "&": try append("&amp;")
            case "\u{a0}": try append("&nbsp;")
            case "<": try append("&lt;")
            case ">": try append("&gt;")
            case "\"" where attribute: try append("&quot;")
            default:
                try charge(scalar.utf8.count)
                output.unicodeScalars.append(scalar)
            }
        }
    }
}

extension QualifiedName {
    fileprivate var serialized: String {
        switch namespace {
        case QualifiedName.xml: "xml:" + localName
        case QualifiedName.xmlns: localName == "xmlns" ? localName : "xmlns:" + localName
        case QualifiedName.xlink: "xlink:" + localName
        default: qualified
        }
    }
}
