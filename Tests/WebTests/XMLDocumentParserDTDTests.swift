import Foundation
import Testing

@testable import DOM
@testable import Web

@Suite("XMLDocumentParser internal DTD subset: ENTITY and ATTLIST")
struct XMLDocumentParserDTDTests {
    @Test func expandsInternalGeneralEntitiesInContentAndAttributes() throws {
        let xml = #"""
            <!DOCTYPE doc [
              <!ENTITY greeting "Hello">
              <!ENTITY target "World">
              <!ENTITY greeting "Overridden">
              <!ENTITY full "&greeting;, &target;&#33;">
              <!ENTITY nested "<item kind='note'>&full;</item>">
            ]>
            <doc label="&greeting; &target;" title="&full;">&nested; &target;</doc>
            """#

        let doc = try XMLDocumentParser.parseResult(xml).get()
        let root = try #require(doc.firstElementChild)
        #expect(root.tag == "doc")
        #expect(root.attribute(qualified: "label")?.value == "Hello World")
        #expect(root.attribute(qualified: "title")?.value == "Hello, World!")
        #expect(root.elementChildren.count == 1)
        let item = try #require(root.firstElementChild)
        #expect(item.tag == "item")
        #expect(item.attribute(qualified: "kind")?.value == "note")
        #expect(item.textContent == "Hello, World!")
        #expect(root.textContent == "Hello, World! World")
    }

    @Test func expandsCharacterReferencesAtEntityDeclarationTime() throws {
        let xml = #"""
            <!DOCTYPE doc [
              <!ENTITY escapedLT "&#38;#60;">
              <!ENTITY markup "&#60;em&#62;hi&#60;/em&#62;">
              <!ENTITY ampRef "a &amp; b">
            ]>
            <doc attr="&escapedLT;" both="&ampRef;">&escapedLT; &markup; &ampRef;</doc>
            """#

        let doc = try XMLDocumentParser.parseResult(xml).get()
        let root = try #require(doc.firstElementChild)
        #expect(root.attribute(qualified: "attr")?.value == "<")
        #expect(root.attribute(qualified: "both")?.value == "a & b")
        #expect(root.elementChildren.count == 1)
        #expect(root.firstElementChild?.tag == "em")
        #expect(root.firstElementChild?.textContent == "hi")
        #expect(root.textContent == "< hi a & b")
    }

    @Test func rejectsLessThanInExpandedAttributeValues() {
        let xmlWithLiteralLT = #"""
            <!DOCTYPE doc [
              <!ENTITY bad "&#60;tag&#62;">
            ]>
            <doc a="&bad;"/>
            """#
        #expect(XMLDocumentParser.parseStrict(xmlWithLiteralLT) == nil)

        let xmlWithDefaultLT = #"""
            <!DOCTYPE doc [
              <!ENTITY bad "a &#60; b">
              <!ATTLIST doc a CDATA "&bad;">
            ]>
            <doc/>
            """#
        #expect(XMLDocumentParser.parseStrict(xmlWithDefaultLT) == nil)
    }

    @Test func rejectsUnbalancedMarkupInContentEntities() {
        let unclosedInEntity = #"""
            <!DOCTYPE doc [
              <!ENTITY open "<a>">
              <!ENTITY close "</a>">
            ]>
            <doc>&open;&close;</doc>
            """#
        #expect(XMLDocumentParser.parseStrict(unclosedInEntity) == nil)

        let closingOuterInEntity = #"""
            <!DOCTYPE doc [
              <!ENTITY close "</doc>">
            ]>
            <doc>&close;<doc/>
            """#
        #expect(XMLDocumentParser.parseStrict(closingOuterInEntity) == nil)
    }

    @Test func detectsDirectAndIndirectEntityCyclesWhileAllowingDAGReuse() throws {
        let directCycle = #"""
            <!DOCTYPE doc [
              <!ENTITY a "&a;">
            ]>
            <doc>&a;</doc>
            """#
        #expect(XMLDocumentParser.parseStrict(directCycle) == nil)

        let indirectCycle = #"""
            <!DOCTYPE doc [
              <!ENTITY a "&b;">
              <!ENTITY b "&c;">
              <!ENTITY c "&a;">
            ]>
            <doc>&a;</doc>
            """#
        #expect(XMLDocumentParser.parseStrict(indirectCycle) == nil)

        let attrCycle = #"""
            <!DOCTYPE doc [
              <!ENTITY a "&b;">
              <!ENTITY b "&a;">
            ]>
            <doc x="&a;"/>
            """#
        #expect(XMLDocumentParser.parseStrict(attrCycle) == nil)

        let dagReuse = #"""
            <!DOCTYPE doc [
              <!ENTITY leaf "x">
              <!ENTITY pair "&leaf;&leaf;">
              <!ENTITY quad "&pair;&pair;">
            ]>
            <doc v="&quad;">&quad;</doc>
            """#
        let doc = try XMLDocumentParser.parseResult(dagReuse).get()
        #expect(doc.firstElementChild?.attribute(qualified: "v")?.value == "xxxx")
        #expect(doc.firstElementChild?.textContent == "xxxx")
    }

    @Test func rejectsExponentialEntityAmplification() {
        let billionLaughs = #"""
            <!DOCTYPE doc [
              <!ENTITY e0 "xxxxxxxxxx">
              <!ENTITY e1 "&e0;&e0;&e0;&e0;&e0;&e0;&e0;&e0;&e0;&e0;">
              <!ENTITY e2 "&e1;&e1;&e1;&e1;&e1;&e1;&e1;&e1;&e1;&e1;">
              <!ENTITY e3 "&e2;&e2;&e2;&e2;&e2;&e2;&e2;&e2;&e2;&e2;">
              <!ENTITY e4 "&e3;&e3;&e3;&e3;&e3;&e3;&e3;&e3;&e3;&e3;">
              <!ENTITY e5 "&e4;&e4;&e4;&e4;&e4;&e4;&e4;&e4;&e4;&e4;">
            ]>
            <doc>&e5;</doc>
            """#
        #expect(XMLDocumentParser.parseStrict(billionLaughs) == nil)

        let attrBomb = #"""
            <!DOCTYPE doc [
              <!ENTITY e0 "xxxxxxxxxx">
              <!ENTITY e1 "&e0;&e0;&e0;&e0;&e0;&e0;&e0;&e0;&e0;&e0;">
              <!ENTITY e2 "&e1;&e1;&e1;&e1;&e1;&e1;&e1;&e1;&e1;&e1;">
              <!ENTITY e3 "&e2;&e2;&e2;&e2;&e2;&e2;&e2;&e2;&e2;&e2;">
              <!ENTITY e4 "&e3;&e3;&e3;&e3;&e3;&e3;&e3;&e3;&e3;&e3;">
              <!ENTITY e5 "&e4;&e4;&e4;&e4;&e4;&e4;&e4;&e4;&e4;&e4;">
            ]>
            <doc a="&e5;"/>
            """#
        #expect(XMLDocumentParser.parseStrict(attrBomb) == nil)
    }

    @Test func gracefullySkipsExternalAndParameterEntities() throws {
        let xml = #"""
            <!DOCTYPE doc [
              <!ENTITY % param "<!ENTITY ignored 'nope'>">
              %param;
              <!ENTITY ext SYSTEM "https://example.invalid/external.xml">
              <!ENTITY pub PUBLIC "-//Example//ENT//EN" "https://example.invalid/pub.xml">
              <!ENTITY ext "should-not-override-first-wins">
              <!ENTITY img SYSTEM "https://example.invalid/pic.bin" NDATA raw>
              <!ENTITY local "ok">
              <!ELEMENT doc (#PCDATA)>
              <!NOTATION raw SYSTEM "image/raw">
              <!-- comment in dtd -->
              <?dtd-pi data?>
            ]>
            <doc>&ext;&pub;&local;</doc>
            """#

        let doc = try XMLDocumentParser.parseResult(xml).get()
        let root = try #require(doc.firstElementChild)
        #expect(root.textContent == "ok")

        let extInAttr = #"""
            <!DOCTYPE doc [
              <!ENTITY ext SYSTEM "https://example.invalid/external.xml">
            ]>
            <doc a="&ext;"/>
            """#
        #expect(XMLDocumentParser.parseStrict(extInAttr) == nil)

        let unparsedRef = #"""
            <!DOCTYPE doc [
              <!ENTITY img SYSTEM "https://example.invalid/pic.bin" NDATA raw>
            ]>
            <doc>&img;</doc>
            """#
        #expect(XMLDocumentParser.parseStrict(unparsedRef) == nil)
    }

    @Test func appliesAttlistDefaultsFixedAndFirstWinsAcrossDeclarations() throws {
        let xml = #"""
            <!DOCTYPE root [
              <!ENTITY ver "2.0">
              <!ATTLIST root
                mode (fast | slow | 1) "fast"
                version CDATA #FIXED "&ver;"
                id ID #REQUIRED
                opt CDATA #IMPLIED
              >
              <!ATTLIST root
                mode (fast | slow) "slow"
                opt CDATA "ignored-after-implied"
                extra CDATA "merged"
              >
            ]>
            <root id="r1"><child/></root>
            """#

        let doc = try XMLDocumentParser.parseResult(xml).get()
        let root = try #require(doc.firstElementChild)
        #expect(root.attribute(qualified: "mode")?.value == "fast")
        #expect(root.attribute(qualified: "version")?.value == "2.0")
        #expect(root.attribute(qualified: "id")?.value == "r1")
        #expect(root.attribute(qualified: "opt") == nil)
        #expect(root.attribute(qualified: "extra")?.value == "merged")

        // Explicit attribute overrides default.
        let xmlExplicit = #"""
            <!DOCTYPE root [
              <!ATTLIST root mode (fast | slow) "fast" extra CDATA "default">
            ]>
            <root mode="slow" extra="custom"/>
            """#
        let doc2 = try XMLDocumentParser.parseResult(xmlExplicit).get()
        let root2 = try #require(doc2.firstElementChild)
        #expect(root2.attribute(qualified: "mode")?.value == "slow")
        #expect(root2.attribute(qualified: "extra")?.value == "custom")
    }

    @Test func appliesDefaultAndFixedNamespaceDeclarations() throws {
        let xml = #"""
            <!DOCTYPE ns:root [
              <!ATTLIST ns:root
                xmlns CDATA #FIXED "http://example.org/default"
                xmlns:ns CDATA "http://example.org/prefixed"
              >
              <!ATTLIST child
                xml:lang NMTOKEN "  en  "
              >
            ]>
            <ns:root><child/></ns:root>
            """#

        let doc = try XMLDocumentParser.parseResult(xml).get()
        let root = try #require(doc.firstElementChild)
        #expect(root.tag == "root")
        #expect(root.prefix == "ns")
        #expect(root.namespace == .other("http://example.org/prefixed"))
        #expect(root.attribute(qualified: "xmlns")?.value == "http://example.org/default")
        #expect(root.attribute(qualified: "xmlns:ns")?.value == "http://example.org/prefixed")

        let child = try #require(root.firstElementChild)
        #expect(child.tag == "child")
        #expect(child.namespace == .other("http://example.org/default"))
        #expect(
            child.attributeList[QualifiedName("lang", namespace: QualifiedName.xml, prefix: "xml")] == "en"
        )
    }

    @Test func normalizesCDATAAndNonCDATAAttributeValuesPerSpec() throws {
        let xml = #"""
            <!DOCTYPE item [
              <!ENTITY d "&#xD;">
              <!ENTITY a "&#xD;&#xA;">
              <!ATTLIST item
                cd CDATA #IMPLIED
                nm NMTOKENS #IMPLIED
                defNm NMTOKENS "  alpha   beta  "
                defCd CDATA "  alpha&#9;beta  "
                enumAttr (one | two) "  one  "
              >
            ]>
            <item
              cd="  &#x9; a   b &d; c &a; "
              nm="  a   &#x9;  b  &#x20;&#x20; c &d; "
            />
            """#

        let doc = try XMLDocumentParser.parseResult(xml).get()
        let item = try #require(doc.firstElementChild)
        // CDATA preserves leading/trailing/multiple spaces and literal char refs, converts entity whitespace to space.
        #expect(item.attribute(qualified: "cd")?.value == "  \t a   b   c    ")
        // Non-CDATA collapses/strips #x20 (including from &#x20; and entity &d;) while preserving &#x9;.
        #expect(item.attribute(qualified: "nm")?.value == "a \t b c")
        #expect(item.attribute(qualified: "defNm")?.value == "alpha beta")
        #expect(item.attribute(qualified: "defCd")?.value == "  alpha\tbeta  ")
        #expect(item.attribute(qualified: "enumAttr")?.value == "one")
    }
}
