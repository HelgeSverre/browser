import CryptoKit
import Foundation
import ImageIO
import Metal

private struct FixturePlan: Decodable {
    let directory: String
    let exact: Set<String>
    let smoke: [String: [Int]]
}

private struct Asset: Decodable {
    let name: String?
    let path: String
    let sha256: String?
    let fixtureSHA256: String?
    let bytes: Int?
    let viewportCSSPixels: [Int]?
}

private struct Rendering: Decodable {
    let viewportCSSPixels: [Int]?
    let viewportsCSSPixels: [String: [Int]]?
}

private struct Manifest: Decodable {
    let fixtureDocument: Asset
    let sourceDocument: Asset
    let reference: Asset?
    let references: [Asset]?
    let assets: [Asset]
    let rendering: Rendering
}

private struct Viewport {
    let name: String
    let width: Int
    let height: Int
    let reference: URL?

    init(name: String, size: [Int], reference: URL? = nil) {
        guard !name.isEmpty, !name.contains("/"), size.count == 2,
              size.allSatisfy({ (1...8192).contains($0) }), size[0] * size[1] <= 16_777_216
        else { fail("Invalid viewport \(name) \(size)") }
        self.name = name
        width = size[0]
        height = size[1]
        self.reference = reference
    }
}

private let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
private let fixtures = ProcessInfo.processInfo.environment["ACCEPTANCE_FIXTURES"].map {
    URL(fileURLWithPath: $0, isDirectory: true).standardizedFileURL
} ?? root.appending(path: "agent/fixtures")
private let output = root.appending(path: "agent/output/acceptance")
private let snapshot = root.appending(path: ".build/release/Snapshot")

private func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("\(message)\n".utf8))
    exit(EXIT_FAILURE)
}

private func validate(_ condition: Bool, _ message: String) {
    guard condition else { fail(message) }
}

private func fixtureURL(_ root: URL, path: String) -> URL {
    let url = root.appending(path: path).standardizedFileURL
    validate(url.path.hasPrefix(root.path + "/"), "Fixture path escapes its directory: \(path)")
    return url
}

private func checksum(_ bytes: Data) -> String {
    SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
}

@discardableResult
private func validateAsset(_ asset: Asset, in fixture: URL) -> URL {
    let url = fixtureURL(fixture, path: asset.path)
    let bytes: Data
    do { bytes = try Data(contentsOf: url) }
    catch { fail("Missing fixture input \(asset.path): \(error.localizedDescription)") }
    guard let digest = asset.fixtureSHA256 ?? asset.sha256 else { fail("Fixture input has no digest: \(asset.path)") }
    validate(checksum(bytes) == digest, "Unexpected fixture drift in \(asset.path)")
    if let expectedSize = asset.bytes {
        validate(bytes.count == expectedSize, "Unexpected byte count in \(asset.path)")
    }
    return url
}

private func dimensions(of url: URL) -> (width: Int, height: Int) {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
        fail("Unreadable reference image: \(url.path)")
    }
    return (image.width, image.height)
}

private func render(
    _ viewport: Viewport, input: URL, name: String, flags: [String] = []
) -> (image: URL, differs: Bool) {
    let image = output.appending(path: "\(name).png")
    let process = Process()
    process.executableURL = snapshot
    var arguments = [input.path, image.path, String(viewport.width), String(viewport.height)] + flags
    if let reference = viewport.reference {
        arguments += ["--compare", reference.path, output.appending(path: "\(name)-diff.png").path]
    }
    process.arguments = arguments
    print("Rendering \(name) at \(viewport.width) × \(viewport.height)")
    do { try process.run() }
    catch { fail("Could not launch Snapshot for \(name): \(error.localizedDescription)") }
    process.waitUntilExit()
    let differs = viewport.reference != nil && process.terminationStatus == 3
    validate(process.terminationReason == .exit && (process.terminationStatus == 0 || differs),
             "Snapshot \(name) failed with status \(process.terminationStatus)")
    validate(dimensions(of: image) == (viewport.width, viewport.height), "Unexpected dimensions for \(name)")
    return (image, differs)
}

