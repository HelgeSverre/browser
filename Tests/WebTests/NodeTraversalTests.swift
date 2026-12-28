import DOM
import Foundation
import Graphics
import Layout
import Networking
import Testing
import Web

@Suite struct NodeTraversalTests {
    @Test func nodeListsIterateSnapshotsAndLiveChildren() async throws {
        let page = Page(
            html: """
                <section><i></i><b></b></section>
                <script>
                  const root = document.querySelector("section");
                  const snapshot = root.querySelectorAll("*"), live = root.childNodes;
                  const observer = new MutationObserver(() => {});
                  observer.observe(root, { childList: true });
                  const seen = [];
                  const result = live.forEach(function (node, index, list) {
                    if (list === live && node === list[index]) this.push(node.localName + index);
                    if (index === 0) root.appendChild(document.createElement("em"));
                  }, seen);
                  const added = observer.takeRecords()[0].addedNodes;
                  const entries = live.entries();
                  const first = entries.next().value;
                  root.firstChild.remove();
                  const next = entries.next().value;
                  const original = [];
                  snapshot.forEach(node => original.push(node.localName));
                  if (result === undefined && first[0] === 0 && first[1] === snapshot[0] &&
                      next[0] === 1 && next[1] === added[0] && entries.next().done &&
                      [...snapshot.keys()].join() === "0,1" && [...added.values()][0] === live[1])
                    document.title = seen.join() + "/" + original.join();
                </script>
                """,
            url: URL(string: "https://example.org/lists")!
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "i0,b1/i,b")
    }

    @Test func valueIterableMethodsBelongToTheNodeListPrototype() async throws {
        let page = Page(
            html: """
                <section><i></i></section>
                <script>
                  const parent = document.querySelector("section");
                  const collection = parent.children;
                  const proto = NodeList.prototype;
                  const methods = ["keys", "values", "entries", "forEach"];
                  if (parent.childNodes instanceof NodeList && parent.querySelectorAll("i") instanceof NodeList &&
                      collection instanceof HTMLCollection && Object.keys(parent.childNodes).join() === "0" &&
                      proto.values === proto[Symbol.iterator] && proto.values === Array.prototype.values &&
                      methods.every(name => proto[name] === Array.prototype[name] && !(name in collection)) &&
                      [...collection][0] === parent.firstChild) document.title = "ok";
                </script>
                """,
            url: URL(string: "https://example.org/lists")!
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "ok")
    }

