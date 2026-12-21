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
}
