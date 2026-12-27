extension DOMString.Builder {
    fileprivate mutating func append(_ string: String) {
        append(.unicode(string))
    }
}

/// DOM Parsing and Serialization §5.2.1, with require well-formed set to false.
package struct XMLSerializer {
    package enum SerializationError: Error, Equatable {
        /// A tree assembled through direct storage mutation contains a cycle.
        /// Normal DOM insertion cannot create one, but serialization must not
        /// loop forever when handed an invalid tree.
        case cyclicTree
    }

    package init() {}

    package func serializeToString(_ node: Node) throws -> DOMString {
        var serializer = Serializer()
        return try serializer.serialize(node)
    }

    private enum Namespace: Hashable {
        case none
        case uri(String)

        init(_ uri: String?) {
            guard let uri, !uri.isEmpty else {
                self = .none
                return
            }
            self = .uri(uri)
        }

        var string: String? {
            switch self {
            case .none: nil
            case .uri(let uri): uri
            }
        }
    }

    /// A namespace prefix map keeps active declarations in encounter order.
    /// Rebinding a prefix shadows any prior binding for that prefix so stale
    /// ancestor declarations are never reused for a different namespace.
    private struct PrefixMap {
        private var prefixes: [Namespace: [String]] = [:]
        private var bindings: [String: Namespace] = [:]

        mutating func add(_ prefix: String, for namespace: Namespace) {
            if let previous = bindings[prefix] {
                prefixes[previous]?.removeAll { $0 == prefix }
                if prefixes[previous]?.isEmpty == true {
                    prefixes.removeValue(forKey: previous)
                }
            }
            bindings[prefix] = namespace
            if namespace != .none {
                prefixes[namespace, default: []].append(prefix)
            }
        }

        func preferred(_ preferred: String?, for namespace: Namespace) -> String? {
            guard let candidates = prefixes[namespace] else { return nil }
            if let preferred, candidates.contains(preferred) { return preferred }
            return candidates.last
        }

        func contains(_ prefix: String, for namespace: Namespace) -> Bool {
            bindings[prefix] == namespace
        }

        func isBound(_ prefix: String) -> Bool {
            bindings[prefix] != nil
        }
    }

    private struct ElementSerialization {
        let markup: DOMString
        let endTag: DOMString?
        let children: [Node]
        let inheritedNamespace: Namespace
        let prefixMap: PrefixMap
    }

    private enum Work {
        case serialize(Node, Namespace, PrefixMap)
        case append(DOMString)
        case leave(ObjectIdentifier)
    }

    private struct Serializer {
        private var prefixIndex = 1
        private var output = DOMString.Builder()

        mutating func serialize(_ root: Node) throws -> DOMString {
            var prefixMap = PrefixMap()
            prefixMap.add("xml", for: Namespace(QualifiedName.xml))

            var pending: [Work] = [.serialize(root, .none, prefixMap)]
            var active = Set<ObjectIdentifier>()
            while let work = pending.popLast() {
                switch work {
                case .append(let text):
                    output.append(text)
                case .leave(let identity):
                    active.remove(identity)
                case .serialize(let node, let namespace, let map):
                    let identity = ObjectIdentifier(node)
                    guard active.insert(identity).inserted else {
                        throw SerializationError.cyclicTree
                    }
                    pending.append(.leave(identity))
                    append(node, namespace: namespace, prefixMap: map, pending: &pending)
                }
            }
            return output.value
        }

        private mutating func append(
            _ node: Node,
            namespace: Namespace,
            prefixMap: PrefixMap,
            pending: inout [Work]
        ) {
            switch node.tag {
            case "#document", "#document-fragment":

                for child in node.children.reversed() {
                    pending.append(.serialize(child, namespace, prefixMap))
                }
            case "#text":
                output.append(escaped(node.domData))

            case "#cdata-section":
                output.append("<![CDATA[")
                output.append(node.domData)
                output.append("]]>")

            case "#comment":
                output.append("<!--")
                output.append(node.domData)
                output.append("-->")

            case "#doctype":
                output.append(serializedDocumentType(node))

            case "#processing-instruction":
                if let target = node.processingInstructionTarget {
                    output.append("<?\(target) ")
                    output.append(node.domData)
                    output.append("?>")
                }

            default:
                guard node.isElement else {

                    return
                }
                let element = serializeElement(node, inheritedNamespace: namespace, prefixMap: prefixMap)
                output.append(element.markup)
                guard let endTag = element.endTag else {

                    return
                }

                pending.append(.append(endTag))
                for child in element.children.reversed() {
                    pending.append(.serialize(child, element.inheritedNamespace, element.prefixMap))
                }
            }
        }

        private mutating func serializeElement(
            _ node: Node,
            inheritedNamespace: Namespace,
            prefixMap inheritedMap: PrefixMap
        ) -> ElementSerialization {
            var map = inheritedMap
            var localPrefixes: [String: Namespace] = [:]
            let localDefaultNamespace = recordNamespaceInformation(
                node.attributeList.entries,
                map: &map,
                localPrefixes: &localPrefixes
            )
            // Tracks every prefix declared or referenced on this start tag so
            // collision checks avoid rebinding inherited prefixes without
            // turning redundant declarations into local declarations.
            var usedPrefixes = Set(localPrefixes.keys)
            let namespace = Namespace(node.namespace.uri)
            var childNamespace = inheritedNamespace
            var qualifiedName = ""
            var markup = DOMString.Builder()
            markup.append("<")
            var ignoreDefaultNamespaceAttribute = false

            if inheritedNamespace == namespace {
                if localDefaultNamespace != nil { ignoreDefaultNamespaceAttribute = true }
                qualifiedName = namespace == Namespace(QualifiedName.xml) ? "xml:\(node.tag)" : node.tag
                markup.append(qualifiedName)
            } else {
                let prefix = node.prefix
                var candidatePrefix = map.preferred(prefix, for: namespace)
                if prefix == "xmlns" { candidatePrefix = prefix }

                if let candidatePrefix {
                    usedPrefixes.insert(candidatePrefix)
                    qualifiedName = "\(candidatePrefix):\(node.tag)"
                    if let localDefaultNamespace, localDefaultNamespace != Namespace(QualifiedName.xml) {
                        childNamespace = localDefaultNamespace
                    }
                    markup.append(qualifiedName)
                } else if var prefix {
                    if usedPrefixes.contains(prefix) || prefix == "xml" || prefix == "xmlns" {
                        prefix = generatedPrefix(for: namespace, map: &map, usedPrefixes: usedPrefixes)
                    } else {
                        map.add(prefix, for: namespace)
                    }
                    localPrefixes[prefix] = namespace
                    usedPrefixes.insert(prefix)
                    qualifiedName = "\(prefix):\(node.tag)"
                    markup.append(qualifiedName)
                    markup.append(" xmlns:\(prefix)=\"")
                    markup.append(escaped(.unicode(namespace.string ?? ""), attribute: true))
                    markup.append("\"")
                    if let localDefaultNamespace, localDefaultNamespace != Namespace(QualifiedName.xml) {
                        childNamespace = localDefaultNamespace
                    }
                } else if localDefaultNamespace == nil || localDefaultNamespace != namespace {
                    ignoreDefaultNamespaceAttribute = true
                    qualifiedName = node.tag
                    childNamespace = namespace
                    markup.append(qualifiedName)
                    markup.append(" xmlns=\"")
                    markup.append(escaped(.unicode(namespace.string ?? ""), attribute: true))
                    markup.append("\"")
                } else {
                    qualifiedName = node.tag
                    childNamespace = namespace
                    markup.append(qualifiedName)
                }
            }

            markup.append(
                serializeAttributes(
                    node.attributeList.entries,
                    map: &map,
                    localPrefixes: &localPrefixes,
                    usedPrefixes: &usedPrefixes,
                    ignoreDefaultNamespaceAttribute: ignoreDefaultNamespaceAttribute
                )
            )

            let children =
                node.namespace == .html && node.tag == "template"
                ? node.templateContents?.children ?? []
                : node.children
            let empty = children.isEmpty
            let skipsEndTag = empty && (node.namespace != .html || isHTMLVoidElement(node.tag))
            if skipsEndTag {
                markup.append(node.namespace == .html ? " />" : "/>")
                return ElementSerialization(
                    markup: markup.value,
                    endTag: nil,
                    children: [],
                    inheritedNamespace: childNamespace,
                    prefixMap: map
                )
            }

            markup.append(">")
            return ElementSerialization(
                markup: markup.value,
                endTag: .unicode("</\(qualifiedName)>"),
                children: children,
                inheritedNamespace: childNamespace,
                prefixMap: map
            )
        }

        private mutating func recordNamespaceInformation(
            _ attributes: [AttributeList.Entry],
            map: inout PrefixMap,
            localPrefixes: inout [String: Namespace]
        ) -> Namespace? {
            var defaultNamespace: Namespace?
            for attribute in attributes where attribute.name.namespace == QualifiedName.xmlns {
                guard attribute.name.prefix != nil else {
                    defaultNamespace = Namespace(attribute.value)
                    continue
                }
                let namespace = Namespace(attribute.value)
                if attribute.name.localName == "xml"
                    || attribute.name.localName == "xmlns"
                    || namespace == Namespace(QualifiedName.xml)
                    || map.contains(attribute.name.localName, for: namespace)
                {
                    continue
                }
                map.add(attribute.name.localName, for: namespace)
                localPrefixes[attribute.name.localName] = namespace
            }
            return defaultNamespace
        }

        private mutating func serializeAttributes(
            _ attributes: [AttributeList.Entry],
            map: inout PrefixMap,
            localPrefixes: inout [String: Namespace],
            usedPrefixes: inout Set<String>,
            ignoreDefaultNamespaceAttribute: Bool
        ) -> DOMString {
            var result = DOMString.Builder()
            for attribute in attributes {
                let namespace = Namespace(attribute.name.namespace)
                var candidatePrefix: String?
                if attribute.name.namespace != nil {
                    let prefix = attribute.name.prefix
                    candidatePrefix = map.preferred(prefix, for: namespace)
                    if attribute.name.namespace == QualifiedName.xmlns {
                        if attribute.value == QualifiedName.xml
                            || (prefix == nil && ignoreDefaultNamespaceAttribute)
                            || (prefix != nil
                                && shouldSkipNamespaceAttribute(
                                    attribute,
                                    map: map,
                                    localPrefixes: localPrefixes
                                ))
                        {
                            continue
                        }
                        if prefix == "xmlns" { candidatePrefix = "xmlns" }
                    } else if candidatePrefix == nil {
                        if let prefix, prefix != "xml", prefix != "xmlns", !usedPrefixes.contains(prefix) {
                            candidatePrefix = prefix
                            map.add(prefix, for: namespace)
                        } else {
                            candidatePrefix = generatedPrefix(
                                for: namespace,
                                map: &map,
                                usedPrefixes: usedPrefixes
                            )
                        }
                        if let candidatePrefix {
                            localPrefixes[candidatePrefix] = namespace
                            usedPrefixes.insert(candidatePrefix)
                            result.append(" xmlns:\(candidatePrefix)=\"")
                            result.append(escaped(.unicode(namespace.string ?? ""), attribute: true))
                            result.append("\"")
                        }
                    } else if let existing = candidatePrefix {
                        usedPrefixes.insert(existing)
                    }
                }

                result.append(" ")
                if let candidatePrefix { result.append("\(candidatePrefix):") }
                result.append(attribute.name.localName)
                result.append("=\"")
                result.append(escaped(attribute.domValue, attribute: true))
                result.append("\"")
            }
            return result.value
        }

        private func shouldSkipNamespaceAttribute(
            _ attribute: AttributeList.Entry,
            map: PrefixMap,
            localPrefixes: [String: Namespace]
        ) -> Bool {
            let prefix = attribute.name.localName
            guard let localNamespace = localPrefixes[prefix] else { return true }
            return localNamespace != Namespace(attribute.value)
                && map.contains(prefix, for: Namespace(attribute.value))
        }

        private mutating func generatedPrefix(
            for namespace: Namespace,
            map: inout PrefixMap,
            usedPrefixes: Set<String>
        ) -> String {
            var prefix: String
            repeat {
                prefix = "ns\(prefixIndex)"
                prefixIndex += 1
            } while map.isBound(prefix) || usedPrefixes.contains(prefix)
            map.add(prefix, for: namespace)
            return prefix
        }

        private func serializedDocumentType(_ node: Node) -> DOMString {
            let identifiers = node.doctypeIdentifiers
            let publicID = identifiers?.publicID ?? ""
            let systemID = identifiers?.systemID ?? ""
            var result = DOMString.Builder()
            result.append("<!DOCTYPE \(node.data)")
            if publicID != "" {
                result.append(" PUBLIC \"")
                result.append(publicID)
                result.append("\"")
                if systemID != "" {
                    result.append(" \"")
                    result.append(systemID)
                    result.append("\"")
                }
            } else if systemID != "" {
                result.append(" SYSTEM \"")
                result.append(systemID)
                result.append("\"")
            }
            result.append(">")
            return result.value
        }

        private func escaped(_ value: DOMString, attribute: Bool = false) -> DOMString {
            let input = value.utf16
            var units: [UInt16] = []
            var start = 0
            for (index, unit) in input.enumerated() {
                let replacement: String
                switch unit {
                case 38: replacement = "&amp;"
                case 60: replacement = "&lt;"
                case 62: replacement = "&gt;"
                case 34 where attribute: replacement = "&quot;"
                case 9 where attribute: replacement = "&#9;"
                case 10 where attribute: replacement = "&#xA;"
                case 13 where attribute: replacement = "&#xD;"
                default: continue
                }
                units.append(contentsOf: input[start..<index])
                units.append(contentsOf: replacement.utf16)
                start = index + 1
            }
            guard start != 0 else { return value }
            units.append(contentsOf: input[start...])
            return DOMString(utf16: units)
        }

        private func isHTMLVoidElement(_ name: String) -> Bool {
            switch name {
            case "area", "base", "basefont", "bgsound", "br", "col", "embed", "frame", "hr", "img",
                "input", "keygen", "link", "menuitem", "meta", "param", "source", "track", "wbr":
                true
            default: false
            }
        }
    }
}
