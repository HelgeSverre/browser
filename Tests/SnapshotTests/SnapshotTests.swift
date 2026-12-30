import CoreGraphics
import Foundation
import Metal
import PixelTest
import Synchronization
import Testing

@testable import Snapshot

@Suite("Snapshot options")
struct SnapshotTests {
    private func run(_ arguments: [String]) async -> (status: Int32, output: String, errors: String) {
        let transcript = Mutex((output: "", errors: ""))
        let status = await Snapshot.run(
            arguments,
            write: { text in transcript.withLock { $0.output += text } },
            diagnose: { text in transcript.withLock { $0.errors += text } }
        )
        let text = transcript.withLock { $0 }
        return (status, text.output, text.errors)
    }

    /// The bytes of each pixel, from the top left.
    private func pixels(of image: CGImage) throws -> [UInt8] {
        var rgba = [UInt8](repeating: 0, count: image.width * image.height * 4)
        try rgba.withUnsafeMutableBytes { bytes in
            let bitmap = try #require(
                CGContext(
                    data: bytes.baseAddress,
                    width: image.width,
                    height: image.height,
                    bitsPerComponent: 8,
                    bytesPerRow: image.width * 4,
                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                        | CGBitmapInfo.byteOrder32Big.rawValue
                )
            )
            bitmap.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return rgba
    }

