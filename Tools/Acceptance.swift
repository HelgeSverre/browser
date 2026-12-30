import CryptoKit
import Foundation
import ImageIO
import Metal

private struct FixturePlan: Decodable {
    let directory: String
    let manifestSHA256: String
    let exact: Set<String>
    let classicScrollbars: Bool?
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
    let reducedMotion: Bool?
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
private let configuredFixtures = ProcessInfo.processInfo.environment["ACCEPTANCE_FIXTURES"]
private let fixtures =
    configuredFixtures.map {
        URL(fileURLWithPath: $0, isDirectory: true).standardizedFileURL
    } ?? root.appending(path: "agent/output/sites")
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
    do { bytes = try Data(contentsOf: url) } catch {
        fail("Missing fixture input \(asset.path): \(error.localizedDescription)")
    }
    guard let digest = asset.fixtureSHA256 ?? asset.sha256 else {
        fail("Fixture input has no digest: \(asset.path)")
    }
    validate(checksum(bytes) == digest, "Unexpected fixture drift in \(asset.path)")
    if let expectedSize = asset.bytes {
        validate(bytes.count == expectedSize, "Unexpected byte count in \(asset.path)")
    }
    return url
}

private func dimensions(of url: URL) -> (width: Int, height: Int) {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
        let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
    else {
        fail("Unreadable reference image: \(url.path)")
    }
    return (image.width, image.height)
}

private func render(
    _ viewport: Viewport,
    input: URL,
    name: String,
    flags: [String] = []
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
    do { try process.run() } catch {
        fail("Could not launch Snapshot for \(name): \(error.localizedDescription)")
    }
    process.waitUntilExit()
    let differs = viewport.reference != nil && process.terminationStatus == 3
    validate(
        process.terminationReason == .exit && (process.terminationStatus == 0 || differs),
        "Snapshot \(name) failed with status \(process.terminationStatus)"
    )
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
            names.insert(name).inserted, plan.smoke[name] == nil
        else {
            fail("Missing or duplicate viewport name for \(reference.path)")
        }
        let declared = manifest.rendering.viewportsCSSPixels?[name] ?? manifest.rendering.viewportCSSPixels
        guard let size = reference.viewportCSSPixels ?? declared, declared == nil || declared == size else {
            fail("Inconsistent viewport for \(reference.path)")
        }
        let url = validateAsset(reference, in: fixture)
        let viewport = Viewport(name: name, size: size, reference: url)
        validate(
            dimensions(of: url) == (viewport.width, viewport.height),
            "Reference size changed for \(name)"
        )
        return viewport
    }
    validate(plan.exact.isSubset(of: names), "Missing required reference for \(plan.directory)")
    viewports += plan.smoke.sorted(by: { $0.key < $1.key }).map { Viewport(name: $0.key, size: $0.value) }
    return viewports
}

private func runScriptSmokeTest(metal: Bool) {
    let document = output.appending(path: "script.html")
    do {
        try """
        <!doctype html><style>
        body {margin:0}
        .done {width:100%;height:64px;background:#137348}
        @media (min-width:96px) { .done {background:#195aa7} }
        </style>
        <div id="result"></div><script>
        let el = document.getElementById("result");
        el.className = "done";
        </script>
        """.write(to: document, atomically: true, encoding: .utf8)
    } catch { fail("Could not write script smoke test: \(error.localizedDescription)") }
    for width in [64, 128] {
        let viewport = Viewport(name: "script", size: [width, 64])
        let expected: [UInt8] = width == 64 ? [19, 115, 72, 255] : [25, 90, 167, 255]
        for useGPU in metal ? [false, true] : [false] {
            let name = "script-\(width)-\(useGPU ? "metal" : "cpu")"
            let flags = useGPU ? ["--scripts", "--metal"] : ["--scripts"]
            let image = render(viewport, input: document, name: name, flags: flags).image
            checkPaint(image, expected: expected)
        }
    }
}

private func checkPaint(_ image: URL, expected: [UInt8]) {
    guard let source = CGImageSourceCreateWithURL(image as CFURL, nil),
        let outputImage = CGImageSourceCreateImageAtIndex(source, 0, nil),
        let space = CGColorSpace(name: CGColorSpace.sRGB),
        let context = CGContext(
            data: nil,
            width: outputImage.width,
            height: outputImage.height,
            bitsPerComponent: 8,
            bytesPerRow: outputImage.width * 4,
            space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let data = context.data
    else { fail("Could not inspect script smoke test") }
    context.draw(outputImage, in: CGRect(x: 0, y: 0, width: context.width, height: context.height))
    let pixels = UnsafeRawBufferPointer(start: data, count: context.bytesPerRow * context.height)
    for index in stride(from: 0, to: pixels.count, by: 4) {
        validate(
            pixels[index..<(index + 4)].elementsEqual(expected),
            "Script-driven CSS paint failed in \(image.lastPathComponent) at pixel \(index / 4)"
        )
    }
}

private func run() throws {
    let arguments = CommandLine.arguments.dropFirst()
    validate(
        arguments.isEmpty || arguments.elementsEqual(["--sites"]),
        "Usage: swift Tools/Acceptance.swift [--sites]"
    )
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    validate(FileManager.default.isExecutableFile(atPath: snapshot.path), "Build the release Snapshot first")
    let metal = MTLCreateSystemDefaultDevice() != nil
    if !metal { print("Metal unavailable. Skipping GPU comparisons.") }
    runScriptSmokeTest(metal: metal)
    guard !arguments.isEmpty || configuredFixtures != nil else {
        print("Self-contained checks passed. Use --sites for exact comparisons with local captures.")
        return
    }
    validate(
        FileManager.default.fileExists(atPath: fixtures.path),
        "Missing local captures at \(fixtures.path). Set ACCEPTANCE_FIXTURES to the capture directory."
    )
    let plans = try JSONDecoder().decode(
        [FixturePlan].self,
        from: Data(contentsOf: root.appending(path: "agent/fixtures/acceptance.json"))
    )
    validate(plans.contains { !$0.exact.isEmpty }, "Missing exact-match gate")
    var failures = [String]()
    for plan in plans {
        let fixture = fixtureURL(fixtures, path: plan.directory)
        let data = try Data(contentsOf: fixture.appending(path: "provenance.json"))
        validate(checksum(data) == plan.manifestSHA256, "Unexpected manifest for \(plan.directory)")
        let manifest = try JSONDecoder().decode(Manifest.self, from: data)
        for asset in manifest.assets + [manifest.sourceDocument] { validateAsset(asset, in: fixture) }
        let input = validateAsset(manifest.fixtureDocument, in: fixture)
        var flags = plan.classicScrollbars == true ? ["--classic-scrollbars"] : []
        if manifest.rendering.reducedMotion == true { flags.append("--reduced-motion") }
        for viewport in viewports(for: plan, manifest: manifest, fixture: fixture) {
            let name = "\(plan.directory)-\(viewport.name)"
            let cpu = render(viewport, input: input, name: "\(name)-cpu", flags: flags)
            if cpu.differs && plan.exact.contains(viewport.name) { failures.append(name) }
            if metal { _ = render(viewport, input: input, name: "\(name)-metal", flags: flags + ["--metal"]) }
        }
    }
    if !failures.isEmpty {
        print("Exact reference comparisons failed for \(failures.joined(separator: ", "))")
        exit(3)
    }
}

do { try run() } catch { fail("Acceptance could not finish: \(error)") }
