import Foundation

let files = FileManager.default
let root = URL(fileURLWithPath: files.currentDirectoryPath)
let identifier = "no.helgesverre.browser"
let arguments = Array(CommandLine.arguments.dropFirst())
let applications = files.homeDirectoryForCurrentUser.appending(path: "Applications")
let installed = applications.appending(path: "Browser.app")
let bundle = root.appending(path: "dist/Browser.app")

func verifyOwnership(_ url: URL) throws {
    guard files.fileExists(atPath: url.path) else { return }
    let plist = try Data(contentsOf: url.appending(path: "Contents/Info.plist"))
    struct BundleIdentity: Decodable {
        let CFBundleIdentifier: String
    }
    let identity = try PropertyListDecoder().decode(BundleIdentity.self, from: plist)
    guard identity.CFBundleIdentifier == identifier,
        try url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true
    else {
        throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: url.path])
    }
}

func replace(_ url: URL, with staged: URL) throws {
    try verifyOwnership(url)
    if files.fileExists(atPath: url.path) {
        _ = try files.replaceItemAt(url, withItemAt: staged)
    } else {
        try files.moveItem(at: staged, to: url)
    }
}

func build(_ configuration: String) throws {
    let version = try String(contentsOf: root.appending(path: "VERSION"), encoding: .utf8).trimmingCharacters(
        in: .whitespacesAndNewlines
    )
    let output = bundle.deletingLastPathComponent()
    let staged = output.appending(path: "\(UUID()).app")
    defer { try? files.removeItem(at: staged) }
    try files.createDirectory(at: staged.appending(path: "Contents/MacOS"), withIntermediateDirectories: true)
    let executable = root.appending(path: ".build/\(configuration)/Browser")
    try files.copyItem(at: executable, to: staged.appending(path: "Contents/MacOS/Browser"))

    // Launch Services can choose the URL schemes of an older copy with the same identifier and
    // build number. Use the executable's timestamp so repackaging the same build keeps its number.
    let built = try executable.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate

    let plist: [String: Any] = [
        "CFBundleIdentifier": identifier,
        "CFBundleName": "Browser",
        "CFBundleExecutable": "Browser",
        "CFBundleDisplayName": "Browser",
        "CFBundleInfoDictionaryVersion": "6.0",
        "CFBundlePackageType": "APPL",
        "CFBundleVersion": String(Int((built ?? Date()).timeIntervalSince1970)),
        "CFBundleShortVersionString": version,
        "LSMinimumSystemVersion": "15.0",
        "NSPrincipalClass": "NSApplication",
        "NSAppleScriptEnabled": true,
        "OSAScriptingDefinition": "Browser.sdef",
        // An application that opens both schemes can be the default web browser.
        "CFBundleURLTypes": [
            [
                "CFBundleURLName": "Web address",
                "CFBundleTypeRole": "Viewer",
                "CFBundleURLSchemes": ["http", "https"],
            ],
            [
                "CFBundleURLName": "Gopher address",
                "CFBundleTypeRole": "Viewer",
                "CFBundleURLSchemes": ["gopher"],
            ],
            [
                "CFBundleURLName": "Gemini address",
                "CFBundleTypeRole": "Viewer",
                "CFBundleURLSchemes": ["gemini"],
            ],
            [
                "CFBundleURLName": "File server address",
                "CFBundleTypeRole": "Viewer",
                "CFBundleURLSchemes": ["ftp", "ftpes", "ftps", "sftp"],
            ],
        ],
        // Explicit HTTP navigations and their resources use URLSession in our own engine.
        "NSAppTransportSecurity": ["NSAllowsArbitraryLoads": true],
        "CFBundleIconFile": "AppIcon",
        "NSCameraUsageDescription": "Allow camera access for websites you explicitly approve.",
        "NSMicrophoneUsageDescription": "Allow microphone access for websites you explicitly approve.",
        "NSHumanReadableCopyright": "Copyright © 2026 Helge Sverre",
        "LSApplicationCategoryType": "public.app-category.productivity",
    ]

    try files.createDirectory(
        at: staged.appending(path: "Contents/Resources"),
        withIntermediateDirectories: true
    )
    try files.copyItem(
        at: root.appending(path: "Tools/AppIcon.icns"),
        to: staged.appending(path: "Contents/Resources/AppIcon.icns")
    )
    try files.copyItem(
        at: root.appending(path: "Tools/Browser.sdef"),
        to: staged.appending(path: "Contents/Resources/Browser.sdef")
    )
    try files.copyItem(
        at: root.appending(path: ".build/webrtc-openssl/openssl-4.1.1/LICENSE.txt"),
        to: staged.appending(path: "Contents/Resources/OpenSSL-LICENSE.txt")
    )
    let terminalFonts = "Terminal_TerminalFonts.bundle"
    try files.copyItem(
        at: root.appending(path: ".build/\(configuration)/\(terminalFonts)"),
        to: staged.appending(path: "Contents/Resources/\(terminalFonts)")
    )
    let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    try data.write(to: staged.appending(path: "Contents/Info.plist"))
    let sign = Process()
    sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
    sign.arguments = [
        "--force", "--sign", "-",
        "--entitlements", root.appending(path: "Tools/Browser.entitlements").path,
        staged.path,
    ]
    try sign.run()
    sign.waitUntilExit()
    guard sign.terminationStatus == 0 else { throw CocoaError(.executableLoad) }
    try replace(bundle, with: staged)
    if arguments.last == "install" {
        try files.createDirectory(at: applications, withIntermediateDirectories: true)
        let copy = applications.appending(path: "\(UUID()).app")
        defer { try? files.removeItem(at: copy) }
        try files.copyItem(at: bundle, to: copy)
        try replace(installed, with: copy)
    }
}

do {
    switch arguments.first {
    case "uninstall":
        try verifyOwnership(installed)
        if files.fileExists(atPath: installed.path) { try files.removeItem(at: installed) }
    case "debug", "release": try build(arguments[0])
    default:
        print("Usage: swift Tools/Bundle.swift debug | release [install] | uninstall")
        exit(2)
    }
} catch {
    FileHandle.standardError.write(Data("Bundle error: \(error)\n".utf8))
    exit(1)
}
