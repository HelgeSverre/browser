import CoreGraphics
import DOM
import Foundation
import Layout
import Networking
import Rendering
import Synchronization
import Web

enum InteractionBenchmarks {
    private enum Change: String, CaseIterable {
        case hover = "hover.paint"
        case paint = "attribute.paint"
        case unchanged = "attribute.unchanged"
        case geometry = "attribute.geometry"

        var attribute: String? {
            switch self {
            case .hover: nil
            case .paint: "data-tone"
            case .unchanged: "data-note"
            case .geometry: "data-height"
            }
        }
    }

    private static let rows = 256
    private static let rowHeight = 24.0
    private static let expandedHeight = 32.0
    private static let viewport = CGSize(width: 240, height: 120)

    static func make() -> [Benchmark] { Change.allCases.map(workload) + [visibility()] }

    private static func workload(_ change: Change) -> Benchmark {
        Benchmark("interaction.\(change.rawValue)", unit: "transitions") {
            let session = BrowserSession()
            let page = Page(
                html: markup(attribute: change.attribute),
                url: URL(fileURLWithPath: "/interaction.html")
            )
            try await page.prepare(session: session)
            let nodes = page.document.descendants
            guard let subject = nodes.first(where: { $0["id"] == "subject" }),
                let driver = nodes.first(where: { $0["id"] == "driver" })
            else { throw BenchmarkError.invalidResult("Missing interaction targets") }

            func pointer(_ phase: DocumentInput.PointerPhase, overSubject: Bool) -> DocumentInput {
                var mouse = MouseEventDetails()
                mouse.clientX = 8
                mouse.clientY = overSubject ? 8 : 40
                return DocumentInput(
                    documentID: ObjectIdentifier(page.document),
                    action: .pointer(
                        phase,
                        target: ObjectIdentifier(overSubject ? subject : driver),
                        focus: nil,
                        mouse: mouse
                    )
                )
            }

            _ = try await page.runDueTask(session: session, input: pointer(.boundary, overSubject: false))
            let initialLayout = page.makeLayout(viewport: viewport)
            let initialFrames = initialLayout.paint(scroll: 0).frames
            var layout: LayoutEngine? = initialLayout
            var enabled = false
            // Time the event and content update together. Both lanes already have a live document and layout.
            return Trial.asynchronous(
                {
                    let input = pointer(.move, overSubject: !enabled)
                    guard let update = try await page.runDueTask(session: session, input: input) else {
                        throw BenchmarkError.invalidResult("No document task update")
                    }
                    _ = update.applyLayout(to: &layout)
                    if layout == nil { layout = page.makeLayout(viewport: viewport) }
                    enabled.toggle()
                    return enabled
                },
                check: { enabled in
                    if let attribute = change.attribute, (subject[attribute] != nil) != enabled {
                        return false
                    }

                    guard let layout else { return false }
                    let result = layout.paint(scroll: 0)
                    let fresh = page.makeLayout(viewport: viewport).paint(scroll: 0)
                    let changesGeometry = enabled && change == .geometry
                    let height = changesGeometry ? expandedHeight : rowHeight
                    guard result.frames == fresh.frames, result.contentHeight == fresh.contentHeight,
                        result.contentHeight == Double(rows - 1) * rowHeight + height,
                        changesGeometry || result.frames == initialFrames,
                        result.frames[ObjectIdentifier(subject)]?.height == CGFloat(height),
                        result.frames[ObjectIdentifier(driver)]?.minY == CGFloat(height)
                    else { return false }

                    let image = try SoftwareRenderer.render(result.displayList)
                    let comparison = try SoftwareRenderer.render(fresh.displayList)
                    guard let pixels = image.dataProvider?.data,
                        let reference = comparison.dataProvider?.data,
                        CFEqual(pixels, reference)
                    else { return false }
                    let color: SIMD4<UInt8> =
                        enabled && (change == .hover || change == .paint)
                        ? SIMD4(204, 102, 34, 255)
                        : SIMD4(34, 51, 68, 255)
                    return image.checkPixels(size: viewport) { $0(8, 8) == color }
                }
            )
        }
    }

