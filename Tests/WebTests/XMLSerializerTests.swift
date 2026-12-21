import Foundation
import Networking
import Testing

@testable import Web

@Suite("XMLSerializer")
struct XMLSerializerTests {
    @Test func exposesTheWindowInterfaceAndSerializesNodeKinds() async throws {
        let page = Page(
            html: """
                <script>
                const serializer = new XMLSerializer();
                const failures = [];
                for (const invoke of [
                  () => serializer.serializeToString(),
                  () => serializer.serializeToString({})
                ]) {
                  try { invoke(); }
                  catch (error) { failures.push(error.name); }
                }
                try { XMLSerializer.prototype.serializeToString.call({}, document); }
                catch (error) { failures.push(error.name); }
                const attached = document.createAttribute('data-attached');
                document.documentElement.setAttributeNode(attached);
                const detached = document.createAttribute('data-detached');
                const namespaced = document.createElementNS('urn:example:xml-serializer', 'example:item');
                const documentResult = serializer.serializeToString(document);
                document.title = [
                  typeof XMLSerializer,
                  XMLSerializer.length,
                  XMLSerializer.prototype.serializeToString.length,
                  serializer instanceof XMLSerializer,
                  Object.prototype.toString.call(serializer),
                  typeof documentResult,
                  serializer.serializeToString(document.createTextNode('plain text')),
                  serializer.serializeToString(document.createComment('note')),
                  serializer.serializeToString(document.createDocumentFragment()).length,
                  serializer.serializeToString(attached).length,
                  serializer.serializeToString(detached).length,
                  serializer.serializeToString(namespaced).includes('urn:example:xml-serializer'),
                  failures.join(',')
                ].join('|');
                </script>
                """,
            url: URL(string: "https://example.test/")!
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)

        #expect(
            page.title
                == "function|0|1|true|[object XMLSerializer]|string|plain text|<!--note-->|0|0|0|true|TypeError,TypeError,TypeError"
        )
        #expect(page.diagnostics.isEmpty)
    }
}
