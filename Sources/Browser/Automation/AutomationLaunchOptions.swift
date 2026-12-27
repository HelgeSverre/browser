import Commands
import CoreGraphics
import Foundation
import Profile
import Web

/// Parsed launch flags controlling headless execution, profile selection, appearance, and automation.
struct AutomationLaunchOptions: Sendable, Equatable {
    var remoteDebuggingPort: UInt16?
    var remoteDebuggingAddress: String = "127.0.0.1"
    var headless: Bool = false
    var windowSize: CGSize?
    var profilePath: String?
    var appearance: Settings.ColorMode?
    var initialAddress: String?
    /// What `--ad-blocker` asks for. Nil leaves it to the kind of launch.
    var adBlocker: Bool?
    /// Explicit `--no-jit` / `--jit` override for new JavaScript realms.
    var jitMode: WebJITMode?

    /// Whether this launch replaces the user's choice. Scripts and tests need pages as they are, and a
    /// profile in memory would download every list again at each launch.
    @MainActor func adBlocking(for profile: UserProfile) -> Bool? {
        if let adBlocker { return adBlocker }
        return headless || remoteDebuggingPort != nil || profile.location == .memory ? false : nil
    }

    private static let remoteDebuggingPortOption = Option<String>(
        "remote-debugging-port",
        valueName: "port",
        repeatable: true,
        help: "Enable the localhost automation server on this port (0 for ephemeral)."
    )
    private static let remoteDebuggingAddressOption = Option<String>(
        "remote-debugging-address",
        valueName: "host",
        repeatable: true,
        help: "Loopback address for the automation server."
    ) { normalizedLoopbackAddress($0) }
    private static let headlessOption = Option<Bool>(
        "headless",
        valueName: "mode",
        repeatable: true,
        implicitValue: true,
        help: "Run without opening windows."
    ) { parseHeadless($0) }
    private static let windowSizeOption = Option<CGSize>(
        "window-size",
        valueName: "width,height",
        repeatable: true,
        help: "Default viewport size for headless execution."
    ) { parseWindowSize($0) }
    private static let profileOption = Option<String>(
        "profile",
        valueName: "dir",
        repeatable: true,
        help: "Directory holding persistent profile data."
    )
    private static let appearanceOption = Option<String>(
        "appearance",
        valueName: "mode",
        repeatable: true,
        help: "Override the color mode for this launch (light, dark, or system)."
    )
    private static let adBlockerOption = Option<Bool>(
        "ad-blocker",
        valueName: "mode",
        repeatable: true,
        implicitValue: true,
        help: "Turn the adblocker on or off (on or off) for this launch."
    ) { ["on": true, "true": true, "1": true, "off": false, "false": false, "0": false][$0.lowercased()] }
    private static let noJITOption = Flag("no-jit", help: "Disable baseline JavaScript JIT compilation.")
    private static let jitOption = Option<WebJITMode>(
        "jit",
        valueName: "mode",
        repeatable: true,
        help: "Baseline JavaScript JIT mode: auto, off, or force."
    ) { WebJITMode(rawValue: $0.lowercased()) }
    private static let ignoredValueFlags: [Option<String>] = [
        "user-data-dir",
        "window-position",
        "proxy-server",
        "proxy-bypass-list",
        "lang",
        "user-agent",
        "force-device-scale-factor",
    ].map { name in
        Option<String>(
            name,
            valueName: "value",
            repeatable: true,
            help: "Accepted and ignored."
        )
    }
    private static let addresses = RemainingArguments(
        "address",
        help: "Initial address to open."
    )

    static let command = Command(
        "Browser",
        summary: "Launch Browser.",
        parameters: [
            remoteDebuggingPortOption,
            remoteDebuggingAddressOption,
            headlessOption,
            windowSizeOption,
            profileOption,
            appearanceOption,
            adBlockerOption,
            noJITOption,
            jitOption,
        ] + ignoredValueFlags + [addresses]
    )

    /// Parses process launch arguments (skipping `argv[0]`).
    static func parse(_ arguments: [String]) -> AutomationLaunchOptions {
        let parsed: ParsedArguments
        do {
            parsed = try command.parse(Array(arguments.dropFirst()), lenient: true)
        } catch {
            preconditionFailure("Invalid Browser command definition: \(error)")
        }
        return AutomationLaunchOptions(
            remoteDebuggingPort: parsed[remoteDebuggingPortOption].flatMap(parsePort),
            remoteDebuggingAddress: parsed[remoteDebuggingAddressOption] ?? "127.0.0.1",
            headless: parsed[headlessOption] ?? false,
            windowSize: parsed[windowSizeOption],
            profilePath: parsed[profileOption].flatMap { $0.isEmpty ? nil : $0 },
            appearance: parsed[appearanceOption].flatMap(Settings.ColorMode.init(rawValue:)),
            initialAddress: parsed[addresses].first { !$0.isEmpty },
            adBlocker: parsed[adBlockerOption],
            jitMode: parsed[noJITOption] ? .off : parsed[jitOption]
        )
    }

    static func isLoopbackAddress(_ raw: String) -> Bool {
        normalizedLoopbackAddress(raw) != nil
    }

    private static func normalizedLoopbackAddress(_ raw: String) -> String? {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.hasPrefix("["), trimmed.hasSuffix("]"), trimmed.count >= 2 {
            trimmed = String(trimmed.dropFirst().dropLast())
        }
        switch trimmed {
        case "127.0.0.1", "localhost", "::1":
            return trimmed
        default:
            return nil
        }
    }

    private static func parseHeadless(_ raw: String) -> Bool {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "false", "0":
            return false
        default:
            return true
        }
    }

    private static func parsePort(_ raw: String) -> UInt16? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.allSatisfy(\.isASCII) else { return nil }
        return UInt16(trimmed)
    }

    private static func parseWindowSize(_ raw: String) -> CGSize? {
        let separators = CharacterSet(charactersIn: ",xX")
        let parts = raw.components(separatedBy: separators)
        guard parts.count == 2,
            let width = Double(parts[0].trimmingCharacters(in: .whitespaces)),
            let height = Double(parts[1].trimmingCharacters(in: .whitespaces)),
            width > 0, height > 0
        else { return nil }
        return CGSize(width: width, height: height)
    }
}
