import Foundation
import Graphics
import Layout
import Networking
import Testing
import Web

@Suite struct NodeTraversalTests {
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
}
