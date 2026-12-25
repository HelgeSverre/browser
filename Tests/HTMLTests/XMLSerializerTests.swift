import DOM
import Testing

@Suite struct XMLSerializerTests {
    @Test func preservesNamespacesAndEscapesAttributeValues() throws {
        let document = try #require(
            XMLDocumentParser.parseStrict(
                """
                <root xmlns="urn:root" xmlns:p="urn:attribute"><p:item p:flag="value"/><plain xmlns=""/></root>
                """
            )
        )
        let item = try #require(document.descendants.first { $0.tag == "item" })
        item.updateAttribute(
            QualifiedName("flag", namespace: "urn:attribute", prefix: "p"),
            value: "a&<>\"\t\n\r"
        )

        #expect(
            try XMLSerializer().serializeToString(document)
                == "<root xmlns=\"urn:root\" xmlns:p=\"urn:attribute\"><p:item p:flag=\"a&amp;&lt;&gt;&quot;&#9;&#xA;&#xD;\"/><plain xmlns=\"\"/></root>"
        )
    }

    @Test func generatesPrefixesAndPreservesNodeKinds() throws {
        let document = Node.emptyDocument()
        let doctype = try document.createDocumentType(name: "note", publicID: "public", systemID: "system")
        let root = try document.createElement(named: "root", namespace: .other(nil))
        let item = try document.createElement(named: "item", namespace: .other("urn:item"))
        item.updateAttribute(QualifiedName("name", namespace: "urn:attribute"), value: "value")
        let cdata = try document.createCDATASection("left < right")
        let instruction = try document.createProcessingInstruction(target: "status", data: "ok")
        item.append(cdata)
        root.append(Node(tag: "#comment", data: "note"))
        root.append(item)
        document.append(doctype)
        document.append(instruction)
        document.append(root)

        #expect(
            try XMLSerializer().serializeToString(document)
                == "<!DOCTYPE note PUBLIC \"public\" \"system\"><?status ok?><root><!--note--><item xmlns=\"urn:item\" xmlns:ns1=\"urn:attribute\" ns1:name=\"value\"><![CDATA[left < right]]></item></root>"
        )
    }

    @Test func usesXMLSyntaxForForeignElementsAndHTMLSyntaxForHTML() throws {
        let foreign = Node(tag: "shape", namespace: .svg)
        let html = Node(tag: "div")
        let lineBreak = Node(tag: "br")

        #expect(
            try XMLSerializer().serializeToString(foreign) == "<shape xmlns=\"http://www.w3.org/2000/svg\"/>"
        )
        #expect(
            try XMLSerializer().serializeToString(html)
                == "<div xmlns=\"http://www.w3.org/1999/xhtml\"></div>"
        )
        #expect(
            try XMLSerializer().serializeToString(lineBreak)
                == "<br xmlns=\"http://www.w3.org/1999/xhtml\" />"
        )
    }

    @Test func rejectsCyclicStorageTrees() {
        let root = Node(tag: "root", namespace: .other(nil))
        root.children = [root]

        #expect(throws: XMLSerializer.SerializationError.cyclicTree) {
            try XMLSerializer().serializeToString(root)
        }
    }

    @Test func shadowedPrefixesDoNotLeakStaleAncestorBindings() throws {
        let document = Node.emptyDocument()
        let root = try document.createElement(named: "root", namespace: .other(nil))
        root.updateAttribute(
            QualifiedName("p", namespace: QualifiedName.xmlns, prefix: "xmlns"),
            value: "urn:one"
        )
        let child = try document.createElement(named: "child", namespace: .other(nil))
        child.updateAttribute(
            QualifiedName("p", namespace: QualifiedName.xmlns, prefix: "xmlns"),
            value: "urn:two"
        )
        child.updateAttribute(QualifiedName("old", namespace: "urn:one", prefix: "p"), value: "1")
        child.updateAttribute(QualifiedName("new", namespace: "urn:two", prefix: "p"), value: "2")

        let restored = try document.createElement(named: "restored", namespace: .other(nil))
        restored.updateAttribute(
            QualifiedName("p", namespace: QualifiedName.xmlns, prefix: "xmlns"),
            value: "urn:one"
        )
        child.append(restored)
        root.append(child)
        document.append(root)

        #expect(
            try XMLSerializer().serializeToString(document)
                == "<root xmlns:p=\"urn:one\"><child xmlns:p=\"urn:two\" xmlns:ns1=\"urn:one\" ns1:old=\"1\" p:new=\"2\"><restored xmlns:p=\"urn:one\"/></child></root>"
        )
    }

    @Test func avoidsPrefixCollisionsWhilePreservingPreferredAttributePrefixes() throws {
        let document = Node.emptyDocument()
        let root = try document.createElement(named: "root", namespace: .other(nil))
        root.updateAttribute(
            QualifiedName("p", namespace: QualifiedName.xmlns, prefix: "xmlns"),
            value: "urn:one"
        )
        root.updateAttribute(
            QualifiedName("ns1", namespace: QualifiedName.xmlns, prefix: "xmlns"),
            value: "urn:existing"
        )

        let elementCollision = try document.createElement(named: "p:item", namespace: .other("urn:one"))
        elementCollision.updateAttribute(
            QualifiedName("flag", namespace: "urn:two", prefix: "p"),
            value: "a"
        )
        elementCollision.updateAttribute(QualifiedName("extra", namespace: "urn:three"), value: "b")

        let preferredAttribute = try document.createElement(named: "plain", namespace: .other(nil))
        preferredAttribute.updateAttribute(
            QualifiedName("tag", namespace: "urn:four", prefix: "p"),
            value: "c"
        )

        let siblingAttribute = try document.createElement(named: "attrs", namespace: .other(nil))
        siblingAttribute.updateAttribute(
            QualifiedName("first", namespace: "urn:one", prefix: "p"),
            value: "1"
        )
        siblingAttribute.updateAttribute(
            QualifiedName("second", namespace: "urn:five", prefix: "p"),
            value: "2"
        )

        root.append(elementCollision)
        root.append(preferredAttribute)
        root.append(siblingAttribute)
        document.append(root)

        #expect(
            try XMLSerializer().serializeToString(document)
                == "<root xmlns:p=\"urn:one\" xmlns:ns1=\"urn:existing\"><p:item xmlns:ns2=\"urn:two\" ns2:flag=\"a\" xmlns:ns3=\"urn:three\" ns3:extra=\"b\"/><plain xmlns:p=\"urn:four\" p:tag=\"c\"/><attrs p:first=\"1\" xmlns:ns4=\"urn:five\" ns4:second=\"2\"/></root>"
        )
    }

    @Test func handlesNullNamespaceXmlnsAndEmptyDefaultNamespaceDeclarations() throws {
        let document = Node.emptyDocument()
        let root = try document.createElement(named: "root", namespace: .other("urn:root"))
        let redundantEmpty = try document.createElement(named: "inner", namespace: .other("urn:root"))
        redundantEmpty.updateAttribute(
            QualifiedName("xmlns", namespace: QualifiedName.xmlns),
            value: ""
        )
        let resetToNone = try document.createElement(named: "bare", namespace: .other(nil))
        resetToNone.updateAttribute(
            QualifiedName("xmlns", namespace: QualifiedName.xmlns),
            value: ""
        )
        let nullXmlns = try document.createElement(named: "fake", namespace: .other("urn:root"))
        nullXmlns.setAttribute("xmlns", value: "urn:literal")
        root.append(redundantEmpty)
        root.append(resetToNone)
        root.append(nullXmlns)
        document.append(root)

        #expect(
            try XMLSerializer().serializeToString(document)
                == "<root xmlns=\"urn:root\"><inner/><bare xmlns=\"\"/><fake xmlns=\"urn:literal\"/></root>"
        )
    }

    @Test func omitsRedundantInheritedPrefixDeclarationsWhenPrefixIsReused() throws {
        let document = try #require(
            XMLDocumentParser.parseStrict(
                """
                <root xmlns:p="urn:one"><p:item xmlns:p="urn:one"/><item p:a="1" xmlns:p="urn:one"/></root>
                """
            )
        )

        #expect(
            try XMLSerializer().serializeToString(document)
                == "<root xmlns:p=\"urn:one\"><p:item/><item p:a=\"1\"/></root>"
        )
    }
}