    @Test func traversalAndCharacterDataStayLiveAcrossTreeMutations() async throws {
        let page = Page(
            html: """
                <style>p { margin: 0 }</style><div id=container>lead<!--note--><i id=middle>inside</i>tail</div><p id=visible>old</p><script>
                  const container = document.getElementById('container');
                  const list = container.childNodes;
                  const lead = list.item(0);
                  const comment = list.item(1);
                  const middle = list.item(2);
                  const tail = list.item(3);
                  const detached = document.createTextNode('😀');
                  const holder = document.createElement('section');
                  const initial = list === container.childNodes && list.length === 4 &&
                    list[0] === lead && list.item(4) === null && container.firstChild === lead &&
                    container.lastChild === tail && lead.previousSibling === null &&
                    lead.nextSibling === comment && comment.previousSibling === lead &&
                    comment.nextSibling === middle && middle.nextSibling === tail &&
                    tail.previousSibling === middle && container.hasChildNodes();
                  const metadata = document.nodeType === 9 && document.nodeName === '#document' &&
                    document.ownerDocument === null && container.nodeType === 1 &&
                    container.nodeName === 'DIV' && container.nodeValue === null &&
                    typeof container.data === 'undefined' && lead.nodeType === 3 &&
                    lead.nodeName === '#text' && lead.nodeValue === 'lead' && lead.length === 4 &&
                    comment.nodeType === 8 && comment.nodeName === '#comment' && comment.data === 'note' &&
                    comment.length === 4 && lead.ownerDocument === document &&
                    comment.ownerDocument === document && detached.ownerDocument === document && detached.length === 2;
                  comment.nodeValue = null;
                  const nullValue = comment.data === '' && comment.length === 0;
                  comment.data = 'meta';
                  lead.nodeValue = 'start';
                  container.appendChild(detached);
                  holder.appendChild(middle);
                  container.removeChild(comment);
                  const updated = list.length === 3 && list[0] === lead && list[1] === tail &&
                    list[2] === detached && container.firstChild === lead && container.lastChild === detached &&
                    lead.nextSibling === tail && tail.previousSibling === lead && tail.nextSibling === detached &&
                    detached.previousSibling === tail && detached.nextSibling === null &&
                    middle.parentNode === holder && middle.previousSibling === null && middle.nextSibling === null &&
                    comment.parentNode === null && comment.data === 'meta' && comment.nodeValue === 'meta' &&
                    container.hasChildNodes();
                  if (initial && metadata && nullValue && updated) document.title = 'ok';
                  setTimeout(() => { document.getElementById('visible').firstChild.data = 'new'; }, 0);
                </script>
                """,
            url: URL(string: "https://example.org/nodes")!
        )

        let session = BrowserSession()
        try await page.prepare(session: session)

        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "ok")
        #expect(try await page.runDueTask(session: session)?.needsLayout == true)
        let visible = try #require(page.document.descendants.first { $0["id"] == "visible" })
        #expect(visible.textContent == "new")
        let result = page.layout(viewport: CGSize(width: 120, height: 80))
        #expect(
            result.displayList.commands.contains {
                if case .text("new", _, _, _, _) = $0 { return true }
                return false
            }
        )
    }

    @Test func connectionStateStyleAncestryAndSiblingHintsFollowRepeatedMutations() async throws {
        let page = Page(
            html: """
                <style id=sheet>#probe { color: rgb(10, 20, 30); }</style>
                <div id=list><span id=a>1</span><span id=b>2</span><span id=c>3</span></div>
                <p id=probe>text</p>
                <script>
                  const list = document.getElementById("list");
                  const a = document.getElementById("a");
                  const b = document.getElementById("b");
                  const c = document.getElementById("c");
                  let shiftsOk = true;
                  for (let i = 0; i < 40; i++) {
                    const temp = document.createElement("em");
                    temp.appendChild(document.createTextNode("t" + i));
                    list.insertBefore(temp, b);
                    if (!temp.isConnected || !temp.firstChild.isConnected ||
                        b.previousSibling !== temp || temp.previousSibling !== a ||
                        temp.nextSibling !== b || c.previousSibling !== b) {
                      shiftsOk = false;
                      break;
                    }
                    list.removeChild(temp);
                    if (temp.isConnected || temp.firstChild.isConnected ||
                        b.previousSibling !== a || a.nextSibling !== b) {
                      shiftsOk = false;
                      break;
                    }
                  }

                  const host = document.createElement("div");
                  const shadow = host.attachShadow({ mode: "open" });
                  const inner = document.createElement("span");
                  shadow.appendChild(inner);
                  const detachedShadow = !host.isConnected && !shadow.isConnected && !inner.isConnected;
                  list.appendChild(host);
                  const connectedShadow = host.isConnected && shadow.isConnected && inner.isConnected;
                  list.removeChild(host);
                  const disconnectedShadow = !host.isConnected && !shadow.isConnected && !inner.isConnected;

                  const tpl = document.createElement("template");
                  const tplChild = document.createElement("b");
                  tpl.content.appendChild(tplChild);
                  list.appendChild(tpl);
                  const templateInert = tpl.isConnected && !tpl.content.isConnected && !tplChild.isConnected;

                  const firstMatch = list.querySelector("span");
                  const allMatches = list.querySelectorAll("span");
                  const selectorsOk = firstMatch === a && allMatches.length === 3 &&
                    allMatches[0] === a && allMatches[1] === b && allMatches[2] === c;

                  const probe = document.getElementById("probe");
                  const beforeColor = getComputedStyle(probe).color;
                  const sheet = document.getElementById("sheet");
                  const extraRule = document.createTextNode(" #probe { color: rgb(40, 50, 60); }");
                  sheet.appendChild(extraRule);
                  const afterAppendColor = getComputedStyle(probe).color;
                  sheet.removeChild(extraRule);
                  const afterRemoveColor = getComputedStyle(probe).color;
                  const styleOk = beforeColor === "rgb(10, 20, 30)" &&
                    afterAppendColor === "rgb(40, 50, 60)" &&
                    afterRemoveColor === "rgb(10, 20, 30)";

                  if (shiftsOk && detachedShadow && connectedShadow && disconnectedShadow &&
                      templateInert && selectorsOk && styleOk) {
                    document.title = "ok";
                  } else {
                    document.title = JSON.stringify({
                      shiftsOk, detachedShadow, connectedShadow, disconnectedShadow,
                      templateInert, selectorsOk, styleOk, beforeColor, afterAppendColor, afterRemoveColor
                    });
                  }
                </script>
                """,
            url: URL(string: "https://example.org/mutations")!
        )
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "ok")
    }

    @Test func parentAndDocumentDeinitClearNonOwningChildLinks() throws {
        let survivingChild: Node
        let survivingDetached: Node
        do {
            let doc = Node(tag: "#document")
            let parent = try doc.createElement(named: "div")
            doc.append(parent)
            let child = try doc.createElement(named: "span")
            try parent.insertSingleDetachedChild(child, before: nil)
            #expect(child.parent === parent)
            #expect(child.ownerDocument === doc)
            #expect(child.isConnected)
            survivingChild = child
            survivingDetached = Node(characterDataTag: "#text", domData: "hello", ownerDocument: doc)
            #expect(survivingDetached.ownerDocument === doc)
        }
        #expect(survivingChild.parent == nil)
        #expect(survivingChild.ownerDocument == nil)
        #expect(!survivingChild.isConnected)
        #expect(survivingDetached.ownerDocument == nil)
    }
}
