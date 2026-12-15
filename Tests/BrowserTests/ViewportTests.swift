import AppKit
import Testing

@testable import Browser

@MainActor
@Suite("Browser viewport", .serialized)
struct ViewportTests {
    @Test func liveResizeReflowsAndClampsScroll() async throws {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 800, height: 300),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let viewport = Viewport()
        window.contentView = viewport
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".html")
        defer { try? FileManager.default.removeItem(at: url) }
        try """
        <style>
        body { margin:0 }
        div { height:50px }
        p { margin:0; font-size:18px; line-height:24px }
        @media (max-width:500px) { div { height:220px } }
        </style>
        <div></div><p>\(String(repeating: "real text with line breaks ", count: 18))</p>
        <a href="/end">Bottom</a>
        """.write(to: url, atomically: true, encoding: .utf8)
        _ = try await viewport.content.navigate(to: url)
        viewport.startPage()
        await viewport.drawing?.value
        let wide = try #require(viewport.frameData)
        #expect(wide.request.size.width == 800)
        #expect(viewport.surface.frame.size == wide.request.size)
        #expect(viewport.surface.contentsGravity == .topLeft)
        #expect(viewport.surface.contentsScale == window.backingScaleFactor)
        window.setContentSize(CGSize(width: 480, height: 300))
        window.setContentSize(wide.request.size)
        await viewport.drawing?.value
        #expect(viewport.frameData?.request == wide.request)
        for width in stride(from: 790, through: 330, by: -10) {
            window.setContentSize(CGSize(width: width, height: 300))
        }
        // While the next paint is pending, AppKit must clip the original bitmap.
        #expect(viewport.bounds.width == 330)
        #expect(viewport.surface.frame.size == wide.request.size)
        await viewport.drawing?.value
        let narrow = try #require(viewport.frameData)
        #expect(narrow.request.size == CGSize(width: 330, height: 300))
        #expect(narrow.height > wide.height + 170)
        if let layer = viewport.surface.sublayers?.first as? CAMetalLayer {
            #expect(narrow.image == nil)
            #expect(layer.drawableSize.width == 330 * window.backingScaleFactor)
            #expect(layer.frame.size == narrow.request.size)
        } else {
            #expect(narrow.image?.width == Int(330 * window.backingScaleFactor))
        }
        #expect(viewport.surface.frame.size == narrow.request.size)
        let previous = try #require(wide.links.first)
        let moved = try #require(narrow.links.first)
        #expect(moved.rect.minY > previous.rect.minY + 170)

        viewport.scroll(by: 10_000)
        await viewport.drawing?.value
        let scrolled = try #require(viewport.frameData)
        #expect(scrolled.request.scroll == narrow.height - 300)
        #expect(scrolled.links[0].rect.minY < 300)
        window.setContentSize(CGSize(width: 800, height: 640))
        await viewport.drawing?.value
        let final = try #require(viewport.frameData)
        #expect(final.request.scroll == 0)
        #expect(final.request.size == viewport.bounds.size)
        #expect(final.height < 640)
        #expect(final.links.first?.rect.minY == previous.rect.minY)
    }
}
