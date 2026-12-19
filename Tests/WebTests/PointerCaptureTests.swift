import DOM
import Foundation
import Networking
import Testing

@testable import Web

@Suite struct PointerCaptureTests {
    @Test func captureRetargetsTheDragUntilReleaseOrCancel() async throws {
        let page = Page(
            html: """
                <body id=area><div id=handle>drag</div>
                <script>
                const handle = document.querySelector("#handle"), log = [];
                const record = entry => { log.push(entry); document.title = log.join(" "); };
                for (const type of ["pointerdown", "pointermove", "pointerup", "pointercancel",
                    "gotpointercapture", "lostpointercapture", "mousemove", "mouseup"]) {
                    document.addEventListener(type, e => {
                        const id = type === "pointerdown" ? e.pointerId + e.pointerType : "";
                        record(type + id + "@" + e.target.id);
                    }, true);
                }
                for (const id of [7, 0]) {
                    try { handle.setPointerCapture(id); } catch (e) { record(e.name); }
                }
                handle.releasePointerCapture(1);
                record("released");
                handle.onpointerdown = e => {
                    handle.setPointerCapture(e.pointerId);
                    record("has:" + handle.hasPointerCapture(e.pointerId));
                };
                handle.onlostpointercapture = e => record("has:" + handle.hasPointerCapture(e.pointerId));
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        let handle = try #require(page.document.descendants.first { $0["id"] == "handle" })
        let area = try #require(page.document.descendants.first { $0.tag == "body" })
        func point(_ phase: DocumentInput.PointerPhase, at target: Node) async throws {
            var mouse = MouseEventDetails()
            mouse.buttons = phase == .up || phase == .cancel ? 0 : 1
            let id = ObjectIdentifier(target)
            let input = DocumentInput(
                documentID: ObjectIdentifier(page.document),
                action: .pointer(phase, target: id, focus: nil, mouse: mouse)
            )
            _ = try await page.runDueTask(session: session, input: input)
        }
        // The drag leaves the handle, but its events stay with the handle.
        try await point(.down, at: handle)
        try await point(.move, at: area)
        try await point(.up, at: area)
        try await point(.move, at: area)
        try await point(.down, at: handle)
        try await point(.cancel, at: handle)
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title.split(separator: " ") == [
                "NotFoundError", "NotFoundError", "released",
                "pointerdown1mouse@handle", "has:true",
                "gotpointercapture@handle", "pointermove@handle", "mousemove@handle",
                "pointerup@handle", "lostpointercapture@handle", "has:false", "mouseup@handle",
                "pointermove@area", "mousemove@area",
                "pointerdown1mouse@handle", "has:true",
                "gotpointercapture@handle", "pointercancel@handle", "lostpointercapture@handle", "has:false",
            ]
        )
    }

    @Test func captureOnMoveAndExplicitReleaseValidateStateAndPointerId() async throws {
        let page = Page(
            html: """
                <body id=area><div id=dial>dial</div>
                <script>
                const dial = document.querySelector("#dial"), log = [];
                const record = entry => { log.push(entry); document.title = log.join(" "); };
                try { dial.releasePointerCapture(9); } catch (e) { record("rel:" + e.name); }
                record("has9:" + dial.hasPointerCapture(9));
                try { document.createElement("div").setPointerCapture(1); } catch (e) { record("disc:" + e.name); }
                let captured = false;
                for (const type of ["gotpointercapture", "lostpointercapture", "pointermove"]) {
                    document.addEventListener(type, e => record(type + "@" + e.target.id), true);
                }
                dial.onpointermove = e => {
                    if (!captured) {
                        captured = true;
                        dial.setPointerCapture(e.pointerId);
                    } else if (dial.hasPointerCapture(e.pointerId)) {
                        dial.releasePointerCapture(e.pointerId);
                    }
                };
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(session: session)
        let dial = try #require(page.document.descendants.first { $0["id"] == "dial" })
        let area = try #require(page.document.descendants.first { $0.tag == "body" })
        func point(_ phase: DocumentInput.PointerPhase, at target: Node) async throws {
            var mouse = MouseEventDetails()
            mouse.buttons = phase == .up || phase == .cancel ? 0 : 1
            let input = DocumentInput(
                documentID: ObjectIdentifier(page.document),
                action: .pointer(phase, target: ObjectIdentifier(target), focus: nil, mouse: mouse)
            )
            _ = try await page.runDueTask(session: session, input: input)
        }
        try await point(.down, at: dial)
        try await point(.move, at: dial)
        // Leaves dial while captured; handler releases capture on this move.
        try await point(.move, at: area)
        // Next move fires lostpointercapture and delivers to area.
        try await point(.move, at: area)
        try await point(.up, at: area)
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title.split(separator: " ") == [
                "rel:NotFoundError", "has9:false", "disc:InvalidStateError",
                "pointermove@dial",
                "gotpointercapture@dial", "pointermove@dial",
                "lostpointercapture@dial", "pointermove@area",
            ]
        )
    }
}