    /// Time a complete open/close cycle, including the pixels for each visible state.
    /// Advance the document clock to each animation frame instead of timing a display wait.
    private static func visibility() -> Benchmark {
        Benchmark("interaction.visibility.frames", unit: "cycles") {
            let session = BrowserSession()
            let clock = Mutex(ContinuousClock.now)
            let page = Page(
                html: """
                    <!doctype html>
                    <style>
                      body { margin: 0 }
                      div { height: \(rowHeight)px; background: #223344 }
                      .expanded { background: #cc6622 }
                      #panel { background: #55aa77; display: none }
                    </style>
                    <div id=control></div><div id=panel></div>
                    \(String(repeating: "<div></div>", count: rows))
                    <script>
                      const control = document.getElementById("control");
                      const panel = document.getElementById("panel");
                      control.addEventListener("click", () => {
                        const open = control.classList.toggle("expanded");
                        requestAnimationFrame(() => { panel.style.display = open ? "block" : "none"; });
                      });
                    </script>
                    """,
                url: URL(fileURLWithPath: "/visibility.html")
            )
            try await page.prepare(session: session, now: { clock.withLock { $0 } })
            guard let control = page.document.descendants.first(where: { $0["id"] == "control" }) else {
                throw BenchmarkError.invalidResult("Missing visibility control")
            }
            var layout: LayoutEngine? = page.makeLayout(viewport: viewport)
            func input(_ phase: DocumentInput.PointerPhase) -> DocumentInput {
                DocumentInput(
                    documentID: ObjectIdentifier(page.document),
                    action: .pointer(
                        phase,
                        target: ObjectIdentifier(control),
                        focus: nil,
                        mouse: MouseEventDetails()
                    )
                )
            }
            func advance(_ event: DocumentInput? = nil) async throws {
                guard let update = try await page.runDueTask(session: session, input: event) else {
                    throw BenchmarkError.invalidResult("Missing visibility update")
                }
                _ = update.applyLayout(to: &layout)
            }
            func paint() throws -> CGImage {
                let current = layout ?? page.makeLayout(viewport: viewport)
                layout = current
                return try SoftwareRenderer.render(current.paint(scroll: 0).displayList)
            }

            return Trial.asynchronous(
                {
                    var images: [CGImage] = []
                    for _ in 0..<2 {
                        try await advance(input(.down))
                        try await advance(input(.up))
                        images.append(try paint())
                        guard let frame = page.nextTaskDeadline else {
                            throw BenchmarkError.invalidResult("Missing visibility frame")
                        }
                        clock.withLock { $0 = frame }
                        try await advance()
                        images.append(try paint())
                    }
                    return images
                },
                check: { images in
                    let row = SIMD4<UInt8>(34, 51, 68, 255)
                    let active = SIMD4<UInt8>(204, 102, 34, 255)
                    let panel = SIMD4<UInt8>(85, 170, 119, 255)
                    let states = [(active, row), (active, panel), (row, panel), (row, row)]
                    return page.nextTaskDeadline == nil && images.count == states.count
                        && zip(images, states).allSatisfy { image, colors in
                            image.checkPixels(size: viewport) { pixel in
                                pixel(8, 8) == colors.0 && pixel(8, Int(rowHeight) + 8) == colors.1
                            }
                        }
                }
            )
        }
    }

    private static func markup(attribute: String?) -> String {
        let attributeName = attribute.map { "\"\($0)\"" } ?? "null"
        let hoverClass = attribute == nil ? " class=hover" : ""
        return """
            <!doctype html>
            <style>
              body { margin: 0 }
              .row { height: \(rowHeight)px; background: #223344 }
              .hover #subject:hover, #subject[data-tone] { background: #cc6622 }
              #subject[data-height] { height: \(expandedHeight)px }
            </style>
            <main\(hoverClass)><div id=subject class=row></div><div id=driver class=row></div>
            \(String(repeating: "<div class=row></div>", count: rows - 2))</main>
            <script>
              const attribute = \(attributeName);
              const subject = document.getElementById("subject");
              document.querySelector("main").addEventListener("mousemove", event => {
                if (attribute === null) return;
                if (event.target === subject) subject.setAttribute(attribute, "");
                else subject.removeAttribute(attribute);
              });
            </script>
            """
    }
}