private func viewports(for plan: FixturePlan, manifest: Manifest, fixture: URL) -> [Viewport] {
    let references: [Asset]
    switch (manifest.reference, manifest.references) {
    case (let single?, nil): references = [single]
    case (nil, let many?) where !many.isEmpty: references = many
    default: fail("Expected one reference format for \(plan.directory)")
    }
    var names = Set<String>()
    var viewports = references.map { reference in
        guard let name = reference.name ?? (references.count == 1 ? "desktop" : nil),
              names.insert(name).inserted, plan.smoke[name] == nil else {
            fail("Missing or duplicate viewport name for \(reference.path)")
        }
        let declared = manifest.rendering.viewportsCSSPixels?[name] ?? manifest.rendering.viewportCSSPixels
        guard let size = reference.viewportCSSPixels ?? declared, declared == nil || declared == size else {
            fail("Inconsistent viewport for \(reference.path)")
        }
        let url = validateAsset(reference, in: fixture)
        let viewport = Viewport(name: name, size: size, reference: url)
        validate(dimensions(of: url) == (viewport.width, viewport.height), "Reference size changed for \(name)")
        return viewport
    }
    validate(plan.exact.isSubset(of: names), "Missing required reference for \(plan.directory)")
    viewports += plan.smoke.sorted(by: { $0.key < $1.key }).map { Viewport(name: $0.key, size: $0.value) }
    return viewports
}

private func runScriptSmokeTest() {
    let document = output.appending(path: "script.html")
    do {
        try """
        <!doctype html><style>body {margin:0} .done {width:100%;height:64px;background:#137348}</style>
        <div id="result"></div><script>
        let el = document.getElementById("result");
        el.className = "done";
        </script>
        """.write(to: document, atomically: true, encoding: .utf8)
    } catch { fail("Could not write script smoke test: \(error.localizedDescription)") }
    let viewport = Viewport(name: "script", size: [64, 64])
    let image = render(viewport, input: document, name: "script", flags: ["--scripts"]).image
    guard let source = CGImageSourceCreateWithURL(image as CFURL, nil),
          let outputImage = CGImageSourceCreateImageAtIndex(source, 0, nil),
          let context = CGContext(
              data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 256,
              space: CGColorSpace(name: CGColorSpace.sRGB)!,
              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
          ) else { fail("Could not inspect script smoke test") }
    context.draw(outputImage, in: CGRect(x: 0, y: 0, width: 64, height: 64))
    let pixels = context.data!.assumingMemoryBound(to: UInt8.self)
    for index in stride(from: 0, to: 64 * 64 * 4, by: 4) {
        validate(
            pixels[index] == 19 && pixels[index + 1] == 115 && pixels[index + 2] == 72 && pixels[index + 3] == 255,
            "Script-driven CSS paint failed"
        )
    }
}

private func run() throws {
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    validate(FileManager.default.isExecutableFile(atPath: snapshot.path), "Build the release Snapshot first")
    let plans = try JSONDecoder().decode(
        [FixturePlan].self, from: Data(contentsOf: root.appending(path: "agent/fixtures/acceptance.json")))
    validate(plans.contains { !$0.exact.isEmpty }, "Missing exact-match gate")
    let metal = MTLCreateSystemDefaultDevice() != nil
    if !metal { print("Metal unavailable. Skipping GPU comparisons.") }
    var failures = [String]()
    runScriptSmokeTest()
    for plan in plans {
        let fixture = fixtureURL(fixtures, path: plan.directory)
        let manifest = try JSONDecoder().decode(
            Manifest.self, from: Data(contentsOf: fixture.appending(path: "provenance.json")))
        for asset in manifest.assets + [manifest.sourceDocument] { validateAsset(asset, in: fixture) }
        let input = validateAsset(manifest.fixtureDocument, in: fixture)
        for viewport in viewports(for: plan, manifest: manifest, fixture: fixture) {
            let name = "\(plan.directory)-\(viewport.name)"
            let cpu = render(viewport, input: input, name: "\(name)-cpu")
            if cpu.differs && plan.exact.contains(viewport.name) { failures.append(name) }
            if metal { _ = render(viewport, input: input, name: "\(name)-metal", flags: ["--metal"]) }
        }
    }
    if !failures.isEmpty {
        print("Exact reference comparisons failed for \(failures.joined(separator: ", "))")
        exit(3)
    }
}

do { try run() }
catch { fail("Acceptance could not finish: \(error)") }
