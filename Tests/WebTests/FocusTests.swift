import DOM
import Foundation
import Graphics
import Networking
import Testing
@testable import Web

@Suite struct FocusTests {
    private let origin = URL(string: "https://example.test/")!

    @Test func scriptCannotFocusNonRenderedElementsBeforeFirstPaint() async throws {
        let page = Page(html: """
            <style>section { display:none } input { visibility:hidden }</style>
            <section><button>Hidden</button></section><input>
            <script>
              document.querySelector("button").focus();
              document.querySelector("input").focus();
              document.title = String(document.activeElement === document.body);
            </script>
            """, url: origin)
        try await page.prepare(session: BrowserSession())
        #expect(page.title == "true")
    }

    @Test func scriptFocusTracksTheActiveElementAndDispatchesTransitions() async throws {
        let page = Page(html: """
            <style>
              #second:focus-visible { height: 23px }
              #container:focus-within { width: 41px }
            </style>
            <div id=container><button id=first></button><div id=second tabindex=-1></div></div>
            <script>
              let first = document.getElementById('first');
              let second = document.getElementById('second');
              let events = '';
              first.addEventListener('blur', event => { events += event.relatedTarget === second ? 'b' : 'B'; });
              first.addEventListener('focusout', event => { events += event.relatedTarget === second ? 'o' : 'O'; });
              second.addEventListener('focus', event => { events += event.relatedTarget === first ? 'f' : 'F'; });
              second.addEventListener('focusin', event => { events += event.relatedTarget === first ? 'i' : 'I'; });
              first.focus();
              if (!first.matches(':focus-visible')) events += 'missing-ring';
              second.focus({ preventScroll: true, focusVisible: true });
              document.title = (document.activeElement === second) + ':' + second.tabIndex + ':' + events;
            </script>
            """, url: origin)

        try await page.prepare(session: BrowserSession())

        #expect(page.title == "true:-1:bofi")
        #expect(page.diagnostics.isEmpty)
        let second = try #require(page.document.descendants.first { $0["id"] == "second" })
        let container = try #require(page.document.descendants.first { $0["id"] == "container" })
        let layout = page.layout(viewport: CGSize(width: 100, height: 100))
        #expect(layout.frames[ObjectIdentifier(second)]?.height == 23)
        #expect(layout.frames[ObjectIdentifier(container)]?.width == 41)
    }

    @Test func focusReconcilesTreeChangesAndDoesNotResumeAReentrantTransition() {
        let document = Node(tag: "#document")
        let root = Node(tag: "html")
        let firstParent = Node(tag: "section")
        let secondParent = Node(tag: "section")
        let first = Node(tag: "button")
        let second = Node(tag: "button")
        let third = Node(tag: "button")
        #expect(document.append(root))
        #expect(root.append(firstParent))
        #expect(root.append(secondParent))
        #expect(firstParent.append(first))
        #expect(firstParent.append(second))
        #expect(secondParent.append(third))
        let focus = DocumentFocus(document: document)

        focus.focus(first, visible: true)
        #expect(firstParent.userActionState.contains(.focusWithin))
        #expect(first.userActionState.contains(.focusVisible))
        #expect(secondParent.append(first))
        focus.reconcile()
        #expect(!firstParent.userActionState.contains(.focusWithin))
        #expect(secondParent.userActionState.contains(.focusWithin))

        var secondReceivedFocusIn = false
        _ = second.addEventListener("focus") { _ in focus.focus(third, visible: true) }
        _ = second.addEventListener("focusin") { _ in secondReceivedFocusIn = true }
        focus.focus(second, visible: false)
        #expect(focus.focused === third)
        #expect(!secondReceivedFocusIn)

        #expect(secondParent.remove(third))
        focus.reconcile()
        #expect(focus.focused == nil)
        #expect(!secondParent.userActionState.contains(.focusWithin))
    }
}