    @Test func listMarkersPaintOutsideAndInsideTheirItems() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appending(path: "index.html")
        let output = folder.appending(path: "result.png")
        try """
        <!DOCTYPE html>
        <style>body{margin:0;font:16px/20px Times;color:red}ul{margin:0;padding-left:20px}</style>
        <ul style="list-style-type:square"><li><li style="list-style-position:inside"></ul>
        """.write(to: source, atomically: true, encoding: .utf8)
        let result = await run([source.path, output.path, "40", "40"])
        try #require(result.status == 0, "\(result.errors)")
        let image = try PNG.read(output)
        let rgba = try pixels(of: image)
        func columns(_ rows: Range<Int>) -> Set<Int> {
            Set(rows.flatMap { y in (0..<40).filter { rgba[(y * 40 + $0) * 4 + 1] == 0 } })
        }
        #expect(columns(0..<20) == Set(4..<9))
        #expect(columns(20..<40) == Set(20..<25))
    }

    private func flags(_ options: Options) -> [Bool] {
        [
            options.fullPage, options.classicScrollbars, options.metal, options.scripts,
            options.diagnostics, options.trace,
        ]
    }

    @Test(arguments: [false, true])
    func canvasImageDataPaintsClippedRowsAndReplacesTransparentPixels(metal: Bool) async throws {
        if metal && MTLCreateSystemDefaultDevice() == nil { return }
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appending(path: "index.html")
        let output = folder.appending(path: "result.png")
        try """
        <style>body{margin:0;background:black}canvas{display:block}</style>
        <body><script>
          const c = document.createElement("canvas");
          c.width = 2; c.height = 2;
          const ctx = c.getContext("2d");
          const p = ctx.createImageData(3, 2);
          p.data.set([0,0,0,0, 300,-2,0,255, 0,0,255,255]);
          p.data[17] = 251.5; p.data[19] = 300;
          p.data.set([255,0,0,128], 20);
          ctx.putImageData(p, -1, 0);
          p.data[4] = 0;
          ctx.putImageData(p, 1, 0, 1, 1, -1, -1);
          document.body.append(c);
        </script>
        """.write(to: source, atomically: true, encoding: .utf8)
        let arguments = [source.path, output.path, "2", "2", "--scripts", "--diagnostics"]
        let result = await run(arguments + (metal ? ["--metal"] : []))
        try #require(result.status == 0, "\(result.errors)")
        #expect(result.output.isEmpty)
        let rgba = try pixels(of: PNG.read(output))
        #expect(rgba == [255, 0, 0, 255, 0, 0, 0, 255, 0, 252, 0, 255, 128, 0, 0, 255])
    }

    @Test("Options may precede or follow the page, the image and the viewport size")
    func options() throws {
        let plain = try #require(try Options.parse(["page.html", "page.png", "320", "200"]))
        #expect(plain.input.isFileURL)
        #expect(plain.input.lastPathComponent == "page.html")
        #expect(plain.output.lastPathComponent == "page.png")
        #expect(plain.width == 320)
        #expect(plain.height == 200)
        #expect(plain.scale == 1)
        #expect(flags(plain) == Array(repeating: false, count: 6))
        #expect(plain.comparison == nil)

        let full = try #require(
            try Options.parse([
                "--scripts", "https://example.com/a?b=1", "page.png", "8192", "1", "--scale", "2",
                "--full-page", "--classic-scrollbars", "--metal", "--diagnostics", "--trace",
                "--compare", "old.png", "diff.png",
            ])
        )
        #expect(full.input.absoluteString == "https://example.com/a?b=1")
        #expect(full.width == 8192)
        #expect(full.scale == 2)
        #expect(flags(full) == Array(repeating: true, count: 6))
        #expect(full.comparison?.reference.lastPathComponent == "old.png")
        #expect(full.comparison?.difference.lastPathComponent == "diff.png")
        #expect(try Options.parse(["page.html", "page.png", "4096", "4096", "--scale", "4"]) != nil)
        #expect(try Options.parse(["page.html", "page.png", "8192", "8192", "--scale", "2"]) != nil)
        #expect(try Options.parse(["page.html", "page.png", "8", "9000", "--scale", "5"]) != nil)
        #expect(
            try Options.parse(["page.html", "page.png", "8192", "100", "--scale", "4", "--metal"]) != nil
        )
        #expect(try Options.parse(["--help"]) == nil)

        let scripted = try #require(
            try Options.parse([
                "page.html", "page.png", "320", "200", "--eval", "a()", "--eval", "b()", "--wait", "50",
            ])
        )
        #expect(scripted.scripts)
        #expect(scripted.scriptsToEvaluate == ["a()", "b()"])
        #expect(scripted.wait == .milliseconds(50))
    }

    @Test(
        "Invalid arguments and viewports beyond the render limits return status 2",
        arguments: [
            (["page.html", "page.png", "320"], "Missing required argument <height>"),
            (["page.html", "page.png", "0", "200"], "Invalid value '0' for <width>"),
            (
                ["page.html", "page.png", "320", "200", "--scale", "0"],
                "Invalid value '0' for --scale <factor>"
            ),
            (["page.html", "page.png", "320", "200", "--scale"], "Option '--scale' requires <factor>"),
            (["page.html", "page.png", String(Int.max), "2"], "exceeds the render limits"),
            (
                ["page.html", "page.png", "320", "200", "--compare", "old.png"],
                "Option '--compare' requires <reference.png> <diff.png>"
            ),
            (["page.html", "page.png", "320", "200", "--gpu"], "Unknown option '--gpu'"),
        ]
    )
    func usageErrors(_ arguments: [String], _ reason: String) async {
        let result = await run(arguments)
        #expect(result.status == 2)
        #expect(result.errors.contains(reason))
        #expect(
            result.errors.contains("Usage: Snapshot [options] <file-or-url> <output.png> <width> <height>")
        )
        #expect(result.output.isEmpty)
    }

    @Test(arguments: [false, true])
    func fullPageCaptureCanExceedASingleTexture(metal: Bool) async throws {
        if metal && MTLCreateSystemDefaultDevice() == nil { return }
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "page.html")
        let image = folder.appending(path: "page.png")
        try Data("<body style='margin:0;height:20000px'>".utf8).write(to: file)
        let result = await run([file.path, image.path, "4", "8", "--full-page"] + (metal ? ["--metal"] : []))
        try #require(result.status == 0)
        #expect(try PNG.read(image).height == 20_000)
    }

    @Test(arguments: [false, true])
    func captureStopsAtWindowLoad(missing: Bool) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func file(_ name: String) -> String { folder.appending(path: name).path }
        let box = "<body style='margin:0'><div style='height:8px;background:red'></div>"
        let html =
            box + """
                <script>
                  const script = document.createElement("script");
                  script.src = "change.js";
                  script.onerror = () => { document.title = "missing"; };
                  window.addEventListener("load", () => {
                    document.title += " loaded";
                    document.querySelector("div").style.backgroundColor = "green";
                    setTimeout(() => { document.title = "late"; }, 0);
                  });
                  document.head.appendChild(script);
                </script>
                """
        if !missing {
            try Data("document.title = 'ran';".utf8).write(to: folder.appending(path: "change.js"))
        }
        try Data(html.utf8).write(to: folder.appending(path: "page.html"))
        let reference = box.replacingOccurrences(of: "red", with: "green")
        try Data(reference.utf8).write(to: folder.appending(path: "reference.html"))
        let expected = await run([file("reference.html"), file("reference.png"), "8", "8"])
        try #require(expected.status == 0)
        let result = await run([
            file("page.html"), file("shot.png"), "8", "8", "--scripts",
            "--compare", file("reference.png"), file("diff.png"),
        ])
        #expect(result.output.hasPrefix(missing ? "missing loaded · " : "ran loaded · "))
        #expect(result.status == 0, "\(result.output) \(result.errors)")
    }

    @Test("Help succeeds, a failed load returns status 1 and differing pixels return status 3")
    func exitStatus() async throws {
        let help = await run(["--help"])
        #expect(help.status == 0)
        #expect(help.output.contains("--compare <reference.png> <diff.png>"))

        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func file(_ name: String) -> String { folder.appending(path: name).path }
        let red = file("red.html")
        let control = "<body style='margin:0'><div style='width:4px;height:4px;background:red'></div>"
        try Data(control.utf8).write(to: URL(fileURLWithPath: red))
        let motion = file("motion.html")
        let motionHTML = """
            <style>
            body { margin:0 }
            div { width:4px; height:4px; background:blue }
            @media (prefers-reduced-motion: reduce) { div { background:red } }
            </style><div></div>
            """
        try Data(motionHTML.utf8).write(to: URL(fileURLWithPath: motion))

        let reference = await run([red, file("red.png"), "8", "8"])
        #expect(reference.status == 0)
        #expect(reference.errors.isEmpty)

        let same = await run([
            motion, file("same.png"), "8", "8", "--reduced-motion", "--compare", file("red.png"),
            file("same-diff.png"),
        ])
        #expect(same.status == 0)
        #expect(same.output.hasSuffix("0 of 64 pixels differ\n"))

        let changed = await run([
            motion, file("blue.png"), "8", "8", "--compare", file("red.png"), file("blue-diff.png"),
        ])
        #expect(changed.status == 3)
        #expect(changed.output.hasSuffix("16 of 64 pixels differ\n"))
        #expect(try PNG.read(URL(fileURLWithPath: file("blue-diff.png"))).width == 8)

        let measure = """
            <style>body { margin:0; height:100vh }</style><body><script>
              const box = document.body.getBoundingClientRect();
              document.title = [box.width, box.height].join();
            </script>
            """
        try Data(measure.utf8).write(to: folder.appending(path: "measure.html"))
        let measured = await run([
            file("measure.html"), file("measure.png"), "24", "18", "--scripts", "--scale", "2",
        ])
        #expect(measured.output.hasPrefix("24,18 · "))

        let missing = await run([file("missing.html"), file("missing.png"), "8", "8"])
        #expect(missing.status == 1)
        #expect(!missing.errors.isEmpty)
        let quiet = await run([file("missing.html"), file("missing.png"), "8", "8", "--diagnostics"])
        #expect(quiet.status == 1)
        #expect(quiet.errors == "Snapshot failed\n")

        let html = "<title>private</title><script>missingBinding()</script><script>throw 'secret'</script>"
        try Data(html.utf8).write(to: folder.appending(path: "script.html"))
        let report = await run([
            file("script.html"), file("script.png"), "8", "8", "--scripts", "--diagnostics", "--trace",
        ])
        #expect(report.status == 0)
        #expect(report.errors.isEmpty)
        #expect(report.output == "Script runtime failure (ReferenceError, other exception)\n")
    }

    @Test func evalAndWaitRunAfterLoad() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let page = folder.appending(path: "page.html")
        let output = folder.appending(path: "page.png")
        try """
        <button onclick="setTimeout(() => { document.title = 'updated'; }, 10)">go</button>
        """.write(to: page, atomically: true, encoding: .utf8)
        let result = await run([
            page.path, output.path, "32", "32",
            "--eval", "document.querySelector('button').click()",
            "--wait", "80",
        ])
        try #require(result.status == 0, "\(result.errors)")
        #expect(result.output.hasPrefix("updated · "))
    }

    @Test func clientRectangleTraceIncludesTransforms() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let page = folder.appending(path: "page.html")
        let output = folder.appending(path: "page.png")
        try """
        <style>body{margin:0}div{width:10px;height:20px;transform:rotate(90deg);transform-origin:0 0}</style>
        <div></div>
        """.write(to: page, atomically: true, encoding: .utf8)

        let layout = await run([page.path, output.path, "40", "20", "--trace"])
        let client = await run([page.path, output.path, "40", "20", "--trace", "--trace-client-rects"])
        try #require(layout.status == 0, "\(layout.errors)")
        try #require(client.status == 0, "\(client.errors)")
        #expect(layout.output.contains("div  (0.0, 0.0, 10.0, 20.0)"))
        #expect(client.output.contains("div  (-20.0, 0.0, 20.0,"))
    }
}
