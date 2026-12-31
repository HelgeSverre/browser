import Darwin
import Foundation
import Synchronization

/// One identity for requests, windows and workers. Hint selection and
/// permission checks belong to the caller.
package struct UserAgentIdentity: Sendable {
    package struct BrandVersion: Equatable, Sendable {
        package let brand: String
        package let version: String
    }

    private static let brand = "Browser"
    private static let embeddedVersion = String(decoding: PackageResources.VERSION, as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)

    /// Browser's own identity.
    package static let browser: UserAgentIdentity = {
        let bundle = Bundle.main
        let version =
            bundle.object(forInfoDictionaryKey: "CFBundleName") as? String == brand
            ? bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String : nil
        return UserAgentIdentity(appVersion: version)
    }()

    private static let active = Mutex<UserAgentIdentity?>(nil)

    /// The identity new requests and documents take.
    package static var current: UserAgentIdentity { active.withLock { $0 } ?? browser }

    package static func use(_ identity: UserAgentIdentity) {
        active.withLock { $0 = identity }
    }

    /// Other products to compare a site's behavior with.
    package enum Product: Sendable {
        case chrome, firefox, safari
    }

    /// The prefix every current browser on a Mac sends. The platform is frozen at these values.
    private static let compatibility = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7)"

    package let userAgent: String
    package let brands: [BrandVersion]
    package let mobile = false
    package let platform = "macOS"
    package let architecture = platformArchitecture()
    package let bitness = String(Int.bitWidth)
    package let formFactors = ["Desktop"]
    package let fullVersionList: [BrandVersion]
    package let model = ""
    package let platformVersion: String
    package let uaFullVersion: String
    package let wow64 = false
    /// Empty for an identity that has no UA Client Hints.
    package let headers: [ClientHint: String]
    /// The headers a request sends without being asked for them.
    let defaultHeaders: [ClientHint: String]
    /// `navigator.platform`. Pages look for "Mac" in it to choose keyboard shortcuts.
    package let navigatorPlatform = "MacIntel"

    package var hasClientHints: Bool { !brands.isEmpty }

    init(appVersion: String?) {
        // VERSION identifies the browser in both app bundles and standalone tools.
        // It also keeps the legacy header and UA Client Hints mutually consistent.
        let version = appVersion ?? Self.embeddedVersion
        // Describe the default navigator.product and productSub in a comment.
        // Legacy parsers can fall back to the Mozilla compatibility family
        // while Browser remains the product in the header and Client Hints.
        let compatibility = "\(Self.compatibility) (rv: \(version); like Gecko/20100101)"
        self.init(
            userAgent: "\(compatibility) \(Self.brand)/\(version)",
            brands: [Self.brand],
            version: version
        )
    }

    package init(_ product: Product) {
        switch product {
        case .chrome:
            self.init(
                userAgent: Self.compatibility
                    + " AppleWebKit/537.36 (KHTML, like Gecko) Chrome/159.0.0.0 Safari/537.36",
                brands: ["Chromium", "Google Chrome"],
                version: "159.0.8154.113"
            )
        case .firefox:
            self.init(
                userAgent:
                    "Mozilla/5.0 (Macintosh; Intel Mac OS X 10.15; rv:162.0) Gecko/20100101 Firefox/162.0"
            )
        case .safari:
            self.init(
                userAgent: Self.compatibility
                    + " AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.5 Safari/605.1.15"
            )
        }
    }

    /// Nil for text that cannot be sent as a header.
    package init?(custom userAgent: String) {
        guard !userAgent.isEmpty, userAgent.utf8.allSatisfy({ (0x20...0x7E).contains($0) }) else {
            return nil
        }
        self.init(userAgent: userAgent)
    }

    /// - Parameter brands: The names the client hints give; none leaves the hints out.
    private init(userAgent: String, brands names: [String] = [], version: String = "") {
        self.userAgent = userAgent
        uaFullVersion = version
        let os = ProcessInfo.processInfo.operatingSystemVersion
        platformVersion = "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
        guard !names.isEmpty else {
            (brands, fullVersionList, headers, defaultHeaders) = ([], [], [:], [:])
            return
        }
        (brands, fullVersionList) = Self.brandLists(names, version: version)

        let values: [ClientHint: String?] = [
            .ua: StructuredField.versionedList(brands.map { ($0.brand, $0.version) }),
            .uaMobile: StructuredField.boolean(mobile),
            .uaPlatform: StructuredField.string(platform),
            .uaFullVersion: StructuredField.string(uaFullVersion),
            .uaFullVersionList: StructuredField.versionedList(fullVersionList.map { ($0.brand, $0.version) }),
            .uaPlatformVersion: StructuredField.string(platformVersion),
            .uaArch: StructuredField.string(architecture),
            .uaBitness: StructuredField.string(bitness),
            .uaModel: StructuredField.string(model),
            .uaWoW64: StructuredField.boolean(wow64),
            .uaFormFactors: StructuredField.stringList(formFactors),
        ]
        headers = values.compactMapValues { $0 }
        defaultHeaders = headers.filter { $0.key.isDefault }
    }

    // UA Client Hints §4.1.2–3. Seed the GREASE separators and ordering
    // with the significant version so they don't vary by user or request.
    private static func brandLists(_ names: [String], version: String) -> ([BrandVersion], [BrandVersion]) {
        let major = String(version.prefix { $0 != "." })
        let seed = major.utf8.reduce(UInt(0)) { ($0 &* 31) &+ UInt($1) }
        let separators = Array(" ()-./:;=?_")
        let count = UInt(separators.count)
        let first = separators[Int(seed % count)]
        let second = separators[Int(seed / count % count)]
        let arbitrary = "Not\(first)A\(second)Brand"
        let otherMajor = String((major.first?.wholeNumberValue ?? 0) % 9 + 1) + major.dropFirst()
        let otherFull = otherMajor + String(repeating: ".0", count: version.count { $0 == "." })

        func list(_ actual: String, _ other: String) -> [BrandVersion] {
            let products = names.map { BrandVersion(brand: $0, version: actual) }
            let extra = BrandVersion(brand: arbitrary, version: other)
            return seed.isMultiple(of: 2) ? products + [extra] : [extra] + products
        }
        return (list(major, otherMajor), list(version, otherFull))
    }

    private static func platformArchitecture() -> String {
        #if arch(arm64)
            return "arm"
        #elseif arch(x86_64)
            // The platform architecture remains Arm under Rosetta.
            var translated: Int32 = 0
            var size = MemoryLayout.size(ofValue: translated)
            if sysctlbyname("sysctl.proc_translated", &translated, &size, nil, 0) == 0, translated == 1 {
                return "arm"
            }
            return "x86"
        #else
            return ""
        #endif
    }
}
