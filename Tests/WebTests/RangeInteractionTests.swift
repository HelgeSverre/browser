import DOM
import Foundation
import Layout
import Networking
import Testing

@testable import Web

@Suite struct RangeInteractionTests {
    @Test func numericWritesUseTheSameStepGridAndStaySilent() async throws {
        let page = Page(
            html: """
                <input type=range min=-1 max=1 step=.3>
                <script>
                const slider = document.querySelector("input"), log = [];
                document.oninput = document.onchange = e => log.push(e.type);
                slider.valueAsNumber = -0.55;
                log.push(slider.value, slider.valueAsNumber);
                slider.stepUp(20);
                log.push(slider.value);
                slider.valueAsNumber = NaN;
                log.push(slider.value);
                slider.step = "any";
                slider.valueAsNumber = .12;
                log.push(slider.value);
                try { slider.stepDown(); } catch (e) { log.push(e.name); }
                try { slider.valueAsNumber = Infinity; } catch (e) { log.push(e.name); }
                document.title = log.join();
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        try await page.prepare(session: BrowserSession())
        #expect(page.diagnostics.isEmpty)
        #expect(page.title == "-0.4,-0.4,0.8,-0.1,0.12,InvalidStateError,TypeError")
    }

    @Test func keyboardRespectsDirectionCancellationAndStepBounds() async throws {
        let page = Page(
            html: """
                <input type=range style="direction:rtl" min=1 max=8 step=2 value=3>
                <script>
                const field = document.querySelector("input");
                field.addEventListener("keydown", e => { if (e.key === "ArrowDown") e.preventDefault(); });
                document.oninput = document.onchange = e => document.title += e.type + field.value + "|";
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(
            session: session,
            viewport: LayoutViewport(size: CGSize(width: 320, height: 120))
        )
        let slider = try #require(page.document.descendants.first { $0.tag == "input" })
        func send(_ action: DocumentInput.Action) async throws {
            let input = DocumentInput(documentID: ObjectIdentifier(page.document), action: action)
            _ = try await page.runDueTask(session: session, input: input)
        }
        try await send(.focus(ObjectIdentifier(slider)))
        for key in ["ArrowLeft", "ArrowDown", "End", "ArrowUp", "ArrowRight", "Home"] {
            let details = KeyboardEventDetails(key: key, code: key)
            try await send(.key(details, down: true))
            try await send(.key(details, down: false))
        }
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title.split(separator: "|") == [
                "input5", "change5", "input7", "change7", "input5", "change5", "input1", "change1",
            ]
        )
    }

    @Test func dragTracksOutsideTheControlAndCommitsOnceOnRelease() async throws {
        let page = Page(
            html: """
                <style>body { margin:0 } input { display:block; margin:0; padding:0; border:0; width:116px; height:16px }</style>
                <input type=range value=50 step=10>
                <script>
                const field = document.querySelector("input");
                field.addEventListener("mousedown", e => e.preventDefault(), {once:true});
                document.oninput = document.onchange = e => document.title += e.type + field.value + "|";
                </script>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(
            session: session,
            viewport: LayoutViewport(size: CGSize(width: 320, height: 120))
        )
        let slider = try #require(page.document.descendants.first { $0.tag == "input" })
        func point(_ phase: DocumentInput.PointerPhase, _ x: Double) async throws {
            let id = x > 116 ? nil : ObjectIdentifier(slider)
            var mouse = MouseEventDetails()
            mouse.buttons = phase == .up ? 0 : 1
            mouse.clientX = x
            mouse.clientY = 8
            let input = DocumentInput(
                documentID: ObjectIdentifier(page.document),
                action: .pointer(phase, target: id, focus: id, mouse: mouse)
            )
            _ = try await page.runDueTask(session: session, input: input)
        }
        try await point(.down, 8)
        try await point(.up, 8)
        #expect(slider.controlValue == "50")
        try await point(.down, 28)
        try await point(.move, 31)
        try await point(.move, 170)
        #expect(slider.controlValue == "100")
        try await point(.up, 170)
        try await point(.down, 28)
        try await point(.move, 108)
        try await point(.up, 108)
        try await point(.down, 68)
        try await point(.cancel, 68)
        try await point(.move, 8)
        try await point(.up, 8)
        #expect(slider.controlValue == "60")
        slider.setAttribute("disabled", value: "")
        try await point(.down, 8)
        try await point(.up, 8)
        #expect(page.diagnostics.isEmpty)
        #expect(
            page.title.split(separator: "|") == [
                "input20", "input100", "change100", "input20", "input100", "input60",
            ]
        )
    }

    @Test func scriptlessDragKeepsTheGrabOffsetOnARightToLeftTrack() async throws {
        let page = Page(
            html: """
                <style>body { margin:0 } input { display:block; margin:0; padding:0; border:0; width:116px; height:16px }</style>
                <input type=range dir=rtl min=0 max=10 value=5 step=.1>
                """,
            url: URL(string: "https://example.org/")!
        )
        defer { page.close() }
        let session = BrowserSession()
        try await page.prepare(
            session: session,
            scripting: false,
            viewport: LayoutViewport(size: CGSize(width: 320, height: 120))
        )
        let slider = try #require(page.document.descendants.first { $0.tag == "input" })
        let id = ObjectIdentifier(slider)
        var mouse = MouseEventDetails()
        mouse.buttons = 1
        mouse.clientX = 62
        mouse.clientY = 8
        func point(_ phase: DocumentInput.PointerPhase) async throws -> Bool {
            let input = DocumentInput(
                documentID: ObjectIdentifier(page.document),
                action: .pointer(phase, target: id, focus: id, mouse: mouse)
            )
            return try await page.runDueTask(session: session, input: input)?.needsLayout == true
        }
        let pressed = try await point(.down)
        #expect(!pressed)
        #expect(slider.controlValue == "5")
        mouse.clientX += 21
        let moved = try await point(.move)
        #expect(moved)
        #expect(slider.controlValue == "2.9")
        mouse.buttons = 0
        _ = try await point(.up)

        slider.setAttribute("step", value: "any")
        slider.setControlValue("0.1")
        mouse.buttons = 1
        mouse.clientX = 108
        let grabbed = try await point(.down)
        #expect(!grabbed)
        mouse.clientX = 50
        _ = try await point(.move)
        mouse.clientX = 108
        _ = try await point(.move)
        #expect(slider.controlValue == "0.1")
    }
}
