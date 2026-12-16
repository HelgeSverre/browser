import Foundation
import Networking
import Testing
import Web

@Suite struct NodeInterfaceTests {
    private let url = URL(string: "https://example.org/")!

    @Test func nodeInterfacesFollowTheTreeAndNamespace() async throws {
        let page = Page(
            html: """
                <section>one<!--two--></section><svg></svg>
                <script>
                  const parent = document.querySelector("section");
                  const text = parent.firstChild, comment = parent.lastChild;
                  const graphic = document.querySelector("svg");
                  if (document instanceof Document && document instanceof Node &&
                      document instanceof EventTarget && !(document instanceof Element) &&
                      parent instanceof HTMLElement && parent instanceof Element && parent instanceof Node &&
                      text instanceof Text && comment instanceof Comment &&
                      text instanceof CharacterData && comment instanceof CharacterData &&
                      text instanceof Node && !(text instanceof Element) && !(comment instanceof Element) &&
                      graphic instanceof Element && !(graphic instanceof HTMLElement) &&
                      Object.getPrototypeOf(HTMLElement) === Element &&
                      Object.getPrototypeOf(Element.prototype) === Node.prototype &&
                      Object.prototype.toString.call(comment) === "[object Comment]") {
                    try { new Element(); } catch (error) { document.title = error.name; }
                  }
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "TypeError")
    }

    @Test func sharedMethodsUseTheActualReceiverAndStayInTheirRealm() async throws {
        let page = Page(
            html: """
                <script>
                  const first = document.body;
                  const proto = window.Element.prototype;
                  const set = first.setAttribute;
                  proto.describe = function () { return this.localName };
                  proto.setAttribute = function (name, value) { set.call(this, name, this.describe() + value); };
                  window.Element = null;
                  const other = document.createElement("aside");
                  if (other.setAttribute === proto.setAttribute && !first.hasOwnProperty("getAttribute") &&
                      proto.propertyIsEnumerable("getAttribute") && first.getAttribute === other.getAttribute &&
                      set.length === 2) {
                    first.setAttribute.call(other, "title", "!");
                    set.call(first, "TITLE", { toString() { return "body" } });
                    document.title = other.getAttribute("title") + first.getAttribute("title");
                  }
                </script>
                """,
            url: url
        )
        let session = BrowserSession()
        try await page.prepare(session: session)
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "aside!body")

        let fresh = Page(
            html: "<script>document.title = typeof document.body.describe + ':' + typeof Element</script>",
            url: url
        )
        try await fresh.prepare(session: session)
        #expect(fresh.diagnostics.isEmpty)
        #expect(fresh.title == "undefined:function")
    }

    @Test func rootAndSelectorMethodsTrackMoves() async throws {
        let page = Page(
            html: """
                <script>
                  const parent = document.createElement("article");
                  const child = document.createElement("span");
                  const getRoot = Node.prototype.getRootNode;
                  const detached = child.getRootNode() === child;
                  parent.appendChild(child);
                  const nested = getRoot.call(child) === parent && Element.prototype.matches.call(child, "span") &&
                    Element.prototype.closest.call(child, "article") === parent;
                  document.body.appendChild(parent);
                  if (detached && nested && child.getRootNode({ composed: true }) === document &&
                      getRoot.call(document) === document) document.title = "ok";
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "ok")
    }

    @Test func elementOperationsRejectNonElementsAndPrototypeImpostors() async throws {
        let page = Page(
            html: """
                <script>
                  const proto = Element.prototype;
                  const fake = Object.create(proto);
                  const getter = Object.getOwnPropertyDescriptor(proto, "localName").get;
                  const checks = [
                    () => Node.prototype.getRootNode.call(fake),
                    () => proto.getAttribute.call(fake, "title"),
                    () => proto.hasAttribute.call(document, "id"),
                    () => proto.setAttribute.call(document.createTextNode(""), "id", "x"),
                    () => proto.removeAttribute.call(null, "title"),
                    () => getter.call(fake)
                  ];
                  document.title = checks.every(check => {
                    try { check(); } catch (error) { return error instanceof TypeError; }
                  }) ? "ok" : "missed";
                </script>
                """,
            url: url
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "ok")
    }
}
